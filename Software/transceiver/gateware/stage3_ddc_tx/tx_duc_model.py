#!/usr/bin/env python3
"""Bit-exact Python golden DSP model for the Dev-iCE Stage 3 DUC TX gateware.

Models:
  1. tx_fir_interpolator.sv  (19-tap symmetric Q2.14 2x interpolating CIC-compensating FIR)
  2. tx_cic_interpolator.sv  (3-stage dual-rate CIC interpolator, R=320 or R=160, 5/4 gain)
  3. nco.sv                  (32-bit phase accumulator + 256-entry 8-bit sin/cos LUT)
  4. tx_upconverter.sv       (I*cos - Q*sin quadrature mixer, TX_GAIN, offset-binary DAC)

All arithmetic matches the SystemVerilog widths, slices, rounding, and saturation.
"""

from __future__ import annotations

import math
import os
from typing import Iterable, List, Tuple


COEFFS_Q2_14 = [18070, 10770, -987, -3714, 176, 1582, -29, -613, -3, 167]
CLOCK_HZ = 30_720_000


def _sign_extend(val: int, bits: int) -> int:
    mask = (1 << bits) - 1
    val &= mask
    sign_bit = 1 << (bits - 1)
    if val & sign_bit:
        val -= 1 << bits
    return val


def _sat_signed(val: int, bits: int) -> int:
    hi = (1 << (bits - 1)) - 1
    lo = -(1 << (bits - 1))
    if val > hi:
        return hi
    if val < lo:
        return lo
    return val


def load_nco_roms(common_dir: str | None = None) -> Tuple[List[int], List[int]]:
    if common_dir is None:
        common_dir = os.path.abspath(
            os.path.join(os.path.dirname(__file__), "..", "common")
        )
    sin_path = os.path.join(common_dir, "nco_sine.mem")
    cos_path = os.path.join(common_dir, "nco_cosine.mem")

    def _read_mem(path: str) -> List[int]:
        values: List[int] = []
        with open(path, "r", encoding="utf-8") as fh:
            for raw in fh:
                token = raw.split("//", 1)[0].strip()
                if token:
                    values.append(_sign_extend(int(token, 16), 8))
        if len(values) != 256:
            raise ValueError(f"Expected 256 entries in {path}, got {len(values)}")
        return values

    return _read_mem(sin_path), _read_mem(cos_path)


