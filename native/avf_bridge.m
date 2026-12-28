#import "avf_bridge.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <mach/mach.h>
#import <math.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

static void bc_set_err(uint8_t *buf, size_t cap, size_t *out_len, const char *msg) {
    if (out_len) *out_len = 0;
    if (!buf || cap == 0 || !msg) return;
    size_t n = strlen(msg);
    if (n > cap) n = cap;
    memcpy(buf, msg, n);
    if (out_len) *out_len = n;
}

static void bc_set_err_ns(uint8_t *buf, size_t cap, size_t *out_len, NSString *msg) {
    if (!msg) {
        bc_set_err(buf, cap, out_len, "unknown AVFoundation error");
        return;
    }
    const char *utf8 = [msg UTF8String];
    bc_set_err(buf, cap, out_len, utf8 ? utf8 : "unknown AVFoundation error");
}

static NSString *bc_string_from_bytes(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0 || len > 1048576u) return nil;
    if (memchr(bytes, '\0', len) != NULL) return nil;
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

static char *bc_dup_cstr(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0 || len > PATH_MAX) return NULL;
    if (memchr(bytes, '\0', len) != NULL) return NULL;
    char *s = (char *)malloc(len + 1);
    if (!s) return NULL;
    memcpy(s, bytes, len);
    s[len] = '\0';
    return s;
}

static uint32_t bc_container_from_path(NSString *path) {
    NSString *ext = [[path pathExtension] lowercaseString];
    if ([ext isEqualToString:@"mp4"]) return BC_CONTAINER_MP4;
    if ([ext isEqualToString:@"mov"]) return BC_CONTAINER_MOV;
    if ([ext isEqualToString:@"m4v"]) return BC_CONTAINER_M4V;
    return BC_CONTAINER_UNKNOWN;
}

static uint32_t bc_codec_from_track(AVAssetTrack *track) {
    if (!track) return BC_CODEC_UNKNOWN;
    NSArray *descs = track.formatDescriptions;
    if (!descs || descs.count == 0) return BC_CODEC_UNKNOWN;
    CMFormatDescriptionRef fmt = (__bridge CMFormatDescriptionRef)descs[0];
    if (!fmt) return BC_CODEC_UNKNOWN;
    FourCharCode sub = CMFormatDescriptionGetMediaSubType(fmt);
    if (sub == kCMVideoCodecType_H264) return BC_CODEC_H264;
    if (sub == kCMVideoCodecType_HEVC) return BC_CODEC_HEVC;
    return BC_CODEC_UNKNOWN;
}

static uint32_t bc_track_is_hdr(AVAssetTrack *track) {
    if (!track || track.formatDescriptions.count == 0) return 0u;
    CMFormatDescriptionRef fmt = (__bridge CMFormatDescriptionRef)track.formatDescriptions[0];
    if (!fmt) return 0u;
    CFTypeRef tf = CMFormatDescriptionGetExtension(fmt, kCMFormatDescriptionExtension_TransferFunction);
    if (tf && CFGetTypeID(tf) == CFStringGetTypeID()) {
        CFStringRef tfs = (CFStringRef)tf;
        if (CFEqual(tfs, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ) ||
            CFEqual(tfs, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG) ||
            CFEqual(tfs, kCMFormatDescriptionTransferFunction_Linear)) {
            return 1u;
        }
    }
    CFTypeRef log_tf = CMFormatDescriptionGetExtension(fmt, kCMFormatDescriptionExtension_LogTransferFunction);
    if (log_tf != NULL) {
        return 1u;
    }
    CFTypeRef bpc = CMFormatDescriptionGetExtension(fmt, kCMFormatDescriptionExtension_BitsPerComponent);
    if (bpc && CFGetTypeID(bpc) == CFNumberGetTypeID()) {
        int b = 0;
        if (CFNumberGetValue((CFNumberRef)bpc, kCFNumberIntType, &b) && b > 8) {
            return 1u;
        }
    }
    CFTypeRef depth = CMFormatDescriptionGetExtension(fmt, kCMFormatDescriptionExtension_Depth);
    if (depth && CFGetTypeID(depth) == CFNumberGetTypeID()) {
        int d = 0;
        if (CFNumberGetValue((CFNumberRef)depth, kCFNumberIntType, &d) && d > 24) {
            // Note: 24-bit is standard 8bpc RGB; some 10-bit profiles report 30+.
            return 1u;
        }
    }
    return 0u;
}

static int bc_cmp_u64(const void *a, const void *b) {
    uint64_t ua = *(const uint64_t *)a;
    uint64_t ub = *(const uint64_t *)b;
    if (ua < ub) return -1;
    if (ua > ub) return 1;
    return 0;
}

static size_t bc_dedup_sorted_u64(uint64_t *arr, size_t n) {
    if (n <= 1) return n;
    size_t out = 1;
    for (size_t i = 1; i < n; i++) {
        if (arr[i] != arr[out - 1]) {
            arr[out++] = arr[i];
        }
    }
    return out;
}

static size_t bc_map_media_pts_to_track(AVAssetTrack *track, CMTime media_pts, CMTime *out_times, size_t max_out) {
    if (!out_times || max_out == 0) return 0;
    if (!CMTIME_IS_VALID(media_pts) || CMTIME_IS_INDEFINITE(media_pts)) return 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<AVAssetTrackSegment *> *segs = track ? track.segments : nil;
#pragma clang diagnostic pop
    if (!segs || segs.count == 0) {
        out_times[0] = media_pts;
        return 1;
    }
    size_t n = 0;
    for (AVAssetTrackSegment *seg in segs) {
        if (seg.empty) continue;
        CMTimeRange sr = seg.timeMapping.source;
        if (CMTimeRangeContainsTime(sr, media_pts)) {
            CMTime mapped = CMTimeMapTimeFromRangeToRange(media_pts, sr, seg.timeMapping.target);
            if (CMTIME_IS_VALID(mapped) && !CMTIME_IS_INDEFINITE(mapped) && n < max_out) {
                out_times[n++] = mapped;
            }
        }
    }
    return n;
}

static int bc_has_isobmff_ftyp(int fd) {
    uint8_t hdr[12];
    ssize_t n = pread(fd, hdr, sizeof(hdr), 0);
    if (n < 12) return 0;
    return memcmp(hdr + 4, "ftyp", 4) == 0;
}

static int bc_open_regular_ftyp(
    const char *fs_path,
    struct stat *out_st,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len,
    int32_t *out_err_code
) {
    int fd = open(fs_path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        if (out_err_code) *out_err_code = BC_ERR_NOT_FOUND;
        bc_set_err(err_buf, err_cap, err_len, "source file not found or unreadable");
        return -1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        if (out_err_code) *out_err_code = BC_ERR_ARG;
        bc_set_err(err_buf, err_cap, err_len, "source path is not a regular file");
        return -1;
    }
    if (!bc_has_isobmff_ftyp(fd)) {
        close(fd);
        if (out_err_code) *out_err_code = BC_ERR_CORRUPT;
        bc_set_err(err_buf, err_cap, err_len, "invalid container signature: missing ISO BMFF ftyp header");
        return -1;
    }
    if (out_st) *out_st = st;
    return fd;
}

int32_t bc_avf_preflight_source(
    const uint8_t *path_bytes,
    size_t path_len,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        if (!path_bytes || path_len == 0) {
            bc_set_err(err_buf, err_cap, err_len, "invalid source path");
            return BC_ERR_ARG;
        }
        NSString *path = bc_string_from_bytes(path_bytes, path_len);
        if (!path) {
            bc_set_err(err_buf, err_cap, err_len, "invalid UTF-8 file path");
            return BC_ERR_ARG;
        }
        if ([path containsString:@"://"]) {
            bc_set_err(err_buf, err_cap, err_len, "remote URLs are refused: BloodCut v1 is local-file-only");
            return BC_ERR_UNSUPPORTED;
        }
        if (bc_container_from_path(path) == BC_CONTAINER_UNKNOWN) {
            bc_set_err(err_buf, err_cap, err_len, "unsupported container: BloodCut v1 supports MP4, MOV, and M4V only");
            return BC_ERR_UNSUPPORTED;
        }
        const char *fs_path = [path fileSystemRepresentation];
        int32_t ec = BC_ERR_NOT_FOUND;
        int fd = bc_open_regular_ftyp(fs_path, NULL, err_buf, err_cap, err_len, &ec);
        if (fd < 0) return ec;
        close(fd);
        bc_set_err(err_buf, err_cap, err_len, "");
        return BC_OK;
    }
}

void *bc_avf_forbid_refs_options(void) {
    @autoreleasepool {
        NSDictionary *opts = @{
            AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll),
        };
        return (__bridge_retained void *)opts;
    }
}

static uint64_t bc_cmtime_to_ns(CMTime t) {
    if (!CMTIME_IS_VALID(t) || CMTIME_IS_INDEFINITE(t)) return 0;
    double sec = CMTimeGetSeconds(t);
    if (!isfinite(sec) || sec <= 0.0) return 0;
    double ns = sec * 1000000000.0;
    if (ns >= (double)UINT64_MAX) return UINT64_MAX;
    return (uint64_t)llround(ns);
}

static CMTime bc_ns_to_cmtime(uint64_t ns, int32_t timescale) {
    int32_t ts = timescale > 0 ? timescale : 60000;
    double sec = (double)ns / 1000000000.0;
    int64_t val = (int64_t)llround(sec * (double)ts);
    if (val < 0) val = 0;
    return CMTimeMake(val, ts);
}

