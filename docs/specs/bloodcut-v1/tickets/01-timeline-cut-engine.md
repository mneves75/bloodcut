# 01: Timeline and Cut Engine

**What to build:** Pure Blood timeline, editing, undo/redo, Fast Copy snap/overlap resolver, 24 fps splice-jump preview clock, and export-target validation built on `pkg/timeline` (`Fps`, `Timebase`, `ShotWindow`, `cut_frame`, `frame_to_ns`, `ns_to_frame`, `EditClock`).

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] Reuses `pkg/timeline` primitives with zero duplicate frame-math helpers
- [ ] `ExportMode` strictly separates `FastCopy` (keyframe-aligned snap + overlap merge/disclosure: `max_snap_delta_ns`, `cuts_collapsed`, `total_restored_ns`) from `PreciseExport` (strictly zero keyframe snapping)
- [ ] `CutPlan` supports split at timestamp, In/Out trim, Keep/Cut toggle, boundary deletion, applying `SilencePause` proposals, and undo/redo history
- [ ] `splice_preview_sample(cut_idx, phase_ms, mode)` maps a `1.0 s` (`-500 ms..+500 ms`) loop at `24 fps` (`24` frames) with splice-beat flash and mode-aware boundaries
- [ ] `validate_export_target(src, dst)` refuses empty, NUL, non-MP4/MOV/M4V, and identical source/target paths
- [ ] TDD tests pass under `blood test`
