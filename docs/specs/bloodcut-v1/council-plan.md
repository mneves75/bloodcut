# Council Plan Mode Summary — BloodCut v1

- **Session:** `/Users/mnhomelab/.council/bloodcut-plan-20261228-010515-b04bc600` (Round 1 of 1)
- **Members:** `claude` (`2.1.358`, `rc=0`, 21.1s), `codex` (`0.180.0`, `rc=0`, 17.9s), `pi` (`1.12.0` / `opencode-go/deepseek-v4.1-flash:high`, `rc=0`, 36.6s). `agy` skipped (lead is Gemini Neon).
- **Verdicts:** Unanimous **SHIP WITH CHANGES** (core architecture endorsed; correctness/safety gaps flagged before MVP build).

## Strongest Objections & Lead Decisions

1. **Plain `rename(2)` clobbers existing files and has a TOCTOU window** (raised by all three members)
   - *Decision: Adopted.* Capture Source Media `(st_dev, st_ino)` via `fstat()` on open, write into a private `mkdtemp` (`0700`) sibling directory, publish with Darwin `renamex_np(..., RENAME_EXCL)` by default (explicit `allow_overwrite` only on user confirmation, never allowing source overwrite), and wait for session/writer shutdown on cancel before cleanup.
2. **Backward keyframe snapping in Fast Copy can overlap cuts and resurrect discarded footage; untested packet fallback should not ship** (raised by all three members)
   - *Decision: Adopted.* `resolve_fast_copy_ranges()` merges/clamps overlapping spans explicitly and reports `restored_cut_ns` + `cuts_collapsed` in UI & receipt; hover-preview timestamps follow resolved mode boundaries; dead `bc_avf_export_fast_copy_packets` fallback is removed (fail explicitly if passthrough fails); `scripts/bench.sh` verifies Fast Copy packets via `ffprobe -show_packets` and discloses edit-list behavior.
3. **Swallowed audio insert errors, dropped extra audio tracks, and unwarned 10-bit/HDR down-conversion**
   - *Decision: Adopted.* Fail export on audio `insertTimeRange` error, record `audio_track_count` / `audio_sample_rate` / `audio_channels` / `is_hdr` in probe, preserve source audio rate & 1/2 channel count in Precise Export, warn explicitly when HDR is re-encoded to 8-bit SDR or extra audio tracks are dropped.
4. **Extension-only filtering & capability omission do not stop renamed files or native URL loads**
   - *Decision: Adopted.* Validate ISO BMFF `ftyp` magic bytes at offset 4, reject `hasProtectedContent` and non-`file://` paths before decoding.
5. **10 fps (16 frames / 1.6 s) hover preview is too choppy; fixed 8-tile cap conflicts with "every proposed cut"**
   - *Decision: Adopted (scoped).* Upgrade to **24 fps** (`1.0 s` window, 24 frames @ `256×144` BGRA8 ≈ `3.5 MB`/cut) and expand to **12 simultaneous visible live tiles** (`ExternalSlot 2..=13`) with paging across unbounded proposals (`9`, `20`, `50+`) and cancellable on-demand decode.
6. **Full VFR-native edit graph in v1**
   - *Decision: Deferred as partial.* Nominal FPS tolerance tightened to `0.005`, `first_pts_ns` and empty-buffer filtering added to keyframe scan; full arbitrary-VFR frame-index database deferred to v2 while `pkg/timeline` handles rational timebase math cleanly.
