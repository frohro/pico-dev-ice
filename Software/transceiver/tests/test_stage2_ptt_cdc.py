#!/usr/bin/env python3
"""Stage 2 hardware test: Half-duplex PTT switching, FPGA RX/TX CRAM swap, & safety guards.

Verifies on live hardware over USB CDC:
1. Initial RX boot state (FPGA,RX, TX=0, GPIO 28 high = RX).
2. VNA reference guard: REF,1 forces TX,1 rejection; REF,0 re-enables TX.
3. TX,1 -> swaps FPGA to TX bitstream, drops GPIO 28 low (g28=0), accepts TXFREQ/TXGAIN/TXMODE/CWKEY.
4. TX,0 -> restores FPGA to RX bitstream, raises GPIO 28 high (g28=1).
5. Watchdog test: TXTIMEOUT,300 -> TX,1 auto-releases to TX=0 / FPGA,RX within < 1 s.
6. Optional rapid PTT stress cycling (--cycles).

Usage:
    python3 tests/test_stage2_ptt_cdc.py [--port /dev/ttyACM0] [--cycles 5]
"""

from __future__ import annotations

import argparse
import glob
import re
import sys
import time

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


def send_cdc(ser: "serial.Serial", cmd: str, timeout: float = 2.0) -> str:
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
    raise TimeoutError(f"Timeout waiting for CDC reply to {cmd!r}; partial={''.join(chunks)!r}")


def parse_debug(reply: str) -> dict[str, str]:
    result: dict[str, str] = {}
    for key, val in re.findall(r"([A-Za-z0-9_]+)=([A-Za-z0-9_]+)", reply):
        result[key] = val
    return result


def assert_contains(reply: str, needle: str, label: str) -> None:
    if needle not in reply:
        raise AssertionError(f"{label}: expected {needle!r} in {reply!r}")


