# PuckPTT for Linux

Python companion for using a [Puck.js](https://www.puck-js.com/) button as a tap-to-toggle microphone mute button on Linux.

## Requirements

- **BlueZ** (Bluetooth service running: `sudo systemctl enable --now bluetooth`)
- **Python 3.9+**
- One of: **PipeWire** (`wpctl`), **PulseAudio** (`pactl`), or **ALSA** (`amixer`)

## Install & Run

```bash
cd linux
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt

python3 puck_ptt.py
```

### Options

```bash
python3 puck_ptt.py --floor 0.0      # Hard mute (0% + OS mute flag)
python3 puck_ptt.py --floor 0.005    # Balanced default (0.5%)
python3 puck_ptt.py --floor 0.01     # 1% floor to avoid dead-mic banners
python3 puck_ptt.py --address XX:XX:XX:XX:XX:XX
python3 puck_ptt.py --test           # Verify BLE handshake and exit
```

## Optional: Run on Login with systemd

Create `~/.config/systemd/user/puck-ptt.service`:

```ini
[Unit]
Description=PuckPTT Bluetooth microphone toggle
After=bluetooth.target sound.target

[Service]
ExecStart=%h/puck-ptt/linux/.venv/bin/python %h/puck-ptt/linux/puck_ptt.py
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
```

Then enable it:

```bash
systemctl --user daemon-reload
systemctl --user enable --now puck-ptt.service
```

## Behavior

- **Tap once** → Mic **LIVE** (Puck.js green LED on)
- **Tap again** → Mic **MUTED** (Puck.js LED off)
- **Ctrl+C / disconnect** → Automatically restores your microphone volume and mute flag.
