#!/usr/bin/env python3
"""Stage 1 hardware test: I2S TX -> FPGA loopback -> I2S RX bit-exact verification.

Prerequisites:
1. Build gateware/build/i2s_tx_loopback.bin (via ./gateware/build_gateware.sh synth)
   or run with --dfu to upload it automatically over USB DFU.
2. Connect the Pico Dev-iCE over USB (with unified ddc_sdr firmware flashed).

Usage:
    python3 tests/test_stage1_i2s_loopback.py [--port /dev/ttyACM0] [--rate 48000]
                                              [--dfu gateware/build/i2s_tx_loopback.bin]
"""

from __future__ import annotations

import argparse
import glob
import math
import os
import re
import struct
import subprocess
import sys
import time
import wave

try:
    import serial
    import serial.tools.list_ports
except ImportError:  # pragma: no cover - runtime dependency check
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


def send_cdc(ser: "serial.Serial", cmd: str, timeout: float = 1.5) -> str:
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
            if "\nOK\r\n" in joined or joined.endswith("OK\r\n") or "ERROR," in joined or joined.strip() == "ERR":
                return joined
        else:
            time.sleep(0.01)
    return "".join(chunks)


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


def generate_test_wav(path: str, rate: int, duration_s: float = 1.5) -> tuple[list[int], list[int]]:
    n_frames = int(rate * duration_s)
    # Two orthogonal deterministic tones so channel swap/MSB truncation show up clearly.
    f_i = 1000.0
    f_q = 2300.0
    scale = int(0.4 * ((1 << 23) - 1))
    i_vals: list[int] = []
    q_vals: list[int] = []
    with wave.open(path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(3)
        wf.setframerate(rate)
        buf = bytearray()
        for n in range(n_frames):
            vi = int(scale * math.sin(2.0 * math.pi * f_i * n / rate))
            vq = int(scale * math.cos(2.0 * math.pi * f_q * n / rate))
            i_vals.append(vi)
            q_vals.append(vq)
            buf.extend(struct.pack("<i", vi)[:3])
            buf.extend(struct.pack("<i", vq)[:3])
        wf.writeframes(bytes(buf))
    return i_vals, q_vals


def unpack_s24_3le(raw: bytes) -> tuple[list[int], list[int]]:
    i_ch: list[int] = []
    q_ch: list[int] = []
    frame_bytes = 6
    n_frames = len(raw) // frame_bytes
    for idx in range(n_frames):
        off = idx * frame_bytes
        b_i = raw[off : off + 3]
        b_q = raw[off + 3 : off + 6]
        vi = int.from_bytes(b_i + (b"\xff" if (b_i[2] & 0x80) else b"\x00"), "little", signed=True)
        vq = int.from_bytes(b_q + (b"\xff" if (b_q[2] & 0x80) else b"\x00"), "little", signed=True)
        i_ch.append(vi)
        q_ch.append(vq)
    return i_ch, q_ch


def find_exact_alignment(tx_i: list[int], tx_q: list[int], rx_i: list[int], rx_q: list[int]) -> tuple[int, int]:
    # Skip initial zeros / startup frames and locate an exact matching 256-sample window.
    win = 256
    for rx_off in range(len(rx_i) // 6, len(rx_i) - win):
        if rx_i[rx_off] == 0 and rx_q[rx_off] == 0:
            continue
        target_i = rx_i[rx_off]
        target_q = rx_q[rx_off]
        for tx_off in range(0, len(tx_i) - win):
            if tx_i[tx_off] == target_i and tx_q[tx_off] == target_q:
                matched = 0
                while (
                    tx_off + matched < len(tx_i)
                    and rx_off + matched < len(rx_i)
                    and tx_i[tx_off + matched] == rx_i[rx_off + matched]
                    and tx_q[tx_off + matched] == rx_q[rx_off + matched]
                ):
                    matched += 1
                if matched >= win:
                    return tx_off, rx_off
    return -1, -1


def run_test(args: argparse.Namespace) -> int:
    if serial is None:
        print("FAIL: pyserial is required (pip install pyserial)", file=sys.stderr)
        return 2

    if args.rate == 96000:
        print(
            "Note: Simultaneous full-duplex 96 kHz 24-bit stereo (582 B/ms IN + 582 B/ms OUT = 1164 B/ms)\n"
            "exceeds USB 1.1 Full-Speed (12 Mbps) periodic isochronous bandwidth, so Linux rejects opening\n"
            "arecord and aplay together at 96 kHz. Use --rate 48000 for Stage 1 full-duplex loopback,\n"
            "and test 96 kHz TX in half-duplex via:\n"
            "  python3 tests/test_stage3_rf_signals.py iq --rate 96000 --freq 7074000 --tone 1500 --gain 16",
            file=sys.stderr,
        )
        return 2

    port = find_serial_port(args.port)
    alsa_dev = find_alsa_device(args.alsa)

    if args.dfu:
        if not os.path.isfile(args.dfu):
            print(f"FAIL: Bitstream not found: {args.dfu}", file=sys.stderr)
            return 2
        dfu_tool = os.path.join(os.path.dirname(__file__), "..", "firmware", "tools", "dfu_fpga.py")
        print(f"Uploading Stage 1 loopback bitstream via DFU: {args.dfu}")
        subprocess.check_call([sys.executable, dfu_tool, args.dfu])
        time.sleep(0.5)

    with serial.Serial(port, 115200, timeout=0.5) as ser:
        ver = send_cdc(ser, "VER")
        if "OK" not in ver:
            raise RuntimeError(f"CDC VER failed: {ver!r}")
        print(f"Connected: {ver.strip()}")

        dbg_before = send_cdc(ser, "DEBUG")
        if "play_alt=" not in dbg_before:
            raise RuntimeError(
                "RP2040 is running legacy RX-only firmware without USB Audio playback / i2s_tx.pio. "
                "Build and flash firmware/build/ddc_sdr.uf2 first (python3 firmware/tools/flash_rp2040.py)."
            )

        rate_resp = send_cdc(ser, f"RATE,{args.rate}")
        if f"RATE,{args.rate}" not in rate_resp:
            raise RuntimeError(f"CDC RATE,{args.rate} failed: {rate_resp!r}")

        print(dbg_before.strip())

        tx_wav = f"/tmp/dev_ice_stage1_tx_{args.rate}.wav"
        rx_wav = f"/tmp/dev_ice_stage1_rx_{args.rate}.wav"
        tx_i, tx_q = generate_test_wav(tx_wav, args.rate, duration_s=1.8)

        rec_cmd = [
            "arecord",
            "-D",
            alsa_dev,
            "-f",
            "S24_3LE",
            "-c",
            "2",
            "-r",
            str(args.rate),
            "-d",
            "2",
            rx_wav,
        ]
        play_cmd = ["aplay", "-D", alsa_dev, tx_wav]

        rec_proc = subprocess.Popen(rec_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            time.sleep(0.25)
            subprocess.check_call(play_cmd)
        except Exception:
            rec_proc.terminate()
            rec_proc.wait(timeout=5)
            raise
        _, rec_err = rec_proc.communicate(timeout=10)
        if rec_proc.returncode != 0:
            raise RuntimeError(f"arecord failed: {rec_err.decode('utf-8', errors='replace')}")

        dbg_after = send_cdc(ser, "DEBUG")
        print(dbg_after.strip())

    with wave.open(rx_wav, "rb") as wf:
        if wf.getnchannels() != 2 or wf.getsampwidth() != 3 or wf.getframerate() != args.rate:
            raise RuntimeError(
                f"Unexpected WAV format: ch={wf.getnchannels()} width={wf.getsampwidth()} rate={wf.getframerate()}"
            )
        rx_raw = wf.readframes(wf.getnframes())

    rx_i, rx_q = unpack_s24_3le(rx_raw)
    tx_off, rx_off = find_exact_alignment(tx_i, tx_q, rx_i, rx_q)
    if tx_off < 0:
        print("FAIL: Could not align bit-exact 256-sample I/Q window between UAC1 OUT and IN")
        nz = [k for k in range(len(rx_i)) if rx_i[k] != 0 or rx_q[k] != 0]
        print(
            f"Diagnostics: rx_frames={len(rx_i)}, non_zero_frames={len(nz)}, "
            f"rx_i=[{min(rx_i) if rx_i else 0}, {max(rx_i) if rx_i else 0}], "
            f"rx_q=[{min(rx_q) if rx_q else 0}, {max(rx_q) if rx_q else 0}]"
        )
        if nz:
            s = nz[min(10, len(nz) - 1)]
            print(
                "Sample RX hex[s..s+4]:",
                [(hex(rx_i[k] & 0xFFFFFF), hex(rx_q[k] & 0xFFFFFF)) for k in range(s, min(s + 4, len(rx_i)))],
            )
            print(
                "Sample TX hex[0..4]:  ",
                [(hex(tx_i[k] & 0xFFFFFF), hex(tx_q[k] & 0xFFFFFF)) for k in range(min(4, len(tx_i)))],
            )
        return 1

    check_len = min(len(tx_i) - tx_off, len(rx_i) - rx_off, args.rate // 2)
    mismatches = 0
    for k in range(check_len):
        if tx_i[tx_off + k] != rx_i[rx_off + k] or tx_q[tx_off + k] != rx_q[rx_off + k]:
            mismatches += 1
            if mismatches <= 5:
                print(
                    f"Mismatch at +{k}: tx=({tx_i[tx_off+k]},{tx_q[tx_off+k]}) "
                    f"rx=({rx_i[rx_off+k]},{rx_q[rx_off+k]})"
                )

    if mismatches > 0 or check_len < 4096:
        print(f"FAIL: {mismatches} mismatches over {check_len} aligned frames")
        return 1

    print(
        f"PASS: Stage 1 I2S loopback bit-exact at {args.rate} Hz "
        f"({check_len} consecutive 24-bit I/Q frames matched, tx_off={tx_off}, rx_off={rx_off})"
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Stage 1 RP2040<->FPGA I2S TX/RX loopback test")
    parser.add_argument("--port", help="CDC serial port (e.g. /dev/ttyACM0)")
    parser.add_argument("--alsa", help="ALSA device name (e.g. plughw:2,0)")
    parser.add_argument("--rate", type=int, default=48000, choices=(48000, 96000))
    parser.add_argument("--dfu", help="Optional path to i2s_tx_loopback.bin to upload via DFU")
    args = parser.parse_args()
    return run_test(args)


if __name__ == "__main__":
    raise SystemExit(main())
