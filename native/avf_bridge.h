#ifndef BLOODCUT_AVF_BRIDGE_H
#define BLOODCUT_AVF_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BC_OK 0
#define BC_ERR_ARG -1
#define BC_ERR_NOT_FOUND -2
#define BC_ERR_UNSUPPORTED -3
#define BC_ERR_CORRUPT -4
#define BC_ERR_EXPORT -5
#define BC_ERR_CANCELLED -6
#define BC_ERR_SAME_FILE -7
#define BC_ERR_IO -8

#define BC_CODEC_UNKNOWN 0u
#define BC_CODEC_H264 1u
#define BC_CODEC_HEVC 2u

#define BC_CONTAINER_UNKNOWN 0u
#define BC_CONTAINER_MP4 1u
#define BC_CONTAINER_MOV 2u
#define BC_CONTAINER_M4V 3u

#define BC_MAX_KEYFRAMES 65536u
#define BC_MAX_SILENCES 1024u
#define BC_MAX_SEGMENTS 4096u
#define BC_MAX_DIM 16384u

typedef struct BcMediaInfo {
    uint64_t duration_ns;
    uint64_t file_size_bytes;
    uint32_t width;
    uint32_t height;
    uint32_t codec;
    uint32_t container;
    uint32_t timescale;
    uint32_t has_audio;
    uint32_t fps_num;
    uint32_t fps_den;
    double nominal_fps;
} BcMediaInfo;

typedef struct BcRangeNs {
    uint64_t start_ns;
    uint64_t end_ns;
} BcRangeNs;

int32_t bc_avf_probe_asset(
    const void *av_url_asset,
    const uint8_t *path_bytes,
    size_t path_len,
    BcMediaInfo *out_info,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
);

int32_t bc_avf_scan_keyframes(
    const void *av_url_asset,
    uint64_t *out_ns,
    size_t max_count,
    size_t *out_count,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
);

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
);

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
);

// Returns a +1 retained AVAssetExportSession pointer (owned by caller) or NULL on failure.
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
);

// Export-completion semaphore registry for Blood @objc_block("once").
uint64_t bc_avf_signal_create(void);
void bc_avf_signal_fire(uint64_t token);
int32_t bc_avf_signal_wait(uint64_t token, uint64_t timeout_ms);
void bc_avf_signal_destroy(uint64_t token);

int32_t bc_avf_session_error(
    const void *av_export_session,
    uint8_t *err_buf,
    size_t err_cap,
    size_t *err_len
);

// Lossless packet-level passthrough fallback for multi-segment compositions.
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
);

// Frame-accurate VideoToolbox re-encode export.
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
);

// Cooperative export progress/cancel handle (safe to share across threads by u64 token).
uint64_t bc_avf_job_create(void);
void bc_avf_job_cancel(uint64_t token);
uint32_t bc_avf_job_progress_permille(uint64_t token);
void bc_avf_job_destroy(uint64_t token);

// Safe filesystem helpers (never follow symlinks on temp writes, inode check against source).
int32_t bc_avf_same_file(
    const uint8_t *a_bytes, size_t a_len,
    const uint8_t *b_bytes, size_t b_len
);
int32_t bc_avf_file_size(
    const uint8_t *path_bytes, size_t path_len,
    uint64_t *out_size
);
int32_t bc_avf_atomic_rename(
    const uint8_t *tmp_bytes, size_t tmp_len,
    const uint8_t *dst_bytes, size_t dst_len
);
void bc_avf_unlink_path(const uint8_t *path_bytes, size_t path_len);
uint32_t bc_avf_getpid(void);
uint64_t bc_avf_process_rss_bytes(void);

#ifdef __cplusplus
}
#endif

#endif // BLOODCUT_AVF_BRIDGE_H
