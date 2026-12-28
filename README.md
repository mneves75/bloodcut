# BloodCut

Fast native macOS video clipper written in [Blood](https://blood-lang.org) — QuickTime immediacy, LosslessCut utility, and simultaneous hover-to-preview of proposed cuts.

- Local H.264/HEVC MP4/MOV via `pkg/objc`, `pkg/timeline`, `pkg/ui`, and Apple `AVFoundation`/`VideoToolbox`.
- Explicit **Fast Copy** (keyframe-aligned, lossless passthrough) vs **Precise Export** (frame-accurate boundary/full re-encode) modes.
- Zero network, zero TLS/credentials in v1.
- Status: initialized workspace (feasibility spike pending).
