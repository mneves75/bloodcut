# BloodCut work log

- Confirmed clean ce0f510 against origin/main. Blood 0.0.25, all 13 locked entries unchanged by blood pkg update. No prior CI workflow or web/mobile target.
- Measured real Retina presentation and verified six baseline exports. With valid and invalid fixtures available all 14 tests ran. The 4K nine-cut median over three launches was 11,492 ms for ring preparation.
- Reproduced invalid CLI success, split-only false collapse, out-of-order loss and stale UI transitions. Checked three negative controls in docs/model/Studio.tla with Everystate 0.4.14. Each exited 12 with its named invariant. Fixed model explored 216 states.
