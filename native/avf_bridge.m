#import "avf_bridge.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <dispatch/dispatch.h>
#import <errno.h>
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
        { 23.976, 24000u, 1001u },
        { 24.0, 24u, 1u },
        { 25.0, 25u, 1u },
        { 29.97, 30000u, 1001u },
        { 30.0, 30u, 1u },
        { 50.0, 50u, 1u },
        { 59.94, 60000u, 1001u },
        { 60.0, 60u, 1u },
        { 120.0, 120u, 1u },
    };
    for (size_t i = 0; i < sizeof(known) / sizeof(known[0]); i++) {
        if (fabs((double)nominal_fps - known[i].fps) < 0.05) {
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

static int bc_job_is_cancelled(uint64_t token) {
    if (token == 0) return 0;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_reg_mu);
    int c = 0;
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

void bc_avf_job_destroy(uint64_t token) {
    if (token == 0) return;
    uint32_t slot = (uint32_t)(token & 0xFFu);
    uint64_t gen = token >> 8;
    if (slot >= BC_MAX_SLOTS) return;
    pthread_mutex_lock(&g_reg_mu);
    if (g_jobs[slot].used && g_jobs[slot].gen == gen) {
        g_jobs[slot].used = 0;
        g_jobs[slot].gen = 0;
    }
    pthread_mutex_unlock(&g_reg_mu);
}

// ---------- Container / Probe ----------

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

            struct stat st;
            if (stat([path fileSystemRepresentation], &st) != 0) {
                bc_set_err(err_buf, err_cap, err_len, "source file not found or unreadable");
                return BC_ERR_NOT_FOUND;
            }
            if (!S_ISREG(st.st_mode)) {
                bc_set_err(err_buf, err_cap, err_len, "source path is not a regular file");
                return BC_ERR_ARG;
            }

            uint32_t container = bc_container_from_path(path);
            if (container == BC_CONTAINER_UNKNOWN) {
                bc_set_err(err_buf, err_cap, err_len, "unsupported container: BloodCut v1 supports MP4, MOV, and M4V only");
                return BC_ERR_UNSUPPORTED;
            }

            AVURLAsset *asset = (__bridge AVURLAsset *)av_url_asset;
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
            if (dur_ns == 0) {
                dur_ns = bc_cmtime_to_ns(vtrack.timeRange.duration);
            }
            if (dur_ns == 0) {
                bc_set_err(err_buf, err_cap, err_len, "media has zero or invalid duration");
                return BC_ERR_CORRUPT;
            }

            uint32_t fps_num = 30u, fps_den = 1u;
            bc_fps_rational(vtrack.nominalFrameRate, &fps_num, &fps_den);

            out_info->duration_ns = dur_ns;
            out_info->file_size_bytes = st.st_size > 0 ? (uint64_t)st.st_size : 0u;
            out_info->width = (uint32_t)llround(dw);
            out_info->height = (uint32_t)llround(dh);
            out_info->codec = codec;
            out_info->container = container;
            out_info->timescale = vtrack.naturalTimeScale > 0 ? (uint32_t)vtrack.naturalTimeScale : 60000u;
            out_info->has_audio = (audio_tracks && audio_tracks.count > 0) ? 1u : 0u;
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
            NSError *err = nil;
            AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
            if (!reader || err) {
                bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription);
                return BC_ERR_CORRUPT;
            }
            AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:video_tracks[0] outputSettings:nil];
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

            size_t count = 0;
            uint64_t last_ns = UINT64_MAX;
            while (reader.status == AVAssetReaderStatusReading && count < max_count) {
                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                if (!sb) break;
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
                    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                    uint64_t ns = bc_cmtime_to_ns(pts);
                    if (count == 0 || ns > last_ns) {
                        out_ns[count++] = ns;
                        last_ns = ns;
                    }
                }
                CFRelease(sb);
            }
            if (reader.status == AVAssetReaderStatusReading) {
                [reader cancelReading];
            }
            if (reader.status == AVAssetReaderStatusFailed) {
                bc_set_err_ns(err_buf, err_cap, err_len, reader.error.localizedDescription);
                return BC_ERR_CORRUPT;
            }
            *out_count = count;
            if (count == 0) {
                out_ns[0] = 0;
                *out_count = 1;
            }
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
            if (!audio_tracks || audio_tracks.count == 0) {
                return BC_OK;
            }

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
            if (![reader canAddOutput:out]) {
                return BC_OK;
            }
            [reader addOutput:out];
            if (![reader startReading]) {
                return BC_OK;
            }

            float lin_thresh = powf(10.0f, threshold_db / 20.0f);
            float sq_thresh = lin_thresh * lin_thresh;
            const size_t win_samples = (size_t)(sample_rate * 0.05); // 50ms RMS window
            const uint64_t win_ns = 50000000ULL;

            double sum_sq = 0.0;
            size_t in_win = 0;
            uint64_t cur_ns = 0;
            int in_silence = 0;
            uint64_t sil_start_ns = 0;
            size_t found = 0;

            while (reader.status == AVAssetReaderStatusReading && found < max_ranges) {
                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                if (!sb) break;
                CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                if (bb) {
                    size_t total_len = 0;
                    char *data = NULL;
                    if (CMBlockBufferGetDataPointer(bb, 0, NULL, &total_len, &data) == kCMBlockBufferNoErr && data) {
                        size_t n_floats = total_len / sizeof(float);
                        const float *samples = (const float *)data;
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
                                } else {
                                    if (in_silence) {
                                        uint64_t dur = cur_ns > sil_start_ns ? cur_ns - sil_start_ns : 0;
                                        if (dur >= min_dur_ns && found < max_ranges) {
                                            out_ranges[found++] = (BcRangeNs){ sil_start_ns, cur_ns };
                                        }
                                        in_silence = 0;
                                    }
                                }
                                cur_ns += win_ns;
                            }
                        }
                    }
                }
                CFRelease(sb);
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

