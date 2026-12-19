# Long press to switch voice agents — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A long press on the Puck mutes the current voice agent inside its app and unmutes the next one, while a short tap keeps muting the system mic.

**Architecture:** The Puck reports how long the button was held (`PTT:TAP` / `PTT:HOLD`). PuckPTT finds agents with a live voice session through Core Audio process objects, and presses each app's own mic-mute button through the Accessibility API.

**Tech Stack:** Swift (`swiftc`, no package manager), AppKit, CoreBluetooth, CoreAudio, ApplicationServices (AX), Espruino JS on the Puck.

**Spec:** `docs/superpowers/specs/2026-12-19-long-press-agent-switch-design.md`

**Where:** branch `feature/long-press-switch` in its own worktree. The main checkout stays clean on `main`; move the uncommitted spec into the worktree in Task 0.

## Global Constraints
- Long press threshold: held ≥ 0.8 s. Shorter is a tap.
- Agents: Claude (`com.anthropic.claudefordesktop`, recorder `com.anthropic.claudefordesktop.helper`) and ChatGPT (`com.openai.codex`, recorder `com.openai.codex.helper`). No other apps.
- Switch order: Claude → ChatGPT → Claude.
- Claude: enable AX with `AXManualAccessibility = true` (accepted). ChatGPT: rejects both `AXManualAccessibility` (-25205) and `AXEnhancedUserInterface` (-25208) but exposes its tree anyway once PuckPTT is trusted; setting the attributes is harmless, so set both on every agent.
- Mute buttons (verified in Task 1, pressed both ways with `AXPress`):
  - Claude: `AXButton`, title `Turn off microphone` (live) ↔ `Turn on microphone` (muted).
  - ChatGPT: title `Mute microphone` (live) ↔ `Unmute microphone` (muted). The control is sometimes an `AXCheckBox`, sometimes only an `AXButton` (seen in Task 4); both toggle with `AXPress`, so match by title in any role.
  - An app muted in-app still shows as recording in Core Audio, so it stays in the live set.
- Dev builds: `make app SIGN_ID="Apple Development: …"` so the Accessibility grant survives rebuilds. Launch through `open` (not from a shell) so macOS checks PuckPTT's own permission.
- `LSMinimumSystemVersion` becomes `14.2`.
- No new dependencies. Linux companion unchanged.
- Commits: short, "why" not "what", no trailers, no mention of AI.

## Review Focus
1. Accessibility not granted (or revoked by a rebuild): a long press must not crash, must log why, blink the red LED, and taps must keep working.
2. A mute button can't be found (app redesigned or voice bar hidden): never end with both agents unmuted; leave state as it was and show the error in the menu bar text.
3. Only one live agent: long press does nothing but blink; no app is muted.
4. An agent's voice session ends between switches: it drops out of the cycle on the next long press.
5. System mic is muted during a long press: the in-app switch still happens; system mute state is untouched.

Tests for 3 and 4 go in Task 2 (pure logic); 1, 2 and 5 are manual checks in Task 4.

---

### Task 0: Repo setup and worktree

**Files:**
- Create: `AGENTS.md`, `CLAUDE.md` (only `@AGENTS.md`), `BACKLOG.md`, `HISTORY.md`, `scripts/check-backlog.sh`
- Modify: `Makefile` (`test` target runs the check)
- Move: `docs/superpowers/specs/2026-12-19-long-press-agent-switch-design.md`, `PLAN.md` into the worktree

- [ ] **Step 1:** Create worktree on `feature/long-press-switch` from `main`; move the spec and this plan into it.
- [ ] **Step 2:** Write `AGENTS.md`: what the project is, build/test commands (`make app`, `make test`), the commit rules above, the BACKLOG/HISTORY/PLAN rules.
- [ ] **Step 3:** `BACKLOG.md` with one row: `PTT-1 | Long press switches voice agent | P1 | in progress`, record in `backlog/PTT-1.md` pointing at the spec. Empty `HISTORY.md`.
- [ ] **Step 4:** `scripts/check-backlog.sh` fails when `BACKLOG.md` exceeds 200 lines or has a row with status `done` or `dropped`. Run: `scripts/check-backlog.sh` → exit 0. Add a temporary `done` row → exit 1. Remove it.
- [ ] **Step 5:** Commit.

