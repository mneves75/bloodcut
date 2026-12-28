# BloodCut v1 Specification (v2 — Post-Council)

**Tier:** Feature — new behavior (sized: `to-spec` → `to-tickets` → `implement`).
**Status:** ready-for-agent (autonomous mode; council Plan Mode Round 1 complete).

## Explicit Autonomous Assumptions

No interactive interview was run (autonomous execution mode). Every open product/architecture decision is stated below and built as written:

1. **File open paths (Blood `v0.0.25`):** `ui.CAP_FILE_DROP` is `Reserved` in `pkg/ui` `v0.0.25`, so drag-and-drop onto the OS window is deferred until Blood activates it. Opening Source Media in v1 works via CLI argument, `⌘O` native `NSOpenPanel` (`ui.desktop.Host.open_files` filtered to `mp4`, `mov`, `m4v`), and `⌘V` clipboard file URL (`ui.desktop.Host.clipboard_read_files`).
2. **Silence-pause proposals:** Default detector uses `50 ms` mono `16 kHz` RMS windows, threshold `-35 dB`, minimum pause duration `600 ms`, producing reversible `SilencePause` Segments marked `keep: false` (Proposed Cuts).
3. **Simultaneous Hover-to-Preview (24 fps, unbounded cuts via paging):** Hovering any Cut Card (or toggling `Preview All Cuts`) plays up to **12 simultaneous live visible tiles** (`ui.ExternalSlot` `2..=13`, within `UI_MAX_EXTERNAL = 64`), with paging/controls across **any** number of Proposed Cuts (`1`, `9`, `20`, `50+`). Each cut loops a `1.0 s` splice-jump window (`-500 ms` pre-cut → `+500 ms` post-cut) pre-decoded at **24 fps** (`24` frames @ `256×144` BGRA8 ≈ `3.5 MB`/cut) on a cancellable background worker, with a crisp splice-beat flash on the cut frame. Preview timestamps follow the active Export Mode's resolved ranges (disclosing Fast Copy snap deltas).
4. **Fast Copy contract (strictly lossless, overlap-resolved):** Fast Copy snaps each kept segment's start backward to the nearest prior IDR keyframe (never dropping requested frames), explicitly merges/clamps overlapping ranges caused by backward snapping (reporting `restored_cut_ns` and `cuts_collapsed`), preserves exact requested end timestamp in `AVMutableComposition`, reports exact `Δ ms` snap delta per range and maximum delta overall, discloses whether edit lists are present via packet verification, and **never** silently re-encodes. The untested `AVAssetReader`+`AVAssetWriter` packet fallback is deleted: if `AVAssetExportPresetPassthrough` fails on an unsupported composition, Fast Copy fails explicitly with a clear error message.
5. **Precise Export contract:** Matches Source Media video codec (`H.264` → `AVVideoCodecTypeH264`, `HEVC` → `AVVideoCodecTypeHEVC`) via VideoToolbox with bitrate scaled proportionally to display pixel count (clamped `2–35 Mbps`), preserving source audio sample rate and channel count (`1` or `2` channels, AAC `128 kbps`), honoring exact Cut Boundaries with zero keyframe snapping. Detects 10-bit/HDR input (`is_hdr`) and warns explicitly if Precise Export converts HDR to 8-bit SDR (noting Fast Copy preserves HDR losslessly). Discloses `extra_audio_tracks_dropped` when `audio_track_count > 1`.
6. **Truly atomic, non-clobbering publication:** Captures Source Media `(st_dev, st_ino)` via `fstat()` at `MediaSession.open()` time. Creates a private sibling temporary directory via `mkdtemp("<parent>/.bloodcut-tmp-XXXXXX")` (mode `0700`) and writes `export.<ext>` inside it. Publishes with Darwin `renamex_np(tmp_file, dst_path, RENAME_EXCL)` by default so **any** existing destination file fails with `EEXIST`. Overwriting an existing non-source file requires explicit `allow_overwrite: true` (user-confirmed `NSSavePanel` or CLI `--overwrite`), and overwriting Source Media `(st_dev, st_ino)` is **always** blocked. Cancellation always waits for session/writer shutdown before unlinking temp file and removing temp dir.
7. **Source admission & zero-network boundary:** Verifies ISO BMFF `ftyp` header magic bytes at offset 4, rejects non-`file://` paths, rejects `asset.hasProtectedContent`, checks container + codec (`H.264`/`HEVC`) format descriptions, and keeps `package.blood` restricted to `caps: [.Fs, .Env, .Stdio, .Clock, .Scheduler]` (omits `.Net` and `.Process`).
8. **Platform & signing:** Apple Silicon macOS `15.0+` only (tested on macOS `27.3.1`). Local builds use hardened-runtime ad-hoc signing (`codesign --force --options runtime --sign -`) without custom Keychain designated-requirement rules. Apple Developer ID signing, notarization, and Homebrew cask distribution are owner release handoff items.
9. **Pixel format split:** `sh.upload_external(..., ui.PixelOrder.Bgra8)` consumes `BGRA8` (main stage & cut hover tiles); `sh.upload_image(...)` consumes `RGBA8` (filmstrip thumbnails). The bridge accepts an explicit `pixel_order` flag (`0 = BGRA8`, `1 = RGBA8`) so R/B channels are never swapped.