def frequency_to_fcw(freq_hz: int, clock_hz: int = CLOCK_HZ) -> int:
    return ((freq_hz << 32) + clock_hz // 2) // clock_hz & 0xFFFFFFFF


class TxFirInterpolatorModel:
    """Bit-exact model of shared 16-bit tx_fir_interpolator.sv."""

    def __init__(self) -> None:
        self.d = [0] * 10

    @staticmethod
    def _round_24_to_16(sample_s24: int) -> int:
        x = _sat_signed(int(sample_s24), 24)
        rnd = x + 128
        return _sat_signed(rnd >> 8, 16)

    @staticmethod
    def _half_sum16(a: int, b: int) -> int:
        return (a + b) >> 1

    def step_sample(self, sample_s24: int) -> Tuple[int, int]:
        x = self._round_24_to_16(sample_s24)
        self.d = [x] + self.d[:-1]
        d = self.d

        acc_even = (
            (d[5] >> 1) * COEFFS_Q2_14[0]
            + self._half_sum16(d[4], d[6]) * COEFFS_Q2_14[2]
            + self._half_sum16(d[3], d[7]) * COEFFS_Q2_14[4]
            + self._half_sum16(d[2], d[8]) * COEFFS_Q2_14[6]
            + self._half_sum16(d[1], d[9]) * COEFFS_Q2_14[8]
        )
        acc_odd = (
            self._half_sum16(d[4], d[5]) * COEFFS_Q2_14[1]
            + self._half_sum16(d[3], d[6]) * COEFFS_Q2_14[3]
            + self._half_sum16(d[2], d[7]) * COEFFS_Q2_14[5]
            + self._half_sum16(d[1], d[8]) * COEFFS_Q2_14[7]
            + self._half_sum16(d[0], d[9]) * COEFFS_Q2_14[9]
        )

        def _round_sat(acc: int) -> int:
            scaled = (acc + 4096) >> 13
            return _sat_signed(scaled, 16)

        return _round_sat(acc_even), _round_sat(acc_odd)

    def process(self, samples_s24: Iterable[int]) -> List[int]:
        out: List[int] = []
        for s in samples_s24:
            even, odd = self.step_sample(s)
            out.append(even)
            out.append(odd)
        return out


class TxCicInterpolatorModel:
    """Bit-exact model of compact 16->34-bit tx_cic_interpolator.sv (R=320 @ 48k, R=160 @ 96k)."""

    WIDTH = 34

    def __init__(self, rate_select: int = 0) -> None:
        self.rate_select = 1 if rate_select else 0
        self.r = 160 if self.rate_select else 320
        self.comb_d = [0, 0, 0]
        self.integ = [0, 0, 0]

    def step_2x_sample(self, x_s16: int) -> List[int]:
        x = _sign_extend(int(x_s16), 16)
        c1 = _sign_extend(x - self.comb_d[0], 17)
        self.comb_d[0] = x
        c2 = _sign_extend(c1 - self.comb_d[1], 18)
        self.comb_d[1] = c1
        c3 = _sign_extend(c2 - self.comb_d[2], 19)
        self.comb_d[2] = c2

        shift = 15 if self.rate_select else 17
        out: List[int] = []
        for idx in range(self.r):
            stuffed = c3 if idx == 0 else 0
            self.integ[0] = _sign_extend(self.integ[0] + stuffed, self.WIDTH)
            self.integ[1] = _sign_extend(self.integ[1] + self.integ[0], self.WIDTH)
            self.integ[2] = _sign_extend(self.integ[2] + self.integ[1], self.WIDTH)

            raw_slice = _sign_extend(self.integ[2] >> shift, 16)
            norm = raw_slice + (raw_slice >> 2)
            if norm > 32767:
                norm = 32767
            elif norm < -32768:
                norm = -32768
            out.append(norm)
        return out


class TxDucModel:
    """End-to-end 30.72 MSPS DUC model matching ddc_tx_top.sv."""

    def __init__(
        self,
        sample_rate: int = 48_000,
        carrier_hz: int = 7_074_000,
        tx_gain: int = 255,
        tx_mode: int = 0,
        tx_enable: bool = True,
        cw_key: bool = False,
        common_dir: str | None = None,
    ) -> None:
        if sample_rate not in (48_000, 96_000):
            raise ValueError("sample_rate must be 48000 or 96000")
        self.sample_rate = sample_rate
        self.rate_select = 1 if sample_rate == 96_000 else 0
        self.fcw = frequency_to_fcw(carrier_hz)
        self.tx_gain = tx_gain & 0xFF
        self.tx_mode = tx_mode & 0x03
        self.tx_enable = bool(tx_enable)
        self.cw_key = bool(cw_key)

        self.sin_rom, self.cos_rom = load_nco_roms(common_dir)
        self.phase_acc = 0

        self.fir_i = TxFirInterpolatorModel()
        self.fir_q = TxFirInterpolatorModel()
        self.cic_i = TxCicInterpolatorModel(self.rate_select)
        self.cic_q = TxCicInterpolatorModel(self.rate_select)

        self.cw_tick = 0
        self.cw_env = 0

    def _step_cw_env(self) -> int:
        if not self.tx_enable or self.tx_mode != 1:
            self.cw_tick = 0
            self.cw_env = 0
            return 0
        if self.cw_tick >= 306:
            self.cw_tick = 0
            if self.cw_key and self.cw_env < 255:
                self.cw_env += 1
            elif not self.cw_key and self.cw_env > 0:
                self.cw_env -= 1
        else:
            self.cw_tick += 1
        return self.cw_env

    def run_dac_samples(self, iq_samples_s24: Iterable[Tuple[int, int]]) -> List[int]:
        """Generate 30.72 MSPS 8-bit offset-binary DAC samples for baseband I/Q pairs."""
        dac_out: List[int] = []
        for i_s24, q_s24 in iq_samples_s24:
            fi_even, fi_odd = self.fir_i.step_sample(i_s24)
            fq_even, fq_odd = self.fir_q.step_sample(q_s24)
            cic_i_vec = self.cic_i.step_2x_sample(fi_even) + self.cic_i.step_2x_sample(fi_odd)
            cic_q_vec = self.cic_q.step_2x_sample(fq_even) + self.cic_q.step_2x_sample(fq_odd)

            for i_bb, q_bb in zip(cic_i_vec, cic_q_vec):
                env = self._step_cw_env()
                rf_active = self.tx_enable and ((self.tx_mode != 1) or (env != 0))
                idx = (self.phase_acc >> 24) & 0xFF
                nco_sin = self.sin_rom[idx]
                nco_cos = self.cos_rom[idx]
                self.phase_acc = (self.phase_acc + self.fcw) & 0xFFFFFFFF

                if self.tx_mode == 1:
                    i_val, q_val = env << 7, 0
                elif self.tx_mode == 2:
                    i_val, q_val = 32000, 0
                else:
                    i_val, q_val = i_bb, q_bb

                rf_sum = i_val * nco_cos - q_val * nco_sin
                rf_top = _sign_extend(rf_sum >> 8, 16)
                gain_prod = rf_top * self.tx_gain
                dac_round = (gain_prod + 16384) >> 15
                if dac_round > 127:
                    dac_round = 127
                elif dac_round < -127:
                    dac_round = -127
                dac_byte = ((dac_round ^ 0x80) & 0xFF) if rf_active else 0x80
                dac_out.append(dac_byte)
        return dac_out


def dft_tone_db(dac_bytes: List[int], freq_hz: float, clock_hz: float = CLOCK_HZ) -> float:
    """Measure DFT tone power at freq_hz in dBFS (relative to full-scale +/-127)."""
    n = len(dac_bytes)
    if n == 0:
        return -200.0
    re = 0.0
    im = 0.0
    w = 2.0 * math.pi * freq_hz / clock_hz
    for k, b in enumerate(dac_bytes):
        x = b - 128.0
        ang = w * k
        re += x * math.cos(ang)
        im -= x * math.sin(ang)
    amp = 2.0 * math.hypot(re, im) / n
    return 20.0 * math.log10(max(amp / 127.0, 1e-12))


def main() -> None:
    sample_rate = 48_000
    f_bb = 1500.0
    fc = 7_074_000
    n_bb = 96

    iq_usb = []
    scale = int(0.80 * ((1 << 23) - 1))
    for n in range(n_bb):
        ang = 2.0 * math.pi * f_bb * n / sample_rate
        iq_usb.append((int(scale * math.cos(ang)), int(scale * math.sin(ang))))

    model = TxDucModel(sample_rate=sample_rate, carrier_hz=fc, tx_gain=255)
    dac = model.run_dac_samples(iq_usb)
    tail = dac[len(dac) // 3 :]

    p_usb = dft_tone_db(tail, fc + f_bb)
    p_lsb = dft_tone_db(tail, fc - f_bb)
    print(f"USB tone (fc+{f_bb:.0f} Hz): {p_usb:.2f} dBFS")
    print(f"LSB image (fc-{f_bb:.0f} Hz): {p_lsb:.2f} dBFS")
    print(f"Sideband suppression: {p_usb - p_lsb:.2f} dB")


if __name__ == "__main__":
    main()
