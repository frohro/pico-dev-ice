#!/usr/bin/env python3
"""Stage 3 RF hardware test: NCO tone, CW keying, and USB/LSB IQ sideband emission.

Uses a low-power TXGAIN (default 16/255) and a 30+ dB attenuator into a TinySA,
oscilloscope FFT, or second SDR receiver to verify:
  - tone : Internal FPGA NCO carrier at f_tx (TXMODE,TONE)
  - cw   : Shaped CW carrier keying via CWKEY,1 / CWKEY,0
  - iq   : Single-sideband baseband I/Q stream at f_tx +/- f_bb (USB/LSB) via ALSA playback
  - safe : Immediately forces TX,0 and leaves hardware in RX mode

Usage:
    python3 tests/test_stage3_rf_signals.py iq --freq 7074000 --tone 1500 --sideband usb --gain 16
    python3 tests/test_stage3_rf_signals.py tone --freq 7074000 --gain 16 --duration 3
    python3 tests/test_stage3_rf_signals.py cw --freq 7030000 --gain 16 --cycles 4
"""

from __future__ import annotations

import argparse
import glob
import math
import re
import struct
import subprocess
import sys
import time
import wave

try:
    import serial
    import serial.tools.list_ports
except ImportError:  # pragma: no cover
    serial = None  # type: ignore[assignment]


def find_serial_port(requested: str | None) -> str:
    if requested:
        return requested
    if serial is not None:
        for port in serial.tools.list_ports.comports():
            if port.vid == 0x1209 and port.pid == 0xB1C0:
                return port.device
    for pattern in ("/dev/serial/by-id/*DDC*", "/dev/ttyACM*", "/dev/ttyUSB*"):
        matches = sorted(glob.glob(pattern))
        if matches:
            return matches[0]
    raise RuntimeError("No CDC serial port found. Pass --port /dev/ttyACM0 explicitly.")


def find_alsa_device(requested: str | None) -> str:
    if requested:
        return requested
    out = subprocess.check_output(["arecord", "-l"], text=True, stderr=subprocess.STDOUT)
    for line in out.splitlines():
        if "DDC SDR" in line or "Pico" in line or "Dev-iCE" in line:
            m = re.search(r"card\s+(\d+):.*device\s+(\d+):", line)
            if m:
                return f"plughw:{m.group(1)},{m.group(2)}"
    raise RuntimeError("Could not find DDC SDR ALSA audio device. Pass --alsa plughw:X,0.")


def send_cdc(ser: "serial.Serial", cmd: str, timeout: float = 3.0) -> str:
    ser.reset_input_buffer()
    ser.write((cmd.strip() + "\r\n").encode("ascii"))
    ser.flush()
    deadline = time.monotonic() + timeout
    chunks: list[str] = []
    while time.monotonic() < deadline:
        waiting = ser.in_waiting
        data = ser.read(waiting or 1)
        if data:
            chunks.append(data.decode("ascii", errors="replace"))
            joined = "".join(chunks)
            if "\nOK\r\n" in joined or joined.endswith("OK\r\n"):
                return joined
            if "ERROR," in joined or joined.strip() == "ERR" or joined.endswith("ERR\r\n"):
                raise RuntimeError(
                    f"Command {cmd!r} rejected by RP2040 ({joined.strip()!r}). "
                    "Ensure DDC SDR 0.3 transceiver firmware is flashed."
                )
        else:
            time.sleep(0.01)
    raise TimeoutError(f"Timeout waiting for {cmd!r}")


