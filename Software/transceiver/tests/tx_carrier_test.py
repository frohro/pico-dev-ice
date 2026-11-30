#!/usr/bin/env python3
"""
Continuous CW beacon test for the Pico Dev-iCE HF SDR Transceiver.
Sends "de KL7NA -- test" repeatedly at 14.050 MHz using TXMODE,CW + CWKEY,1/0
until stopped with ENTER or Ctrl+C.
"""

import argparse
import sys
import threading
import time
import serial
from serial.tools import list_ports

MORSE_TABLE = {
    "A": ".-",    "B": "-...",  "C": "-.-.",  "D": "-..",   "E": ".",
    "F": "..-.",  "G": "--.",   "H": "....",  "I": "..",    "J": ".---",
    "K": "-.-",   "L": ".-..",  "M": "--",    "N": "-.",    "O": "---",
    "P": ".--.",  "Q": "--.-",  "R": ".-.",   "S": "...",   "T": "-",
    "U": "..-",   "V": "...-",  "W": ".--",   "X": "-..-",  "Y": "-.--",
    "Z": "--..",
    "0": "-----", "1": ".----", "2": "..---", "3": "...--", "4": "....-",
    "5": ".....", "6": "-....", "7": "--...", "8": "---..", "9": "----.",
    "-": "-....-", "/": "-..-.", ".": ".-.-.-", ",": "--..--", "?": "..--..",
    "=": "-...-",
}


def find_default_port() -> str:
    for p in list_ports.comports():
        if "ttyACM" in p.device or "CDC" in (p.description or ""):
            return p.device
    return "/dev/ttyACM0"


def send_cmd(ser: serial.Serial, cmd: str) -> list[str]:
    ser.reset_input_buffer()
    ser.write((cmd + "\r\n").encode("ascii"))
    ser.flush()

    lines = []
    deadline = time.monotonic() + 3.0  # >994 ms to allow half-duplex CRAM swap on TX,1/TX,0
    while time.monotonic() < deadline:
        raw = ser.readline()
        if not raw:
            continue
        line = raw.decode("ascii", errors="replace").strip()
        if not line:
            continue
        if line == "OK":
            return lines
        if line == "ERR" or line.startswith("ERROR"):
            raise RuntimeError(f"Command '{cmd}' failed: {line}")
        lines.append(line)
    raise TimeoutError(f"Timed out waiting for OK on '{cmd}' (got: {lines})")


def wait_until(target_t: float, stop_event: threading.Event) -> bool:
    """Sleep until target_t unless stop_event is triggered. Returns True if time elapsed."""
    remaining = target_t - time.monotonic()
    if remaining > 0:
        return not stop_event.wait(remaining)
    return not stop_event.is_set()


def start_enter_watcher(stop_event: threading.Event) -> None:
    if not sys.stdin.isatty():
        return

    def _watch():
        try:
            input()
            stop_event.set()
        except EOFError:
            pass

    t = threading.Thread(target=_watch, daemon=True)
    t.start()


def send_cw_loop(
    ser: serial.Serial,
    message: str,
    wpm: float,
    stop_event: threading.Event,
) -> None:
    dit = 1.2 / wpm  # Standard PARIS timing: 1 dit = 1.2 / WPM seconds
    words = message.upper().split()
    if not words:
        raise ValueError("CW message is empty.")

    while not stop_event.is_set():
        for w_idx, word in enumerate(words):
            for c_idx, ch in enumerate(word):
                if stop_event.is_set():
                    return
                pattern = MORSE_TABLE.get(ch)
                if not pattern:
                    continue

                sys.stdout.write(ch)
                sys.stdout.flush()

                for e_idx, elem in enumerate(pattern):
                    if stop_event.is_set():
                        return

                    down_dur = dit if elem == "." else 3.0 * dit
                    t_start = time.monotonic()
                    send_cmd(ser, "CWKEY,1")
                    if not wait_until(t_start + down_dur, stop_event):
                        return

                    # Determine key-up gap after this element:
                    # 1 dit intra-character, 3 dits inter-character, 7 dits inter-word
                    is_last_elem = e_idx == len(pattern) - 1
                    is_last_char = c_idx == len(word) - 1
                    if not is_last_elem:
                        gap_dur = 1.0 * dit
                    elif not is_last_char:
                        gap_dur = 3.0 * dit
                    else:
                        gap_dur = 7.0 * dit

                    t_up = time.monotonic()
                    send_cmd(ser, "CWKEY,0")
                    if not wait_until(t_up + gap_dur, stop_event):
                        return

            if w_idx < len(words) - 1:
                sys.stdout.write(" ")
            else:
                sys.stdout.write("  |  ")
            sys.stdout.flush()