static AVFileType bc_filetype_for_container(uint32_t container) {
    if (container == BC_CONTAINER_MOV) return AVFileTypeQuickTimeMovie;
    if (container == BC_CONTAINER_M4V) return AVFileTypeAppleM4V;
    return AVFileTypeMPEG4;
}

static void bc_fps_rational(float nominal_fps, uint32_t *out_num, uint32_t *out_den) {
    if (!isfinite(nominal_fps) || nominal_fps <= 0.0f) {
        *out_num = 30u;
        *out_den = 1u;
        return;
    }
    struct { double fps; uint32_t num; uint32_t den; } known[] = {
        { 24.0, 24u, 1u },
        { 25.0, 25u, 1u },
        { 30.0, 30u, 1u },
        { 50.0, 50u, 1u },
        { 60.0, 60u, 1u },
        { 120.0, 120u, 1u },
        { 23.976023976, 24000u, 1001u },
        { 29.970029970, 30000u, 1001u },
        { 59.940059940, 60000u, 1001u },
    };
    for (size_t i = 0; i < sizeof(known) / sizeof(known[0]); i++) {
        if (fabs((double)nominal_fps - known[i].fps) < 0.005) {
            *out_num = known[i].num;
            *out_den = known[i].den;
            return;
        }
    }
    uint32_t num = (uint32_t)llround((double)nominal_fps * 1000.0);
    if (num == 0) num = 30000u;
    *out_num = num;
    *out_den = 1000u;
}

// ---------- Signal & Job Token Registries ----------

#define BC_MAX_SLOTS 64

typedef struct BcSignalSlot {
    uint64_t gen;
    int used;
    dispatch_semaphore_t sem;
} BcSignalSlot;

typedef struct BcJobSlot {
    uint64_t gen;
    int used;
    _Atomic int32_t cancelled;
    _Atomic uint32_t progress_permille;
    _Atomic int32_t state; // 0 = running, 1 = ok, -1 = err
    uint64_t out_bytes;
    uint64_t elapsed_ms;
    char err_msg[512];
    dispatch_semaphore_t done_sem;
} BcJobSlot;

static pthread_mutex_t g_reg_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_next_gen = 1u;
static BcSignalSlot g_signals[BC_MAX_SLOTS];
static BcJobSlot g_jobs[BC_MAX_SLOTS];

static uint64_t bc_pack_token(uint64_t gen, uint32_t slot) {
    return (gen << 8) | (uint64_t)(slot & 0xFFu);
}

uint64_t bc_avf_signal_create(void) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    if (!sem) return 0;
    pthread_mutex_lock(&g_reg_mu);
    for (uint32_t i = 0; i < BC_MAX_SLOTS; i++) {
        if (!g_signals[i].used) {
            uint64_t gen = g_next_gen++;
            g_signals[i].used = 1;
            g_signals[i].gen = gen;
            g_signals[i].sem = sem;
            pthread_mutex_unlock(&g_reg_mu);
            return bc_pack_token(gen, i);
        }
    }
    pthread_mutex_unlock(&g_reg_mu);
    return 0;
}

void bc_avf_signal_fire(uint64_t token) {
    if (token == 0) return;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return;
    dispatch_semaphore_t sem = nil;
    pthread_mutex_lock(&g_reg_mu);
    if (g_signals[slot].used && g_signals[slot].gen == gen) {
        sem = g_signals[slot].sem;
    }
    pthread_mutex_unlock(&g_reg_mu);
    if (sem) dispatch_semaphore_signal(sem);
}

int32_t bc_avf_signal_wait(uint64_t token, uint64_t timeout_ms) {
    if (token == 0) return BC_ERR_ARG;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return BC_ERR_ARG;
    dispatch_semaphore_t sem = nil;
    pthread_mutex_lock(&g_reg_mu);
    if (g_signals[slot].used && g_signals[slot].gen == gen) {
        sem = g_signals[slot].sem;
    }
    pthread_mutex_unlock(&g_reg_mu);
    if (!sem) return BC_ERR_ARG;
    dispatch_time_t dl = (timeout_ms == 0)
        ? DISPATCH_TIME_FOREVER
        : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout_ms * 1000000ULL));
    long r = dispatch_semaphore_wait(sem, dl);
    return r == 0 ? BC_OK : BC_ERR_CANCELLED;
}

void bc_avf_signal_destroy(uint64_t token) {
    if (token == 0) return;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return;
    pthread_mutex_lock(&g_reg_mu);
    if (g_signals[slot].used && g_signals[slot].gen == gen) {
        g_signals[slot].used = 0;
        g_signals[slot].gen = 0;
        g_signals[slot].sem = nil;
    }
    pthread_mutex_unlock(&g_reg_mu);
}

uint64_t bc_avf_job_create(void) {
    pthread_mutex_lock(&g_reg_mu);
    for (uint32_t i = 0; i < BC_MAX_SLOTS; i++) {
        if (!g_jobs[i].used) {
            uint64_t gen = g_next_gen++;
            g_jobs[i].used = 1;
            g_jobs[i].gen = gen;
            atomic_store(&g_jobs[i].cancelled, 0);
            atomic_store(&g_jobs[i].progress_permille, 0u);
            atomic_store(&g_jobs[i].state, 0);
            g_jobs[i].out_bytes = 0;
            g_jobs[i].elapsed_ms = 0;
            g_jobs[i].err_msg[0] = '\0';
            g_jobs[i].done_sem = nil;
            pthread_mutex_unlock(&g_reg_mu);
            return bc_pack_token(gen, i);
        }
    }
    pthread_mutex_unlock(&g_reg_mu);
    return 0;
}

void bc_avf_job_cancel(uint64_t token) {
    if (token == 0) return;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return;
    pthread_mutex_lock(&g_reg_mu);
    if (g_jobs[slot].used && g_jobs[slot].gen == gen) {
        atomic_store(&g_jobs[slot].cancelled, 1);
    }
    pthread_mutex_unlock(&g_reg_mu);
}

int32_t bc_avf_job_is_cancelled(uint64_t token) {
    if (token == 0) return 0;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_reg_mu);
    int32_t c = 0;
    if (g_jobs[slot].used && g_jobs[slot].gen == gen) {
        c = atomic_load(&g_jobs[slot].cancelled);
    }
    pthread_mutex_unlock(&g_reg_mu);
    return c;
}

static void bc_job_set_progress(uint64_t token, uint32_t permille) {
    if (token == 0) return;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return;
    if (permille > 1000u) permille = 1000u;
    pthread_mutex_lock(&g_reg_mu);
    if (g_jobs[slot].used && g_jobs[slot].gen == gen) {
        atomic_store(&g_jobs[slot].progress_permille, permille);
    }
    pthread_mutex_unlock(&g_reg_mu);
}

uint32_t bc_avf_job_progress_permille(uint64_t token) {
    if (token == 0) return 0;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_reg_mu);
    uint32_t p = 0;
    if (g_jobs[slot].used && g_jobs[slot].gen == gen) {
        p = atomic_load(&g_jobs[slot].progress_permille);
    }
    pthread_mutex_unlock(&g_reg_mu);
    return p;
}

static void bc_job_finish(uint64_t token, int32_t ok, uint64_t out_bytes, uint64_t elapsed_ms, const uint8_t *err, size_t err_len) {
    if (token == 0) return;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return;
    dispatch_semaphore_t sem = nil;
    pthread_mutex_lock(&g_reg_mu);
    if (g_jobs[slot].used && g_jobs[slot].gen == gen) {
        g_jobs[slot].out_bytes = out_bytes;
        g_jobs[slot].elapsed_ms = elapsed_ms;
        size_t n = err_len < sizeof(g_jobs[slot].err_msg) - 1 ? err_len : sizeof(g_jobs[slot].err_msg) - 1;
        if (err && n > 0) memcpy(g_jobs[slot].err_msg, err, n);
        g_jobs[slot].err_msg[n] = '\0';
        atomic_store(&g_jobs[slot].state, ok ? 1 : -1);
        sem = g_jobs[slot].done_sem;
    }
    pthread_mutex_unlock(&g_reg_mu);
    if (sem) dispatch_semaphore_signal(sem);
}

int32_t bc_avf_job_poll(
    uint64_t token,
    uint64_t *out_bytes,
    uint64_t *out_elapsed_ms,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    if (out_bytes) *out_bytes = 0;
    if (out_elapsed_ms) *out_elapsed_ms = 0;
    if (err_len) *err_len = 0;
    if (token == 0) return -1;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return -1;
    pthread_mutex_lock(&g_reg_mu);
    if (!g_jobs[slot].used || g_jobs[slot].gen != gen) {
        pthread_mutex_unlock(&g_reg_mu);
        return -1;
    }
    int32_t st = atomic_load(&g_jobs[slot].state);
    if (st != 0) {
        if (out_bytes) *out_bytes = g_jobs[slot].out_bytes;
        if (out_elapsed_ms) *out_elapsed_ms = g_jobs[slot].elapsed_ms;
        bc_set_err(err_buf, err_cap, err_len, g_jobs[slot].err_msg);
    }
    pthread_mutex_unlock(&g_reg_mu);
    return st;
}

void bc_avf_job_wait(uint64_t token) {
    if (token == 0) return;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return;
    dispatch_semaphore_t sem = nil;
    pthread_mutex_lock(&g_reg_mu);
    if (g_jobs[slot].used && g_jobs[slot].gen == gen && atomic_load(&g_jobs[slot].state) == 0) {
        sem = g_jobs[slot].done_sem;
    }
    pthread_mutex_unlock(&g_reg_mu);
    if (sem) dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
}

