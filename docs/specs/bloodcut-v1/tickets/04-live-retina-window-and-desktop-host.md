# 04: Live Retina Window Loop and Desktop Host

**What to build:** Connect the studio UI, hardened AVFoundation engine, `ui.desktop.Host.Live` dialogs/reveal/clipboard, and background `std.tasks.PoolTasks` decode/export workers into a responsive Retina macOS app with CLI modes for deterministic verification.

**Blocked by:** 02: AVFoundation Bridge Hardening and Correctness Gate, 03: Studio UI and Simultaneous Hover-to-Preview Cut Deck

**Status:** ready-for-agent

- [ ] Uses `ui.Window.open` + `ui.Scene.open` + `sh.poll_inputs_with` + `w.step_with` + `sh.present` with `sh.release_image` on file switch and `sh.haptic(ui.HAPTIC_ALIGNMENT)` on keyframe snap
- [ ] Runs probe, thumbnail strip decode, cancellable 24 fps hover-preview ring decode, and exports off the UI thread via `std.tasks.PoolTasks` + `std.sync.Channel` + `Window.post_event(EV_TICK, ...)`
- [ ] Uploads RGBA8 thumbnails via `sh.upload_image`, main preview on `ExternalSlot 1` (BGRA8), and active page of up to 12 simultaneous cut previews on `ExternalSlot 2..=13` (BGRA8)
- [ ] Wires `ui.desktop.Host.Live` (`open_files`, `save_file`, `reveal_file`, `clipboard_read_files`) and supports CLI modes (`[file]`, `--probe`, `--export-fast`, `--export-precise`, `--overwrite`, `--benchmark`, `--screenshot`, `--width`, `--height`, `--frames`)
