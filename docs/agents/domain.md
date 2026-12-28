# Domain Model Notes

See [GLOSSARY.md](../../GLOSSARY.md) for the canonical BloodCut vocabulary.

## Non-Negotiable Domain Invariants

1. **Strict Export Mode Separation:** **Fast Copy** (keyframe-aligned lossless passthrough) and **Precise Export** (frame-accurate VideoToolbox re-encode) are distinct contracts. Fast Copy must never silently fall back to re-encoding, and Precise Export must never snap Cut Boundaries to keyframes.
2. **Source Media Immutability:** Exporting must never overwrite, truncate, or mutate the Source Media file, including through relative paths or symlinks.
3. **Local-Only v1 Boundary:** Zero network requests, zero TLS, zero accounts or credentials, and zero runtime shelling out to external media CLIs (`ffmpeg`/`ffprobe` are test/verification tools only).
4. **Measured Evidence Only:** Performance, memory, export time, and file-size claims in docs must come from reproducible runs on real fixtures and a visible Retina display.
5. **Export ownership.** Keep the same source until the worker has finished cancellation or publication. Report the result for the mode and source that started it.
6. **Time and paging.** Keep ranges ordered and non-overlapping. A split with no removed gap adds no snap or restoration. Invalidate previews when the source, plan, mode or visible page changes. See the [state model](../model/README.md).
