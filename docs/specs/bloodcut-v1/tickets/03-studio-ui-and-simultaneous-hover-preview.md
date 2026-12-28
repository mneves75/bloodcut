# 03: Studio UI and Simultaneous Hover-to-Preview Cut Deck

**What to build:** Precision Dark Cinema native `pkg/ui` interface featuring the Live RGBA8 Thumbnail Timeline, Main Stage HUD, explicit Fast Copy vs Precise Export segmented switch, Simultaneous Hover-to-Preview Cut Deck (up to 12 live tiles + paging for unlimited proposals at 24 fps), Export Receipt, and non-crashing error banner.

**Blocked by:** 01: Timeline and Cut Engine, 02: AVFoundation Bridge Hardening and Correctness Gate

**Status:** ready-for-agent

- [ ] Neutral obsidian dark palette (`#111214` / `#181A1E` / `#22252B` / `#2D3139`), crimson `#E53945`, emerald `#22C55E` Fast Copy, amber `#F59E0B` Precise Export, `tabular_digits: true`, zero AI-slop aesthetics
- [ ] Hovering any Cut Card (or toggling `Preview All Cuts`) plays all visible Proposed Cuts (up to 12 live tiles on `ExternalSlot 2..=13`) simultaneously with splice-beat border flash and paging for `13+` proposals
- [ ] Clearly displays Fast Copy snap `Δ ms` + collapsed/restored footage warning, and Precise Export HDR-to-SDR / extra-audio-track warnings
- [ ] Keyboard shortcuts (`Space`, `←/→`, `Shift+←/→`, `I`, `O`, `S`, `X`, `⌘Z`, `⇧⌘Z`, `⌘O`, `⌘E`, `⌘V`) and timeline click/drag scrubbing wired cleanly
- [ ] Headless `ui.FakeShell` + `ui.OutlineText` tests cover empty state, open, split, mode toggle, hover activation across multiple cut slots, paging >12 cuts, keyboard shortcuts, and error banner
