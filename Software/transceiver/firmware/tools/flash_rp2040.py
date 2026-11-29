#!/usr/bin/env python3
"""Headless RP2040 UF2 flasher for SSH / remote hosts without BOOTSEL button access.

Puts the running Dev-iCE / DDC SDR firmware into RP2040 USB ROM BOOTSEL mode
using either the CDC `BOOTSEL` command or a 1200-bps serial line-coding touch,
then flashes the built `.uf2` via USB-enabled `picotool` or `RPI-RP2` mass storage.

Usage:
    python3 firmware/tools/flash_rp2040.py [firmware/build/ddc_sdr.uf2] [--port /dev/ttyACM0] [--sudo]
"""

from __future__ import annotations

import argparse
import glob
import os
import pathlib
import shutil
import subprocess
import tempfile
import sys
import time

try:
    import serial
    import serial.tools.list_ports
except ImportError:
    serial = None  # type: ignore[assignment]

DDC_VID = 0x1209
DDC_PID = 0xB1C0
RP2040_BOOT_VID = "2e8a"
RP2040_BOOT_PID = "0003"


def find_ddc_port(requested: str | None) -> str | None:
    if requested:
        return requested
    if serial is not None:
        for port in serial.tools.list_ports.comports():
            if port.vid == DDC_VID and port.pid == DDC_PID:
                return port.device
    for pattern in ("/dev/serial/by-id/*DDC*", "/dev/serial/by-id/*pico*", "/dev/ttyACM*"):
        matches = sorted(glob.glob(pattern))
        if matches:
            return matches[0]
    return None


def bootsel_device_present() -> bool:
    for usb_dir in glob.glob("/sys/bus/usb/devices/*"):
        vid_path = os.path.join(usb_dir, "idVendor")
        pid_path = os.path.join(usb_dir, "idProduct")
        if os.path.isfile(vid_path) and os.path.isfile(pid_path):
            try:
                vid = pathlib.Path(vid_path).read_text(encoding="ascii").strip().lower()
                pid = pathlib.Path(pid_path).read_text(encoding="ascii").strip().lower()
                if vid == RP2040_BOOT_VID and pid == RP2040_BOOT_PID:
                    return True
            except OSError:
                pass
    return False


def trigger_bootsel(port: str) -> None:
    # Method 1: CDC `BOOTSEL` command (instant in both DDC SDR 0.2 and 0.3)
    if serial is not None:
        try:
            with serial.Serial(port, 115200, timeout=0.5) as ser:
                ser.write(b"BOOTSEL\r\n")
                ser.flush()
                time.sleep(0.15)
        except Exception:
            pass

    if bootsel_device_present():
        return

    # Method 2: 1200-bps line-coding reboot signal (also supported by both firmwares)
    if serial is not None:
        try:
            with serial.Serial(port, 1200, timeout=0.2) as ser:
                ser.dtr = False
                time.sleep(0.1)
        except Exception:
            pass
    else:
        subprocess.run(
            ["stty", "-F", port, "1200"],
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )


def picotool_supports_usb(picotool_bin: str) -> bool:
    res = subprocess.run([picotool_bin, "help", "load"], text=True, capture_output=True)
    return res.returncode == 0 and "without USB support" not in (res.stdout + res.stderr)


def find_picotool(repo_root: pathlib.Path, explicit: str | None) -> str | None:
    if explicit:
        return explicit if os.path.isfile(explicit) and picotool_supports_usb(explicit) else None
    candidates = [
        shutil.which("picotool"),
        str(repo_root / "firmware" / "build" / "_deps" / "picotool" / "picotool"),
        str(pathlib.Path.home() / ".pico-sdk" / "picotool" / "2.1.1" / "picotool" / "picotool"),
    ]
    candidates.extend(
        sorted(glob.glob(str(pathlib.Path.home() / ".pico-sdk" / "picotool" / "*" / "picotool" / "picotool")))
    )
    for c in candidates:
        if c and os.path.isfile(c) and os.access(c, os.X_OK) and picotool_supports_usb(c):
            return c
    return None


def find_rpi_rp2_mount() -> pathlib.Path | None:
    try:
        mounts = pathlib.Path("/proc/mounts").read_text(encoding="utf-8", errors="replace")
        for line in mounts.splitlines():
            parts = line.split()
            if len(parts) >= 2:
                mnt = pathlib.Path(parts[1].replace("\\040", " "))
                if (mnt / "INFO_UF2.TXT").is_file():
                    return mnt
    except OSError:
        pass
    for base in (f"/media/{os.environ.get('USER', '')}", "/media", "/mnt", f"/run/media/{os.environ.get('USER', '')}"):
        candidate = pathlib.Path(base) / "RPI-RP2"
        if (candidate / "INFO_UF2.TXT").is_file():
            return candidate
    return None


def find_rpi_rp2_block_dev() -> pathlib.Path | None:
    by_label = pathlib.Path("/dev/disk/by-label/RPI-RP2")
    if by_label.exists():
        return by_label
    for match in sorted(glob.glob("/dev/disk/by-id/usb-RPI_RP2*-part1")):
        p = pathlib.Path(match)
        if p.exists():
            return p
    return None