void bc_avf_job_destroy(uint64_t token) {
    if (token == 0) return;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return;
    pthread_mutex_lock(&g_reg_mu);
    if (g_jobs[slot].used && g_jobs[slot].gen == gen) {
        g_jobs[slot].used = 0;
        g_jobs[slot].gen = 0;
        g_jobs[slot].done_sem = nil;
    }
    pthread_mutex_unlock(&g_reg_mu);
}

// ---------- Container / Magic-Byte Admission & Probe ----------

int32_t bc_avf_probe_asset(
    const void *av_url_asset,
    const uint8_t *path_bytes,
    size_t path_len,
    BcMediaInfo *out_info,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        @try {
            if (!av_url_asset || !out_info || !path_bytes || path_len == 0) {
                bc_set_err(err_buf, err_cap, err_len, "invalid probe arguments");
                return BC_ERR_ARG;
            }
            memset(out_info, 0, sizeof(*out_info));
            NSString *path = bc_string_from_bytes(path_bytes, path_len);
            if (!path) {
                bc_set_err(err_buf, err_cap, err_len, "invalid UTF-8 file path");
                return BC_ERR_ARG;
            }
            // Reject URL-like schemes before touching filesystem or AVFoundation.
            if ([path containsString:@"://"]) {
                bc_set_err(err_buf, err_cap, err_len, "remote URLs are refused: BloodCut v1 is local-file-only");
                return BC_ERR_UNSUPPORTED;
            }

            uint32_t container = bc_container_from_path(path);
            if (container == BC_CONTAINER_UNKNOWN) {
                bc_set_err(err_buf, err_cap, err_len, "unsupported container: BloodCut v1 supports MP4, MOV, and M4V only");
                return BC_ERR_UNSUPPORTED;
            }

            const char *fs_path = [path fileSystemRepresentation];
            struct stat st;
            int32_t ec = BC_ERR_NOT_FOUND;
            int fd = bc_open_regular_ftyp(fs_path, &st, err_buf, err_cap, err_len, &ec);
            if (fd < 0) return ec;
            close(fd);

            AVURLAsset *asset = (__bridge AVURLAsset *)av_url_asset;
            if (!asset.URL || !asset.URL.isFileURL) {
                bc_set_err(err_buf, err_cap, err_len, "non-local media URL refused");
                return BC_ERR_UNSUPPORTED;
            }
            if (asset.hasProtectedContent) {
                bc_set_err(err_buf, err_cap, err_len, "DRM-protected media cannot be edited");
                return BC_ERR_UNSUPPORTED;
            }
            if (!asset.isReadable || !asset.isPlayable) {
                bc_set_err(err_buf, err_cap, err_len, "media file is corrupt or not playable by AVFoundation");
                return BC_ERR_CORRUPT;
            }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            NSArray<AVAssetTrack *> *video_tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
            NSArray<AVAssetTrack *> *audio_tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
#pragma clang diagnostic pop
            if (!video_tracks || video_tracks.count == 0) {
                bc_set_err(err_buf, err_cap, err_len, "no playable video track found");
                return BC_ERR_CORRUPT;
            }

            AVAssetTrack *vtrack = video_tracks[0];
            uint32_t codec = bc_codec_from_track(vtrack);
            if (codec == BC_CODEC_UNKNOWN) {
                bc_set_err(err_buf, err_cap, err_len, "unsupported video codec: BloodCut v1 supports H.264 and HEVC only");
                return BC_ERR_UNSUPPORTED;
            }

            CGRect transformed = CGRectApplyAffineTransform(
                CGRectMake(0, 0, vtrack.naturalSize.width, vtrack.naturalSize.height),
                vtrack.preferredTransform
            );
            double dw = fabs(transformed.size.width);
            double dh = fabs(transformed.size.height);
            if (!isfinite(dw) || !isfinite(dh) || dw < 1.0 || dh < 1.0 ||
                dw > (double)BC_MAX_DIM || dh > (double)BC_MAX_DIM) {
                bc_set_err(err_buf, err_cap, err_len, "invalid or oversized video dimensions");
                return BC_ERR_CORRUPT;
            }

            uint64_t dur_ns = bc_cmtime_to_ns(asset.duration);
            if (dur_ns == 0) dur_ns = bc_cmtime_to_ns(vtrack.timeRange.duration);
            if (dur_ns == 0 || dur_ns > BC_MAX_DURATION_NS) {
                bc_set_err(err_buf, err_cap, err_len, "media has zero or oversized duration");
                return BC_ERR_CORRUPT;
            }

            uint32_t fps_num = 30u, fps_den = 1u;
            bc_fps_rational(vtrack.nominalFrameRate, &fps_num, &fps_den);

            uint32_t a_count = audio_tracks ? (uint32_t)audio_tracks.count : 0u;
            uint32_t a_rate = 48000u;
            uint32_t a_ch = 2u;
            if (a_count > 0 && audio_tracks[0].formatDescriptions.count > 0) {
                CMFormatDescriptionRef afmt = (__bridge CMFormatDescriptionRef)audio_tracks[0].formatDescriptions[0];
                const AudioStreamBasicDescription *asbd = afmt ? CMAudioFormatDescriptionGetStreamBasicDescription(afmt) : NULL;
                if (asbd) {
                    if (asbd->mSampleRate >= 8000.0 && asbd->mSampleRate <= 96000.0) {
                        a_rate = (uint32_t)llround(asbd->mSampleRate);
                    }
                    if (asbd->mChannelsPerFrame == 1u || asbd->mChannelsPerFrame == 2u) {
                        a_ch = asbd->mChannelsPerFrame;
                    }
                }
            }

            out_info->duration_ns = dur_ns;
            out_info->file_size_bytes = st.st_size > 0 ? (uint64_t)st.st_size : 0u;
            out_info->src_dev = (uint64_t)st.st_dev;
            out_info->src_ino = (uint64_t)st.st_ino;
            out_info->first_pts_ns = bc_cmtime_to_ns(vtrack.timeRange.start);
            out_info->width = (uint32_t)llround(dw);
            out_info->height = (uint32_t)llround(dh);
            out_info->codec = codec;
            out_info->container = container;
            out_info->timescale = vtrack.naturalTimeScale > 0 ? (uint32_t)vtrack.naturalTimeScale : 60000u;
            out_info->has_audio = a_count > 0u ? 1u : 0u;
            out_info->audio_track_count = a_count;
            out_info->audio_sample_rate = a_rate;
            out_info->audio_channels = a_ch;
            out_info->is_hdr = bc_track_is_hdr(vtrack);
            out_info->fps_num = fps_num;
            out_info->fps_den = fps_den;
            out_info->nominal_fps = (double)fps_num / (double)fps_den;

            bc_set_err(err_buf, err_cap, err_len, "");
            return BC_OK;
        } @catch (NSException *ex) {
            bc_set_err_ns(err_buf, err_cap, err_len, ex.reason ?: ex.name);
            return BC_ERR_CORRUPT;
        }
    }
}

// ---------- Real IDR Keyframe Scanner ----------

