#!/usr/bin/env python3

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from awg_protocol import (  # noqa: E402
    CLOCK_HZ,
    frequency_to_fcw,
    make_u32_frame,
    parse_status,
    status_has_ready_fpga,
    validate_amplitude,
)


class AwgProtocolTests(unittest.TestCase):
    def test_one_mhz_fcw(self):
        fcw = frequency_to_fcw(1_000_000)
        self.assertEqual(fcw, 0x08555555)

    def test_frequency_limits(self):
        self.assertEqual(frequency_to_fcw(0), 0)
        with self.assertRaises(ValueError):
            frequency_to_fcw(-1)
        with self.assertRaises(ValueError):
            frequency_to_fcw(15_360_001)

    def test_amplitude_limits(self):
        self.assertEqual(validate_amplitude(0), 0)
        self.assertEqual(validate_amplitude(255), 255)
        with self.assertRaises(ValueError):
            validate_amplitude(-1)
        with self.assertRaises(ValueError):
            validate_amplitude(256)

    def test_little_endian_frame(self):
        frame = make_u32_frame(0x01, 0x08555555)
        self.assertEqual(frame, bytes.fromhex("d5 01 01 04 55 55 55 08"))

    def test_status_parser(self):
        state = parse_status("AWG ready\nfreq=1000000\nwave=2\namp=192\nout=1\ntest=3\nOK")
        self.assertEqual(state.frequency_hz, 1_000_000)
        self.assertEqual(state.waveform, "triangle")
        self.assertEqual(state.amplitude, 192)
        self.assertTrue(state.output_enabled)
        self.assertEqual(state.test_mode, "preset")

    def test_status_has_ready_fpga(self):
        self.assertTrue(status_has_ready_fpga("fpga=1\nout=0\nOK\r\n"))
        self.assertFalse(status_has_ready_fpga("fpga=0\nout=0\nOK\r\n"))
        self.assertFalse(status_has_ready_fpga("out=0\nOK\r\n"))


if __name__ == "__main__":
    unittest.main()