def write_iq_tone_wav(path: str, rate: int, f_bb: float, lsb: bool, duration_s: float) -> None:
    n_frames = int(rate * duration_s)
    scale = int(0.8 * ((1 << 23) - 1))
    sign = -1.0 if lsb else 1.0
    with wave.open(path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(3)
        wf.setframerate(rate)
        buf = bytearray()
        for n in range(n_frames):
            ang = 2.0 * math.pi * f_bb * n / rate
            i_val = int(scale * math.cos(ang))
            q_val = int(sign * scale * math.sin(ang))
            buf.extend(struct.pack("<i", i_val)[:3])
            buf.extend(struct.pack("<i", q_val)[:3])
        wf.writeframes(bytes(buf))


def main() -> int:
    parser = argparse.ArgumentParser(description="Stage 3 RF transmit test helper")
    parser.add_argument("mode", choices=("tone", "cw", "iq", "safe"))
    parser.add_argument("--port", help="CDC serial port")
    parser.add_argument("--alsa", help="ALSA playback device")
    parser.add_argument("--freq", type=int, default=7_074_000, help="Carrier frequency in Hz")
    parser.add_argument("--rate", type=int, default=48_000, choices=(48000, 96000))
    parser.add_argument("--tone", type=float, default=1500.0, help="Baseband SSB tone in Hz")
    parser.add_argument("--sideband", choices=("usb", "lsb"), default="usb")
    parser.add_argument("--gain", type=int, default=16, help="TXGAIN (0..255, keep low into test RX)")
    parser.add_argument("--duration", type=float, default=3.0, help="Transmit duration in seconds")
    parser.add_argument("--cycles", type=int, default=4, help="CW key-down/up cycles")
    args = parser.parse_args()

    if serial is None:
        print("FAIL: pyserial is required (pip install pyserial)", file=sys.stderr)
        return 2

    port = find_serial_port(args.port)
    with serial.Serial(port, 115200, timeout=0.5) as ser:
        if args.mode == "safe":
            print(send_cdc(ser, "TX,0").strip())
            return 0

        try:
            send_cdc(ser, "TX,0")
            send_cdc(ser, f"RATE,{args.rate}")
            send_cdc(ser, f"TXFREQ,{args.freq}")
            send_cdc(ser, f"TXGAIN,{args.gain}")

            if args.mode == "tone":
                send_cdc(ser, "TXMODE,TONE")
                send_cdc(ser, "TX,1")
                print(f"Transmitting TONE carrier at {args.freq} Hz (TXGAIN={args.gain}) for {args.duration}s...")
                time.sleep(args.duration)

            elif args.mode == "cw":
                send_cdc(ser, "TXMODE,CW")
                send_cdc(ser, "CWKEY,0")
                send_cdc(ser, "TX,1")
                print(f"Keying CW at {args.freq} Hz ({args.cycles} cycles)...")
                for _ in range(args.cycles):
                    send_cdc(ser, "CWKEY,1")
                    time.sleep(0.25)
                    send_cdc(ser, "CWKEY,0")
                    time.sleep(0.25)

            elif args.mode == "iq":
                alsa_dev = find_alsa_device(args.alsa)
                wav_path = f"/tmp/dev_ice_stage3_{args.sideband}_{args.rate}.wav"
                write_iq_tone_wav(
                    wav_path,
                    args.rate,
                    args.tone,
                    lsb=(args.sideband == "lsb"),
                    duration_s=args.duration,
                )
                target_hz = args.freq + (args.tone if args.sideband == "usb" else -args.tone)
                send_cdc(ser, "TXMODE,IQ")
                send_cdc(ser, "TX,1")
                print(
                    f"Transmitting {args.sideband.upper()} tone at {target_hz:.0f} Hz "
                    f"(carrier={args.freq} Hz, gain={args.gain}, rate={args.rate} Hz)..."
                )
                subprocess.check_call(["aplay", "-D", alsa_dev, wav_path])
                print(send_cdc(ser, "DEBUG").strip())
        finally:
            try:
                send_cdc(ser, "CWKEY,0")
            except Exception:
                pass
            send_cdc(ser, "TX,0")
            send_cdc(ser, "TXFREQ,0")
            print("Returned safely to RX mode (TX,0).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
