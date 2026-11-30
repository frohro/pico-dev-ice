"""AWG CDC protocol constants and validation helpers."""

from dataclasses import dataclass

CLOCK_HZ = 30_720_000
SYNC_BYTE = 0xD5
PROTOCOL_VERSION = 0x01

CMD_SET_FREQUENCY = 0x01
CMD_SET_WAVEFORM = 0x10
CMD_SET_AMPLITUDE = 0x11
CMD_SET_OUTPUT = 0x12
CMD_RESET_PHASE = 0x13
CMD_SET_TEST_MODE = 0x14

WAVEFORMS = {"sine": 0, "square": 1, "triangle": 2, "sawtooth": 3}
TEST_MODES = {"preset": 3, "ramp": 1, "midscale": 0, "fixed": 2}


@dataclass(frozen=True)
class AwgState:
    waveform: str = "sine"
    frequency_hz: int = 1000
    amplitude: int = 255
    output_enabled: bool = False
    test_mode: str = "preset"


def frequency_to_fcw(frequency_hz: int) -> int:
    if not 0 <= frequency_hz <= 15_360_000:
        raise ValueError("frequency must be in the range 0..15360000 Hz")
    return (frequency_hz * (1 << 32) + CLOCK_HZ // 2) // CLOCK_HZ & 0xFFFFFFFF


def validate_amplitude(amplitude: int) -> int:
    if not 0 <= amplitude <= 255:
        raise ValueError("amplitude must be in the range 0..255")
    return amplitude


def make_u32_frame(command: int, value: int) -> bytes:
    value &= 0xFFFFFFFF
    return bytes((SYNC_BYTE, PROTOCOL_VERSION, command, 4,
                  value & 0xFF, (value >> 8) & 0xFF,
                  (value >> 16) & 0xFF, (value >> 24) & 0xFF))


def parse_status(reply: str) -> AwgState:
    fields = {}
    for line in reply.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key.strip()] = value.strip()

    waveform_id = int(fields.get("wave", "0"))
    waveform = next((name for name, value in WAVEFORMS.items() if value == waveform_id), "sine")
    test_id = int(fields.get("test", "3"))
    test_mode = next((name for name, value in TEST_MODES.items() if value == test_id), "preset")

    return AwgState(
        waveform=waveform,
        frequency_hz=int(fields.get("freq", "1000")),
        amplitude=int(fields.get("amp", "255")),
        output_enabled=fields.get("out", "0") == "1",
        test_mode=test_mode,
    )


def status_has_ready_fpga(reply: str) -> bool:
    for line in reply.splitlines():
        key, separator, value = line.partition("=")
        if separator and key.strip() == "fpga":
            return value.strip() == "1"
    return False
