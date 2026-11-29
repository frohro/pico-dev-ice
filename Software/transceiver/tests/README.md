# Dev-iCE Transceiver Verification Suite

Staged test plan from zero hardware up to live HF SSB/CW transmission:

## Stage 0: Offline DSP & Protocol Checks (No Hardware Required)
```bash
python3 tests/test_offline_dsp_vectors.py
./gateware/build_gateware.sh sim
./gateware/build_gateware.sh synth
```

## Step 1: Build Gateware & Flash Unified RP2040 Firmware (Required Before Stage 1–3)
Legacy `DDC SDR 0.2` firmware lacks USB Audio playback (`OUT`) and `i2s_tx.pio`, so flash `ddc_sdr.uf2` first (works remotely over SSH without touching the BOOTSEL button):
```bash
./gateware/build_gateware.sh synth
cp gateware/build/ddc_sdr_tx.bin firmware/bitstreams/ddc_sdr_tx.bin
cp gateware/build/ddc_sdr_fdx.bin firmware/bitstreams/ddc_sdr_fdx.bin
(cd firmware && ./build.sh)
python3 firmware/tools/flash_rp2040.py firmware/build/ddc_sdr.uf2
```

## Stage 1: USB Audio -> RP2040 PIO -> FPGA I2S Loopback
Verifies bit-exact 16-bit (`S16_LE`, MSB-aligned in 32-bit Left-Justified-with-Philips-channel-order I2S slots: `WS=0` I, `WS=1` Q) full-duplex TX+RX streaming and UAC1 Async Feedback rate tracking at both 48 kHz and 96 kHz:
```bash
python3 tests/test_stage1_i2s_loopback.py --rate 48000 --dfu gateware/build/i2s_tx_loopback.bin
python3 tests/test_stage1_i2s_loopback.py --rate 96000 --dfu gateware/build/i2s_tx_loopback.bin
```

## Stage 2: Half-Duplex PTT, T/R Pin, & Dual-Bitstream CRAM Swap
Restore the stored RX FPGA bitstream (after Stage 1 DFU) or re-run `flash_rp2040.py`, then verify RX/TX FPGA bitstream swapping, GPIO 28 T/R timing, `REF,1` safety interlock, and TX watchdog timeout:
```bash
python3 tests/test_stage2_ptt_cdc.py
```

## Stage 3: Live RF Verification (Use >=30 dB Attenuation Into Test Receiver / TinySA)
```bash
python3 tests/test_stage3_rf_signals.py tone --freq 7074000 --gain 16
python3 tests/test_stage3_rf_signals.py cw   --freq 7030000 --gain 16 --cycles 4
python3 tests/test_stage3_rf_signals.py iq   --freq 7074000 --tone 1500 --sideband usb --gain 16
python3 tests/test_stage3_rf_signals.py iq   --freq 7074000 --tone 1500 --sideband lsb --gain 16
python3 tests/test_stage3_rf_signals.py iq   --freq 7074000 --tone 1500 --sideband usb --gain 16 --rate 96000
```

## Full-Duplex / PureSignal Test (`ddc_sdr_fdx.bin`)
Verifies `FPGA,LOAD,FDX`, fast no-swap PTT (`TX,1`/`TX,0` keeping `img=FDX`), safety guards, and simultaneous 48 kHz or 96 kHz TX playback + RX capture with shared NCO (`TXFREQ,0`) to measure T/R RF leakage and sideband suppression:
```bash
python3 tests/test_full_duplex.py --rate 48000 --freq 7074000 --tone 1500 --gain 32 --pga 0
python3 tests/test_full_duplex.py --rate 96000 --freq 7074000 --tone 1500 --gain 32 --pga 0
```