## Verified Phase 1 Spike Evidence

Measured on macOS `27.3.1` arm64, `3840×2160` main display, Blood `0.0.25 (store vintage #e480e909)`:

- **AVFoundation via `pkg/objc`:** `NSString` → `NSURL` → `AVURLAsset` → `AVAssetImageGenerator` bridged with linear `Retained<AnyObj>`, `with_autorelease_pool`, `with_id`, and `@objc_block("once")` (`AVAssetExportSession`).
- **Visible Retina Window (`2560×1520` px):** `89 MB` RSS, `12` 4K HEVC thumbnails decoded in `732 ms`, 4K scrub mean `64 ms` (max `299 ms`), `4×60` simultaneous cut tile upload+present loop in `500 ms` (`120 fps` effective).
- **Exports:** 1080p H.264 mid-GOP `700–3300 ms`: Fast Copy `15 ms` (`3.233 s`, snapped `700→66 ms`), Precise Export `663 ms` (`2.600 s`). 1080p H.264 multi-segment `0–2500, 4500–12000 ms`: Fast Copy `19 ms` (`10.433 s`, `fallback=false`), Precise Export `1474 ms` (`10.000 s`). 4K HEVC MOV multi-segment `0–3000, 5000–10000 ms`: Fast Copy `27 ms` (`9.000 s`, `hvc1`, `fallback=false`). 4K HEVC MOV mid-GOP `700–3300 ms`: Precise Export `1531 ms` (`2.600 s`, `hvc1`). All decoded cleanly with `ffmpeg -v error -f null -`.
- **Spike defects fixed in v1 MVP:** (a) `upload_image` RGBA8 vs BGRA8 channel swap on thumbnails, (b) `bc_fps_rational` tolerance `0.05` misclassifying `30.0` as `30000/1001` (tighten to `0.005`), (c) H.264 MP4 keyframe scan returned `66 ms` B-frame shift and trailing `12000 ms` end marker (filter `CMSampleBufferGetNumSamples > 0`, `< duration_ns`, record `first_pts_ns`).

## Problem Statement

People who record screen demos, talks, or clips on Mac hate launching heavy NLEs (Premiere, DaVinci Resolve, CapCut) just to remove dead air and trim edges, while QuickTime lacks multi-cut removal/preview and `ffmpeg` CLI commands make users guess timestamps and keyframe snap behavior blind.

## Solution

BloodCut delivers QuickTime-fast startup and LosslessCut utility in a native macOS app written in Blood (`0.0.25`): open any local H.264/HEVC MP4/MOV/M4V file, inspect a live color-accurate thumbnail timeline marked with real IDR keyframes, auto-propose silent pauses, **hover any cut to simultaneously preview proposed cuts' splice jumps at 24 fps**, explicitly pick **Fast Copy** (lossless keyframe-aligned passthrough showing exact `Δ ms`, overlap/restored footage, and edit-list honesty) or **Precise Export** (frame-accurate VideoToolbox re-encode), and receive a verified **Export Receipt**.

## User Stories

