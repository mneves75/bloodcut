# BloodCut performance and correctness plan

Baseline is ce0f510 on Apple Silicon. Reproduce with Blood 0.0.25, scripts/build-app.sh, scripts/bench.sh and blood test with all media fixtures present. See progress.md for decisions and tests.json for measured results.

| Order | Finding and evidence at baseline | Change and acceptance gate | Effort / risk |
|---|---|---|---|
| 1 | main.blood:270 silently coerces invalid numbers, drops ranges and permits overlaps. model.blood:401 counts a split as a removed gap. | Reject the entire malformed request before starting the job. Check the real CLI leaves no output. Compute union duration, restored footage and distinct gaps against ordered requests. | S / medium |
| 2 | ui_state.blood:176 and main.blood:755 allow an old job to attach a receipt to a new source. | Model cancel, load and completion interleavings. Prevent replacement while a job owns the source. Verify failure clears transient status. | S / medium |
| 3 | main.blood:90–222 does a synchronous seek per tile frame and repeats planning. A partial ring changes playback speed. | Compare 3 runs of 9 × 24 previews at 1280 × 800 on the same 4K HEVC. Share one bounded cancellable batch between benchmark and live UI. Reject missing frames, stale generations or worse resource use without justification. | L / high |
| 4 | bench.sh:11 can use old binaries. avf_tests.blood:22 skips checks on a clean checkout. | Generate fixtures once, isolate output, check failure paths and decoded packet equivalence. Review redundant synchronous export paths. | M / medium |
| 5 | ui_view.blood changes control widths with labels. | Inspect 860 × 620, compact and normal window renders, stabilize controls, check input and playback. | M / low |
| 6 | No release automation in the tree. | Check, lint, test, build, benchmark, independent review, Developer ID, notarization, signed release and download verification. Stop publication on a failed gate. | M / high |

Keep all work local at runtime. Never trade packet identity, precise boundaries, cancellation, audio, source safety or display resolution for timing. Do not remove behavior to hit a line target. No browser, server, TypeScript, LLM or Cloudflare runtime exists here. Adding one would change the product contract.
