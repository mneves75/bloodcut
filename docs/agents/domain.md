# Domain Model Notes

See [GLOSSARY.md](../../GLOSSARY.md) for the canonical BloodCut vocabulary.

## Non-Negotiable Domain Invariants

1. **Strict Export Mode Separation:** **Fast Copy** (keyframe-aligned lossless passthrough) and **Precise Export** (frame-accurate VideoToolbox re-encode) are distinct contracts. Fast Copy must never silently fall back to re-encoding, and Precise Export must never snap Cut Boundaries to keyframes.
2. **Source Media Immutability:** Exporting must never overwrite, truncate, or mutate the Source Media file, including through relative paths or symlinks.
3. **Local-Only v1 Boundary:** Zero network requests, zero TLS, zero accounts or credentials, and zero runtime shelling out to external media CLIs (`ffmpeg`/`ffprobe` are test/verification tools only).
4. **Measured Evidence Only:** Performance, memory, export time, and file-size claims in docs must come from reproducible runs on real fixtures and a visible Retina display.