def main():
    parser = argparse.ArgumentParser(description="Send continuous CW text on the Pico Dev-iCE SDR.")
    parser.add_argument("--port", default=None, help="CDC serial port (default: auto-detect ttyACM)")
    parser.add_argument("--freq", type=int, default=14_050_000, help="TX frequency in Hz (default: 14050000)")
    parser.add_argument("--gain", type=int, default=128, help="TXGAIN 0..255 (default: 128)")
    parser.add_argument("--wpm", type=float, default=18.0, help="CW speed in WPM (default: 18)")
    parser.add_argument(
        "--message",
        default="de KL7NA -- test",
        help='CW text to loop (default: "de KL7NA -- test")',
    )
    args = parser.parse_args()

    if not (1 <= args.freq <= 30_000_000):
        sys.exit("Frequency must be between 1 and 30000000 Hz.")
    if not (0 <= args.gain <= 255):
        sys.exit("TXGAIN must be between 0 and 255.")
    if args.wpm <= 0:
        sys.exit("WPM must be positive.")

    port = args.port or find_default_port()
    print(f"Opening {port} at 115200 baud (keeping DTR high)...")

    ser = serial.Serial()
    ser.port = port
    ser.baudrate = 115200
    ser.timeout = 1.0
    ser.dtr = True  # Dropping DTR unkeys TX in firmware
    ser.open()

    tx_active = False
    timeout_disabled = False
    stop_event = threading.Event()

    try:
        print("VER:        ", send_cmd(ser, "VER"))
        print("FPGA,STATUS:", send_cmd(ser, "FPGA,STATUS"))
        ref_state = send_cmd(ser, "REF")
        print("REF:        ", ref_state)
        if any("1" in line.split(",")[-1] for line in ref_state):
            raise RuntimeError("REF,1 (GPIO 26) is active; TX is interlocked off.")

        send_cmd(ser, f"FREQ,{args.freq}")
        send_cmd(ser, "TXFREQ,0")
        send_cmd(ser, f"TXGAIN,{args.gain}")
        send_cmd(ser, "TXMODE,CW")
        send_cmd(ser, "CWKEY,0")
        send_cmd(ser, "TXTIMEOUT,0")  # Disable 180 s TX watchdog while running test
        timeout_disabled = True

        print(f"Keying PTT at {args.freq / 1e6:.6f} MHz (TXGAIN={args.gain}, {args.wpm:.1f} WPM)...")
        send_cmd(ser, "TX,1")
        tx_active = True

        for line in send_cmd(ser, "DEBUG"):
            print("DEBUG:      ", line)

        print(f'\nSending "{args.message}" continuously. Press ENTER or Ctrl+C to stop...\n')
        start_enter_watcher(stop_event)
        send_cw_loop(ser, args.message, args.wpm, stop_event)

    except KeyboardInterrupt:
        stop_event.set()
        print("\nCtrl+C received, stopping...")
    finally:
        print()
        try:
            if tx_active:
                send_cmd(ser, "CWKEY,0")
                send_cmd(ser, "TX,0")
                print("Transmitter unkeyed (CWKEY,0 / TX,0).")
            if timeout_disabled:
                send_cmd(ser, "TXTIMEOUT,180000")  # Restore 3-minute safety watchdog
        except Exception as exc:
            print(f"Cleanup warning: {exc}", file=sys.stderr)
        ser.close()


if __name__ == "__main__":
    main()
