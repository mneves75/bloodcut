# BloodCut

Native macOS video clipper written in [Blood](https://blood-lang.org) (`0.0.25`) — QuickTime immediacy, LosslessCut utility, and simultaneous hover-to-preview of proposed cuts.

- **Local-only v1:** H.264 / HEVC in MP4, MOV, and M4V via `pkg/objc`, `pkg/timeline`, `pkg/ui`, `pkg/ui/desktop`, and Apple `AVFoundation` / `VideoToolbox`. `package.blood` omits `.Net` and `.Process` (zero network, zero TLS, zero accounts, zero runtime `ffmpeg` calls).
- **Strict Export Mode separation:**
  - **Fast Copy** (emerald): keyframe-aligned lossless passthrough via `AVAssetExportPresetPassthrough`. Snaps kept segment starts backward to the prior IDR keyframe, explicitly merges overlapping snaps, discloses `Δ ms` / `cuts collapsed` / `restored ms`, and never silently re-encodes.
  - **Precise Export** (amber): frame-accurate VideoToolbox re-encode matching source codec and audio sample rate/channels (`1` or `2`). Never snaps boundaries to keyframes; explicitly warns when HDR input converts to 8-bit SDR.
- **Atomic, non-clobbering exports:** Captures source `(st_dev, st_ino)` via `fstat()` at open time (using `O_NONBLOCK` before `S_ISREG` so FIFOs never hang), sets `AVAssetReferenceRestrictionForbidAll` to block external media references, re-verifies source identity on the pinned `AVURLAsset` before exporting, stages inside a private sibling `mkdtemp` (`0700`) directory, publishes with Darwin `renamex_np(..., RENAME_EXCL)` by default (GUI overwrite consent is bound to the exact existing destination inode confirmed in `NSSavePanel`), always blocks overwriting Source Media, and checks cancellation before publication while waiting for writer/session shutdown before cleaning temp files.
- **Simultaneous Hover-to-Preview:** Hovering any Cut Card (or toggling `Preview Live`) plays up to 12 visible proposed cuts simultaneously at 24 fps (`1.0 s` `-500 ms / +500 ms` splice window @ `256×144` BGRA8) with a crimson splice-beat border flash and paging across any number of cuts. Live ring decoding runs incrementally (4 frames per loop tick: hovered cut only on single hover, round-robin under `Preview Live`). Cuts collapsed by Fast Copy backward snapping play continuously forward and display an amber `Collapsed (kept in Fast)` badge.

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

| Scenario | Backing Pixels | Open | RSS | 12 RGBA8 Thumbs | Scrub p50 / p95 / max | Ring Pre-Decode (24f/cut) | Preview Loop |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 4K HEVC MOV, 4 cuts (`1280×800`) | `2560×1600` | `28 ms` | `103 MB` | `896 ms` | `66 / 105 / 115 ms` | `6195 ms` | `48f` in `400 ms` |
| 4K HEVC MOV, 9 cuts (`1280×800`) | `2560×1600` | `37 ms` | `126 MB` | `828 ms` | `69 / 99 / 113 ms` | `14272 ms` | `48f` in `404 ms` |
| 1080p H.264 MP4, 4 cuts (`900×680`) | `1800×1360` | `49 ms` | `104 MB` | `252 ms` | `22 / 73 / 83 ms` | `1800 ms` | `24f` in `200 ms` |

Note: `--benchmark` synchronously pre-decodes all 24 frames (`256×144` BGRA8) for every visible cut before timing the upload+present loop (`Preview Loop`). The interactive GUI decodes incrementally (4 frames per event-loop tick) so hovering a single cut stays responsive.

### Export Verification

| Input & Kept Ranges (ms) | Mode | Elapsed | Output Bytes | Duration | Video Packets | Verification |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| 1080p H.264 `700–3300` | Fast Copy (`-700 ms` snap) | `13 ms` | `2,733,962` | `3.300 s` | `99` | `99/99` MD5 exact, clean decode |
| 1080p H.264 `700–3300` | Precise Export | `556 ms` | `2,748,118` | `2.600 s` | `78` | clean decode |
| 1080p H.264 `0–2500, 4500–12000` | Fast Copy (`-500 ms` snap) | `27 ms` | `8,646,582` | `10.500 s` | `376`* | clean decode |
| 1080p H.264 `0–2500, 4500–12000` | Precise Export | `1469 ms` | `10,468,658` | `10.000 s` | `300` | clean decode |
| 4K HEVC MOV `0–3000, 5000–10000` | Fast Copy (`-1000 ms` snap, `hvc1`) | `25 ms` | `9,241,521` | `9.000 s` | `270` | `270/270` MD5 exact, clean decode |
| 4K HEVC MOV `700–3300` | Precise Export (`hvc1`) | `1581 ms` | `4,165,219` | `2.600 s` | `78` | clean decode |

\* `AVAssetExportPresetPassthrough` retains edit-list lead-in packets from source GOPs when splicing mid-GOP (`376` packets for `315` presented frames in `h264_fast_multi.mp4`). `scripts/bench.sh` verifies exact packet size, flags, and MD5 `data_hash` equality (`ffprobe -show_data_hash MD5`) for `h264_fast_mid.mp4` (starts at PTS `0.000 s` on a non-discarded `K__` keyframe) and `hevc_fast_multi.mov` across both kept spans including the splice boundary. Keyframe discovery uses `AVSampleCursor` mapped through `AVAssetTrack.segments` (`elst` edit lists) with overflow rejection (`BC_ERR_OVERFLOW`) at `65,536` keyframes.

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