// ---------- BGRA8 Frame Decoder ----------

int32_t bc_avf_decode_frame_bgra(
    const void *av_img_gen,
    uint64_t time_ns,
    int32_t exact,
    uint32_t max_w,
    uint32_t max_h,
    uint8_t *out_bgra,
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
            if (!av_img_gen || !out_bgra || !out_w || !out_h || max_w == 0 || max_h == 0) {
                bc_set_err(err_buf, err_cap, err_len, "invalid frame decode arguments");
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
                bc_set_err(err_buf, err_cap, err_len, "caller BGRA buffer too small");
                return BC_ERR_ARG;
            }

            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            if (!cs) {
                CGImageRelease(cg);
                bc_set_err(err_buf, err_cap, err_len, "failed to create RGB color space");
                return BC_ERR_CORRUPT;
            }
            CGBitmapInfo bi = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            CGContextRef ctx = CGBitmapContextCreate(out_bgra, cw, ch, 8, row_bytes, cs, bi);
            CGColorSpaceRelease(cs);
            if (!ctx) {
                CGImageRelease(cg);
                bc_set_err(err_buf, err_cap, err_len, "failed to create bitmap context");
                return BC_ERR_CORRUPT;
            }
            CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)cw, (CGFloat)ch), cg);
            CGContextRelease(ctx);
            CGImageRelease(cg);

            // Force opaque alpha so sRGB blending in Metal matches decoded video cleanly.
            for (size_t i = 3; i < need; i += 4) {
                out_bgra[i] = 255u;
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

// ---------- Composition Helper ----------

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
            bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription);
            return nil;
        }
        if (dst_a && src_a) {
            CMTime a_dur = src_a.timeRange.duration;
            if (CMTIME_COMPARE_INLINE(start, <, a_dur)) {
                CMTime a_end = CMTIME_COMPARE_INLINE(end, <, a_dur) ? end : a_dur;
                CMTimeRange atr = CMTimeRangeMake(start, CMTimeSubtract(a_end, start));
                [dst_a insertTimeRange:atr ofTrack:src_a atTime:cursor error:nil];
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

// ---------- Fast Copy (AVAssetExportPresetPassthrough) ----------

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
            unlink([tmp_path fileSystemRepresentation]);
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

// ---------- Fast Copy Packet-Level Fallback (Lossless Bitstream Retiming) ----------

int32_t bc_avf_export_fast_copy_packets(
    const void *av_url_asset,
    const BcRangeNs *ranges,
    size_t range_count,
    const uint8_t *tmp_path_bytes,
    size_t tmp_path_len,
    uint32_t container,
    uint64_t cancel_token,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
) {
    @autoreleasepool {
        @try {
            if (!av_url_asset || !ranges || range_count == 0 || !tmp_path_bytes || tmp_path_len == 0) {
                bc_set_err(err_buf, err_cap, err_len, "invalid packet passthrough args");
                return BC_ERR_ARG;
            }
            NSString *tmp_path = bc_string_from_bytes(tmp_path_bytes, tmp_path_len);
            if (!tmp_path) {
                bc_set_err(err_buf, err_cap, err_len, "invalid output path");
                return BC_ERR_ARG;
            }
            unlink([tmp_path fileSystemRepresentation]);
            AVURLAsset *asset = (__bridge AVURLAsset *)av_url_asset;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            NSArray<AVAssetTrack *> *video_tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
            NSArray<AVAssetTrack *> *audio_tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
#pragma clang diagnostic pop
            if (!video_tracks || video_tracks.count == 0) {
                bc_set_err(err_buf, err_cap, err_len, "source has no video track");
                return BC_ERR_CORRUPT;
            }
            AVAssetTrack *src_v = video_tracks[0];
            AVAssetTrack *src_a = (audio_tracks && audio_tracks.count > 0) ? audio_tracks[0] : nil;

            NSError *err = nil;
            AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:tmp_path]
                                                              fileType:bc_filetype_for_container(container)
                                                                 error:&err];
            if (!writer || err) {
                bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription);
                return BC_ERR_EXPORT;
            }

            CMFormatDescriptionRef v_fmt = (__bridge CMFormatDescriptionRef)src_v.formatDescriptions[0];
            AVAssetWriterInput *w_v = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeVideo outputSettings:nil sourceFormatHint:v_fmt];
            w_v.transform = src_v.preferredTransform;
            w_v.expectsMediaDataInRealTime = NO;
            if (![writer canAddInput:w_v]) {
                bc_set_err(err_buf, err_cap, err_len, "writer cannot accept passthrough video input");
                return BC_ERR_EXPORT;
            }
            [writer addInput:w_v];

            AVAssetWriterInput *w_a = nil;
            if (src_a && src_a.formatDescriptions.count > 0) {
                CMFormatDescriptionRef a_fmt = (__bridge CMFormatDescriptionRef)src_a.formatDescriptions[0];
                w_a = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio outputSettings:nil sourceFormatHint:a_fmt];
                w_a.expectsMediaDataInRealTime = NO;
                if ([writer canAddInput:w_a]) {
                    [writer addInput:w_a];
                } else {
                    w_a = nil;
                }
            }

            if (![writer startWriting]) {
                bc_set_err_ns(err_buf, err_cap, err_len, writer.error.localizedDescription);
                return BC_ERR_EXPORT;
            }
            [writer startSessionAtSourceTime:kCMTimeZero];

            int32_t ts = src_v.naturalTimeScale > 0 ? src_v.naturalTimeScale : 60000;
            CMTime cursor = kCMTimeZero;
            uint64_t total_ns = 0;
            for (size_t i = 0; i < range_count; i++) {
                if (ranges[i].end_ns > ranges[i].start_ns) total_ns += (ranges[i].end_ns - ranges[i].start_ns);
            }
            uint64_t done_ns = 0;

            for (size_t i = 0; i < range_count; i++) {
                if (bc_job_is_cancelled(cancel_token)) {
                    [writer cancelWriting];
                    unlink([tmp_path fileSystemRepresentation]);
                    bc_set_err(err_buf, err_cap, err_len, "export cancelled");
                    return BC_ERR_CANCELLED;
                }
                if (ranges[i].end_ns <= ranges[i].start_ns) continue;
                CMTime start = bc_ns_to_cmtime(ranges[i].start_ns, ts);
                CMTime end = bc_ns_to_cmtime(ranges[i].end_ns, ts);
                CMTime dur = CMTimeSubtract(end, start);
                CMTimeRange tr = CMTimeRangeMake(start, dur);

                AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
                if (!reader || err) {
                    [writer cancelWriting];
                    unlink([tmp_path fileSystemRepresentation]);
                    bc_set_err_ns(err_buf, err_cap, err_len, err.localizedDescription);
                    return BC_ERR_EXPORT;
                }
                reader.timeRange = tr;
                AVAssetReaderTrackOutput *r_v = [[AVAssetReaderTrackOutput alloc] initWithTrack:src_v outputSettings:nil];
                [reader addOutput:r_v];
                AVAssetReaderTrackOutput *r_a = nil;
                if (w_a && src_a) {
                    r_a = [[AVAssetReaderTrackOutput alloc] initWithTrack:src_a outputSettings:nil];
                    [reader addOutput:r_a];
                }
                if (![reader startReading]) {
                    [writer cancelWriting];
                    unlink([tmp_path fileSystemRepresentation]);
                    bc_set_err_ns(err_buf, err_cap, err_len, reader.error.localizedDescription);
                    return BC_ERR_EXPORT;
                }

                CMTime offset = CMTimeSubtract(cursor, start);
                BOOL v_done = NO;
                BOOL a_done = (r_a == nil);
                CMTime seg_max_end = cursor;

                while (!v_done || !a_done) {
                    if (bc_job_is_cancelled(cancel_token)) {
                        [reader cancelReading];
                        [writer cancelWriting];
                        unlink([tmp_path fileSystemRepresentation]);
                        bc_set_err(err_buf, err_cap, err_len, "export cancelled");
                        return BC_ERR_CANCELLED;
                    }
                    BOOL did_work = NO;
                    if (!v_done && w_v.readyForMoreMediaData) {
                        did_work = YES;
                        CMSampleBufferRef sb = [r_v copyNextSampleBuffer];
                        if (!sb) {
                            v_done = YES;
                        } else {
                            CMItemCount tc = 0;
                            CMSampleBufferGetSampleTimingInfoArray(sb, 0, NULL, &tc);
                            if (tc > 0) {
                                CMSampleTimingInfo *ti = (CMSampleTimingInfo *)calloc((size_t)tc, sizeof(CMSampleTimingInfo));
                                if (ti && CMSampleBufferGetSampleTimingInfoArray(sb, tc, ti, &tc) == noErr) {
                                    for (CMItemCount k = 0; k < tc; k++) {
                                        if (CMTIME_IS_VALID(ti[k].presentationTimeStamp))
                                            ti[k].presentationTimeStamp = CMTimeAdd(ti[k].presentationTimeStamp, offset);
                                        if (CMTIME_IS_VALID(ti[k].decodeTimeStamp))
                                            ti[k].decodeTimeStamp = CMTimeAdd(ti[k].decodeTimeStamp, offset);
                                    }
                                    CMSampleBufferRef retimed = NULL;
                                    if (CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sb, tc, ti, &retimed) == noErr && retimed) {
                                        CMTime pe = CMTimeAdd(CMSampleBufferGetPresentationTimeStamp(retimed), CMSampleBufferGetDuration(retimed));
                                        if (CMTIME_COMPARE_INLINE(pe, >, seg_max_end)) seg_max_end = pe;
                                        [w_v appendSampleBuffer:retimed];
                                        CFRelease(retimed);
                                    }
                                }
                                free(ti);
                            }
                            CFRelease(sb);
                        }
                    }
                    if (!a_done && w_a && w_a.readyForMoreMediaData) {
                        did_work = YES;
                        CMSampleBufferRef sb = [r_a copyNextSampleBuffer];
                        if (!sb) {
                            a_done = YES;
                        } else {
                            CMItemCount tc = 0;
                            CMSampleBufferGetSampleTimingInfoArray(sb, 0, NULL, &tc);
                            if (tc > 0) {
                                CMSampleTimingInfo *ti = (CMSampleTimingInfo *)calloc((size_t)tc, sizeof(CMSampleTimingInfo));
                                if (ti && CMSampleBufferGetSampleTimingInfoArray(sb, tc, ti, &tc) == noErr) {
                                    for (CMItemCount k = 0; k < tc; k++) {
                                        if (CMTIME_IS_VALID(ti[k].presentationTimeStamp))
                                            ti[k].presentationTimeStamp = CMTimeAdd(ti[k].presentationTimeStamp, offset);
                                        if (CMTIME_IS_VALID(ti[k].decodeTimeStamp))
                                            ti[k].decodeTimeStamp = CMTimeAdd(ti[k].decodeTimeStamp, offset);
                                    }
                                    CMSampleBufferRef retimed = NULL;
                                    if (CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sb, tc, ti, &retimed) == noErr && retimed) {
                                        [w_a appendSampleBuffer:retimed];
                                        CFRelease(retimed);
                                    }
                                }
                                free(ti);
                            }
                            CFRelease(sb);
                        }
                    }
                    if (!did_work) usleep(1000);
                }
                cursor = seg_max_end;
                done_ns += (ranges[i].end_ns - ranges[i].start_ns);
                if (total_ns > 0) bc_job_set_progress(cancel_token, (uint32_t)((done_ns * 980ULL) / total_ns));
            }

            [w_v markAsFinished];
            if (w_a) [w_a markAsFinished];
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

            if (writer.status != AVAssetWriterStatusCompleted) {
                unlink([tmp_path fileSystemRepresentation]);
                bc_set_err_ns(err_buf, err_cap, err_len, writer.error.localizedDescription ?: @"packet passthrough failed");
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

// ---------- Precise Export (Frame-Accurate VideoToolbox Re-Encode) ----------

int32_t bc_avf_export_precise(
    const void *av_url_asset,
    const BcRangeNs *ranges,
    size_t range_count,
    const uint8_t *tmp_path_bytes,
    size_t tmp_path_len,
    uint32_t container,
    uint32_t codec,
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
            unlink([tmp_path fileSystemRepresentation]);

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

            AVAssetReaderTrackOutput *r_a = nil;
            if (atrack) {
                NSDictionary *a_read_opts = @{
                    AVFormatIDKey: @(kAudioFormatLinearPCM),
                    AVLinearPCMBitDepthKey: @16,
                    AVLinearPCMIsBigEndianKey: @NO,
                    AVLinearPCMIsFloatKey: @NO,
                    AVLinearPCMIsNonInterleaved: @NO,
                    AVSampleRateKey: @48000,
                    AVNumberOfChannelsKey: @2,
                };
                r_a = [[AVAssetReaderTrackOutput alloc] initWithTrack:atrack outputSettings:a_read_opts];
                if ([reader canAddOutput:r_a]) {
                    [reader addOutput:r_a];
                } else {
                    r_a = nil;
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
            // Match source codec; scale bitrate proportionally to pixel count (reasonable floor/ceiling).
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
                    AVSampleRateKey: @48000,
                    AVNumberOfChannelsKey: @2,
                    AVEncoderBitRateKey: @128000,
                };
                w_a = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio outputSettings:a_write_opts];
                w_a.expectsMediaDataInRealTime = NO;
                if ([writer canAddInput:w_a]) {
                    [writer addInput:w_a];
                } else {
                    w_a = nil;
                    r_a = nil;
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

            while (!v_done || !a_done) {
                @autoreleasepool {
                    if (bc_job_is_cancelled(cancel_token)) {
                        cancelled = 1;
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
                                bc_job_set_progress(cancel_token, (uint32_t)((pts_ns * 980ULL) / total_ns));
                            }
                            if (![w_v appendSampleBuffer:sb]) {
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
                unlink([tmp_path fileSystemRepresentation]);
                bc_set_err(err_buf, err_cap, err_len, "export cancelled");
                return BC_ERR_CANCELLED;
            }
            if (!v_done) [w_v markAsFinished];
            if (!a_done && w_a) [w_a markAsFinished];

            if (reader.status == AVAssetReaderStatusFailed || writer.status == AVAssetWriterStatusFailed) {
                NSString *m = writer.error.localizedDescription ?: reader.error.localizedDescription ?: @"precise export failed";
                [reader cancelReading];
                [writer cancelWriting];
                unlink([tmp_path fileSystemRepresentation]);
                bc_set_err_ns(err_buf, err_cap, err_len, m);
                return BC_ERR_EXPORT;
            }

            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

            if (writer.status != AVAssetWriterStatusCompleted) {
                unlink([tmp_path fileSystemRepresentation]);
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

// ---------- Safe Filesystem & Runtime Helpers ----------

static char *bc_dup_cstr(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0 || len > PATH_MAX) return NULL;
    if (memchr(bytes, '\0', len) != NULL) return NULL;
    char *s = (char *)malloc(len + 1);
    if (!s) return NULL;
    memcpy(s, bytes, len);
    s[len] = '\0';
    return s;
}

int32_t bc_avf_same_file(
    const uint8_t *a_bytes, size_t a_len,
    const uint8_t *b_bytes, size_t b_len
) {
    char *a = bc_dup_cstr(a_bytes, a_len);
    char *b = bc_dup_cstr(b_bytes, b_len);
    if (!a || !b) {
        free(a);
        free(b);
        return 0;
    }
    int32_t same = 0;
    struct stat sa, sb;
    if (stat(a, &sa) == 0 && stat(b, &sb) == 0 && sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino) {
        same = 1;
    }
    if (!same) {
        char ra[PATH_MAX];
        char rb[PATH_MAX];
        if (realpath(a, ra) != NULL && realpath(b, rb) != NULL && strcmp(ra, rb) == 0) {
            same = 1;
        }
    }
    free(a);
    free(b);
    return same;
}

int32_t bc_avf_file_size(const uint8_t *path_bytes, size_t path_len, uint64_t *out_size) {
    if (!out_size) return BC_ERR_ARG;
    *out_size = 0;
    char *p = bc_dup_cstr(path_bytes, path_len);
    if (!p) return BC_ERR_ARG;
    struct stat st;
    int r = stat(p, &st);
    free(p);
    if (r != 0 || !S_ISREG(st.st_mode)) return BC_ERR_IO;
    *out_size = st.st_size > 0 ? (uint64_t)st.st_size : 0u;
    return BC_OK;
}

int32_t bc_avf_atomic_rename(
    const uint8_t *tmp_bytes, size_t tmp_len,
    const uint8_t *dst_bytes, size_t dst_len
) {
    char *t = bc_dup_cstr(tmp_bytes, tmp_len);
    char *d = bc_dup_cstr(dst_bytes, dst_len);
    if (!t || !d) {
        free(t);
        free(d);
        return BC_ERR_ARG;
    }
    int r = rename(t, d);
    if (r != 0) unlink(t);
    free(t);
    free(d);
    return r == 0 ? BC_OK : BC_ERR_IO;
}

void bc_avf_unlink_path(const uint8_t *path_bytes, size_t path_len) {
    char *p = bc_dup_cstr(path_bytes, path_len);
    if (!p) return;
    unlink(p);
    free(p);
}

uint32_t bc_avf_getpid(void) {
    return (uint32_t)getpid();
}

uint64_t bc_avf_process_rss_bytes(void) {
    struct task_basic_info info;
    mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) {
        return 0;
    }
    return (uint64_t)info.resident_size;
}
