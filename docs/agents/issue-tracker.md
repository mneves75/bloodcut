# Issue Tracker

BloodCut uses local Markdown specifications and tickets committed inside the repository under `docs/specs/<feature>/`.

- **Specs:** `docs/specs/<feature>/spec.md` (kept permanently as the feature record).
- **Council records:** `docs/specs/<feature>/council-plan.md` (sanitized summary of plan-mode deliberation).
- **Tickets:** `docs/specs/<feature>/tickets/<NN>-<slug>.md` (one vertical-slice file per ticket, numbered from `01`, declaring `Blocked by:` edges and `Status: ready-for-agent`).
- **Finishing rule:** Delete ticket files in the finishing commit once all acceptance criteria are verified; keep the spec permanently.
- **Triage label vocabulary:** `ready-for-agent`, `blocked`, `in-progress`, `done`.
