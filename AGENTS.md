# BloodCut — Agent Contract

Native macOS video clipper written in Blood (`0.0.27`) using `pkg/objc`, `pkg/timeline`, `pkg/ui`, `pkg/ui/desktop`, `pkg/ui/tokens`, and Apple's `AVFoundation` / `VideoToolbox`.

## Commands

Prefix shell commands using Blood with `export PATH="$HOME/.blood/bin:$PATH"`.

- **Verification** — `./scripts/verify.sh` runs the focused check, prepares synthetic fixtures, runs Blood tests and checks the [Studio model](docs/model/README.md) with Everystate. For tests alone run `./scripts/fixtures.sh && blood test`. Missing fixtures must fail the run.
- **Focused check:** `blood check src/model.blood src/objc_avf.blood src/ui_state.blood src/ui_view.blood src/main.blood`
  (Note: per `pkg/objc` v0.0.27 behavior, external packages still hit `std.Unsafe` refusals on 7 unused helpers in `class_builder.blood` under bare `blood check`; check BloodCut source files directly plus `blood test` and `blood build`.)
- **Lint** — `blood lint` also encounters the same seven upstream `pkg/objc` `std.Unsafe` refusals in Blood 0.0.27. Record the failure and run the focused check.
- **Build app bundle:** `./scripts/build-app.sh`
- **Reproducible benchmark** — `./scripts/bench.sh` rebuilds the signed bundle and verifies synthetic video exports. Requires a graphical macOS session, ffmpeg, ffprobe and Python 3. Keep timing inputs fixed and record failures and peak memory alongside improvements.

## Hard Invariants

1. **Never blur Fast Copy and Precise Export:** Fast Copy = keyframe-aligned lossless passthrough (report exact snap `Δ ms`; never silently re-encode). Precise Export = frame-accurate VideoToolbox re-encode (never snap boundaries to keyframes).
2. **100% local-file-only in v1:** `package.blood` omits `.Net` and `.Process` capabilities. Zero TLS, zero accounts, zero runtime `ffmpeg` calls.
3. **Atomic, non-clobbering exports:** Always verify target differs from Source Media (realpath + inode), write to a sibling temp file, validate non-empty output, and atomically rename. Clean temp file on error or cancel.
4. **Hardened-runtime signing:** Ad-hoc local signing uses `codesign --force --options runtime --sign -` without a custom Keychain designated-requirement rule. Apple Developer ID signing and notarization are release handoff items requiring the owner's signing identity.
5. **Disk hygiene:** Temporary fixtures and screenshots stay in git-ignored `.scratch/` (`<= 200 MB` when `/Volumes/MARCUS_S7` is unmounted) and are removed at closeout via `/usr/bin/trash`.

## Agent skills

- Issue tracker config: [docs/agents/issue-tracker.md](docs/agents/issue-tracker.md)
- Domain invariants & glossary: [docs/agents/domain.md](docs/agents/domain.md), [GLOSSARY.md](GLOSSARY.md)
- Specs & tickets live in `docs/specs/<feature>/` (`to-spec`, `to-tickets`, `implement`, `tdd`, `domain-modeling`)
- Commits: Conventional Commits on working branches, no `Co-Authored-By`.