int32_t bc_avf_scan_keyframes(
    const void *av_url_asset,
    uint64_t duration_ns,
    uint64_t *out_ns,
    size_t max_count,
    size_t *out_count,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        @try {
            if (!av_url_asset || !out_ns || !out_count || max_count == 0) {
                bc_set_err(err_buf, err_cap, err_len, "invalid keyframe scan arguments");
                return BC_ERR_ARG;
            }
            if (max_count > BC_MAX_KEYFRAMES) max_count = BC_MAX_KEYFRAMES;
            *out_count = 0;

            AVURLAsset *asset = (__bridge AVURLAsset *)av_url_asset;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            NSArray<AVAssetTrack *> *video_tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
#pragma clang diagnostic pop
            if (!video_tracks || video_tracks.count == 0) {
                bc_set_err(err_buf, err_cap, err_len, "no video track for keyframe scan");
                return BC_ERR_CORRUPT;
            }
            AVAssetTrack *vtrack = video_tracks[0];
            size_t count = 0;
            BOOL compacted = NO;
            CMTime mapped_pts[16];

            AVSampleCursor *cur = [vtrack makeSampleCursorAtFirstSampleInDecodeOrder];
            if (cur) {
                do {
                    if (cur.currentSampleSyncInfo.sampleIsFullSync) {
                        size_t mn = bc_map_media_pts_to_track(vtrack, cur.presentationTimeStamp, mapped_pts, 16);
                        for (size_t m = 0; m < mn; m++) {
                            uint64_t ns = bc_cmtime_to_ns(mapped_pts[m]);
                            if (duration_ns == 0 || ns < duration_ns) {
                                if (count >= max_count) {
                                    qsort(out_ns, count, sizeof(uint64_t), bc_cmp_u64);
                                    count = bc_dedup_sorted_u64(out_ns, count);
                                    compacted = YES;
                                    if (count >= max_count) {
                                        if (bsearch(&ns, out_ns, count, sizeof(uint64_t), bc_cmp_u64) != NULL) {
                                            continue;
                                        }
                                        bc_set_err(err_buf, err_cap, err_len, "keyframe index exceeded limit; cannot safely snap Fast Copy boundaries");
                                        return BC_ERR_OVERFLOW;
                                    }
                                }
                                out_ns[count++] = ns;
                                compacted = NO;
                            }
                        }
                    }
                } while ([cur stepInDecodeOrderByCount:1] == 1);
            } else {
                NSError *err = nil;
                AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
                if (!reader || err) {
                    bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription);
                    return BC_ERR_CORRUPT;
                }
                AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:vtrack outputSettings:nil];
                out.alwaysCopiesSampleData = NO;
                if (![reader canAddOutput:out]) {
                    bc_set_err(err_buf, err_cap, err_len, "cannot attach video track reader for keyframes");
                    return BC_ERR_CORRUPT;
                }
                [reader addOutput:out];
                if (![reader startReading]) {
                    bc_set_err_ns(err_buf, err_cap, err_len, reader.error.localizedDescription);
                    return BC_ERR_CORRUPT;
                }

                while (reader.status == AVAssetReaderStatusReading) {
                    CMSampleBufferRef sb = [out copyNextSampleBuffer];
                    if (!sb) break;
                    if (CMSampleBufferGetNumSamples(sb) == 0 || !CMSampleBufferDataIsReady(sb)) {
                        CFRelease(sb);
                        continue;
                    }
                    BOOL is_sync = YES;
                    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
                    if (atts && CFArrayGetCount(atts) > 0) {
                        CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
                        CFBooleanRef not_sync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
                        if (not_sync && CFBooleanGetValue(not_sync)) {
                            is_sync = NO;
                        }
                    }
                    if (is_sync) {
                        size_t mn = bc_map_media_pts_to_track(vtrack, CMSampleBufferGetPresentationTimeStamp(sb), mapped_pts, 16);
                        for (size_t m = 0; m < mn; m++) {
                            uint64_t ns = bc_cmtime_to_ns(mapped_pts[m]);
                            if (duration_ns == 0 || ns < duration_ns) {
                                if (count >= max_count) {
                                    qsort(out_ns, count, sizeof(uint64_t), bc_cmp_u64);
                                    count = bc_dedup_sorted_u64(out_ns, count);
                                    compacted = YES;
                                    if (count >= max_count) {
                                        if (bsearch(&ns, out_ns, count, sizeof(uint64_t), bc_cmp_u64) != NULL) {
                                            continue;
                                        }
                                        CFRelease(sb);
                                        [reader cancelReading];
                                        bc_set_err(err_buf, err_cap, err_len, "keyframe index exceeded limit; cannot safely snap Fast Copy boundaries");
                                        return BC_ERR_OVERFLOW;
                                    }
                                }
                                out_ns[count++] = ns;
                                compacted = NO;
                            }
                        }
                    }
                    CFRelease(sb);
                }
                if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
                if (reader.status == AVAssetReaderStatusFailed) {
                    bc_set_err_ns(err_buf, err_cap, err_len, reader.error.localizedDescription);
                    return BC_ERR_CORRUPT;
                }
            }
            (void)compacted;
            if (count > 1) {
                qsort(out_ns, count, sizeof(uint64_t), bc_cmp_u64);
                count = bc_dedup_sorted_u64(out_ns, count);
            }
            if (count == 0) {
                out_ns[0] = 0;
                count = 1;
            }
            *out_count = count;
            return BC_OK;
        } @catch (NSException *ex) {
            bc_set_err_ns(err_buf, err_cap, err_len, ex.reason ?: ex.name);
            return BC_ERR_CORRUPT;
        }
    }
}

// ---------- Silence-Pause Proposal Detector ----------

int32_t bc_avf_detect_silences(
    const void *av_url_asset,
    float threshold_db,
    uint64_t min_dur_ns,
    BcRangeNs *out_ranges,
    size_t max_ranges,
    size_t *out_count,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        @try {
            if (!av_url_asset || !out_ranges || !out_count || max_ranges == 0) {
                bc_set_err(err_buf, err_cap, err_len, "invalid silence detection arguments");
                return BC_ERR_ARG;
            }
            if (max_ranges > BC_MAX_SILENCES) max_ranges = BC_MAX_SILENCES;
            *out_count = 0;

            AVURLAsset *asset = (__bridge AVURLAsset *)av_url_asset;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            NSArray<AVAssetTrack *> *audio_tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
#pragma clang diagnostic pop
            if (!audio_tracks || audio_tracks.count == 0) return BC_OK;

            NSError *err = nil;
            AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
            if (!reader || err) {
                bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription);
                return BC_ERR_CORRUPT;
            }

            const double sample_rate = 16000.0;
            NSDictionary *pcm_settings = @{
                AVFormatIDKey: @(kAudioFormatLinearPCM),
                AVSampleRateKey: @(sample_rate),
                AVNumberOfChannelsKey: @1,
                AVLinearPCMBitDepthKey: @32,
                AVLinearPCMIsFloatKey: @YES,
                AVLinearPCMIsBigEndianKey: @NO,
                AVLinearPCMIsNonInterleaved: @NO,
            };
            AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:audio_tracks[0] outputSettings:pcm_settings];
            if (![reader canAddOutput:out]) return BC_OK;
            [reader addOutput:out];
            if (![reader startReading]) return BC_OK;

            float lin_thresh = powf(10.0f, threshold_db / 20.0f);
            float sq_thresh = lin_thresh * lin_thresh;
            const size_t win_samples = (size_t)(sample_rate * 0.05);
            const uint64_t win_ns = 50000000ULL;

            double sum_sq = 0.0;
            size_t in_win = 0;
            uint64_t cur_ns = 0;
            int have_pts = 0;
            int in_silence = 0;
            uint64_t sil_start_ns = 0;
            size_t found = 0;
            uint8_t *copy_buf = NULL;
            size_t copy_cap = 0;
            const size_t max_buf_bytes = 16u * 1024u * 1024u;
            CMTime mapped_pts[4];

            @try {
                while (reader.status == AVAssetReaderStatusReading && found < max_ranges) {
                    CMSampleBufferRef sb = [out copyNextSampleBuffer];
                    if (!sb) break;
                    size_t mn = bc_map_media_pts_to_track(audio_tracks[0], CMSampleBufferGetPresentationTimeStamp(sb), mapped_pts, 4);
                    if (mn > 0) {
                        uint64_t buf_ns = bc_cmtime_to_ns(mapped_pts[0]);
                        if (!have_pts) {
                            cur_ns = buf_ns;
                            have_pts = 1;
                        } else if (buf_ns > cur_ns + 100000000ULL) {
                            if (in_silence) {
                                uint64_t dur = cur_ns > sil_start_ns ? cur_ns - sil_start_ns : 0;
                                if (dur >= min_dur_ns && found < max_ranges) {
                                    out_ranges[found++] = (BcRangeNs){ sil_start_ns, cur_ns };
                                }
                                in_silence = 0;
                            }
                            cur_ns = buf_ns;
                            sum_sq = 0.0;
                            in_win = 0;
                        }
                    }
                    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                    if (bb) {
                        size_t total_len = CMBlockBufferGetDataLength(bb);
                        if (total_len > 0 && total_len <= max_buf_bytes) {
                            if (total_len > copy_cap) {
                                uint8_t *nb = (uint8_t *)realloc(copy_buf, total_len);
                                if (!nb) {
                                    CFRelease(sb);
                                    break;
                                }
                                copy_buf = nb;
                                copy_cap = total_len;
                            }
                            if (CMBlockBufferCopyDataBytes(bb, 0, total_len, copy_buf) == kCMBlockBufferNoErr) {
                                size_t n_floats = total_len / sizeof(float);
                                const float *samples = (const float *)copy_buf;
                                for (size_t i = 0; i < n_floats; i++) {
                                    float s = samples[i];
                                    sum_sq += (double)s * (double)s;
                                    in_win++;
                                    if (in_win >= win_samples) {
                                        double mean_sq = sum_sq / (double)in_win;
                                        sum_sq = 0.0;
                                        in_win = 0;
                                        if (mean_sq < (double)sq_thresh) {
                                            if (!in_silence) {
                                                in_silence = 1;
                                                sil_start_ns = cur_ns;
                                            }
                                        } else if (in_silence) {
                                            uint64_t dur = cur_ns > sil_start_ns ? cur_ns - sil_start_ns : 0;
                                            if (dur >= min_dur_ns && found < max_ranges) {
                                                out_ranges[found++] = (BcRangeNs){ sil_start_ns, cur_ns };
                                            }
                                            in_silence = 0;
                                        }
                                        cur_ns += win_ns;
                                    }
                                }
                            }
                        }
                    }
                    CFRelease(sb);
                }
            } @finally {
                free(copy_buf);
            }
            if (in_silence && found < max_ranges) {
                uint64_t dur = cur_ns > sil_start_ns ? cur_ns - sil_start_ns : 0;
                if (dur >= min_dur_ns) {
                    out_ranges[found++] = (BcRangeNs){ sil_start_ns, cur_ns };
                }
            }
            if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
            *out_count = found;
            return BC_OK;
        } @catch (NSException *ex) {
            bc_set_err_ns(err_buf, err_cap, err_len, ex.reason ?: ex.name);
            return BC_ERR_CORRUPT;
        }
    }
}

// ---------- BGRA8 / RGBA8 Frame Decoder ----------

static BOOL bc_draw_frame(CGImageRef image, int32_t order, uint8_t *pixels, size_t w, size_t h) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return NO;
    CGBitmapInfo format = order == BC_PIXEL_RGBA8
        ? (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast)
        : (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGContextRef ctx = CGBitmapContextCreate(pixels, w, h, 8, w * 4, cs, format);
    CGColorSpaceRelease(cs);
    if (!ctx) return NO;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
    CGContextRelease(ctx);
    for (size_t i = 3; i < w * h * 4; i += 4) pixels[i] = 255;
    return YES;
}

// One page owns one generator. Callbacks never borrow Blood memory or touch a window.
@interface BCPreviewPage : NSObject
@property(nonatomic, strong) AVAssetImageGenerator *generator;
@property(nonatomic, strong) AVAssetImageGenerator *retry;
@property(nonatomic, strong) NSArray<NSNumber *> *ticks;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSData *> *frames;
@property(nonatomic, strong) dispatch_group_t pending;
@property(nonatomic) size_t width, height;
@property(nonatomic) BOOL failed;
@end

