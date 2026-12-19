# PuckPTT — agent instructions

Puck.js Bluetooth button that mutes/unmutes the Mac's default mic (Swift menu bar app) with a Linux companion in `linux/`.

## Build and test
- `make app` — build and ad-hoc sign `PuckPTT.app`
- `make test` — automated checks (must pass before every commit)
- `make handshake` — Bluetooth handshake with a real Puck (needs hardware)

## Rules
- Commits: short, explain why, no trailers or signatures, never mention AI.
- No comments unless the logic is non-obvious. No speculative error handling or abstractions.
- Verify library/OS behaviour against primary docs before changing code.

## Project files
- `BACKLOG.md`: open work only, max 200 lines, one row per package (ID, problem, priority, status); full record in `backlog/<ID>.md`.
- Closing a package: remove its row in the same change and add one line to `HISTORY.md`.
- `PLAN.md`: plan for multi-step work, ticked as it goes, cleared when done.
