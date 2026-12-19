# Long press to switch voice agents — design

## Why
Mihael runs two voice sessions at once (Claude Desktop and ChatGPT) and talks to them with one Puck. Today the mic is shared, so both agents hear everything. A long press should move "who hears you" to the other agent while both sessions keep running.

## Goals
- Short tap: mute / unmute the system mic, exactly as today.
- Long press (held ≥ 0.8 s): the agent you leave is muted inside its own app, the next agent is unmuted inside its app and brought to the front.
- Only agents with a live voice session take part.

## Non-goals
- Double tap (later, if needed).
- Linux.
- Apps other than Claude Desktop and ChatGPT.
- Virtual mics / audio driver.

## Anti-goals
- A short tap must never feel slower than today.
- Both sessions must never be ended or restarted by a switch.

## Approaches considered
1. **Each app's own mute button, pressed through Accessibility** — picked. Small, controls the voice sessions directly. Breaks only if an app redesigns its voice bar.
2. Virtual mic per agent (audio driver). Rejected: driver plus admin install, and both apps would have to allow picking a specific mic.
3. Bring the next app to the front only. Rejected: both agents keep hearing you.

## Design
**Puck (script uploaded to RAM).** Watch `BTN` on the falling edge; duration = `e.time - e.lastTime` (Espruino reference). Under 0.8 s send `PTT:TAP`, otherwise `PTT:HOLD`. A tap now acts on release (~0.1 s later than today).

**Finding live voice sessions.** Core Audio process objects (`kAudioHardwarePropertyProcessObjectList`, `kAudioProcessPropertyIsRunningInput`, `kAudioProcessPropertyBundleID`; macOS 14.2+). Verified on this Mac: during both voice calls it lists `com.anthropic.claudefordesktop.helper` and `com.openai.codex.helper` as recording. Map helper bundle IDs to their apps: Claude (`com.anthropic.claudefordesktop`), ChatGPT (`com.openai.codex`).

**Pressing mute.** Accessibility API (`AXUIElement`): find the voice bar's mic-mute button in each app and `AXPress` it.
- Claude is Electron: turn on its accessibility tree with `AXManualAccessibility = true` (Electron docs).
- ChatGPT is Chromium-based but not stock Electron (no `AXManualAccessibility` in its binary): use `AXEnhancedUserInterface = true`, which Chromium honours.
- Read the button's label/state to know whether that app is muted, so a switch always ends with exactly one agent unmuted.

**Switch order.** Cycle through the live agents in a fixed order (Claude → ChatGPT). With only one live agent, a long press does nothing except a short LED blink.

**Feedback (my call).** Menu bar status text names the active agent; the Puck flashes its blue LED once on a switch.

**Permission.** PuckPTT asks for Accessibility once (`AXIsProcessTrustedWithOptions` with the prompt option).

## Constraints and risks
- The exact button labels can't be read until PuckPTT itself holds the Accessibility grant (my probe from the shell was refused). **First build step: confirm both mute buttons are reachable and pressable.** If one isn't, we stop and rethink before building the rest.
- Ad-hoc signed builds change their code signature on every rebuild, and macOS drops the Accessibility grant when that happens. Expect to re-grant after each `make app` while developing.
- Requires macOS 14.2+ for the process list (Info.plist says 12.0 today; bump it).

## Left to the builder
- How to search the AX tree efficiently (cache the button element, re-find on failure).
- Exact LED pattern timing.
