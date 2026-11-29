#!/usr/bin/env python3
"""Offline verification suite (stdlib-only) for Dev-iCE DUC TX gateware & protocol."""

from __future__ import annotations

import ast
import math
import os
import re
import sys
import unittest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.join(REPO_ROOT, "gateware", "stage3_ddc_tx"))

import tx_duc_model as duc  # noqa: E402


class TestDucDsp(unittest.TestCase):
    def test_fir_polyphase_dc_unity(self) -> None:
        h = duc.COEFFS_Q2_14
        even_sum = h[0] + 2 * (h[2] + h[4] + h[6] + h[8])
        odd_sum = 2 * (h[1] + h[3] + h[5] + h[7] + h[9])
        self.assertEqual(even_sum, 16384)
        self.assertEqual(odd_sum, 16384)

    def test_fir_plus_cic3_passband_flatness_and_stopband(self) -> None:
        h = duc.COEFFS_Q2_14
        taps = [h[i] / 32768.0 for i in range(9, 0, -1)] + [h[0] / 32768.0] + [
            h[i] / 32768.0 for i in range(1, 10)
        ]

        def combined_mag_db(f_over_fs: float) -> float:
            omega = math.pi * f_over_fs
            re = sum(c * math.cos(omega * (k - 9)) for k, c in enumerate(taps))
            im = sum(c * math.sin(omega * (k - 9)) for k, c in enumerate(taps))
            fir_mag = math.hypot(re, im)
            if abs(omega) < 1e-12:
                cic_mag = 1.0
            else:
                x = math.pi * f_over_fs / 2.0
                cic_mag = abs(math.sin(x) / x) ** 3
            return 20.0 * math.log10(max(fir_mag * cic_mag, 1e-12))

        dc_db = combined_mag_db(0.0)
        self.assertAlmostEqual(dc_db, 0.0, places=6)

        passband_pts = [combined_mag_db(0.35 * i / 35.0) for i in range(1, 36)]
        self.assertLessEqual(max(abs(v) for v in passband_pts), 0.08)

        stopband_pts = [combined_mag_db(0.65 + 0.35 * i / 35.0) for i in range(36)]
        self.assertLess(max(stopband_pts), -48.0)

    def _run_sideband_check(self, rate: int, lsb: bool) -> float:
        fc = 7_074_000
        f_bb = 1500.0
        n_bb = 96 if rate == 48_000 else 192
        scale = int(0.85 * ((1 << 23) - 1))
        iq = []
        sign = -1.0 if lsb else 1.0
        for n in range(n_bb):
            ang = 2.0 * math.pi * f_bb * n / rate
            iq.append((int(scale * math.cos(ang)), int(sign * scale * math.sin(ang))))

        model = duc.TxDucModel(sample_rate=rate, carrier_hz=fc, tx_gain=255)
        dac = model.run_dac_samples(iq)
        self.assertEqual(len(dac), n_bb * (duc.CLOCK_HZ // rate))
        tail = dac[len(dac) // 3 :]

        p_usb = duc.dft_tone_db(tail, fc + f_bb)
        p_lsb = duc.dft_tone_db(tail, fc - f_bb)
        if lsb:
            supp = p_lsb - p_usb
            self.assertGreater(p_lsb, -6.0)
        else:
            supp = p_usb - p_lsb
            self.assertGreater(p_usb, -6.0)
        self.assertGreater(supp, 45.0)
        return p_lsb if lsb else p_usb

    def test_usb_and_lsb_48khz_and_96khz_parity(self) -> None:
        p48_usb = self._run_sideband_check(48_000, lsb=False)
        p48_lsb = self._run_sideband_check(48_000, lsb=True)
        p96_usb = self._run_sideband_check(96_000, lsb=False)
        p96_lsb = self._run_sideband_check(96_000, lsb=True)
        self.assertLess(abs(p48_usb - p96_usb), 0.2)
        self.assertLess(abs(p48_lsb - p96_lsb), 0.2)

    def test_idle_clamp_tone_and_cw_ramp(self) -> None:
        idle = duc.TxDucModel(tx_enable=False, tx_gain=255)
        dac_idle = idle.run_dac_samples([(5_000_000, -5_000_000)] * 8)
        self.assertEqual(set(dac_idle), {0x80})

        tone = duc.TxDucModel(carrier_hz=7_000_000, tx_mode=2, tx_enable=True, tx_gain=255)
        dac_tone = tone.run_dac_samples([(0, 0)] * 24)
        self.assertGreater(duc.dft_tone_db(dac_tone, 7_000_000), -2.0)

        cw = duc.TxDucModel(carrier_hz=7_000_000, tx_mode=1, tx_enable=True, cw_key=False)
        self.assertEqual(set(cw.run_dac_samples([(0, 0)] * 8)), {0x80})
        cw.cw_key = True
        dac_down = cw.run_dac_samples([(0, 0)] * 160)
        head_span = max(abs(b - 128) for b in dac_down[:1000])
        tail_span = max(abs(b - 128) for b in dac_down[-4096:])
        self.assertLess(head_span, 20)
        self.assertGreater(tail_span, 100)


class TestFirmwareGatewareConsistency(unittest.TestCase):
    def test_uac1_config_total_len(self) -> None:
        cfg_path = os.path.join(REPO_ROOT, "firmware", "tusb_config.h")
        desc_path = os.path.join(REPO_ROOT, "firmware", "usb_descriptors.c")
        with open(cfg_path, "r", encoding="utf-8") as fh:
            cfg = fh.read()
        with open(desc_path, "r", encoding="utf-8") as fh:
            desc = fh.read()

        m = re.search(r"#define\s+CONFIG_TOTAL_LEN\s+(\d+)", cfg)
        self.assertIsNotNone(m)
        config_total_len = int(m.group(1))

        tud_config_desc_len = 9
        tud_cdc_desc_len = 66
        tud_dfu_desc_len = 18
        audio_cs_ac_len = 12 + 13 + 9 + 12 + 13 + 9
        audio_cap_alt_len = 9 + 7 + 11 + 9 + 7
        audio_play_alt_len = 9 + 7 + 11 + 9 + 7 + 9
        audio_block_len = (
            8 + 9 + 10 + audio_cs_ac_len + 9 + 2 * audio_cap_alt_len + 9 + 2 * audio_play_alt_len
        )
        expected_total = tud_config_desc_len + tud_cdc_desc_len + audio_block_len + tud_dfu_desc_len

        self.assertEqual(expected_total, 396)
        self.assertEqual(config_total_len, expected_total)
        self.assertIn("TUD_AUDIO10_DESC_STD_AS_ISO_SYNC_EP(EPNUM_AUDIO_FB, 0x04)", desc)
        self.assertIn("CFG_TUD_AUDIO_ENABLE_FEEDBACK_EP 1", cfg)
        self.assertIn("CFG_TUD_AUDIO_FUNC_1_EP_IN_SZ_MAX 388", cfg)
        self.assertIn("CFG_TUD_AUDIO_FUNC_1_EP_OUT_SZ_MAX 388", cfg)
        self.assertIn("CFG_TUD_AUDIO_FUNC_1_EP_IN_SW_BUF_SZ 3104", cfg)
        self.assertIn("CFG_TUD_AUDIO_FUNC_1_EP_OUT_SW_BUF_SZ 3104", cfg)
        self.assertEqual(desc.count("11, TUSB_DESC_CS_INTERFACE, 0x02, 0x01, 2, 2, 16, 1"), 4)
        self.assertEqual(desc.count("196, 0x01,"), 2)
        self.assertEqual(desc.count("388, 0x01,"), 2)

    def test_spi_protocol_opcode_parity(self) -> None:
        hdr_path = os.path.join(REPO_ROOT, "firmware", "ddc_protocol.h")
        sv_path = os.path.join(REPO_ROOT, "gateware", "common", "spi_cmd_parser.sv")
        with open(hdr_path, "r", encoding="utf-8") as fh:
            hdr = fh.read()
        with open(sv_path, "r", encoding="utf-8") as fh:
            sv = fh.read()

        self.assertIn("DDC_FPGA_CMD_SET_TX_CTRL = 0x05", hdr)
        self.assertIn("DDC_FPGA_CMD_SET_TX_GAIN = 0x06", hdr)
        self.assertIn("DDC_FPGA_CMD_SET_TX_FREQUENCY = 0x07", hdr)
        self.assertIn("CMD_SET_TX_CTRL = 8'h05", sv)
        self.assertIn("CMD_SET_TX_GAIN = 8'h06", sv)
        self.assertIn("CMD_SET_TX_FREQUENCY = 8'h07", sv)

    def test_python_ast_validity(self) -> None:
        for root, dirs, files in os.walk(REPO_ROOT):
            dirs[:] = [d for d in dirs if d not in ("node_modules", ".git", "dist", "build")]
            for name in files:
                if name.endswith(".py"):
                    path = os.path.join(root, name)
                    with open(path, "r", encoding="utf-8") as fh:
                        ast.parse(fh.read(), filename=path)


if __name__ == "__main__":
    unittest.main(verbosity=2)