1. As a Mac user, I want to launch BloodCut directly onto a clean workspace, so that I start clipping immediately without project folders or logins.
2. As a Mac user, I want to open a local `.mp4`, `.mov`, or `.m4v` file via CLI argument, `⌘O` file dialog, or `⌘V` pasted file path, so that I can jump into any recording fast.
3. As a user opening an unsupported container (`.mkv`), renamed non-MP4 file (bad `ftyp` header), protected asset, or corrupt file, I want a clear non-crashing refusal message with the previous state intact.
4. As a user, I want BloodCut to display Source Media codec, container, resolution, exact rational FPS, duration, audio presence/track count, HDR status, file size, and real IDR keyframe count.
5. As a user, I want a live color-accurate RGBA8 thumbnail strip overlaid with emerald keyframe ticks, shaded cut-out regions, Fast Copy snap-ghost markers, and a crimson playhead.
6. As a user, I want to scrub the timeline by clicking or dragging, step single frames with `←`/`→`, and jump between real IDR keyframes with `Shift+←`/`Shift+→` (with alignment haptic).
7. As a user, I want to split at the playhead (`S`), set In/Out trim points (`I`/`O`), toggle any segment between Keep and Cut (`X`), remove a boundary, and undo/redo edits (`⌘Z` / `⇧⌘Z`).
8. As a user, I want an `Auto Pauses` action that detects silent pauses (`-35 dB`, `≥ 600 ms`) and marks them as reversible Proposed Cuts.
9. As a user, I want hovering any Cut Card (or toggling `Preview All Cuts`) to play up to 12 visible Proposed Cuts simultaneously at 24 fps (`-500 ms / +500 ms` splice window with splice-beat flash) and page cleanly through any number of proposals (`9`, `20`, `50+`).
10. As a user, I want preview timestamps to reflect the active Export Mode so Fast Copy snap deltas never surprise me after export.
11. As a user, I want clicking a Cut Card to jump the main playhead to that cut and a toggle on each card to switch it between Cut and Keep.
12. As a user, I want an unmistakable **Fast Copy** vs **Precise Export** segmented switch showing keyframe snap `Δ ms`, any collapsed/restored cut duration in Fast Copy mode, and HDR-to-SDR / extra-audio-track warnings in Precise Export mode.
13. As a user, I want exporting via `⌘E` or CLI to refuse overwriting any existing file by default via `renamex_np(..., RENAME_EXCL)` and **always** refuse overwriting Source Media `(st_dev, st_ino)`.
14. As a user, I want to cancel an in-flight export cleanly, wait for AVFoundation writer/session shutdown, and guarantee sibling temp dirs are removed immediately.
15. As a user, I want an Export Receipt showing Export Mode, elapsed ms, output size, percent of source, duration, any extra dropped audio tracks, Fast Copy snap/overlap summary, and a `Reveal in Finder` button.
16. As a privacy-conscious user, I want BloodCut v1 to stay 100% local-file-only with zero network capability, zero TLS, zero telemetry, and zero external CLI dependencies.

## Implementation Decisions