### Task 1: Probe the mute buttons (gate)

Proves the design's riskiest assumption. **If either mute button can't be found and pressed, stop and go back to Mihael.**

**Files:**
- Modify: `puck_ptt.swift` (add `--probe-agents` mode next to `--test`), `Makefile` (add `-framework ApplicationServices`)

**Interfaces:**
- Produces: the exact AX role + label (or description) of each app's mic-mute button and how its muted state reads (label changes, `AXValue`, or `AXSelected`). Write them into Global Constraints of this plan.

- [ ] **Step 1:** `--probe-agents`: call `AXIsProcessTrustedWithOptions` with the prompt option; if untrusted, print `[probe] grant Accessibility to PuckPTT, then rerun` and exit 7.
- [ ] **Step 2:** For each running agent app, set its AX switch (see constraints), wait 1 s, walk the window's AX tree, print every `AXButton` with title, description and value.
- [ ] **Step 3:** Run with both voice sessions live: `make app && ./PuckPTT.app/Contents/MacOS/PuckPTT --probe-agents`. Expected: a mic-mute button listed for both apps.
- [ ] **Step 4:** Add `--probe-press <bundle-id>` that `AXPress`es the found button. Run it on each app twice; Mihael confirms on screen it muted, then unmuted. Record how the muted state reads.
- [ ] **Step 5:** Commit.

### Task 2: Split sources and test the agent logic

`swiftc` only allows top-level code in `main.swift`, so the single file moves before a second file can join it.

**Files:**
- Move: `puck_ptt.swift` → `Sources/main.swift`
- Create: `Sources/AgentRoster.swift`, `Tests/main.swift`
- Modify: `Makefile` (`SRC := $(wildcard Sources/*.swift)`; new `unit` target builds `Sources/AgentRoster.swift Tests/main.swift` and runs it; `test` runs `unit` + backlog check; the hardware handshake moves to `make handshake`)

**Interfaces:**
- Produces:
  - `enum Agent: CaseIterable { case claude, chatgpt }` with `appBundleID: String`, `recorderBundleIDs: Set<String>`, `displayName: String`
  - `func agent(forRecorderBundleID id: String) -> Agent?`
  - `func nextAgent(after current: Agent?, live: Set<Agent>) -> Agent?` — `nil` when fewer than 2 live agents; otherwise the next live agent in `Agent.allCases` order after `current`, wrapping; if `current` isn't live, the first live one.

- [ ] **Step 1: Write failing tests** in `Tests/main.swift` (plain `assert`-style checks that print PASS/FAIL and exit 1 on failure):
  - `agent(forRecorderBundleID: "com.openai.codex.helper") == .chatgpt`; `"com.apple.CoreSpeech"` → `nil`
  - `nextAgent(after: .claude, live: [.claude, .chatgpt]) == .chatgpt`
  - `nextAgent(after: .chatgpt, live: [.claude, .chatgpt]) == .claude`
  - `nextAgent(after: .claude, live: [.claude]) == nil` (Review Focus 3)
  - `nextAgent(after: .chatgpt, live: [.claude]) == nil` and `nextAgent(after: nil, live: [.claude, .chatgpt]) == .claude` (Review Focus 4)
- [ ] **Step 2:** `make unit` → fails to compile (no `AgentRoster.swift`).
- [ ] **Step 3:** Implement `Sources/AgentRoster.swift`.
- [ ] **Step 4:** `make unit` → all PASS. `make app` still builds.
- [ ] **Step 5:** Commit.

### Task 3: Tap vs. hold on the Puck