@implementation BCPreviewPage
- (void)dealloc {
    [_generator cancelAllCGImageGeneration];
}
@end

void *bc_avf_preview_create(const void *asset, const uint64_t *times, size_t count) {
    @autoreleasepool {
        if (!asset || !times || !count || count > 12 * 24) return NULL;
        BCPreviewPage *page = [BCPreviewPage new];
        page.generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:(__bridge AVAsset *)asset];
        page.generator.appliesPreferredTrackTransform = YES;
        page.generator.maximumSize = CGSizeMake(256, 144);
        page.generator.requestedTimeToleranceBefore = CMTimeMake(1, 48);
        page.generator.requestedTimeToleranceAfter = CMTimeMake(1, 48);
        page.frames = [NSMutableDictionary dictionary];
        page.pending = dispatch_group_create();

        // Duplicate times (overlapping cuts and clamped ends) share their pixel storage.
        NSMutableArray *ticks = [NSMutableArray arrayWithCapacity:count];
        for (size_t i = 0; i < count; ++i) [ticks addObject:@(bc_ns_to_cmtime(times[i], 60000).value)];
        page.ticks = ticks;
        NSArray *unique = [[[NSSet setWithArray:ticks] allObjects] sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray *requests = [NSMutableArray arrayWithCapacity:unique.count];
        dispatch_group_t pending = page.pending;
        for (NSNumber *tick in unique) {
            [requests addObject:[NSValue valueWithCMTime:CMTimeMake(tick.longLongValue, 60000)]];
            dispatch_group_enter(pending);
        }

        __weak BCPreviewPage *weakPage = page;
        [page.generator generateCGImagesAsynchronouslyForTimes:requests completionHandler:
            ^(CMTime requested, CGImageRef image, CMTime actual, AVAssetImageGeneratorResult result, NSError *error) {
                (void)actual; (void)error;
                @autoreleasepool {
                    BCPreviewPage *target = weakPage;
                    if (target) {
                        // Some HEVC edit lists fail individual batched seeks (-11821).
                        // Retry only those requests, on this callback queue, with the original preview tolerance.
                        CGImageRef retryImage = NULL;
                        if (result == AVAssetImageGeneratorFailed && error.code == AVErrorDecodeFailed) {
                            @synchronized (target.generator) {
                                if (!target.retry) {
                                    target.retry = [AVAssetImageGenerator assetImageGeneratorWithAsset:target.generator.asset];
                                    target.retry.appliesPreferredTrackTransform = YES;
                                    target.retry.maximumSize = target.generator.maximumSize;
                                    target.retry.requestedTimeToleranceBefore = CMTimeMake(150, 1000);
                                    target.retry.requestedTimeToleranceAfter = CMTimeMake(150, 1000);
                                }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                                retryImage = [target.retry copyCGImageAtTime:requested actualTime:NULL error:NULL];
#pragma clang diagnostic pop
                            }
                            image = retryImage;
                        }
                        size_t w = image ? CGImageGetWidth(image) : 0;
                        size_t h = image ? CGImageGetHeight(image) : 0;
                        NSMutableData *data = nil;
                        if ((result == AVAssetImageGeneratorSucceeded || retryImage) && w && h && w <= 256 && h <= 144) {
                            data = [NSMutableData dataWithLength:w * h * 4];
                            if (!bc_draw_frame(image, BC_PIXEL_BGRA8, data.mutableBytes, w, h)) data = nil;
                        }
                        if (retryImage) CGImageRelease(retryImage);
                        // A shorter payload is LZ4. Incompressible frames stay raw.
                        NSData *packed = [data compressedDataUsingAlgorithm:NSDataCompressionAlgorithmLZ4 error:NULL];
                        @synchronized (target) {
                            if (!data || (target.width && (w != target.width || h != target.height))) {
                                if (!target.failed) fprintf(stderr, "preview failed: time %.6f result %ld image %zux%zu last %zux%zu error %ld\n", CMTimeGetSeconds(requested), (long)result, w, h, target.width, target.height, (long)error.code);
                                target.failed = YES;
                            } else {
                                target.width = w;
                                target.height = h;
                                target.frames[@(CMTimeConvertScale(requested, 60000, kCMTimeRoundingMethod_Default).value)] =
                                    packed && packed.length < data.length ? packed : data;
                            }
                        }
                    }
                    dispatch_group_leave(pending);
                }
            }];
        return (__bridge_retained void *)page;
    }
}

int32_t bc_avf_preview_status(const void *ptr, int32_t wait) {
    BCPreviewPage *page = (__bridge BCPreviewPage *)ptr;
    dispatch_time_t timeout = wait ? dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC) : DISPATCH_TIME_NOW;
    if (dispatch_group_wait(page.pending, timeout)) return wait ? -1 : 0;
    return page.failed || !page.frames.count ? -1 : 1;
}

int32_t bc_avf_preview_frame(const void *ptr, size_t index, uint8_t *dst, size_t cap, uint32_t *w, uint32_t *h) {
    BCPreviewPage *page = (__bridge BCPreviewPage *)ptr;
    if (index >= page.ticks.count || !dst || !w || !h) return -1;
    @autoreleasepool {
        NSData *frame;
        @synchronized (page) {
            frame = page.frames[page.ticks[index]];
            *w = (uint32_t)page.width;
            *h = (uint32_t)page.height;
        }
        if (!frame) return 0;
        const size_t size = (size_t)*w * *h * 4;
        if (frame.length < size) frame = [frame decompressedDataUsingAlgorithm:NSDataCompressionAlgorithmLZ4 error:NULL];
        if (frame.length != size || size > cap) return -1;
        memcpy(dst, frame.bytes, frame.length);
        return 1;
    }
}

int32_t bc_avf_decode_frame(
    const void *av_img_gen,
    uint64_t time_ns,
    int32_t exact,
    uint32_t max_w,
    uint32_t max_h,
    int32_t pixel_order,
    uint8_t *out_px,
    size_t out_cap,
    uint32_t *out_w,
    uint32_t *out_h,
    uint64_t *out_actual_ns,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        @try {
            if (!av_img_gen || !out_px || !out_w || !out_h || max_w == 0 || max_h == 0) {
                bc_set_err(err_buf, err_cap, err_len, "invalid frame decode arguments");
                return BC_ERR_ARG;
            }
            if (pixel_order != BC_PIXEL_BGRA8 && pixel_order != BC_PIXEL_RGBA8) {
                bc_set_err(err_buf, err_cap, err_len, "invalid pixel order");
                return BC_ERR_ARG;
            }
            if (max_w > BC_MAX_DIM || max_h > BC_MAX_DIM) {
                bc_set_err(err_buf, err_cap, err_len, "requested frame size exceeds safe limit");
                return BC_ERR_ARG;
            }
            AVAssetImageGenerator *gen = (__bridge AVAssetImageGenerator *)av_img_gen;
            gen.appliesPreferredTrackTransform = YES;
            gen.maximumSize = CGSizeMake((CGFloat)max_w, (CGFloat)max_h);
            if (exact) {
                gen.requestedTimeToleranceBefore = kCMTimeZero;
                gen.requestedTimeToleranceAfter = kCMTimeZero;
            } else {
                CMTime tol = CMTimeMake(150, 1000);
                gen.requestedTimeToleranceBefore = tol;
                gen.requestedTimeToleranceAfter = tol;
            }

            CMTime req = bc_ns_to_cmtime(time_ns, 60000);
            CMTime actual = kCMTimeInvalid;
            NSError *err = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            CGImageRef cg = [gen copyCGImageAtTime:req actualTime:&actual error:&err];
#pragma clang diagnostic pop
            if (!cg) {
                bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription ?: @"frame decode failed");
                return BC_ERR_CORRUPT;
            }

            size_t cw = CGImageGetWidth(cg);
            size_t ch = CGImageGetHeight(cg);
            if (cw == 0 || ch == 0 || cw > max_w || ch > max_h) {
                CGImageRelease(cg);
                bc_set_err(err_buf, err_cap, err_len, "decoded frame dimensions out of bounds");
                return BC_ERR_CORRUPT;
            }

            size_t row_bytes = 0;
            size_t need = 0;
            if (__builtin_mul_overflow(cw, (size_t)4u, &row_bytes) ||
                __builtin_mul_overflow(row_bytes, ch, &need) ||
                need > out_cap) {
                CGImageRelease(cg);
                bc_set_err(err_buf, err_cap, err_len, "caller pixel buffer too small");
                return BC_ERR_ARG;
            }

            BOOL drawn = bc_draw_frame(cg, pixel_order, out_px, cw, ch);
            CGImageRelease(cg);
            if (!drawn) {
                bc_set_err(err_buf, err_cap, err_len, "failed to create bitmap context");
                return BC_ERR_CORRUPT;
            }
            *out_w = (uint32_t)cw;
            *out_h = (uint32_t)ch;
            if (out_actual_ns) *out_actual_ns = bc_cmtime_to_ns(actual);
            return BC_OK;
        } @catch (NSException *ex) {
            bc_set_err_ns(err_buf, err_cap, err_len, ex.reason ?: ex.name);
            return BC_ERR_CORRUPT;
        }
    }
}

// ---------- Composition Helper (strict audio error propagation) ----------

