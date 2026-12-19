# PTT-2: Mic can stay muted while PuckPTT shows LIVE

**Priority:** P1 · **Status:** open (pre-existing, not from PTT-1)

## Problem
After the AirPods were taken out and put back, the AirPods input stayed muted (`kAudioDevicePropertyMute` = 1) while PuckPTT's log and menu bar said LIVE. Nobody could hear the user until the mute flag was cleared by hand.

## Evidence (2026-12-19 trace)
- Taking the AirPods out switches the default input to Camo Microphone. PuckPTT's default-device handler then restores the AirPods and mutes Camo.
- That restore happens while the AirPods are disappearing, and `restoreDevice` neither checks the result nor retries.
- Likely failing order (not yet reproduced): mute → AirPods out → tap LIVE while on Camo → AirPods back in. The AirPods return still muted, and nothing clears them.

## Next step
Reproduce that exact order with the mute-flag trace running. If confirmed: restore by device UID, check each write, keep failed restores pending, and re-apply them when that device comes back. Only touch the mute flag PuckPTT set itself.
