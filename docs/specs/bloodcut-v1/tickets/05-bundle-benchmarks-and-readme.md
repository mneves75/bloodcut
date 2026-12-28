# 05: App Bundle, Reproducible Retina Benchmarks, and README

**What to build:** Reproducible benchmark and verification harness (`scripts/bench.sh`), final hardened-runtime `.app` bundle verification, visual Retina screenshot inspection (`1280×800` desktop + `900×680` compact), and evidence-only `README.md` with owner release handoff notes.

**Blocked by:** 04: Live Retina Window and Desktop Host

**Status:** ready-for-agent

- [ ] `scripts/bench.sh` measures cold start, Retina pixels, RSS MB, 12-thumb decode ms, 4K scrub p50/p95/mean ms, 24 fps simultaneous hover-preview throughput (4 and 9 cuts), Fast Copy vs Precise Export wall time/bytes/duration, `ffprobe -show_packets` bitstream & edit-list check, and failure cases (`RENAME_EXCL`, corrupt MP4, MKV, source overwrite)
- [ ] Desktop (`1280×800`) and compact (`900×680`) Retina screenshots captured and visually inspected (accurate RGBA8 thumbnail colors, zero clipping/overlap)
- [ ] `README.md` reports only real measured stats from `./scripts/bench.sh`, exact reproduction command, Fast Copy vs Precise Export contract, and Apple Developer ID / notarization / Homebrew cask owner handoff note