static AVMutableComposition *bc_build_composition(
    AVURLAsset *asset,
    const BcRangeNs *ranges,
    size_t range_count,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    if (!ranges || range_count == 0 || range_count > BC_MAX_SEGMENTS) {
        bc_set_err(err_buf, err_cap, err_len, "no valid segments to export");
        return nil;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<AVAssetTrack *> *video_tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    NSArray<AVAssetTrack *> *audio_tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
#pragma clang diagnostic pop
    if (!video_tracks || video_tracks.count == 0) {
        bc_set_err(err_buf, err_cap, err_len, "source has no video track");
        return nil;
    }
    AVAssetTrack *src_v = video_tracks[0];
    AVAssetTrack *src_a = (audio_tracks && audio_tracks.count > 0) ? audio_tracks[0] : nil;
    int32_t ts = src_v.naturalTimeScale > 0 ? src_v.naturalTimeScale : 60000;

    AVMutableComposition *comp = [AVMutableComposition composition];
    AVMutableCompositionTrack *dst_v = [comp addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    dst_v.preferredTransform = src_v.preferredTransform;
    AVMutableCompositionTrack *dst_a = nil;
    if (src_a) {
        dst_a = [comp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
    }

    CMTime asset_dur = asset.duration;
    CMTime cursor = kCMTimeZero;
    for (size_t i = 0; i < range_count; i++) {
        if (ranges[i].end_ns <= ranges[i].start_ns) continue;
        CMTime start = bc_ns_to_cmtime(ranges[i].start_ns, ts);
        CMTime end = bc_ns_to_cmtime(ranges[i].end_ns, ts);
        if (CMTIME_COMPARE_INLINE(end, >, asset_dur)) end = asset_dur;
        if (CMTIME_COMPARE_INLINE(start, >=, end)) continue;
        CMTime dur = CMTimeSubtract(end, start);
        CMTimeRange tr = CMTimeRangeMake(start, dur);

        NSError *err = nil;
        if (![dst_v insertTimeRange:tr ofTrack:src_v atTime:cursor error:&err]) {
            bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription ?: @"video track insert failed");
            return nil;
        }
        if (dst_a && src_a) {
            CMTime a_dur = src_a.timeRange.duration;
            if (CMTIME_COMPARE_INLINE(start, <, a_dur)) {
                CMTime a_end = CMTIME_COMPARE_INLINE(end, <, a_dur) ? end : a_dur;
                CMTimeRange atr = CMTimeRangeMake(start, CMTimeSubtract(a_end, start));
                NSError *aerr = nil;
                if (![dst_a insertTimeRange:atr ofTrack:src_a atTime:cursor error:&aerr]) {
                    bc_set_err_ns(err_buf, err_cap, err_len, aerr.localizedDescription ?: @"audio track insert failed");
                    return nil;
                }
            }
        }
        cursor = CMTimeAdd(cursor, dur);
    }
    if (CMTIME_COMPARE_INLINE(cursor, <=, kCMTimeZero)) {
        bc_set_err(err_buf, err_cap, err_len, "selected segments have zero duration");
        return nil;
    }
    return comp;
}

// ---------- Fast Copy (AVAssetExportPresetPassthrough only; never silently re-encodes) ----------

void *bc_avf_prepare_fast_copy_session(
    const void *av_url_asset,
    const BcRangeNs *ranges,
    size_t range_count,
    const uint8_t *tmp_path_bytes,
    size_t tmp_path_len,
    uint32_t container,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        @try {
            if (!av_url_asset || !tmp_path_bytes || tmp_path_len == 0) {
                bc_set_err(err_buf, err_cap, err_len, "invalid fast copy arguments");
                return NULL;
            }
            NSString *tmp_path = bc_string_from_bytes(tmp_path_bytes, tmp_path_len);
            if (!tmp_path) {
                bc_set_err(err_buf, err_cap, err_len, "invalid output path");
                return NULL;
            }
            AVURLAsset *asset = (__bridge AVURLAsset *)av_url_asset;
            AVMutableComposition *comp = bc_build_composition(asset, ranges, range_count, err_buf, err_cap, err_len);
            if (!comp) return NULL;

            AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:comp presetName:AVAssetExportPresetPassthrough];
            if (!session) {
                bc_set_err(err_buf, err_cap, err_len, "AVAssetExportSession passthrough unavailable");
                return NULL;
            }
            AVFileType ft = bc_filetype_for_container(container);
            if (![session.supportedFileTypes containsObject:ft]) {
                bc_set_err(err_buf, err_cap, err_len, "container does not support lossless passthrough for this codec");
                return NULL;
            }
            session.outputURL = [NSURL fileURLWithPath:tmp_path];
            session.outputFileType = ft;
            session.shouldOptimizeForNetworkUse = NO;
            return (__bridge_retained void *)session;
        } @catch (NSException *ex) {
            bc_set_err_ns(err_buf, err_cap, err_len, ex.reason ?: ex.name);
            return NULL;
        }
    }
}

int32_t bc_avf_session_error(
    const void *av_export_session,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        if (!av_export_session) {
            bc_set_err(err_buf, err_cap, err_len, "missing export session");
            return BC_ERR_EXPORT;
        }
        AVAssetExportSession *s = (__bridge AVAssetExportSession *)av_export_session;
        AVAssetExportSessionStatus st = s.status;
        if (st == AVAssetExportSessionStatusCompleted) return BC_OK;
        if (st == AVAssetExportSessionStatusCancelled) {
            bc_set_err(err_buf, err_cap, err_len, "export cancelled");
            return BC_ERR_CANCELLED;
        }
        bc_set_err_ns(err_buf, err_cap, err_len, s.error.localizedDescription ?: @"passthrough export failed");
        return BC_ERR_EXPORT;
    }
}

// ---------- Precise Export (Frame-Accurate VideoToolbox Re-Encode) ----------

