# Quisk Configuration (`quisk_conf_ddc.py`)

This directory contains the [Quisk](https://james.ahlstrom.name/quisk/) hardware configuration file (`quisk_conf_ddc.py`) for operating the **Pico Dev-iCE** DDC/DUC SDR transceiver (`VER,DDC SDR 0.3`) in full-duplex (`FDX`, default) or half-duplex (`RX`/`TX`) mode.

## Running Quisk

Ensure the RP2040 is flashed with `firmware/build/ddc_sdr.uf2` (with `ddc_sdr_rx.bin`, `ddc_sdr_tx.bin`, and `ddc_sdr_fdx.bin` embedded) and your user has serial/audio access (`firmware/tools/99-ddc-sdr.rules` + `dialout` / `audio` groups), then launch:

```bash
quisk -c quisk/quisk_conf_ddc.py
```

*(You can also point a Quisk radio profile's `Hardware` / config file path to `quisk/quisk_conf_ddc.py`.)*

## How `quisk_conf_ddc.py` Works

- **USB Audio (16-bit `S16_LE` full-duplex):** Configures `name_of_sound_capt`, `name_of_sound_play`, and `name_of_mic_play` to `"alsa:DDC SDR 2026 (hw:D2026,0)"` (default `sample_rate = 48000`; `96000` is also supported in full-duplex) with I/Q transmit channels `mic_play_chan_I = 0` and `mic_play_chan_Q = 1`.
- **CDC Port Discovery (`open`):** Scans `pyserial` ports for VID:PID `1209:b1c0` (falling back to `/dev/ttyACM0..2`), sends `\x03\x04` to resync the CLI (`SDR ready`), verifies `VER`, `XTAL`, and `MODE == DDC`, sets `RATE,48000`, and forces `TX,0` (RX safe state).
- **Tuning (`ChangeFrequency`):** Clamps frequency to `0..30,000,000 Hz` and sends `FREQ,<hz>` while receiving or `TXFREQ,<hz>` while keyed (`self._ptt`). In `FDX` mode, `TXFREQ,0` keeps the TX NCO coherent with RX `FREQ` for PureSignal operation.
- **PTT (`OnButtonPTT`):** Sends `TX,1` or `TX,0`, updates `self._ptt`, and shows `"DDC: TX active"` / `"DDC: RX ready"` in Quisk's status bar via `HeartBeat()`.
- **Clean Exit (`close`):** Forces `TX,0` before closing the CDC port.

## Limitations & Troubleshooting

- **Supported Sample Rates (`48000` / `96000`):** With 16-bit (`S16_LE`) stereo I/Q (`388 B/ms` per direction at 96 kHz), USB 1.1 Full-Speed supports full-duplex operation at both `48000` and `96000` Hz (edit `sample_rate` in `quisk_conf_ddc.py` if you want 96 kHz span).
- **PTT Behavior (`FDX` vs. Half-Duplex `RX`/`TX`):** With default `FDX` (`ddc_sdr_fdx.bin`), `TX,1`/`TX,0` completes in **~2–4 ms** without reloading CRAM, and RX continues streaming TX RF leakage across the shared `GPIO 28` T/R switch (usable for PureSignal calibration). If you switch manually to `FPGA,LOAD,RX`, PTT reloads `~104 KB` into CRAM (~994 ms) and emits zeros on capture during TX.
- **ALSA Device Busy / Card Name:** If PipeWire/PulseAudio claims `DDC SDR 2026` or the ALSA card index differs, inspect `aplay -l` / `arecord -l` and update `name_of_sound_*` (or disable the card in `pavucontrol` so Quisk gets exclusive `hw:D2026,0` access).