**Files:**
- Modify: `Sources/main.swift` (`puckSetupScript`, `handleLine`), `Sources/AgentRoster.swift`, `Tests/main.swift`

**Interfaces:**
- Produces: `enum PuckEvent { case ready, tap, hold }` and `func parsePuckLine(_ line: String) -> PuckEvent?` (strips Espruino `>` prompt and whitespace, as `handleLine` does today).

- [ ] **Step 1: Failing tests:** `parsePuckLine(">PTT:HOLD\r") == .hold`, `parsePuckLine("PTT:TAP") == .tap`, `parsePuckLine("PTT:READY") == .ready`, `parsePuckLine("junk") == nil`.
- [ ] **Step 2:** `make unit` → FAIL.
- [ ] **Step 3:** Implement `parsePuckLine`; `handleLine` switches on it. Change the setup script's watch to `edge:"falling"` and send `PTT:HOLD` when `e.time - e.lastTime >= 0.8`, else `PTT:TAP`.
- [ ] **Step 4:** `make unit` → PASS. On hardware: taps toggle the mic as before; a long hold prints `[ptt] HOLD` in the log.
- [ ] **Step 5:** Commit.

### Task 4: Switch agents on hold

**Files:**
- Create: `Sources/AgentSwitcher.swift`
- Modify: `Sources/main.swift` (wire `.hold`, status text, LED feedback), `Resources/Info.plist` (min 14.2)

**Interfaces:**
- Consumes: `Agent`, `agent(forRecorderBundleID:)`, `nextAgent(after:live:)`, `PuckEvent.hold`; the mute-button facts recorded in Task 1.
- Produces: `final class AgentSwitcher` with `var active: Agent?`, `func liveAgents() -> Set<Agent>` (Core Audio process list, `IsRunningInput`), `func switchToNext() -> Result<Agent, AgentSwitchError>`; `enum AgentSwitchError: Error { case notTrusted, onlyOneLive, muteButtonMissing(Agent) }`.

- [ ] **Step 1:** Implement `liveAgents()` and the per-app mute/unmute/read-state helpers using the Task 1 facts. On the first hold, if `AXIsProcessTrusted()` is false, call `AXIsProcessTrustedWithOptions` with the prompt option and return `.notTrusted`.
- [ ] **Step 2:** `switchToNext()`: compute target with `nextAgent`; read both apps' mute state first and fail with `muteButtonMissing` before pressing anything if either button is missing (Review Focus 2); mute current, unmute target, `NSRunningApplication.activate()` the target; set `active`.
- [ ] **Step 3:** Wire `.hold` in `main.swift`: success → `LED3` flash 200 ms, status text gains `• Agent: <name>`; any error → `LED1` flash 200 ms and the error in status text. System mic state untouched (Review Focus 5).
- [ ] **Step 4:** Bump `LSMinimumSystemVersion` to `14.2`.
- [ ] **Step 5: Manual checks** with both voice sessions live, Mihael at the Puck:
  - Hold → Claude muted in-app, ChatGPT unmuted and in front, blue flash. Hold again → reverse.
  - Taps still mute/unmute the system mic in both states.
  - End the ChatGPT voice session, hold → nothing changes, red/short blink, no crash (Review Focus 3/4).
  - Remove PuckPTT from Accessibility, hold → red flash, log says why, taps still work (Review Focus 1).
- [ ] **Step 6:** `make test` → PASS. Commit.

### Task 5: Docs and close-out

**Files:**
- Modify: `README.md` (long press, Accessibility permission, macOS 14.2+, supported agents), `BACKLOG.md`, `HISTORY.md`

- [ ] **Step 1:** Update README; move the "Multi-gesture double-tap" roadmap line to mention long press shipped.
- [ ] **Step 2:** Close `PTT-1`: remove row from `BACKLOG.md`, one line in `HISTORY.md`. `make test` → PASS.
- [ ] **Step 3:** Clear this `PLAN.md`. Commit.