int32_t bc_avf_export_precise(
    const void *av_url_asset,
    const BcRangeNs *ranges,
    size_t range_count,
    const uint8_t *tmp_path_bytes,
    size_t tmp_path_len,
    uint32_t container,
    uint32_t codec,
    uint32_t audio_sample_rate,
    uint32_t audio_channels,
    uint64_t cancel_token,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        @try {
            if (!av_url_asset || !ranges || range_count == 0 || !tmp_path_bytes || tmp_path_len == 0) {
                bc_set_err(err_buf, err_cap, err_len, "invalid precise export arguments");
                return BC_ERR_ARG;
            }
            NSString *tmp_path = bc_string_from_bytes(tmp_path_bytes, tmp_path_len);
            if (!tmp_path) {
                bc_set_err(err_buf, err_cap, err_len, "invalid output path");
                return BC_ERR_ARG;
            }

            AVURLAsset *asset = (__bridge AVURLAsset *)av_url_asset;
            AVMutableComposition *comp = bc_build_composition(asset, ranges, range_count, err_buf, err_cap, err_len);
            if (!comp) return BC_ERR_EXPORT;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            AVAssetTrack *vtrack = [comp tracksWithMediaType:AVMediaTypeVideo].firstObject;
            AVAssetTrack *atrack = [comp tracksWithMediaType:AVMediaTypeAudio].firstObject;
#pragma clang diagnostic pop
            if (!vtrack) {
                bc_set_err(err_buf, err_cap, err_len, "composition has no video track");
                return BC_ERR_EXPORT;
            }

            NSError *err = nil;
            AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:comp error:&err];
            if (!reader || err) {
                bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription);
                return BC_ERR_EXPORT;
            }
            NSDictionary *v_read_opts = @{
                (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            };
            AVAssetReaderTrackOutput *r_v = [[AVAssetReaderTrackOutput alloc] initWithTrack:vtrack outputSettings:v_read_opts];
            r_v.alwaysCopiesSampleData = NO;
            [reader addOutput:r_v];

            uint32_t target_rate = (audio_sample_rate >= 8000u && audio_sample_rate <= 96000u) ? audio_sample_rate : 48000u;
            uint32_t target_ch = (audio_channels == 1u || audio_channels == 2u) ? audio_channels : 2u;

            AVAssetReaderTrackOutput *r_a = nil;
            if (atrack) {
                NSDictionary *a_read_opts = @{
                    AVFormatIDKey: @(kAudioFormatLinearPCM),
                    AVLinearPCMBitDepthKey: @16,
                    AVLinearPCMIsBigEndianKey: @NO,
                    AVLinearPCMIsFloatKey: @NO,
                    AVLinearPCMIsNonInterleaved: @NO,
                    AVSampleRateKey: @(target_rate),
                    AVNumberOfChannelsKey: @(target_ch),
                };
                r_a = [[AVAssetReaderTrackOutput alloc] initWithTrack:atrack outputSettings:a_read_opts];
                if ([reader canAddOutput:r_a]) {
                    [reader addOutput:r_a];
                } else {
                    bc_set_err(err_buf, err_cap, err_len, "cannot attach audio reader for precise export");
                    return BC_ERR_EXPORT;
                }
            }

            AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:tmp_path]
                                                              fileType:bc_filetype_for_container(container)
                                                                 error:&err];
            if (!writer || err) {
                bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription);
                return BC_ERR_EXPORT;
            }

            int vw = (int)llround(fabs(vtrack.naturalSize.width));
            int vh = (int)llround(fabs(vtrack.naturalSize.height));
            if (vw < 2 || vh < 2) {
                bc_set_err(err_buf, err_cap, err_len, "invalid video dimensions for re-encode");
                return BC_ERR_EXPORT;
            }
            double pixels = (double)vw * (double)vh;
            int64_t bitrate = (int64_t)llround(pixels * 4.0);
            if (bitrate < 2000000) bitrate = 2000000;
            if (bitrate > 35000000) bitrate = 35000000;
            AVVideoCodecType vt_codec = (codec == BC_CODEC_HEVC) ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264;
            NSDictionary *v_write_opts = @{
                AVVideoCodecKey: vt_codec,
                AVVideoWidthKey: @(vw),
                AVVideoHeightKey: @(vh),
                AVVideoCompressionPropertiesKey: @{
                    AVVideoAverageBitRateKey: @(bitrate),
                    AVVideoAllowFrameReorderingKey: @NO,
                },
            };
            AVAssetWriterInput *w_v = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeVideo outputSettings:v_write_opts];
            w_v.transform = vtrack.preferredTransform;
            w_v.expectsMediaDataInRealTime = NO;
            if (![writer canAddInput:w_v]) {
                bc_set_err(err_buf, err_cap, err_len, "VideoToolbox encoder cannot accept video configuration");
                return BC_ERR_EXPORT;
            }
            [writer addInput:w_v];

            AVAssetWriterInput *w_a = nil;
            if (r_a) {
                NSDictionary *a_write_opts = @{
                    AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: @(target_rate),
                    AVNumberOfChannelsKey: @(target_ch),
                    AVEncoderBitRateKey: @(target_ch == 1u ? 96000 : 128000),
                };
                w_a = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio outputSettings:a_write_opts];
                w_a.expectsMediaDataInRealTime = NO;
                if ([writer canAddInput:w_a]) {
                    [writer addInput:w_a];
                } else {
                    bc_set_err(err_buf, err_cap, err_len, "AAC encoder cannot accept audio configuration");
                    return BC_ERR_EXPORT;
                }
            }

            if (![reader startReading]) {
                bc_set_err_ns(err_buf, err_cap, err_len, reader.error.localizedDescription);
                return BC_ERR_EXPORT;
            }
            if (![writer startWriting]) {
                [reader cancelReading];
                bc_set_err_ns(err_buf, err_cap, err_len, writer.error.localizedDescription);
                return BC_ERR_EXPORT;
            }
            [writer startSessionAtSourceTime:kCMTimeZero];

            uint64_t total_ns = bc_cmtime_to_ns(comp.duration);
            BOOL v_done = NO;
            BOOL a_done = (w_a == nil || r_a == nil);
            int32_t cancelled = 0;
            int32_t failed = 0;

            while (!v_done || !a_done) {
                @autoreleasepool {
                    if (bc_avf_job_is_cancelled(cancel_token)) {
                        cancelled = 1;
                        break;
                    }
                    if (writer.status != AVAssetWriterStatusWriting ||
                        reader.status == AVAssetReaderStatusFailed ||
                        reader.status == AVAssetReaderStatusCancelled) {
                        failed = 1;
                        break;
                    }
                    BOOL did_work = NO;
                    if (!v_done && w_v.readyForMoreMediaData) {
                        did_work = YES;
                        CMSampleBufferRef sb = [r_v copyNextSampleBuffer];
                        if (!sb) {
                            [w_v markAsFinished];
                            v_done = YES;
                        } else {
                            uint64_t pts_ns = bc_cmtime_to_ns(CMSampleBufferGetPresentationTimeStamp(sb));
                            if (total_ns > 0) {
                                uint64_t clamped_pts = pts_ns < total_ns ? pts_ns : total_ns;
                                bc_job_set_progress(cancel_token, (uint32_t)((clamped_pts * 980ULL) / total_ns));
                            }
                            if (![w_v appendSampleBuffer:sb]) {
                                failed = 1;
                                CFRelease(sb);
                                break;
                            }
                            CFRelease(sb);
                        }
                    }
                    if (!a_done && w_a && w_a.readyForMoreMediaData) {
                        did_work = YES;
                        CMSampleBufferRef sb = [r_a copyNextSampleBuffer];
                        if (!sb) {
                            [w_a markAsFinished];
                            a_done = YES;
                        } else {
                            if (![w_a appendSampleBuffer:sb]) {
                                failed = 1;
                                CFRelease(sb);
                                break;
                            }
                            CFRelease(sb);
                        }
                    }
                    if (!did_work) usleep(1000);
                }
            }

            if (cancelled) {
                [reader cancelReading];
                [writer cancelWriting];
                bc_set_err(err_buf, err_cap, err_len, "export cancelled");
                return BC_ERR_CANCELLED;
            }
            if (failed || reader.status == AVAssetReaderStatusFailed || writer.status == AVAssetWriterStatusFailed) {
                NSString *m = writer.error.localizedDescription ?: reader.error.localizedDescription ?: @"precise export failed";
                [reader cancelReading];
                [writer cancelWriting];
                bc_set_err_ns(err_buf, err_cap, err_len, m);
                return BC_ERR_EXPORT;
            }
            if (!v_done) [w_v markAsFinished];
            if (!a_done && w_a) [w_a markAsFinished];

            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

            if (bc_avf_job_is_cancelled(cancel_token)) {
                bc_set_err(err_buf, err_cap, err_len, "export cancelled");
                return BC_ERR_CANCELLED;
            }
            if (writer.status != AVAssetWriterStatusCompleted) {
                bc_set_err_ns(err_buf, err_cap, err_len, writer.error.localizedDescription ?: @"precise export finish failed");
                return BC_ERR_EXPORT;
            }
            bc_job_set_progress(cancel_token, 1000u);
            return BC_OK;
        } @catch (NSException *ex) {
            bc_set_err_ns(err_buf, err_cap, err_len, ex.reason ?: ex.name);
            return BC_ERR_EXPORT;
        }
    }
}

// ---------- Private Staging Dir & RENAME_EXCL Publication ----------

int32_t bc_avf_create_stage_dir(
    const uint8_t *dst_bytes, size_t dst_len,
    uint8_t *out_dir, size_t out_cap, size_t *out_len
) {
    if (out_len) *out_len = 0;
    char *dst = bc_dup_cstr(dst_bytes, dst_len);
    if (!dst || !out_dir || out_cap == 0) {
        free(dst);
        return BC_ERR_ARG;
    }
    char *slash = strrchr(dst, '/');
    char parent[PATH_MAX];
    if (!slash) {
        snprintf(parent, sizeof(parent), ".");
    } else if (slash == dst) {
        snprintf(parent, sizeof(parent), "/");
    } else {
        size_t plen = (size_t)(slash - dst);
        if (plen >= sizeof(parent)) {
            free(dst);
            return BC_ERR_ARG;
        }
        memcpy(parent, dst, plen);
        parent[plen] = '\0';
    }
    free(dst);

    char tmpl[PATH_MAX];
    int written = snprintf(tmpl, sizeof(tmpl), "%s/.bloodcut-tmp-XXXXXX", parent);
    if (written <= 0 || (size_t)written >= sizeof(tmpl)) return BC_ERR_ARG;
    if (!mkdtemp(tmpl)) return BC_ERR_IO;

    size_t dlen = strlen(tmpl);
    if (dlen > out_cap) {
        rmdir(tmpl);
        return BC_ERR_ARG;
    }
    memcpy(out_dir, tmpl, dlen);
    if (out_len) *out_len = dlen;
    return BC_OK;
}

void bc_avf_cleanup_stage_dir(
    const uint8_t *dir_bytes, size_t dir_len,
    const uint8_t *file_bytes, size_t file_len
) {
    char *f = bc_dup_cstr(file_bytes, file_len);
    if (f) {
        unlink(f);
        free(f);
    }
    char *d = bc_dup_cstr(dir_bytes, dir_len);
    if (d) {
        rmdir(d);
        free(d);
    }
}

int32_t bc_avf_stat_identity(
    const uint8_t *path_bytes, size_t path_len,
    uint64_t *out_dev, uint64_t *out_ino
) {
    if (out_dev) *out_dev = 0;
    if (out_ino) *out_ino = 0;
    char *p = bc_dup_cstr(path_bytes, path_len);
    if (!p) return BC_ERR_ARG;
    struct stat st;
    int r = stat(p, &st);
    int saved_errno = errno;
    free(p);
    if (r == 0) {
        if (out_dev) *out_dev = (uint64_t)st.st_dev;
        if (out_ino) *out_ino = (uint64_t)st.st_ino;
        return 1;
    }
    if (saved_errno == ENOENT) return 0;
    return BC_ERR_IO;
}

int32_t bc_avf_matches_identity(
    const uint8_t *path_bytes, size_t path_len,
    uint64_t src_dev, uint64_t src_ino
) {
    if (src_ino == 0) return 0;
    char *p = bc_dup_cstr(path_bytes, path_len);
    if (!p) return 0;
    struct stat st;
    int match = 0;
    if (stat(p, &st) == 0 && (uint64_t)st.st_dev == src_dev && (uint64_t)st.st_ino == src_ino) {
        match = 1;
    }
    free(p);
    return match;
}

int32_t bc_avf_file_size(const uint8_t *path_bytes, size_t path_len, uint64_t *out_size) {
    if (!out_size) return BC_ERR_ARG;
    *out_size = 0;
    char *p = bc_dup_cstr(path_bytes, path_len);
    if (!p) return BC_ERR_ARG;
    struct stat st;
    int r = lstat(p, &st);
    free(p);
    if (r != 0 || !S_ISREG(st.st_mode)) return BC_ERR_IO;
    *out_size = st.st_size > 0 ? (uint64_t)st.st_size : 0u;
    return BC_OK;
}