- **Pure Timeline & Edit Engine (`src/model.blood`):** Reuse `pkg/timeline` (`Fps`, `Timebase`, `ShotWindow`, `cut_frame`, `frame_to_ns`, `ns_to_frame`, `EditClock`) for all time/frame math. Immutable `CutPlan` snapshots for Undo/Redo. Explicit `ExportMode` (`FastCopy`, `PreciseExport`). `resolve_fast_copy_ranges()` merges/clamps backward-snapped overlapping spans and returns `FastCopyPlan { ranges, max_snap_delta_ns, cuts_collapsed, total_restored_ns }`. `splice_preview_sample(cut_idx, phase_ms, mode)` computes a `1000 ms` loop at `24 fps` (`24` frames, `-500 ms..+500 ms`) with splice-flash state reflecting the active mode's boundary.
- **Hardened AVFoundation + `pkg/objc` Bridge (`src/objc_avf.blood` + `native/avf_bridge.{h,m}`):** Retain `AVURLAsset` and `AVAssetImageGenerator` through `pkg/objc` linear `Retained<AnyObj>`. Capture Source Media `(st_dev, st_ino)` via `fstat()` at open time. Validate `ftyp` magic bytes + non-protected content. Tight `bc_fps_rational` tolerance (`0.005`), clean keyframe scan skipping empty buffers & `>= duration_ns`, recording `first_pts_ns`, `audio_track_count`, `audio_sample_rate`, `audio_channels`, `is_hdr`. Never ignore audio `insertTimeRange` errors. Delete dead packet-passthrough fallback. Create sibling temp dir via `mkdtemp`, publish with `renamex_np(..., RENAME_EXCL)` (`allow_overwrite` only for explicit user confirmation, always forbidding source `(dev, ino)`). Cooperative Fast Copy cancel via `session_cancel` waiting for completion before temp cleanup. Explicit `pixel_order` (`0=BGRA8`, `1=RGBA8`).
- **Studio UI (`src/ui_state.blood` + `src/ui_view.blood`):** Neutral obsidian dark palette (`#111214` / `#181A1E` / `#22252B` / `#2D3139`), crimson (`#E53945`) playhead/cuts/primary CTA, emerald (`#22C55E`) Fast Copy, amber (`#F59E0B`) Precise Export, `tabular_digits: true` on all numbers. Adapts cleanly across `1280×800` desktop and `900×680` compact. Up to 12 live cut tiles (`ExternalSlot 2..=13`) + page controls for `13+` proposals.
- **Live Desktop Loop (`src/main.blood`):** `ui.Window.open` + `ui.Scene.open` + `sh.poll_inputs_with` + `w.step_with` + `sh.present` paired with `ui.desktop.Host.Live` (`open_files`, `save_file`, `reveal_file`, `clipboard_read_files`). Background `std.tasks.PoolTasks` worker + `std.sync.Channel` + `Window.post_event(ui.engine.EV_TICK, ...)` for non-blocking probe, RGBA8 thumbnails, cancellable 24 fps hover-preview ring decode, and background export with progress + cancel. `sh.release_image` on file switch; `sh.haptic(ui.HAPTIC_ALIGNMENT)` on keyframe snap. CLI modes: `[file]`, `--probe`, `--export-fast`, `--export-precise`, `--overwrite`, `--benchmark`, `--screenshot`, `--width`, `--height`, `--frames`.
- **Capabilities & Packaging:** `package.blood` keeps `caps: [.Fs, .Env, .Stdio, .Clock, .Scheduler]` (no `.Net`, no `.Process`). Minimal `packaging/BloodCut.entitlements`. `scripts/build-app.sh` builds and ad-hoc signs with `codesign --force --options runtime --sign -`.

## Testing Decisions

- **Pure Domain Tests (`src/model_tests.blood`):** Cut split, toggle, In/Out trim, undo/redo, silence merge, Fast Copy snap + overlap collapse/restored duration vs Precise Export zero-snap invariant, 24 fps splice sample math, export target validation.
- **Correctness-Gate Bridge Tests (`src/avf_tests.blood`):** Probe, FPS `30/1`, keyframes, silences, BGRA8 vs RGBA8 pixel format, `RENAME_EXCL` rejecting pre-existing target, `fstat` blocking source overwrite (including symlink), renamed non-`ftyp` / corrupt MP4 / MKV rejection, Fast Copy vs Precise Export mid-GOP & multi-segment.
- **Headless UI Tests (`src/ui_tests.blood`):** `ui.Scene.open` + `ui.FakeShell` + `ui.OutlineText`: empty workspace, loaded timeline, Fast Copy ↔ Precise Export switch, hover activating simultaneous preview across cut slots, paging >12 cuts, keyboard shortcuts, and error banner.
- **Reproducible Media & Retina Benchmark (`scripts/bench.sh`):** Measures cold start, Retina pixels, RSS MB, 12-thumb ms, 4K scrub p50/p95/mean ms, 24 fps hover preview across 4 and 9 cuts, Fast Copy vs Precise Export time/bytes/duration, `ffprobe -show_packets` lossless bitstream/edit-list inspection, failure cases, and captures desktop (`1280×800`) + compact (`900×680`) Retina screenshots.

## Out of Scope

- MKV, WebM, AVI, ProRes, VP9, AV1 containers/codecs (v2).
- Custom WGSL shaders, waveform rendering beyond silence proposals, multi-track editing, Dolby Vision / 10-bit HDR re-encoding in Precise Export (warned explicitly in v1; Fast Copy preserves HDR losslessly).
- MCP server integration, Linux / Windows ports, network/TLS/accounts, runtime `ffmpeg` invocation.
- Public GitHub push, Apple Developer ID notarization, and Homebrew cask publication (owner release handoff items).