def run_test(args: argparse.Namespace) -> int:
    if serial is None:
        print("FAIL: pyserial is required (pip install pyserial)", file=sys.stderr)
        return 2

    port = find_serial_port(args.port)
    with serial.Serial(port, 115200, timeout=0.5) as ser:
        ver = send_cdc(ser, "VER")
        assert_contains(ver, "OK", "VER")
        print(f"1. Firmware: {ver.splitlines()[0]}")
        if "DDC SDR 0.2" in ver:
            raise RuntimeError(
                "RP2040 is running legacy DDC SDR 0.2 firmware. "
                "Flash firmware/build/ddc_sdr.uf2 first (python3 firmware/tools/flash_rp2040.py)."
            )

        # Ensure clean starting state (recovering cleanly if Stage 1 DFU loopback was loaded)
        assert_contains(send_cdc(ser, "TX,0", timeout=3.0), "OK", "TX,0")
        assert_contains(send_cdc(ser, "REF,0"), "OK", "REF,0")
        dbg = parse_debug(send_cdc(ser, "DEBUG"))
        if dbg.get("img") != "RX":
            assert_contains(send_cdc(ser, "FPGA,LOAD,RX", timeout=3.0), "FPGA,RX", "FPGA,LOAD,RX")
            dbg = parse_debug(send_cdc(ser, "DEBUG"))
        assert dbg.get("ready") == "1", f"FPGA not ready: {dbg}"
        assert dbg.get("img") == "RX", f"Expected RX FPGA at idle: {dbg}"
        assert dbg.get("tx") == "0", f"Expected tx=0 at idle: {dbg}"
        assert dbg.get("g28") == "1", f"Expected T/R GPIO 28 high (RX): {dbg}"
        print(f"2. Idle RX baseline OK: img={dbg['img']} g28={dbg['g28']}")

        # Reference interlock check
        assert_contains(send_cdc(ser, "REF,1"), "REF,1", "Assert REF,1")
        ref_reject = send_cdc(ser, "TX,1")
        assert_contains(ref_reject, "ERROR,TX rejected", "REF interlock")
        assert_contains(send_cdc(ser, "REF,0"), "REF,0", "Clear REF,0")
        print("3. VNA REF,1 transmit interlock OK")

        # Key PTT (TX,1)
        t0 = time.monotonic()
        tx1 = send_cdc(ser, "TX,1", timeout=3.0)
        dt_tx_ms = (time.monotonic() - t0) * 1000.0
        assert_contains(tx1, "TX,1", "TX,1")
        dbg_tx = parse_debug(send_cdc(ser, "DEBUG"))
        assert dbg_tx.get("img") == "TX", f"Expected TX image active: {dbg_tx}"
        assert dbg_tx.get("tx") == "1", f"Expected tx=1: {dbg_tx}"
        assert dbg_tx.get("g28") == "0", f"Expected T/R GPIO 28 low (TX): {dbg_tx}"
        print(f"4. PTT TX,1 swap + T/R OK in {dt_tx_ms:.1f} ms (img={dbg_tx['img']} g28={dbg_tx['g28']})")

        # Split TX frequency, gain, mode, CW key checks
        assert_contains(send_cdc(ser, "TXFREQ,7074000"), "7074000", "TXFREQ")
        assert_contains(send_cdc(ser, "TXGAIN,64"), "TXGAIN,64", "TXGAIN")
        assert_contains(send_cdc(ser, "TXMODE,CW"), "TXMODE,CW", "TXMODE,CW")
        assert_contains(send_cdc(ser, "CWKEY,1"), "CWKEY,1", "CWKEY,1")
        assert_contains(send_cdc(ser, "CWKEY,0"), "CWKEY,0", "CWKEY,0")
        assert_contains(send_cdc(ser, "TXMODE,IQ"), "TXMODE,IQ", "TXMODE,IQ")
        assert_contains(send_cdc(ser, "TXFREQ,0"), "0", "TXFREQ reset")
        print("5. TX parameter CDC controls (TXFREQ/TXGAIN/TXMODE/CWKEY) OK")

        # Release PTT (TX,0)
        t1 = time.monotonic()
        tx0 = send_cdc(ser, "TX,0", timeout=3.0)
        dt_rx_ms = (time.monotonic() - t1) * 1000.0
        assert_contains(tx0, "TX,0", "TX,0")
        dbg_rx = parse_debug(send_cdc(ser, "DEBUG"))
        assert dbg_rx.get("img") == "RX", f"Expected RX image restored: {dbg_rx}"
        assert dbg_rx.get("tx") == "0", f"Expected tx=0 restored: {dbg_rx}"
        assert dbg_rx.get("g28") == "1", f"Expected T/R GPIO 28 high (RX): {dbg_rx}"
        print(f"6. PTT TX,0 swap back to RX OK in {dt_rx_ms:.1f} ms")

        # Watchdog timeout test
        assert_contains(send_cdc(ser, "TXTIMEOUT,300"), "TXTIMEOUT,300", "TXTIMEOUT")
        assert_contains(send_cdc(ser, "TX,1", timeout=3.0), "TX,1", "Watchdog TX,1")
        time.sleep(0.55)
        dbg_wd = parse_debug(send_cdc(ser, "DEBUG"))
        assert dbg_wd.get("tx") == "0", f"Watchdog failed to drop TX: {dbg_wd}"
        assert dbg_wd.get("img") == "RX", f"Watchdog failed to restore RX FPGA: {dbg_wd}"
        assert dbg_wd.get("g28") == "1", f"Watchdog failed to release T/R: {dbg_wd}"
        assert_contains(send_cdc(ser, "TXTIMEOUT,180000"), "TXTIMEOUT,180000", "Restore timeout")
        print("7. TX watchdog auto-release OK")

        # Stress cycle check
        for idx in range(args.cycles):
            assert_contains(send_cdc(ser, "TX,1", timeout=3.0), "TX,1", f"Cycle {idx} TX,1")
            assert_contains(send_cdc(ser, "TX,0", timeout=3.0), "TX,0", f"Cycle {idx} TX,0")
        print(f"8. Completed {args.cycles} half-duplex RX/TX swap cycles cleanly")

    print("PASS: Stage 2 PTT / CRAM swap / safety verification passed")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Stage 2 half-duplex PTT and CRAM swap hardware test")
    parser.add_argument("--port", help="CDC serial port (e.g. /dev/ttyACM0)")
    parser.add_argument("--cycles", type=int, default=5, help="Number of RX/TX stress cycles")
    args = parser.parse_args()
    return run_test(args)


if __name__ == "__main__":
    raise SystemExit(main())
