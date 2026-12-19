#!/usr/bin/env python3
"""
PuckPTT for Linux — Physical Bluetooth tap-to-toggle mic mute button.

Uses `bleak` (BlueZ) to connect to a Puck.js / Espruino over Nordic UART
and controls the default Linux microphone via PipeWire (wpctl),
PulseAudio (pactl), or ALSA (amixer).
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import shutil
import signal
import subprocess
import sys
from pathlib import Path
from typing import Optional

try:
    from bleak import BleakClient, BleakScanner
except ImportError:
    print(
        "Missing dependency: bleak. Install it with:\n"
        "  pip install -r linux/requirements.txt",
        file=sys.stderr,
    )
    sys.exit(1)

NUS_SERVICE_UUID = "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
NUS_TX_UUID = "6e400002-b5a3-f393-e0a9-e50e24dcca9e"  # Write to Puck
NUS_RX_UUID = "6e400003-b5a3-f393-e0a9-e50e24dcca9e"  # Notify from Puck

PUCK_SETUP_SCRIPT = (
    '\x03\x10try{if(global.__pttR)clearWatch(global.__pttR);}catch(e){}\n'
    '\x10LED1.reset();LED2.reset();LED3.reset();\n'
    '\x10global.__pttR=setWatch(function(){Bluetooth.println("PTT:TAP");},'
    'BTN,{edge:"rising",repeat:true,debounce:30});\n'
    '\x10Bluetooth.println("PTT:READY");\n'
)

PUCK_CLEANUP_SCRIPT = (
    '\x03\x10try{if(global.__pttR)clearWatch(global.__pttR);}catch(e){}\n'
    '\x10LED2.reset();LED3.reset();\n'
)

CONFIG_PATH = Path.home() / ".config" / "puck-ptt" / "config.json"


def load_config() -> dict:
    try:
        return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return {}


def save_config(cfg: dict) -> None:
    try:
        CONFIG_PATH.parent.mkdir(parents=True, exist_ok=True)
        CONFIG_PATH.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    except OSError as exc:
        print(f"[cfg] Warning: could not save config: {exc}", file=sys.stderr)


class LinuxMicController:
    """Controls the default Linux microphone via wpctl, pactl, or amixer."""

    def __init__(self, muted_floor: float = 0.005) -> None:
        self.muted_floor = min(max(muted_floor, 0.0), 1.0)
        self.backend = self._detect_backend()
        self.is_muted = False
        self._saved_volume: Optional[float] = None
        self._saved_mute: Optional[bool] = None

    @staticmethod
    def _detect_backend() -> str:
        if shutil.which("wpctl"):
            return "wpctl"
        if shutil.which("pactl"):
            return "pactl"
        if shutil.which("amixer"):
            return "amixer"
        print(
            "[mic] ERROR: No supported audio tool found (need wpctl, pactl, or amixer).",
            file=sys.stderr,
        )
        sys.exit(2)

    @staticmethod
    def _run(cmd: list[str]) -> subprocess.CompletedProcess:
        return subprocess.run(cmd, capture_output=True, text=True, check=False)

    def _get_volume_and_mute(self) -> tuple[Optional[float], Optional[bool]]:
        if self.backend == "wpctl":
            res = self._run(["wpctl", "get-volume", "@DEFAULT_AUDIO_SOURCE@"])
            if res.returncode == 0:
                parts = res.stdout.strip().split()
                if len(parts) >= 2:
                    try:
                        vol = float(parts[1])
                    except ValueError:
                        vol = None
                    muted = "[MUTED]" in res.stdout
                    return vol, muted
        elif self.backend == "pactl":
            vres = self._run(["pactl", "get-source-volume", "@DEFAULT_SOURCE@"])
            mres = self._run(["pactl", "get-source-mute", "@DEFAULT_SOURCE@"])
            vol = None
            if vres.returncode == 0:
                for token in vres.stdout.replace("/", " ").split():
                    if token.endswith("%"):
                        try:
                            vol = float(token[:-1]) / 100.0
                            break
                        except ValueError:
                            pass
            muted = "yes" in mres.stdout.lower() if mres.returncode == 0 else None
            return vol, muted
        elif self.backend == "amixer":
            res = self._run(["amixer", "get", "Capture"])
            if res.returncode == 0:
                vol = None
                muted = "[off]" in res.stdout.lower()
                for token in res.stdout.replace("[", " ").replace("]", " ").split():
                    if token.endswith("%"):
                        try:
                            vol = float(token[:-1]) / 100.0
                            break
                        except ValueError:
                            pass
                return vol, muted
        return None, None

    def set_muted(self, mute: bool, log: bool = True) -> bool:
        if mute:
            if not self.is_muted:
                vol, prev_mute = self._get_volume_and_mute()
                if vol is not None and vol > 0.05:
                    self._saved_volume = vol
                elif self._saved_volume is None:
                    self._saved_volume = 0.75
                self._saved_mute = prev_mute if prev_mute is not None else False

            hard_mute = self.muted_floor <= 0.0
            ok = self._apply(volume=self.muted_floor, mute_flag=hard_mute)
            if ok:
                self.is_muted = True
                if log:
                    mode = "mute+0%" if hard_mute else f"vol→{self.muted_floor * 100:.1f}%"
                    print(f"[mic] MUTED   ({self.backend}) [{mode}]", flush=True)
            return ok
        else:
            target_vol = self._saved_volume if self._saved_volume is not None else 0.75
            target_mute = self._saved_mute if self._saved_mute is not None else False
            ok = self._apply(volume=target_vol, mute_flag=target_mute)
            self.is_muted = False
            if log:
                print(
                    f"[mic] LIVE    ({self.backend}) [restored {target_vol * 100:.0f}%]",
                    flush=True,
                )
            return ok

    def _apply(self, volume: float, mute_flag: bool) -> bool:
        volume = min(max(volume, 0.0), 1.0)
        pct = f"{round(volume * 100)}%"
        if self.backend == "wpctl":
            r1 = self._run(["wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "1" if mute_flag else "0"])
            r2 = self._run(["wpctl", "set-volume", "@DEFAULT_AUDIO_SOURCE@", f"{volume:.4f}"])
            return r1.returncode == 0 and r2.returncode == 0
        if self.backend == "pactl":
            r1 = self._run(["pactl", "set-source-mute", "@DEFAULT_SOURCE@", "1" if mute_flag else "0"])
            r2 = self._run(["pactl", "set-source-volume", "@DEFAULT_SOURCE@", pct])
            return r1.returncode == 0 and r2.returncode == 0
        if self.backend == "amixer":
            r1 = self._run(["amixer", "set", "Capture", "nocap" if mute_flag else "cap"])
            r2 = self._run(["amixer", "set", "Capture", pct])
            return r1.returncode == 0 and r2.returncode == 0
        return False


class PuckPTTLinux:
    def __init__(self, floor: float, address: Optional[str], test_mode: bool) -> None:
        self.cfg = load_config()
        self.mic = LinuxMicController(muted_floor=floor)
        self.target_address = address or self.cfg.get("last_address")
        self.test_mode = test_mode
        self.stop_event = asyncio.Event()
        self._rx_buffer = ""
        self._ready_event = asyncio.Event()
        self._active_client: Optional[BleakClient] = None
        self._exit_code = 0

    def request_stop(self, exit_code: int = 0) -> None:
        self._exit_code = exit_code
        self.stop_event.set()

    async def _write_script(self, client: BleakClient, text: str) -> None:
        data = text.encode("utf-8")
        chunk_size = 20  # Safe for Espruino / Puck.js Nordic UART ATT payload
        for offset in range(0, len(data), chunk_size):
            await client.write_gatt_char(NUS_TX_UUID, data[offset : offset + chunk_size], response=True)

    def _on_notify(self, _sender: int, data: bytearray) -> None:
        try:
            chunk = data.decode("utf-8", errors="ignore")
        except Exception:
            return
        self._rx_buffer += chunk
        if len(self._rx_buffer) > 4096:
            self._rx_buffer = self._rx_buffer[-4096:]

        lines = self._rx_buffer.splitlines(keepends=False)
        if not self._rx_buffer.endswith(("\n", "\r")):
            self._rx_buffer = lines.pop() if lines else ""
        else:
            self._rx_buffer = ""

        for raw in lines:
            cleaned = raw.strip("> \t\r\n")
            if not cleaned:
                continue
            if cleaned == "PTT:READY":
                self._ready_event.set()
            elif cleaned == "PTT:TAP":
                self._toggle()
            elif not self._ready_event.is_set():
                print(f"[ble:rx] {cleaned}", flush=True)

    def _toggle(self) -> None:
        if self.mic.is_muted:
            self.mic.set_muted(False, log=True)
            if self._active_client and self._active_client.is_connected:
                asyncio.create_task(self._write_script(self._active_client, "\x10LED2.set();\n"))
        else:
            ok = self.mic.set_muted(True, log=True)
            if ok and self._active_client and self._active_client.is_connected:
                asyncio.create_task(self._write_script(self._active_client, "\x10LED2.reset();\n"))

    async def _discover(self) -> Optional[str]:
        if self.target_address:
            return self.target_address
        print("[ble] Scanning for any Puck.js...", flush=True)
        devices = await BleakScanner.discover(timeout=8.0, return_adv=True)
        for addr, (dev, adv) in devices.items():
            name = (adv.local_name or dev.name or "").lower()
            uuids = [u.lower() for u in (adv.service_uuids or [])]
            if "puck.js" in name or "espruino" in name or NUS_SERVICE_UUID in uuids:
                print(f"[ble] Found {adv.local_name or dev.name or 'Puck.js'} ({addr})", flush=True)
                self.target_address = addr
                self.cfg["last_address"] = addr
                save_config(self.cfg)
                return addr
        return None

    async def run(self) -> int:
        print(f"[mic] Using audio backend: {self.mic.backend} (floor {self.mic.muted_floor * 100:.1f}%)", flush=True)
        while not self.stop_event.is_set():
            addr = await self._discover()
            if not addr:
                if self.test_mode:
                    print("[test] No Puck.js found.", file=sys.stderr)
                    return 4
                print("[ble] No Puck.js found — retrying in 2s...", flush=True)
                await self._sleep_or_stop(2.0)
                continue

            self._rx_buffer = ""
            self._ready_event.clear()
            disconnected = asyncio.Event()

            def on_disconnect(_client: BleakClient) -> None:
                if not self.stop_event.is_set():
                    print("[ble] Disconnected — unmuting mic safely.", flush=True)
                    self.mic.set_muted(False, log=True)
                disconnected.set()

            try:
                print(f"[ble] Connecting to {addr}...", flush=True)
                async with BleakClient(addr, disconnected_callback=on_disconnect, timeout=12.0) as client:
                    self._active_client = client
                    await client.start_notify(NUS_RX_UUID, self._on_notify)
                    print("[ble] Uploading tap-to-toggle handler to Puck.js RAM...", flush=True)
                    await self._write_script(client, PUCK_SETUP_SCRIPT)

                    try:
                        await asyncio.wait_for(self._ready_event.wait(), timeout=12.0)
                    except asyncio.TimeoutError:
                        print("[ble] Handshake timed out waiting for PTT:READY — retrying...", file=sys.stderr)
                        self.target_address = None
                        if self.test_mode:
                            return 5
                        continue

                    print("[ptt] READY! Tap once to unmute and talk, tap again to mute.", flush=True)
                    if self.test_mode:
                        print("[test] Handshake succeeded.", flush=True)
                        await self._write_script(client, PUCK_CLEANUP_SCRIPT)
                        return 0

                    self.mic.set_muted(True, log=True)

                    stop_task = asyncio.create_task(self.stop_event.wait())
                    disc_task = asyncio.create_task(disconnected.wait())
                    done, pending = await asyncio.wait(
                        {stop_task, disc_task}, return_when=asyncio.FIRST_COMPLETED
                    )
                    for task in pending:
                        task.cancel()

                    if self.stop_event.is_set() and client.is_connected:
                        try:
                            await self._write_script(client, PUCK_CLEANUP_SCRIPT)
                        except Exception:
                            pass
            except Exception as exc:
                print(f"[ble] Connection error: {exc}", file=sys.stderr)
                self.mic.set_muted(False, log=True)
                # Clear cached address so next attempt re-scans cleanly
                if self.target_address and not self.test_mode:
                    self.target_address = None
                if self.test_mode:
                    return 6
            finally:
                self._active_client = None

            if not self.stop_event.is_set():
                await self._sleep_or_stop(2.0)

        print("\n[ptt] Shutting down — unmuting microphone...", flush=True)
        self.mic.set_muted(False, log=True)
        return self._exit_code

    async def _sleep_or_stop(self, seconds: float) -> None:
        try:
            await asyncio.wait_for(self.stop_event.wait(), timeout=seconds)
        except asyncio.TimeoutError:
            pass


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="PuckPTT for Linux (BlueZ + PipeWire/PulseAudio/ALSA)")
    parser.add_argument("--floor", type=float, default=0.005, help="Muted mic volume floor 0.0-1.0 (default: 0.005)")
    parser.add_argument("--address", type=str, default=None, help="Specific Puck.js BLE address (optional)")
    parser.add_argument("--test", action="store_true", help="Run BLE handshake test and exit")
    return parser.parse_args()


async def async_main() -> int:
    args = parse_args()
    app = PuckPTTLinux(floor=args.floor, address=args.address, test_mode=args.test)
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, app.request_stop, 0)
        except NotImplementedError:
            pass
    return await app.run()


if __name__ == "__main__":
    raise SystemExit(asyncio.run(async_main()))