def flash_via_mass_storage(uf2_path: pathlib.Path, use_sudo: bool, timeout: float = 10.0) -> tuple[bool, str]:
    last_err = ""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        mnt = find_rpi_rp2_mount()
        if mnt is not None:
            shutil.copyfile(uf2_path, mnt / uf2_path.name)
            return True, ""

        blk = find_rpi_rp2_block_dev()
        if blk is not None:
            if shutil.which("udisksctl") and not use_sudo:
                res = subprocess.run(
                    ["udisksctl", "mount", "-b", str(blk), "--no-user-interaction"],
                    text=True,
                    capture_output=True,
                )
                if res.returncode == 0:
                    mnt = find_rpi_rp2_mount()
                    if mnt is not None:
                        shutil.copyfile(uf2_path, mnt / uf2_path.name)
                        return True, ""
                else:
                    last_err = (res.stderr or res.stdout).strip()

            if use_sudo:
                with tempfile.TemporaryDirectory(prefix="rpi_rp2_") as tmp_mnt:
                    uid = str(os.getuid())
                    gid = str(os.getgid())
                    rc_m = subprocess.run(
                        ["sudo", "mount", "-o", f"uid={uid},gid={gid}", str(blk), tmp_mnt]
                    ).returncode
                    if rc_m == 0:
                        try:
                            shutil.copyfile(uf2_path, pathlib.Path(tmp_mnt) / uf2_path.name)
                            subprocess.run(["sync"], check=False)
                        finally:
                            subprocess.run(["sudo", "umount", tmp_mnt], check=False)
                        return True, ""
                    last_err = f"sudo mount {blk} failed (exit {rc_m})"
                    break
        time.sleep(0.25)

    if not last_err and find_rpi_rp2_block_dev() is None:
        last_err = "RP2040 BOOTSEL block device (/dev/disk/by-label/RPI-RP2) not detected."
    return False, last_err


def main() -> int:
    repo_root = pathlib.Path(__file__).resolve().parents[2]
    default_uf2 = repo_root / "firmware" / "build" / "ddc_sdr.uf2"

    parser = argparse.ArgumentParser(description="Remotely flash Dev-iCE RP2040 without physical BOOTSEL button")
    parser.add_argument("uf2", nargs="?", type=pathlib.Path, default=default_uf2)
    parser.add_argument("--port", help="CDC serial port (auto-detected by VID:PID 1209:b1c0)")
    parser.add_argument("--picotool", help="Explicit path to USB-enabled picotool binary")
    parser.add_argument("--sudo", action="store_true", help="Use sudo for picotool or mounting RPI-RP2 over SSH")
    args = parser.parse_args()

    if not args.uf2.is_file():
        print(f"ERROR: UF2 file not found: {args.uf2}", file=sys.stderr)
        return 2

    if not bootsel_device_present():
        port = find_ddc_port(args.port)
        if not port:
            print("ERROR: Neither BOOTSEL (2e8a:0003) nor DDC SDR CDC port found.", file=sys.stderr)
            return 1
        print(f"Sending BOOTSEL reboot to {port}...")
        trigger_bootsel(port)
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline and not bootsel_device_present():
            time.sleep(0.2)
        if not bootsel_device_present():
            print("ERROR: RP2040 did not enter BOOTSEL mode (2e8a:0003).", file=sys.stderr)
            return 1

    print("RP2040 BOOTSEL device detected (2e8a:0003).")
    flashed = False
    picotool = find_picotool(repo_root, args.picotool)
    if picotool:
        cmd = (["sudo"] if args.sudo else []) + [picotool, "load", "-v", "-x", str(args.uf2)]
        print("Flashing via picotool:", " ".join(cmd))
        rc = subprocess.run(cmd).returncode
        if rc == 0:
            flashed = True
        else:
            print("picotool failed; trying RPI-RP2 mass-storage fallback...")
    else:
        print("No USB-capable picotool found; flashing via RPI-RP2 mass storage...")

    if not flashed:
        ok, err = flash_via_mass_storage(args.uf2, use_sudo=args.sudo)
        if not ok:
            print(f"ERROR: {err or 'Could not mount RPI-RP2.'}", file=sys.stderr)
            print(
                "Run with --sudo over SSH:\n"
                f"  python3 firmware/tools/flash_rp2040.py --sudo {args.uf2}",
                file=sys.stderr,
            )
            return 1

    deadline = time.monotonic() + 10.0
    new_port = None
    while time.monotonic() < deadline:
        new_port = find_ddc_port(args.port)
        if new_port and os.path.exists(new_port):
            break
        time.sleep(0.25)

    if new_port and serial is not None:
        time.sleep(0.4)
        try:
            with serial.Serial(new_port, 115200, timeout=1.0) as ser:
                ser.write(b"VER\r\nFPGA,STATUS\r\n")
                ser.flush()
                time.sleep(0.2)
                reply = ser.read(ser.in_waiting or 128).decode("ascii", errors="replace").strip()
                print(f"Re-enumerated at {new_port}:\n{reply}")
        except Exception as exc:
            print(f"Flashed! Port {new_port} came back (status query skipped: {exc})")
    else:
        print(f"Flashed {args.uf2} successfully.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
