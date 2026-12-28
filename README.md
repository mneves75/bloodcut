# BloodCut

Native macOS video clipper written in [Blood](https://blood-lang.org) (`0.0.25`) — QuickTime immediacy, LosslessCut utility, and simultaneous hover-to-preview of proposed cuts.

- **Local-only v1:** H.264 / HEVC in MP4, MOV, and M4V via `pkg/objc`, `pkg/timeline`, `pkg/ui`, `pkg/ui/desktop`, and Apple `AVFoundation` / `VideoToolbox`. `package.blood` omits `.Net` and `.Process` (zero network, zero TLS, zero accounts, zero runtime `ffmpeg` calls).
- **Strict Export Mode separation:**
  - **Fast Copy** (emerald): keyframe-aligned lossless passthrough via `AVAssetExportPresetPassthrough`. Snaps kept segment starts backward to the prior IDR keyframe, explicitly merges overlapping snaps, discloses `Δ ms` / `cuts collapsed` / `restored ms`, and never silently re-encodes.
  - **Precise Export** (amber): frame-accurate VideoToolbox re-encode matching source codec and audio sample rate/channels (`1` or `2`). Never snaps boundaries to keyframes; explicitly warns when HDR input converts to 8-bit SDR.
- **Atomic, non-clobbering exports:** Captures source `(st_dev, st_ino)` via `fstat()` at open time, stages inside a private sibling `mkdtemp` (`0700`) directory, publishes with Darwin `renamex_np(..., RENAME_EXCL)` by default (refusing pre-existing targets unless confirmed via save panel or `--overwrite`), always blocks overwriting Source Media, and waits for writer/session shutdown on cancel before cleaning temp files.
- **Simultaneous Hover-to-Preview:** Hovering any Cut Card (or toggling `Preview Live`) plays up to 12 visible proposed cuts simultaneously at 24 fps (`1.0 s` `-500 ms / +500 ms` splice window @ `256×144` BGRA8) with a crimson splice-beat border flash and paging across any number of cuts.

## Build, Test & Reproduce Benchmarks

Prefix shell commands using Blood with `export PATH="$HOME/.blood/bin:$PATH"`.

```sh
blood test
./scripts/build-app.sh          # builds out/BloodCut.app + hardened-runtime ad-hoc codesign
./scripts/bench.sh              # generates synthetic fixtures in .scratch/, benchmarks Retina window & verifies exports
```

CLI modes:

```sh
out/BloodCut.app/Contents/MacOS/BloodCut [video.mp4]
out/BloodCut.app/Contents/MacOS/BloodCut --probe <file>
out/BloodCut.app/Contents/MacOS/BloodCut --export-fast <src> <dst> <start_ms-end_ms,...> [--overwrite]
out/BloodCut.app/Contents/MacOS/BloodCut --export-precise <src> <dst> <start_ms-end_ms,...> [--overwrite]
out/BloodCut.app/Contents/MacOS/BloodCut --benchmark <file> [--width W] [--height H] [--cuts N] [--frames F] [--screenshot out.png]
```

## Measured Benchmarks (macOS `27.3.1` arm64, `3840×2160` display)

Captured directly by `./scripts/bench.sh` against the signed `out/BloodCut.app/Contents/MacOS/BloodCut` binary (synthetic `testsrc2` + `440/523 Hz` tone with silent pauses, fixed 2.0 s GOP, `30/1 fps`):

| Scenario | Backing Pixels | Open | RSS | 12 RGBA8 Thumbs | Scrub p50 / p95 / max | Preview Loop |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 4K HEVC MOV, 4 cuts (`1280×800`) | `2560×1600` | `35 ms` | `103 MB` | `746 ms` | `58 / 81 / 83 ms` | `48f` in `397 ms` |
| 4K HEVC MOV, 9 cuts (`1280×800`) | `2560×1600` | `35 ms` | `105 MB` | `715 ms` | `59 / 80 / 80 ms` | `48f` in `406 ms` |
| 1080p H.264 MP4, 4 cuts (`900×680`) | `1800×1360` | `61 ms` | `105 MB` | `219 ms` | `22 / 56 / 85 ms` | `24f` in `192 ms` |

Cut ring pre-decode time (24 frames @ `256×144` BGRA8 per cut, synchronous in `--benchmark`): `4773 ms` (4 cuts, 4K), `8905 ms` (9 cuts, 4K), `1492 ms` (4 cuts, 1080p).

### Export Verification

| Input & Kept Ranges (ms) | Mode | Elapsed | Output Bytes | Duration | Video Packets | `ffmpeg -v error -f null -` |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| 1080p H.264 `700–3300` | Fast Copy (`-633 ms` snap) | `29 ms` | `2,732,607` | `3.233 s` | `99` | clean |
| 1080p H.264 `700–3300` | Precise Export | `591 ms` | `2,748,118` | `2.600 s` | `78` | clean |
| 1080p H.264 `0–2500, 4500–12000` | Fast Copy (`-433 ms` snap) | `36 ms` | `8,645,546` | `10.433 s` | `376`* | clean |
| 1080p H.264 `0–2500, 4500–12000` | Precise Export | `1501 ms` | `10,468,658` | `10.000 s` | `300` | clean |
| 4K HEVC MOV `0–3000, 5000–10000` | Fast Copy (`-1000 ms` snap, `hvc1`) | `24 ms` | `9,241,521` | `9.000 s` | `270` | clean |
| 4K HEVC MOV `700–3300` | Precise Export (`hvc1`) | `1596 ms` | `4,165,219` | `2.600 s` | `78` | clean |

\* `AVAssetExportPresetPassthrough` retains edit-list lead-in packets from source GOPs when cutting mid-GOP (`376` packets for `315` presented frames in `h264_fast_multi.mp4`). On `hevc_fast_multi.mov`, `ffprobe -read_intervals %+0.2` confirmed identical packet sizes/flags (`128937, 57993, 33611, 29864, 28786, 25544` bytes) between source and Fast Copy output.

## Architecture

- `src/model.blood` — pure Blood cut engine built on `pkg/timeline` (`Timebase`, `ShotWindow`, `cut_frame`), Undo/Redo, Fast Copy overlap collapse & disclosure, 24 fps splice preview clock, target validation.
- `src/objc_avf.blood` + `native/avf_bridge.{h,m}` — `pkg/objc` linear `Retained<AnyObj>` bridge to `AVURLAsset` / `AVAssetImageGenerator` / `AVAssetExportSession`, `ftyp` magic & DRM admission, keyframe scan, silence detector, RGBA8/BGRA8 decode, `mkdtemp` + `renamex_np(..., RENAME_EXCL)` publication, and GCD async export job registry.
- `src/ui_state.blood` + `src/ui_view.blood` — Precision Dark Cinema `pkg/ui` state reducer and responsive desktop/compact studio layout.
- `src/main.blood` — live `ui.Window` + `ui.Scene.step_host_with` (CoreText metrics) + `ui.desktop.Host.Live` dialogs/reveal/clipboard + CLI modes.

## Release Handoff Items (Owner Required)

Local builds use hardened-runtime ad-hoc signing (`codesign --force --options runtime --sign -`, no custom Keychain designated requirement) because `security find-identity -v -p codesigning` reports `0 valid identities found` on this machine. Public distribution requires Marcus's approval and credentials for:

1. Apple Developer ID Application signing (`BLOODCUT_SIGN_IDENTITY="Developer ID Application: ..."`).
2. Notarization + stapling (`xcrun notarytool submit` / `xcrun stapler staple`).
3. Creating any public GitHub repository, external push, or Homebrew cask.

## Known v1 Limits

- OS file drag-and-drop awaits Blood activating `ui.CAP_FILE_DROP` (currently `Reserved` in `v0.0.25`); use CLI arg, `⌘O`, or `⌘V`.
- MKV, WebM, ProRes, AV1, VP9, custom WGSL shaders, MCP server, HDR Main10 re-encoding, and Linux/Windows are deferred to v2.
- Only the first audio track is copied/encoded when a source has multiple audio tracks (disclosed in the Export Receipt).
