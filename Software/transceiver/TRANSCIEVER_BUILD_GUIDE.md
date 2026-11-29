# Pico Dev-iCE Half-Duplex Transceiver Build & Bring-Up Guide

## Architecture Summary
- **Half-duplex dynamic FPGA configuration (`STORED` dual-image)**:
  - RX loads `firmware/bitstreams/ddc_sdr_rx.bin` (existing verified DDC receiver, untouched RX DSP behavior).
  - Keying PTT (`TX,1`) via Quisk or CDC loads `firmware/bitstreams/ddc_sdr_tx.bin` (compact 16-bit time-multiplexed half-band FIR $\rightarrow$ 3-stage CIC interpolator $\rightarrow$ quadrature upconverter $v(t)=\text{Re}[(I+jQ)e^{j2\pi f_c t}]$) into iCE40UP5K CRAM (~10–25 ms transition), then asserts `GPIO 28 = 0` (`TR_N`) and enables DAC output.
  - Unkeying (`TX,0`) clamps the DAC to midscale (`0x80`), releases `GPIO 28 = 1`, and restores `ddc_sdr_rx.bin`.
- **I2S & USB UAC1**:
  - FPGA remains I2S clock master (`BCK` on GPIO 15, `WS` on GPIO 16 at `64 * Fs` for both 48 kHz and 96 kHz).
  - Left-Justified framing with Philips channel order (`WS=0` = `I`, `WS=1` = `Q`).
  - TinyUSB UAC1 full-duplex with Asynchronous Playback Feedback IN endpoint (`EPNUM_AUDIO_FB`, 10.14 rate feedback) driven by RP2040 DMA word counts against the FPGA crystal.

## Building Gateware & Firmware
```bash
# 1. Simulate and synthesize all TX / test gateware
./gateware/build_gateware.sh sim
./gateware/build_gateware.sh synth
cp gateware/build/ddc_sdr_tx.bin firmware/bitstreams/ddc_sdr_tx.bin

# 2. Build unified RP2040 firmware (embeds both ddc_sdr_rx.bin and ddc_sdr_tx.bin)
cd firmware
./build.sh
```
Flash `firmware/build/ddc_sdr.uf2` to the RP2040 cleanly over SSH (no physical `BOOTSEL` button needed—the running firmware supports both the CDC `BOOTSEL` command and 1200-bps touch):
```bash
# Optional one-time udev setup on the remote host (adds DFU + RP2040 BOOTSEL permissions):
sudo cp firmware/tools/99-ddc-sdr.rules /etc/udev/rules.d/ && sudo udevadm control --reload-rules && sudo udevadm trigger

# Enter BOOTSEL remotely, flash ddc_sdr.uf2, and verify CDC re-enumeration:
python3 firmware/tools/flash_rp2040.py
```
Then run Quisk with `quisk/quisk_conf_ddc.py` (or the Stage 1–3 tests in `tests/`).
