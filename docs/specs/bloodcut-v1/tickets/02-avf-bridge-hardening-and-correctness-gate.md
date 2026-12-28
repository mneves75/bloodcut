# 02: AVFoundation Bridge Hardening and Correctness Gate

**What to build:** Harden the `pkg/objc` + `AVFoundation`/`VideoToolbox` bridge with every council correctness & safety gate and fix all 3 Phase 1 spike defects before building the studio UI.

**Blocked by:** 01: Timeline and Cut Engine

**Status:** ready-for-agent

- [ ] Captures Source Media `(st_dev, st_ino)` via `fstat()` at open time and blocks overwriting it even via symlink or `allow_overwrite: true`
- [ ] Stages exports inside a private `mkdtemp` (`0700`) sibling directory and publishes with Darwin `renamex_np(..., RENAME_EXCL)` by default (refusing pre-existing destination files unless `allow_overwrite: true`)
- [ ] Validates ISO BMFF `ftyp` magic bytes, rejects `hasProtectedContent` and non-`file://` paths, removes dead `bc_avf_export_fast_copy_packets` fallback
- [ ] Checks audio `insertTimeRange` errors; probes `audio_track_count`, `audio_sample_rate`, `audio_channels`, `is_hdr`, and `first_pts_ns`; preserves source audio rate & 1/2 channel count in Precise Export
- [ ] Explicit `pixel_order` (`0 = BGRA8`, `1 = RGBA8`) fixes R/B swap on uploaded thumbnails; `bc_fps_rational` tolerance tightened to `0.005`; keyframe scan filters empty sample buffers and `>= duration_ns`
- [ ] Cooperative cancellation on Fast Copy calls `session_cancel` and awaits shutdown before temp cleanup
- [ ] Integration tests verify probe, keyframes, silence detection, `RENAME_EXCL`, symlink-to-source refusal, corrupt/MKV/bad-`ftyp` refusal, and Fast Copy vs Precise Export
