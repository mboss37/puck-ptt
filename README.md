# PuckPTT

**A physical Bluetooth tap-to-toggle microphone button for macOS — built for developers talking to AI coding agents.**

Turn a tiny wireless [Puck.js](https://www.puck-js.com/) into an instant, tactile mute button for your Mac. No Electron bloat, no background daemons to babysit, no complex pairing—just a single native Swift menu bar app that connects over Bluetooth LE and controls your default macOS microphone directly via CoreAudio.

---

## Why I Built This

Voice is quickly becoming a primary interface for working with AI coding agents—whether you're talking to Antigravity, Claude Code, ChatGPT, or dictating notes hands-free. The problem? Always-on microphones pick up background noise, coughs, and thinking-out-loud moments, while keyboard shortcuts break your flow.

**PuckPTT** gives you a single physical button on your desk:

- **Tap once** → Mic goes **LIVE** (green menu bar dot + Puck.js green LED)
- **Tap again** → Mic is **MUTED** (red menu bar dot + Puck.js LED off)
- **Hold (≥ 0.8 s)** → Switch voice agent: the agent you leave is muted inside its app, the next one is unmuted and brought to the front (Puck.js flashes blue)

Simple, zero-wear on the button, and works with **every** app that uses your Mac's default input device.

---

## Hardware Used

- **[Puck.js](https://www.puck-js.com/)** (Espruino BLE microcontroller with built-in tactile button and RGB LEDs)
- No permanent firmware flashing required — PuckPTT uploads a tiny ~200-byte button listener straight into RAM on connect, leaving your Puck's flash untouched.

---

## Features

- **Long Press to Switch Voice Agents:** Run voice sessions in Claude Desktop and ChatGPT at once; a long press makes only the next one hear you, without ending either session. Needs Accessibility permission (macOS asks on the first hold).

- **Tap-to-Toggle:** Press once to unmute and speak; press again to mute.
- **Native Menu Bar Status Dot:**
  - 🟢 **Green:** Mic is live
  - 🔴 **Red:** Mic is muted
  - 🟡 **Amber:** Connecting / reconnecting
- **Hardware LED Sync:** The Puck.js green LED mirrors your live mic state.
- **Configurable Mute Floor:** Right/left-click the menu bar dot → **Mute Floor** (`0%`, `0.1%`, `0.5%`, `1%`).
  - `0%` sets hard silence + OS mute flag for complete privacy.
  - `0.5%` (default) or `1%` lowers input gain without tripping "No audio from mic" banners in voice apps that monitor for pure digital silence.
- **Portable Auto-Discovery:** Automatically discovers any Puck.js / Espruino over Nordic UART on any Mac (no hardcoded UUIDs) and caches the last device locally.
- **Fail-Safe Unmute:** Quitting the app or losing Bluetooth connection automatically unmutes your microphone so you are never left stuck muted.
- **Zero Dependencies:** Pure Swift using Apple's `AppKit`, `CoreBluetooth`, and `CoreAudio` frameworks.

---

## Quick Start

### Requirements
- macOS 14.2+
- Xcode Command Line Tools (`xcode-select --install`) for building from source
- A [Puck.js](https://www.puck-js.com/) device

### Build & Run

```bash
git clone https://github.com/mboss37/puck-ptt.git
cd puck-ptt

# Build PuckPTT.app and PuckPTT.dmg
make dmg

# Or just build PuckPTT.app
make app
open PuckPTT.app
```

### Other Makefile Targets

```bash
make build   # Compile standalone CLI binary (./puck-ptt)
make app     # Build and ad-hoc sign PuckPTT.app
make dmg     # Package PuckPTT.dmg installer (drag to /Applications)
make test       # Unit tests and repo checks
make handshake  # Bluetooth handshake with a real Puck.js (--test)
make app SIGN_ID="Apple Development: …"  # Sign with your certificate so Accessibility survives rebuilds
make clean   # Remove build artifacts
```

### First-Launch Notes on macOS
- **Bluetooth Permission:** On first run, macOS will ask for Bluetooth access so PuckPTT can connect to your Puck.js.
- **Accessibility Permission:** Needed only for the long-press agent switch, so PuckPTT can press each app's microphone button.
- **Ad-Hoc Signed App:** Because the local build is ad-hoc signed rather than notarized, the first time you open `PuckPTT.app` on another Mac, use **Right-click → Open** in Finder.
- **App Microphone Selection:** PuckPTT controls your **macOS default input device**. If an app is manually configured to a specific mic, switch it to **System Default**.

---

## How It Works

1. `PuckPTT` scans for a BLE peripheral advertising the Nordic UART Service (`6E400001-B5A3-F393-E0A9-E50E24DCCA9E`) whose name contains `Puck.js` or `Espruino`.
2. On connection, it sends a tiny Espruino JS snippet to RAM that watches `BTN` and prints `PTT:TAP` for a short press and `PTT:HOLD` for a press of 0.8 s or longer.
3. On the Mac side, `MicController` toggles the default input device via CoreAudio (`kAudioHardwarePropertyDefaultInputDevice`, `kAudioDevicePropertyMute`, and `kAudioDevicePropertyVolumeScalar`).
4. Both the menu bar dot and the Puck's green LED (`LED2`) stay synchronized with the live state.

---

## Linux Support

A Python companion for Linux (BlueZ via `bleak` + PipeWire `wpctl`, PulseAudio `pactl`, or ALSA `amixer`) lives in [linux/](linux/README.md):

```bash
cd linux
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
python3 puck_ptt.py
```

---

## Roadmap Ideas

- Optional **Launch at Login** toggle in the menu bar menu
- **Battery level** readout via `E.getBattery()`
- **Double-tap** gesture (long press now switches voice agents)
- **System-level hotkey** fallback when away from the desk

---

## License

MIT License — see [LICENSE](LICENSE).
