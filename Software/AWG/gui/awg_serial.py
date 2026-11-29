"""CDC serial transport for the Pico-Dev-iCE AWG firmware."""

from __future__ import annotations

import time

try:
    import serial
    import serial.tools.list_ports
except ImportError:  # pragma: no cover - GUI reports this at runtime
    serial = None

VID = 0x1209
PID = 0xB1C0


class AwgSerial:
    def __init__(self, port: str | None = None, timeout: float = 2.0) -> None:
        self.port = port
        self.timeout = timeout
        self.ser = None

    @staticmethod
    def find_port() -> str | None:
        if serial is None:
            raise RuntimeError("pyserial is required; install with pip install pyserial")
        for info in serial.tools.list_ports.comports():
            if (info.vid, info.pid) == (VID, PID):
                return info.device
        return None

    def open(self) -> None:
        if serial is None:
            raise RuntimeError("pyserial is required; install with pip install pyserial")
        port = self.port or self.find_port()
        if not port:
            raise RuntimeError("Pico-Dev-iCE AWG not found")
        self.ser = serial.Serial(port, 115200, timeout=0.2)
        self.ser.write(b"\x03\x04")
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            line = self.ser.readline().decode(errors="replace").strip()
            if line == "AWG ready":
                break
        self.ser.reset_input_buffer()

    def close(self) -> None:
        if self.ser:
            try:
                self.send("OUTPUT,0")
            except Exception:
                pass
            self.ser.close()
            self.ser = None

    def send(self, command: str, timeout: float | None = None) -> str:
        if not self.ser:
            raise RuntimeError("AWG serial port is not open")
        timeout = timeout or self.timeout
        self.ser.reset_input_buffer()
        self.ser.write((command.strip() + "\r\n").encode("ascii"))
        self.ser.flush()

        deadline = time.monotonic() + timeout
        chunks: list[str] = []
        while time.monotonic() < deadline:
            waiting = self.ser.in_waiting
            data = self.ser.read(waiting or 1)
            if data:
                chunk = data.decode("ascii", errors="replace")
                chunks.append(chunk)
                reply = "".join(chunks)
                if "\nOK\r\n" in reply or reply.endswith("OK\r\n") or "ERROR," in reply:
                    return reply
        raise TimeoutError("Timeout waiting for CDC reply to " + command)
