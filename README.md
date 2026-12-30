# BloodCut

[![BloodPkg](https://bloodpkg.org/badge/mneves75/bloodcut.svg)](https://bloodpkg.org/pkg/mneves75/bloodcut/)

Native macOS video clipper written in [Blood](https://blood-lang.org) (`0.0.25`) — QuickTime immediacy, LosslessCut utility, and simultaneous hover-to-preview of proposed cuts.

- **Local-only v1:** H.264 / HEVC in MP4, MOV, and M4V via `pkg/objc`, `pkg/timeline`, `pkg/ui`, `pkg/ui/desktop`, and Apple `AVFoundation` / `VideoToolbox`. `package.blood` omits `.Net` and `.Process` (zero network, zero TLS, zero accounts, zero runtime `ffmpeg` calls).
- **Strict Export Mode separation:**
  - **Fast Copy** (emerald): keyframe-aligned lossless passthrough via `AVAssetExportPresetPassthrough`. Snaps kept segment starts backward to the prior IDR keyframe, explicitly merges overlapping snaps, discloses `Δ ms` / `cuts collapsed` / `restored ms`, and never silently re-encodes.
  - **Precise Export** (amber): frame-accurate VideoToolbox re-encode matching source codec and audio sample rate/channels (`1` or `2`). Never snaps boundaries to keyframes; explicitly warns when HDR input converts to 8-bit SDR.
- **Atomic, non-clobbering exports:** Captures source `(st_dev, st_ino)` via `fstat()` at open time (using `O_NONBLOCK` before `S_ISREG` so FIFOs never hang), sets `AVAssetReferenceRestrictionForbidAll` to block external media references, re-verifies source identity on the pinned `AVURLAsset` before exporting, stages inside a private sibling `mkdtemp` (`0700`) directory, publishes with Darwin `renamex_np(..., RENAME_EXCL)` by default (GUI overwrite consent is bound to the exact existing destination inode confirmed in `NSSavePanel`), always blocks overwriting Source Media, and checks cancellation before publication while waiting for writer/session shutdown before cleaning temp files.
- **Cut previews.** Hover a card or select Preview All. Each visible cut loops a one-second splice window with 24 positions, half before and half after the cut. Depending on the window, up to 12 cards fit on one page. If a Fast Copy snap restores an entire gap, the preview plays continuously and marks the collapse.

## Build and verify

Use macOS on Apple Silicon with Blood 0.0.25 and the macOS SDK. Verification uses ffmpeg, ffprobe, Python 3 and [Everystate](https://github.com/mattzcarey/everystate) 0.4.14. Only the display benchmark needs a graphical session.

```sh
export PATH="$HOME/.blood/bin:$PATH"
./scripts/verify.sh             # focused check, fixtures, Blood tests, Studio model
./scripts/build-app.sh          # hardened-runtime local build
./scripts/bench.sh              # rebuild, measure and validate six exports
```

The verification scripts generate synthetic media in the ignored `.scratch/` directory. The benchmark moves its output directory to Trash on exit. Use `./scripts/bench.sh --keep` to inspect the videos and screenshots. For a focused run use `./scripts/fixtures.sh && blood test`. Bare `blood lint` currently reports seven upstream `std.Unsafe` refusals in unused objc class builders. Keep recording lint separately.

## Command line

Ranges are ordered, non-overlapping intervals in whole milliseconds. Each start is inclusive and each end is exclusive. Ends past the source duration are clipped. Any malformed range rejects the request before export. Existing targets require explicit overwrite consent.

For `0-2500,3500-4600` with a keyframe at 2000 ms, the second start moves back 1500 ms. The first 500 ms already belong to the previous range. The union therefore restores only 1000 ms. The receipt shows the largest start adjustment and the net extra footage separately.

```sh
out/BloodCut.app/Contents/MacOS/BloodCut [video.mp4]
out/BloodCut.app/Contents/MacOS/BloodCut --probe <file>
out/BloodCut.app/Contents/MacOS/BloodCut --export-fast <src> <dst> <start_ms-end_ms,...> [--overwrite]
out/BloodCut.app/Contents/MacOS/BloodCut --export-precise <src> <dst> <start_ms-end_ms,...> [--overwrite]
out/BloodCut.app/Contents/MacOS/BloodCut --benchmark <file> [--width W] [--height H] [--cuts N] [--frames F] [--screenshot out.png]
```

## Measurements for 0.2.0

Median of three launches per revision (ce0f510 and 3424562) on an Apple M4, macOS 27.3.1, 2× Retina. Each run used the same ten-second 4K HEVC fixture with a two-second GOP, a 1280 × 800 window, nine proposed cuts, 20 seeks and 48 presentation iterations. See [raw runs, trials and export receipts](tests.json).

| Measurement | 0.1.0 | 0.2.0 candidate |
|---|---:|---:|
| Open and index | 25 ms | 36 ms |
| Prepare 12 thumbnails | 864 ms | 428 ms |
| Prepare 9 × 24 preview positions | 11,492 ms | 1,383 ms |
| Scrub p95 | 91 ms | 92 ms |
| Upload and present 48 iterations | 402 ms | 410 ms |
| Resident memory after playback | 123 MiB | 102 MiB |
| Maximum resident set | 139,919,360 B | 145,965,056 B |
| Peak physical footprint | 193,299,464 B | 182,191,088 B |

The 8.31× gain applies to preparing this preview page. The benchmark waits for a complete batch. The live window polls for available frames and uploads them on the UI thread. The 48-iteration loop measures throughput without a 24 fps clock. Peak resident memory increased despite a smaller steady sample. Three runs do not establish differences across machines or media. A separate run after the final UI recovery adjustment took 1,413 ms for all 216 positions.

To repeat after running the benchmark, use the same fixture and display settings for both revisions.

```sh
for run in 1 2 3; do
  /usr/bin/time -l out/BloodCut.app/Contents/MacOS/BloodCut --benchmark \
    .scratch/fixtures/sample_4k_hevc.mov --width 1280 --height 800 --cuts 9 --frames 48
done
```

All six exports decoded. For the H.264 range 700–3300 ms, Fast Copy restored 700 ms and produced 99 packets over 3.3 s. Precise Export produced 78 packets over 2.6 s. The Fast Copy packet comparison matched all 99 H.264 and 270 HEVC video packets in the two selected cases. Multi-range H.264 can retain packets hidden by edit lists, so the test checks playable duration and decoding for that case.

## How it works

- [Timeline model](src/model.blood) resolves kept intervals and backward snaps. Adjacent retained segments share a range. Overlap restoration is counted once.
- [Native bridge](native/avf_bridge.m) batches sorted unique times through AVFoundation. Each page owns its generator and cached pixels. Small LZ4 payloads save space when they beat raw pixels. Cut previews allow approximately 21 ms of seek tolerance. A failed decode can retry once with 150 ms tolerance, so a tile near a cut can show a neighboring frame. This tolerance applies only to previews. Dismiss a failed page and start Preview All again to retry.
- [Controller](src/main.blood) uses the same export worker for the UI and CLI. [Studio state](src/ui_state.blood) and the [view](src/ui_view.blood) handle input, page capacity and fixed-size controls. The [model and counterexamples](docs/model/README.md) describe job ownership and limits of verification.

## Distribution

Local builds use ad-hoc signing. On an authorized Mac, set `BLOODCUT_SIGN_IDENTITY` to the Developer ID Application identity for a timestamped build. Verify the app signature, sign the distribution image, submit for Apple notarization, staple and validate the ticket, then check Gatekeeper and the downloaded release checksum. Keep the previous signed release available until that succeeds.

## Known v1 Limits

- OS file drag-and-drop awaits Blood activating `ui.CAP_FILE_DROP` (currently `Reserved` in `v0.0.25`); use CLI arg, `⌘O`, or `⌘V`.
- MKV, WebM, ProRes, AV1, VP9, custom WGSL shaders, MCP server, HDR Main10 re-encoding, and Linux/Windows are deferred to v2.
- Only the first audio track is copied/encoded when a source has multiple audio tracks (disclosed in the Export Receipt).
