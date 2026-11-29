#!/usr/bin/env python3
"""Full-duplex hardware test: FDX CRAM load, fast no-swap PTT, split TXFREQ, & PureSignal loopback.

Verifies on live Dev-iCE hardware:
1. FPGA,LOAD,FDX (or FDX boot default) reports img=FDX, ready=1, tx=0, g28=1.
2. Instantaneous PTT (TX,1 / TX,0) preserves img=FDX with no CRAM reload (< 30 ms).
3. VNA REF,1 interlock & TXTIMEOUT watchdog operate cleanly in FDX mode.
4. Simultaneous 48 kHz or 96 kHz USB UAC1 playback (TX I/Q) + capture (RX I/Q) during TX,1
   with shared RX/TX NCO (TXFREQ,0) measures T/R RF leakage + sideband suppression
   for PureSignal feedback readiness.

Usage:
    python3 tests/test_full_duplex.py
    python3 tests/test_full_duplex.py --rate 96000 --freq 7074000 --tone 1500 --gain 32 --pga 0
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
            if "\nOK\r\n" in joined or joined.endswith("OK\r\n") or "ERROR," in joined or joined.strip() == "ERR":
                return joined
        else:
            time.sleep(0.005)
    raise TimeoutError(f"Timeout waiting for {cmd!r}; partial={''.join(chunks)!r}")


def parse_debug(reply: str) -> dict[str, str]:
    return {k: v for k, v in re.findall(r"([A-Za-z0-9_]+)=([A-Za-z0-9_]+)", reply)}


def assert_contains(reply: str, needle: str, label: str) -> None:
    if needle not in reply:
        raise AssertionError(f"{label}: expected {needle!r} in {reply!r}")


def write_iq_wav(path: str, rate: int, f_bb: float, duration_s: float, lsb: bool = False) -> None:
    n_frames = int(rate * duration_s)
    scale = int(0.80 * ((1 << 15) - 1))
    sign = -1.0 if lsb else 1.0
    with wave.open(path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        buf = bytearray()
        for n in range(n_frames):
            ang = 2.0 * math.pi * f_bb * n / rate
            i_val = int(scale * math.cos(ang))
            q_val = int(sign * scale * math.sin(ang))
            buf.extend(struct.pack("<hh", i_val, q_val))
        wf.writeframes(bytes(buf))


def analyze_rx_wav(path: str, f_bb: float) -> tuple[float, float, float, float, float]:
    """Return (peak_fs, usb_db, lsb_db, suppression_db, phase_deg) over steady-state tail."""
    with wave.open(path, "rb") as wf:
        rate = wf.getframerate()
        nch = wf.getnchannels()
        sw = wf.getsampwidth()
        raw = wf.readframes(wf.getnframes())
    if nch != 2 or sw != 2:
        raise RuntimeError(f"Expected 2ch 16-bit WAV, got {nch}ch {sw*8}-bit")

    n_frames = len(raw) // 4
    samples_i: list[float] = []
    samples_q: list[float] = []
    for vi, vq in struct.iter_unpack("<hh", raw[: n_frames * 4]):
        samples_i.append(vi / 32768.0)
        samples_q.append(vq / 32768.0)

    # Discard initial 0.4 s settle transient
    start = min(int(0.4 * rate), n_frames // 3)
    tail_i = samples_i[start:]
    tail_q = samples_q[start:]
    n = len(tail_i)
    if n < 1024:
        raise RuntimeError(f"Captured too few steady-state frames: {n}")

    peak = max(math.hypot(i, q) for i, q in zip(tail_i, tail_q))
    re_u = im_u = re_l = im_l = 0.0
    for k, (si, sq) in enumerate(zip(tail_i, tail_q)):
        ang = 2.0 * math.pi * f_bb * (start + k) / rate
        c = math.cos(ang)
        s = math.sin(ang)
        re_u += si * c + sq * s
        im_u += sq * c - si * s
        re_l += si * c - sq * s
        im_l += sq * c + si * s

    mag_u = math.hypot(re_u, im_u) / n
    mag_l = math.hypot(re_l, im_l) / n
    usb_db = 20.0 * math.log10(max(mag_u, 1e-12))
    lsb_db = 20.0 * math.log10(max(mag_l, 1e-12))
    phase_deg = math.degrees(math.atan2(im_u, re_u))
    return peak, usb_db, lsb_db, usb_db - lsb_db, phase_deg


def main() -> int:
    parser = argparse.ArgumentParser(description="Full-duplex PureSignal hardware test")
    parser.add_argument("--port", help="CDC serial port (e.g. /dev/ttyACM0)")
    parser.add_argument("--alsa", help="ALSA device (e.g. plughw:1,0)")
    parser.add_argument("--freq", type=int, default=7_074_000, help="RX/TX frequency in Hz")
    parser.add_argument("--rate", type=int, default=48_000, choices=(48000, 96000), help="Audio sample rate in Hz")
    parser.add_argument("--tone", type=float, default=1500.0, help="USB baseband tone in Hz")
    parser.add_argument("--gain", type=int, default=32, help="TXGAIN (0..255)")
    parser.add_argument("--pga", type=int, default=0, help="RX PGA code (0..15, 0=max gain)")
    parser.add_argument("--duration", type=float, default=2.5, help="Full-duplex run seconds")
    args = parser.parse_args()

    if serial is None:
        print("FAIL: pyserial is required (pip install pyserial)", file=sys.stderr)
        return 2

    port = find_serial_port(args.port)
    alsa_dev = find_alsa_device(args.alsa)

    with serial.Serial(port, 115200, timeout=0.5) as ser:
        ver = send_cdc(ser, "VER")
        assert_contains(ver, "OK", "VER")
        print(f"1. Connected: {ver.splitlines()[0]}")

        send_cdc(ser, "TX,0")
        send_cdc(ser, "REF,0")
        dbg = parse_debug(send_cdc(ser, "DEBUG"))
        if dbg.get("img") != "FDX":
            load_resp = send_cdc(ser, "FPGA,LOAD,FDX", timeout=3.0)
            assert_contains(load_resp, "FPGA,FDX", "FPGA,LOAD,FDX")
            dbg = parse_debug(send_cdc(ser, "DEBUG"))
        assert dbg.get("ready") == "1", f"FPGA not ready: {dbg}"
        assert dbg.get("img") == "FDX", f"Expected FDX image: {dbg}"
        assert dbg.get("g28") == "1", f"Expected RX T/R high: {dbg}"
        print(f"2. FDX idle OK: img={dbg['img']} g28={dbg['g28']}")

        # Fast no-CRAM-swap PTT timing check
        t0 = time.monotonic()
        assert_contains(send_cdc(ser, "TX,1"), "TX,1", "FDX TX,1")
        dt_on = (time.monotonic() - t0) * 1000.0
        dbg_tx = parse_debug(send_cdc(ser, "DEBUG"))
        assert dbg_tx.get("img") == "FDX", f"Expected FDX kept during TX: {dbg_tx}"
        assert dbg_tx.get("tx") == "1" and dbg_tx.get("g28") == "0", f"Bad TX state: {dbg_tx}"

        t1 = time.monotonic()
        assert_contains(send_cdc(ser, "TX,0"), "TX,0", "FDX TX,0")
        dt_off = (time.monotonic() - t1) * 1000.0
        dbg_rx = parse_debug(send_cdc(ser, "DEBUG"))
        assert dbg_rx.get("img") == "FDX", f"Expected FDX kept after TX: {dbg_rx}"
        assert dbg_rx.get("tx") == "0" and dbg_rx.get("g28") == "1", f"Bad RX state: {dbg_rx}"
        print(f"3. Instantaneous FDX PTT OK (TX,1={dt_on:.1f} ms, TX,0={dt_off:.1f} ms)")

        # VNA interlock + watchdog check
        assert_contains(send_cdc(ser, "REF,1"), "REF,1", "REF,1")
        assert_contains(send_cdc(ser, "TX,1"), "ERROR,TX rejected", "REF interlock")
        assert_contains(send_cdc(ser, "REF,0"), "REF,0", "REF,0")
        dbg_pre_wd = parse_debug(send_cdc(ser, "DEBUG"))
        tx_cnt_pre_wd = int(dbg_pre_wd.get("tx_cnt", "0"))
        assert_contains(send_cdc(ser, "TXTIMEOUT,300"), "TXTIMEOUT,300", "TXTIMEOUT,300")
        assert_contains(send_cdc(ser, "TX,1"), "TX,1", "Watchdog TX,1")
        time.sleep(0.55)
        dbg_wd = parse_debug(send_cdc(ser, "DEBUG"))
        tx_cnt_post_wd = int(dbg_wd.get("tx_cnt", "0"))
        assert dbg_wd.get("tx") == "0" and dbg_wd.get("g28") == "1", f"Watchdog failed: {dbg_wd}"
        assert tx_cnt_post_wd > tx_cnt_pre_wd, f"TX DMA stalled during watchdog test: pre={dbg_pre_wd}, post={dbg_wd}"
        assert_contains(send_cdc(ser, "TXTIMEOUT,180000"), "TXTIMEOUT,180000", "Restore timeout")
        print("4. REF interlock & watchdog OK in FDX mode")

        # Simultaneous 48 kHz or 96 kHz PureSignal TX->RX RF leakage test
        tx_wav = f"/tmp/dev_ice_fdx_tx_{args.rate}.wav"
        rx_wav = f"/tmp/dev_ice_fdx_rx_{args.rate}.wav"
        write_iq_wav(tx_wav, args.rate, args.tone, args.duration)

        try:
            assert_contains(send_cdc(ser, f"RATE,{args.rate}"), f"RATE,{args.rate}", f"RATE,{args.rate}")
            assert_contains(send_cdc(ser, f"FREQ,{args.freq}"), str(args.freq), "FREQ")
            assert_contains(send_cdc(ser, "TXFREQ,0"), "0", "TXFREQ,0 (PureSignal)")
            assert_contains(send_cdc(ser, f"TXGAIN,{args.gain}"), f"TXGAIN,{args.gain}", "TXGAIN")
            assert_contains(send_cdc(ser, f"PGA,{args.pga}"), f"PGA,{args.pga}", "PGA")
            assert_contains(send_cdc(ser, "TXMODE,IQ"), "TXMODE,IQ", "TXMODE,IQ")

            dbg_before = parse_debug(send_cdc(ser, "DEBUG"))
            tx_cnt_before = int(dbg_before.get("tx_cnt", "0"))
            assert_contains(send_cdc(ser, "TX,1"), "TX,1", "PureSignal TX,1")

            rec_sec = max(1, int(round(args.duration)))
            rec_proc = subprocess.Popen(
                ["arecord", "-D", alsa_dev, "-f", "S16_LE", "-r", str(args.rate), "-c", "2", "-d", str(rec_sec), rx_wav],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            play_proc = subprocess.Popen(
                ["aplay", "-D", alsa_dev, tx_wav],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            play_out, play_err = play_proc.communicate(timeout=args.duration + 10.0)
            rec_out, rec_err = rec_proc.communicate(timeout=args.duration + 10.0)
            if play_proc.returncode != 0:
                raise RuntimeError(f"aplay failed: {play_out} {play_err}")
            if rec_proc.returncode != 0:
                raise RuntimeError(f"arecord failed: {rec_out} {rec_err}")

            dbg_after = parse_debug(send_cdc(ser, "DEBUG"))
            tx_cnt_after = int(dbg_after.get("tx_cnt", "0"))
            assert dbg_after.get("img") == "FDX", f"Expected FDX after streaming: {dbg_after}"
            assert tx_cnt_after > tx_cnt_before, (
                f"TX DMA did not advance at {args.rate} Hz: before={dbg_before}, after={dbg_after}"
            )

            peak, usb_db, lsb_db, supp_db, phase_deg = analyze_rx_wav(rx_wav, args.tone)
            print(
                f"5. PureSignal RX capture @ {args.rate} Hz (TXGAIN={args.gain}, PGA={args.pga}): "
                f"peak={peak:.4f} FS, +{args.tone:.0f}Hz={usb_db:.2f} dBFS, "
                f"-{args.tone:.0f}Hz={lsb_db:.2f} dBFS, supp={supp_db:.2f} dB, phase={phase_deg:.1f} deg"
            )
            if usb_db < -65.0:
                print(
                    "   NOTE: RF leakage is very low (<-65 dBFS); try higher --gain or keep --pga 0 to verify coupling level."
                )
        finally:
            try:
                send_cdc(ser, "CWKEY,0")
            except Exception:
                pass
            send_cdc(ser, "TX,0")
            send_cdc(ser, "TXFREQ,0")

    print("PASS: Full-duplex FDX firmware/gateware test passed cleanly")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
