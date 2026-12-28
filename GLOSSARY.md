# BloodCut Glossary

Canonical domain vocabulary for BloodCut. Keep this file free of implementation details.

## Core Terms

- **Source Media:** An immutable local H.264 or HEVC video file in an MP4, MOV, or M4V container that BloodCut reads and never modifies or overwrites.
- **Keyframe Index:** The ordered list of real IDR (sync-sample) timestamps extracted directly from the Source Media video track.
- **Cut Boundary:** A point on the Source Media timeline (in exact nanoseconds, aligned via frame math) that divides two adjacent Segments.
- **Segment:** A half-open time interval `[start_ns, end_ns)` belonging to either `Manual` edits or `SilencePause` proposals, marked as kept (`keep: true`) or cut (`keep: false`).
- **Proposed Cut:** A Segment marked for removal (`keep: false`), surfaced for visual inspection in the cut deck before export.
- **Simultaneous Hover-to-Preview:** Parallel playback of each visible Proposed Cut's splice-jump transition (short window immediately before and after each cut) across live preview tiles when hovering a cut card or toggling preview-all.
- **Fast Copy:** Keyframe-aligned lossless bitstream passthrough export. Starts snap backward to the nearest prior IDR keyframe (with the exact delta reported to the user). Fast Copy never silently re-encodes.
- **Precise Export:** Frame-accurate export that re-encodes through VideoToolbox to honor exact Cut Boundaries without snapping to keyframes.
- **Export Receipt:** Verified post-export record capturing output path, Export Mode, elapsed wall-clock milliseconds, output byte size, source byte size, and output duration.
- **Maximum snap:** Largest backward shift of a requested kept start before overlapping output ranges are merged.
- **Restored duration:** Duration added to the union of requested footage by backward snapping, counting each instant once.