int32_t bc_avf_publish_file(
    const uint8_t *tmp_bytes, size_t tmp_len,
    const uint8_t *dst_bytes, size_t dst_len,
    uint64_t src_dev, uint64_t src_ino,
    int32_t allow_overwrite,
    uint64_t expected_dst_dev, uint64_t expected_dst_ino
) {
    char *t = bc_dup_cstr(tmp_bytes, tmp_len);
    char *d = bc_dup_cstr(dst_bytes, dst_len);
    if (!t || !d) {
        free(t);
        free(d);
        return BC_ERR_ARG;
    }
    struct stat dst_st;
    int dst_rc = stat(d, &dst_st);
    int dst_errno = errno;
    // Always block overwriting the opened Source Media inode (even with allow_overwrite).
    if (src_ino != 0 && dst_rc == 0 &&
        (uint64_t)dst_st.st_dev == src_dev && (uint64_t)dst_st.st_ino == src_ino) {
        free(t);
        free(d);
        return BC_ERR_SAME_FILE;
    }
    int r = -1;
    int saved_errno = 0;
    if (!allow_overwrite) {
        r = renamex_np(t, d, RENAME_EXCL);
        saved_errno = errno;
    } else if (expected_dst_ino != 0) {
        if (dst_rc != 0 && dst_errno == ENOENT) {
            r = renamex_np(t, d, RENAME_EXCL);
            saved_errno = errno;
        } else if (dst_rc == 0 &&
            (uint64_t)dst_st.st_dev == expected_dst_dev &&
            (uint64_t)dst_st.st_ino == expected_dst_ino) {
            r = rename(t, d);
            saved_errno = errno;
        } else {
            free(t);
            free(d);
            return BC_ERR_EXISTS;
        }
    } else {
        r = rename(t, d);
        saved_errno = errno;
    }
    free(t);
    free(d);
    if (r == 0) return BC_OK;
    if (saved_errno == EEXIST) return BC_ERR_EXISTS;
    return BC_ERR_IO;
}

int32_t bc_avf_start_export_async(
    uint64_t job_token,
    const void *av_url_asset,
    const uint8_t *src_bytes, size_t src_len,
    uint64_t src_dev, uint64_t src_ino,
    const uint8_t *dst_bytes, size_t dst_len,
    const BcRangeNs *ranges, size_t range_count,
    int32_t fast_copy,
    uint32_t container,
    uint32_t codec,
    uint32_t audio_sample_rate,
    uint32_t audio_channels,
    int32_t allow_overwrite,
    uint64_t expected_dst_dev,
    uint64_t expected_dst_ino
) {
    if (job_token == 0 || !av_url_asset || !src_bytes || !dst_bytes || !ranges || range_count == 0 || range_count > BC_MAX_SEGMENTS) {
        return BC_ERR_ARG;
    }
    NSString *src_path = bc_string_from_bytes(src_bytes, src_len);
    NSString *dst_path = bc_string_from_bytes(dst_bytes, dst_len);
    if (!src_path || !dst_path) return BC_ERR_ARG;
    BcRangeNs *rcopy = (BcRangeNs *)malloc(range_count * sizeof(BcRangeNs));
    if (!rcopy) return BC_ERR_IO;
    memcpy(rcopy, ranges, range_count * sizeof(BcRangeNs));

    // Retain the opened AVURLAsset before entering the async worker (no pathname reopen).
    AVURLAsset *pinned_asset = (__bridge AVURLAsset *)av_url_asset;

    uint32_t slot = (uint32_t)(job_token & 0xFFu);
    uint64_t gen = job_token >> 8;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    pthread_mutex_lock(&g_reg_mu);
    if (slot >= BC_MAX_SLOTS || !g_jobs[slot].used || g_jobs[slot].gen != gen) {
        pthread_mutex_unlock(&g_reg_mu);
        free(rcopy);
        return BC_ERR_ARG;
    }
    g_jobs[slot].done_sem = sem;
    pthread_mutex_unlock(&g_reg_mu);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            uint64_t t0_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
            uint8_t ebuf[512];
            size_t elen = 0;
            uint8_t sdir[PATH_MAX];
            size_t sdir_len = 0;
            char tmpf[PATH_MAX];
            tmpf[0] = '\0';
            size_t tmpf_len = 0;
            uint64_t out_bytes = 0;
            int32_t rc = BC_ERR_EXPORT;

            @try {
                const char *dst_c = [dst_path fileSystemRepresentation];
                size_t dst_clen = dst_c ? strlen(dst_c) : 0;
                if (bc_avf_create_stage_dir((const uint8_t *)dst_c, dst_clen, sdir, sizeof(sdir) - 1, &sdir_len) != BC_OK) {
                    bc_set_err(ebuf, sizeof(ebuf), &elen, "failed to create staging directory");
                } else {
                    sdir[sdir_len] = '\0';
                    const char *ext = (container == BC_CONTAINER_MOV) ? "mov" : (container == BC_CONTAINER_M4V ? "m4v" : "mp4");
                    snprintf(tmpf, sizeof(tmpf), "%s/export.%s", (char *)sdir, ext);
                    tmpf_len = strlen(tmpf);

                    // Verify source pathname still references the exact opened inode before exporting.
                    const char *src_c = [src_path fileSystemRepresentation];
                    struct stat src_st;
                    int sfd = src_c ? open(src_c, O_RDONLY | O_CLOEXEC | O_NONBLOCK) : -1;
                    BOOL id_ok = NO;
                    if (sfd >= 0) {
                        if (fstat(sfd, &src_st) == 0 && S_ISREG(src_st.st_mode) &&
                            src_ino != 0 && (uint64_t)src_st.st_dev == src_dev && (uint64_t)src_st.st_ino == src_ino) {
                            id_ok = YES;
                        }
                        close(sfd);
                    }

                    if (!id_ok) {
                        rc = BC_ERR_IO;
                        bc_set_err(ebuf, sizeof(ebuf), &elen, "source media changed on disk since open — reopen the file");
                    } else if (bc_avf_job_is_cancelled(job_token)) {
                        rc = BC_ERR_CANCELLED;
                        bc_set_err(ebuf, sizeof(ebuf), &elen, "export cancelled");
                    } else if (!pinned_asset.isReadable || pinned_asset.hasProtectedContent) {
                        bc_set_err(ebuf, sizeof(ebuf), &elen, "source media unreadable or protected");
                    } else if (fast_copy) {
                        void *sp = bc_avf_prepare_fast_copy_session((__bridge const void *)pinned_asset, rcopy, range_count,
                            (const uint8_t *)tmpf, tmpf_len, container, ebuf, sizeof(ebuf), &elen);
                        if (sp) {
                            AVAssetExportSession *sess = (__bridge_transfer AVAssetExportSession *)sp;
                            dispatch_semaphore_t exp_sem = dispatch_semaphore_create(0);
                            [sess exportAsynchronouslyWithCompletionHandler:^{
                                dispatch_semaphore_signal(exp_sem);
                            }];
                            BOOL cancelled_sent = NO;
                            while (dispatch_semaphore_wait(exp_sem, dispatch_time(DISPATCH_TIME_NOW, 50000000LL)) != 0) {
                                uint32_t pm = (uint32_t)llround((double)sess.progress * 980.0);
                                bc_job_set_progress(job_token, pm);
                                if (!cancelled_sent && bc_avf_job_is_cancelled(job_token)) {
                                    cancelled_sent = YES;
                                    [sess cancelExport];
                                }
                            }
                            rc = bc_avf_session_error((__bridge const void *)sess, ebuf, sizeof(ebuf), &elen);
                        }
                    } else {
                        rc = bc_avf_export_precise((__bridge const void *)pinned_asset, rcopy, range_count,
                            (const uint8_t *)tmpf, tmpf_len, container, codec, audio_sample_rate, audio_channels,
                            job_token, ebuf, sizeof(ebuf), &elen);
                    }

                    if (rc == BC_OK && bc_avf_job_is_cancelled(job_token)) {
                        rc = BC_ERR_CANCELLED;
                        bc_set_err(ebuf, sizeof(ebuf), &elen, "export cancelled");
                    }
                    if (rc == BC_OK) {
                        if (bc_avf_file_size((const uint8_t *)tmpf, tmpf_len, &out_bytes) != BC_OK || out_bytes == 0) {
                            rc = BC_ERR_EXPORT;
                            bc_set_err(ebuf, sizeof(ebuf), &elen, "exported file is empty");
                        } else {
                            int32_t prc = bc_avf_publish_file((const uint8_t *)tmpf, tmpf_len,
                                (const uint8_t *)dst_c, dst_clen, src_dev, src_ino,
                                allow_overwrite, expected_dst_dev, expected_dst_ino);
                            if (prc != BC_OK) {
                                rc = prc;
                                bc_set_err(ebuf, sizeof(ebuf), &elen,
                                    prc == BC_ERR_SAME_FILE ? "refusing to overwrite source media file" :
                                    prc == BC_ERR_EXISTS ? "destination file already exists" : "failed to publish export");
                            }
                        }
                    }
                }
            } @catch (NSException *ex) {
                rc = BC_ERR_EXPORT;
                bc_set_err_ns(ebuf, sizeof(ebuf), &elen, ex.reason ?: ex.name);
            }

            if (sdir_len > 0) {
                bc_avf_cleanup_stage_dir(sdir, sdir_len, (rc == BC_OK) ? (const uint8_t *)"" : (const uint8_t *)tmpf, (rc == BC_OK) ? 0 : tmpf_len);
            }
            uint64_t elapsed_ms = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - t0_ns) / 1000000ULL;
            if (rc == BC_OK) bc_job_set_progress(job_token, 1000u);
            bc_job_finish(job_token, rc == BC_OK, out_bytes, elapsed_ms, ebuf, elen);
            free(rcopy);
        }
    });
    return BC_OK;
}

uint64_t bc_avf_process_rss_bytes(void) {
    struct task_basic_info info;
    mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) {
        return 0;
    }
    return (uint64_t)info.resident_size;
}
