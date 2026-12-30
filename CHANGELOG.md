# Changelog

All notable changes to BloodCut are documented in this file.

## [0.2.0] - Unreleased

- Migrated toolchain and locked packages (`13` dependencies) from Blood `0.0.25` to `0.0.27` (`#fcb6d629`, store vintage `#b6a0044a`) on branch `feat/blood-0.0.27`. Declared direct `ui.tokens` dependency in `package.blood` (required by `0.0.27` `undeclared_dep` check for `ui.tokens.Theme`). Verified locked on macOS 27.3.1 arm64: focused `blood check` ok, `14/14` Blood tests passing, `everystate docs/model/Studio.tla` `216` distinct states / `0` errors, hardened-runtime `BloodCut.app` built and signed (`1,755,600 B`), `--probe` smoke check and corrupt-file negative control (`exit 2`) passing. Bare `blood check`/`blood lint` still report the same `7` upstream `pkg/objc` `std.Unsafe` refusals in `class_builder.blood`. Graphical benchmark was not re-run.
- Batch cut previews and timeline thumbnails with AVFoundation. Share duplicate timestamps and retain compressed pixels only when smaller. Nine-cut preparation fell from 11,492 to 1,383 ms in the [three-run comparison](README.md#measurements-for-020).
- Fit complete card rows above the timeline, keep transport and header controls stable, and preserve the visible range across resizes.
- Reject malformed, unordered and overlapping CLI ranges. Preserve continuous splits and count restored footage once. Scan edit lists beyond the former 16-entry limit.
- Bind the export receipt to its source until completion and handle repeated cancellation. Use the same worker for GUI, CLI and bridge tests.
- Generate fixtures before verification, check benchmark uploads and screenshots, and document [three model counterexamples](docs/model/README.md).

## [0.1.0] - 2026-12-28

Initial public release of BloodCut, built with Blood `0.0.25` (`store vintage #e480e909`).

### Added
- **Local-only native macOS video clipper** (`caps: [.Fs, .Env, .Stdio, .Clock, .Scheduler]`, zero network, zero TLS, zero runtime `ffmpeg` calls): H.264 / HEVC in MP4, MOV, and M4V via `pkg/objc`, `pkg/timeline`, `pkg/ui`, `pkg/ui/desktop`, and Apple `AVFoundation` / `VideoToolbox`.
- **Explicit dual export modes:**
  - **Fast Copy:** keyframe-aligned lossless passthrough (`AVAssetExportPresetPassthrough`), backward IDR snapping with `AVSampleCursor` + `AVAssetTrack.segments` (`elst` edit lists), explicit merge of overlapping snaps, and delta/collapsed-cut disclosure.
  - **Precise Export:** frame-accurate VideoToolbox re-encode matching source codec and audio sample rate/channels (`1` or `2`), warning explicitly when HDR input converts to 8-bit SDR.
- **Simultaneous hover-to-preview cut deck:** plays up to 12 visible proposed cuts simultaneously at 24 fps (`1.0 s` `-500 ms / +500 ms` splice window @ `256×144` BGRA8) with crimson splice-beat flash, incremental 4-frame/tick decoding, paging across any number of cuts, and continuous playback badge for collapsed Fast Copy cuts.
- **Safe atomic exports:** `O_NONBLOCK` FIFO refusal, `AVAssetReferenceRestrictionForbidAll`, source `(st_dev, st_ino)` re-verification on pinned `AVURLAsset`, private sibling `mkdtemp` (`0700`) staging, Darwin `renamex_np(..., RENAME_EXCL)` default publication, inode-bound GUI overwrite consent, cancellation recheck before publish, and `65,536` keyframe / 7-day duration caps.
- **CLI modes:** `[video.mp4]`, `--probe`, `--export-fast`, `--export-precise`, and `--benchmark`.

### Security & Verification
- `mneves-security` Round 2 delta re-check (`claude-fable-5-2` `high`): `CONDITIONAL PASS` on `5db51ad` (`9/9` Round 1 items fixed & verified; `0` Critical/High/Medium; `1` non-blocking Low `N-01` for `>16` `elst` mappings).
- `mneves-verify` Round 2 (`gpt-6.3-astra` `high`): `PASS` (`6/6` criteria; `99/99` H.264 + `270/270` HEVC video packet MD5 exact matches, `155`/`423` audio packet MD5 exact matches, clean Retina `2560×1600` & `1800×1360` captures).
- Council Review Round 2 (`claude`, `codex`, `pi`): `8/10` across all three members.

### Known Limits
- OS drag-and-drop awaits Blood `ui.CAP_FILE_DROP`; use CLI arg, `⌘O`, or `⌘V`.
- MKV, WebM, ProRes, AV1, VP9, WGSL shaders, MCP server, HDR Main10 re-encoding, and Linux/Windows are deferred to `v2`.
- Only the first audio track is copied/encoded on multi-audio-track sources.
- Non-blocking Low `N-01`: `bc_map_media_pts_to_track` caps at 16 `elst` mappings.
