# Pico Dev-iCE HF SDR Transceiver (Half-Duplex & Full-Duplex / PureSignal)

A complete hardware/gateware/firmware/host software implementation turning the **Pico Dev-iCE** (Raspberry Pi **RP2040** + Lattice **iCE40UP5K-SG48**) into a USB-connected **HF Direct Digital Conversion / Direct Digital Upconversion (DDC/DUC) SDR transceiver** covering **0–30 MHz**, supporting both **full-duplex simultaneous RX+TX (`ddc_sdr_fdx.bin`)** for **PureSignal** / split operation and classic **half-duplex RX/TX (`ddc_sdr_rx.bin` + `ddc_sdr_tx.bin`)**.

---

## System Architecture Overview

The transceiver implements a classic software-defined quadrature architecture clocked from a single **30.720 MHz** FPGA master oscillator:

- **Receive (DDC):** RF $\rightarrow$ MS9280 8-bit 30.72 MSPS ADC $\rightarrow$ iCE40UP5K DDC (`ddc_sdr_fdx.bin` or `ddc_sdr_rx.bin`) $\rightarrow$ I2S (`[31:16]` 16-bit I/Q) $\rightarrow$ RP2040 PIO/DMA $\rightarrow$ 16-bit USB Audio Class 1 (UAC1) Capture $\rightarrow$ Quisk / SDR host.
- **Transmit (DUC):** Quisk / host baseband I/Q $\rightarrow$ 16-bit USB UAC1 Playback (with asynchronous rate feedback) $\rightarrow$ RP2040 PIO/DMA $\rightarrow$ I2S (`[31:16]` 16-bit I/Q) $\rightarrow$ iCE40UP5K DUC (`ddc_sdr_fdx.bin` or `ddc_sdr_tx.bin`) $\rightarrow$ MS9708 8-bit 30.72 MSPS DAC $\rightarrow$ RF upconversion:
  $$v(t) = \operatorname{Re}\!\left[(I(t) + j Q(t))\,e^{j 2\pi f_c t}\right] = I(t)\cos(2\pi f_c t) - Q(t)\sin(2\pi f_c t)$$

Three stored FPGA bitstreams are embedded inside the unified RP2040 flash image (`ddc_sdr.uf2`):
- **Full-Duplex Mode (`FPGA,FDX` — default when built with `ddc_sdr_fdx.bin`):** Both DDC RX and DUC TX run simultaneously inside the iCE40UP5K (`79%` LCs, `7/8` `SB_MAC16`, `5/30` EBRs). PTT (`TX,1` / `TX,0`) switches only `GPIO 28` and DAC gating in **~2–4 ms** without reloading FPGA CRAM or interrupting USB audio. When `TXFREQ,0` (PureSignal default), TX and RX wire-share the exact same NCO phase accumulator for zero-drift cycle-coherent predistortion feedback; when `TXFREQ,<hz>` differs, TX uses an independent split NCO (`0x07`).
- **Half-Duplex Mode (`FPGA,LOAD,RX`):** Switches between dedicated `ddc_sdr_rx.bin` and `ddc_sdr_tx.bin` bitstreams on PTT via break-before-make CRAM swap (~994 ms).

### Repository Structure

```text
transceiver/
├── README.md                     # This file (system architecture, setup, operation, limits)
├── TRANSCIEVER_BUILD_GUIDE.md    # Condensed bring-up checklist
├── firmware/                     # RP2040 C/PIO firmware, USB descriptors, flashing tools
│   ├── README.md                 # Detailed RP2040 firmware, USB UAC1, PIO, DMA, & CDC docs
│   ├── main.c                    # USB audio/CDC/DFU orchestration, PTT sequencer, AGC, DMA
│   ├── usb_descriptors.c         # Composite USB config (CDC + UAC1 Duplex + Async FB + DFU)
│   ├── tusb_config.h             # TinyUSB buffer & endpoint sizing (CONFIG_TOTAL_LEN = 396)
│   ├── ddc_protocol.h            # Shared 8-byte SPI framing, opcodes, FCW math, TX modes
│   ├── agc_control.h             # ADC overload (OTR) step-attenuator & 2 s decay state machine
│   ├── i2s_rx.pio / i2s_tx.pio   # RP2040 PIO I2S slave receiver & transmitter
│   ├── CMakeLists.txt / build.sh # Pico-SDK / pico-ice-sdk build system
│   ├── bitstreams/               # Stored FPGA bitstreams embedded into ddc_sdr.uf2
│   │   ├── ddc_sdr_rx.bin        # Prebuilt verified DDC RX FPGA image
│   │   ├── ddc_sdr_tx.bin        # Built DUC TX FPGA image (copied from gateware/build/)
│   │   └── ddc_sdr_fdx.bin       # Full-duplex DDC RX + DUC TX FPGA image
│   └── tools/
│       ├── bin2header.py         # Converts .bin FPGA bitstreams to C header arrays
│       ├── dfu_fpga.py           # Uploads temporary bitstreams to iCE40 CRAM via USB DFU
│       ├── flash_rp2040.py       # Headless SSH UF2 flasher (no physical BOOTSEL button)
│       └── 99-ddc-sdr.rules      # Linux udev permissions for DFU, CDC, and BOOTSEL
├── gateware/                     # iCE40UP5K SystemVerilog gateware & golden DSP model
│   ├── README.md                 # Detailed FPGA DSP, I2S timing, SPI CDC, & synthesis docs
│   ├── build_gateware.sh         # Icarus Verilog simulation & Yosys/nextpnr/icepack synth
│   ├── common/                   # Shared I2S master/slave, SPI parser, NCO, PCF pinout
│   ├── stage1_loopback/          # Stage 1 bit-exact I2S TX->RX loopback gateware & TB
│   ├── stage3_tx_tone/           # Stage 3 standalone DAC NCO tone bring-up gateware & TB
│   ├── stage3_ddc_tx/            # Full DUC SSB/CW/TONE transmitter & Python golden model
│   └── full_duplex/              # Simultaneous DDC RX + DUC TX gateware & PureSignal TB
├── quisk/
│   ├── README.md
│   └── quisk_conf_ddc.py         # Quisk hardware module for FDX / half-duplex RX + TX + split
└── tests/                        # Staged verification suite (Stages 0–3 + Full-Duplex)
    ├── README.md
    ├── test_offline_dsp_vectors.py
    ├── test_stage1_i2s_loopback.py
    ├── test_stage2_ptt_cdc.py
    ├── test_stage3_rf_signals.py
    └── test_full_duplex.py
```

---

## Hardware Interface & Pin Mapping

| Function | RP2040 GPIO | iCE40UP5K Pin | Direction / Notes |
| --- | --- | --- | --- |
| Master Clock (`30.720 MHz`) | — | Pin 37 (`GBIN`) | Shared crystal/oscillator clock domain for ADC, DAC, DSP, I2S |
| I2S Bit Clock (`i2s_bck`) | `GPIO 15` | Pin 12 | FPGA Master $\rightarrow$ RP2040 PIO (`3.072 MHz` @ 48k, `6.144 MHz` @ 96k) |
| I2S Word Select (`i2s_ws`) | `GPIO 16` | Pin 9 | FPGA Master $\rightarrow$ RP2040 PIO (`WS=0` I, `WS=1` Q; Left-Justified timing) |
| I2S RX Data (`i2s_rx_data`) | `GPIO 14` | Pin 11 | FPGA $\rightarrow$ RP2040 (`i2s_rx.pio`), 32-bit I2S slots carrying 16-bit I/Q in `[31:16]` |
| I2S TX Data (`i2s_tx_data`) | `GPIO 13` | Pin 10 | RP2040 (`i2s_tx.pio`) $\rightarrow$ FPGA, 32-bit I2S slots carrying 16-bit I/Q in `[31:16]` |
| SPI0 Control / CRAM Bus | `pico_dev_ice` SPI0 | Pins 14, 15, 16, 17 | Shared between boot CRAM loading (`ice_cram`) & `10 MHz` runtime SPI |
| FPGA Config (`CRESET_B` / `CDONE`) | `GPIO 22` / `GPIO 21` | Dedicated | Hardware reset & configuration status |
| ADC Overload IRQ (`fpga_int`) | `GPIO 0` | Pin 13 | Rising-edge OTR trigger for RX AGC (tied `0` in TX mode) |
| RX PGA Attenuator (`4-bit`) | `GPIO 8..11` | — | Stepped `0x0 -> 0x1 -> 0x3 -> 0xF` on OTR; 2 s quiet decay |
| T/R Antenna Switch (`DDC_TR_PIN`) | `GPIO 28` | — | `1` = Receive (fail-safe idle), `0` = Transmit |
| VNA Reference Mux (`DDC_REF_PIN`) | `GPIO 26` | — | `0` = RF RX/TX path, `1` = VNA reference (interlocks TX off) |
| ADC Bus (`MS9280`, 8-bit) | — | Pins 23, 25–28, 31–36 | Used in `ddc_sdr_rx.bin`; `adc_clk` tied `0` in TX image |
| DAC Bus (`MS9708`, 8-bit) | — | Pins 2–4, 6, 44–48 | Offset binary (`0x80` idle midscale), DDR `dac_clk` |

---

## Half-Duplex Operational Flow

### Receive State (`TX,0`)
1. `ddc_sdr_rx.bin` runs inside the iCE40UP5K (`img=RX`), `GPIO 28 = 1` (RX antenna path), and `GPIO 26 = 0` (RF input).
2. The FPGA drives `i2s_bck`/`i2s_ws` and streams demodulated baseband I/Q samples to `i2s_rx.pio`, where the top 16 bits (`S16_LE`) are packed for USB Audio.
3. RP2040 DMA alternates `audio_buffer_a` / `audio_buffer_b` and feeds the TinyUSB UAC1 Capture IN FIFO (`0x81`).
4. `handle_fpga_interrupt()` and `agc_task()` monitor `GPIO 0` (`fpga_int`) and adjust the 4-bit PGA (`GPIO 8..11`).

### Keying & Unkeying PTT (`TX,1` / `TX,0`)
`ptt_set()` in `firmware/main.c` enforces a strict break-before-make sequence:
- **Key (`TX,1`):**
  1. Rejects transmit (`ERROR,TX rejected`) if the FPGA is not ready, DFU update is in progress, or `REF,1` (`GPIO 26` high) is active.
  2. Stops I2S PIO/DMA and runtime SPI, swaps `ddc_sdr_tx.bin` into iCE40 CRAM (~994 ms total transition), and re-initializes runtime SPI.
  3. Sends sample rate (`RATE`), TX carrier FCW (`TXFREQ` if non-zero, else RX `FREQ`), `TXGAIN`, and `TXMODE` with `tx_enable=0` so the DAC holds `0x80` midscale.
  4. Starts I2S RX & TX state machines (TX image outputs `0` on `i2s_rx_data` so ALSA capture never stalls), sleeps 2 ms, pulls `GPIO 28 = 0` (T/R switch to TX), and asserts `tx_enable=1` to modulate the DAC.
  5. Arms the TX safety watchdog (`TXTIMEOUT`, default `180000 ms` = 3 minutes).
- **Unkey (`TX,0` or watchdog / USB suspend / CDC DTR drop):**
  1. Sends `tx_enable=0` over SPI so the DAC immediately clamps to `0x80`.
  2. Waits 2 ms for RF decay, returns `GPIO 28 = 1` (RX antenna), and clears `ptt_active`.
  3. Reloads `ddc_sdr_rx.bin` into CRAM, restores `RATE`, `FREQ`, AGC PGA code, and restarts I2S RX/TX.

---

## Building from Source

### 1. Prerequisites
- **FPGA toolchain:** `yosys`, `nextpnr-ice40`, `fpga-icestorm` (`icepack`), `iverilog` / `vvp`
- **RP2040 toolchain:** `cmake`, `arm-none-eabi-gcc` / `newlib`, `pico-sdk`, `pico-ice-sdk` (with `tinyuf2` submodule), `tinyusb` (`>= 0.21.0` with `AUDIO_FEEDBACK_METHOD_FIFO_COUNT`)
- **Host runtime / test tools:** Python 3, `pyserial`, `dfu-util`, `alsa-utils` (`arecord`/`aplay`), `quisk`

### 2. Simulate & Synthesize Gateware
```bash
./gateware/build_gateware.sh sim
./gateware/build_gateware.sh synth
cp gateware/build/ddc_sdr_tx.bin firmware/bitstreams/ddc_sdr_tx.bin
cp gateware/build/ddc_sdr_fdx.bin firmware/bitstreams/ddc_sdr_fdx.bin
```

### 3. Build Unified RP2040 Firmware
The firmware embeds `ddc_sdr_rx.bin`, `ddc_sdr_tx.bin`, and `ddc_sdr_fdx.bin` via `bin2header.py` (`FPGA_DEFAULT_IMAGE=FDX` when `ddc_sdr_fdx.bin` is present, or override with `FPGA_DEFAULT_IMAGE=RX ./build.sh`):
```bash
cd firmware
./build.sh
```
This produces `firmware/build/ddc_sdr.uf2`.

### 4. Linux udev Permissions & Headless Flashing (Works Over SSH)
Install the udev rules once on the hardware host so `dfu-util`, CDC serial, and RP2040 `BOOTSEL` work cleanly:
```bash
sudo cp firmware/tools/99-ddc-sdr.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger
```
Flash without physical access to the RP2040 `BOOTSEL` button (`flash_rp2040.py` sends `BOOTSEL` over CDC or touches 1200 bps, then flashes via USB `picotool` or mounts `/dev/disk/by-label/RPI-RP2`):
```bash
python3 firmware/tools/flash_rp2040.py firmware/build/ddc_sdr.uf2
# Or over SSH where polkit/udisksctl blocks non-console mounts:
python3 firmware/tools/flash_rp2040.py --sudo firmware/build/ddc_sdr.uf2
```

---

## Running the Transceiver

### Running with Quisk
Point Quisk to `quisk/quisk_conf_ddc.py` (or select it as your radio configuration file):
```bash
quisk -c quisk/quisk_conf_ddc.py
```
Key settings in `quisk/quisk_conf_ddc.py`:
- **Audio devices:** `name_of_sound_capt`, `name_of_sound_play`, and `name_of_mic_play` are all mapped to `"alsa:DDC SDR 2026 (hw:D2026,0)"` at `sample_rate = 48000` (`mic_play_chan_I = 0`, `mic_play_chan_Q = 1`).
- **Tuning (`ChangeFrequency`):** Sends `FREQ,<hz>` in RX and `TXFREQ,<hz>` while keyed (`0`–`30,000,000 Hz`).
- **PTT (`OnButtonPTT`):** Sends `TX,1` / `TX,0` and updates Quisk's status bar (`DDC: TX active` / `DDC: RX ready`).
- **Teardown (`close`):** Forces `TX,0` before closing the serial port.

### CDC Control Protocol (`115200` baud, `\r\n` terminated)
All commands respond with a payload line (optional) followed by `OK\r\n`, or `ERROR,<reason>\r\n` / `ERR\r\n`.

| Command | Description |
| --- | --- |
| `VER`, `MODE`, `XTAL` | Reports `VER,DDC SDR 0.3`, `MODE,DDC`, `XTAL,30720000` |
| `FREQ,<hz>` / `FREQ` | Sets/queries RX NCO frequency (`1..30000000` Hz); also updates TX if `TXFREQ=0` |
| `TXFREQ,<hz>` / `TXFREQ` | Sets/queries split TX frequency (`0` = PureSignal coherent RX `FREQ` tracking) |
| `TX,<0\|1>` / `TX` | Keys/unkeys PTT (~2 ms no-swap gate + `GPIO 28` in `FDX`; ~1 s CRAM swap in `RX`/`TX`) |
| `TXMODE,<IQ\|CW\|TONE>` | Selects DUC modulator: `IQ` (USB/LSB from USB audio), `CW` (keyed), `TONE` (NCO CW carrier) |
| `CWKEY,<0\|1>` | Keys/unkeys shaped CW carrier (2.55 ms ramp) while in `TXMODE,CW` |
| `TXGAIN,<0..255>` / `TXGAIN` | Sets 8-bit TX output scale (`255` = max) |
| `TXTIMEOUT,<ms>` | Sets TX watchdog auto-release timeout (`180000` ms default, `0` disables) |
| `RATE,<48000\|96000>` | Sets I2S/FPGA sample rate (both 48 kHz and 96 kHz support full-duplex 16-bit I/Q) |
| `REF,<0\|1>` / `REF` | Controls `GPIO 26` VNA mux (`REF,1` forces TX rejection) |
| `PGA,<0..15>` / `PGA` | Manual 4-bit RX attenuator code (`0` = max gain) |
| `FPGA,STATUS` / `FPGA,LOAD,<RX\|TX\|FDX>` | Queries active CRAM image (`RX`/`TX`/`FDX`/`DFU`) or forces stored bitstream load |
| `DFU,PREPARE` / `DFU,CANCEL` / `DFU,STATUS` | Stops I2S/SPI and prepares CRAM for `dfu-util` (`firmware/tools/dfu_fpga.py`) |
| `DEBUG` | Prints `ready`, `img`, `cap_alt`, `play_alt`, `tx`, `tx_mode`, `tx_gain`, `freq`, `txfreq`, `tx_cnt`, `tx_uf`, GPIOs `13..16,28,26` |
| `BOOTSEL` / `RESET,BOOTSEL` | Unkeys TX and reboots RP2040 into USB ROM BOOTSEL (`2e8a:0003`) |

---

## Staged Verification Suite

Run in order from offline checks to live RF emission (see `tests/README.md` for full flags):

```bash
# Stage 0: Offline Python golden DSP + protocol checks & gateware Icarus Verilog sims
python3 tests/test_offline_dsp_vectors.py
./gateware/build_gateware.sh sim

# Stage 1: Bit-exact USB Audio OUT -> RP2040 PIO -> FPGA I2S loopback -> USB Audio IN (48 & 96 kHz)
python3 tests/test_stage1_i2s_loopback.py --rate 48000 --dfu gateware/build/i2s_tx_loopback.bin
python3 tests/test_stage1_i2s_loopback.py --rate 96000 --dfu gateware/build/i2s_tx_loopback.bin

# Stage 2: Restore stored RX image, test REF interlock, RX/TX CRAM swap, CDC TX params, watchdog
python3 tests/test_stage2_ptt_cdc.py

# Stage 3: Live RF output into >=30 dB attenuator + TinySA / spectrum analyzer / test RX
python3 tests/test_stage3_rf_signals.py tone --freq 7074000 --gain 16
python3 tests/test_stage3_rf_signals.py cw   --freq 7030000 --gain 16 --cycles 4
python3 tests/test_stage3_rf_signals.py iq   --freq 7074000 --tone 1500 --sideband usb --gain 16
python3 tests/test_stage3_rf_signals.py iq   --freq 7074000 --tone 1500 --sideband lsb --gain 16
python3 tests/test_stage3_rf_signals.py iq   --freq 7074000 --tone 1500 --sideband usb --gain 16 --rate 96000

# Full-Duplex / PureSignal RF-to-RX leakage & phase coherence check (48 kHz or 96 kHz)
python3 tests/test_full_duplex.py --rate 48000 --freq 7074000 --tone 1500 --gain 32 --pga 0
python3 tests/test_full_duplex.py --rate 96000 --freq 7074000 --tone 1500 --gain 32 --pga 0
```

---

## System Limitations & Known Constraints

1. **Full-Duplex (`FDX`) vs. Half-Duplex (`RX`/`TX`) Switching:**
   - In **`FDX` mode** (`ddc_sdr_fdx.bin`, default), both RX and TX DSP live in CRAM simultaneously, so PTT switching (`TX,1`/`TX,0`) takes **~2–4 ms** (relay/T-R settling + SPI gate) with uninterrupted USB audio. Because the board shares a single `GPIO 28` T/R switch, the RX ADC samples TX RF leakage across the T/R switch during `TX,1`, enabling **PureSignal** feedback experiments; adjust `PGA,<code>` if TX leakage saturates or is too weak.
   - In **half-duplex `RX`/`TX` mode** (`FPGA,LOAD,RX`), keying/unkeying reloads `~104 KB` into iCE40 CRAM (~994 ms per swap).
2. **USB 1.1 Full-Speed Bandwidth (16-Bit I/Q at 48 kHz & 96 kHz Full-Duplex):**
   The RP2040 USB controller is **USB 1.1 Full-Speed (12 Mbps)**, not USB 2.0 High-Speed. Using **16-bit (`S16_LE`) stereo I/Q** (`4 B/frame` instead of 24-bit `6 B/frame`) keeps both sample rates comfortably within the USB 1.1 periodic budget:
   - At **48 kHz**, capture + playback require `196 + 196 = 392 B/ms` (~3.14 Mbps payload).
   - At **96 kHz**, capture + playback require `388 + 388 = 776 B/ms` (~6.21 Mbps payload, well below the ~10.8 Mbps USB 1.1 90% periodic limit), enabling **full-duplex 96 kHz** RX+TX streaming and PureSignal operation.
3. **RF Frequency & Dynamic Range Bounds:**
   - Sample clock is **30.720 MHz** (first Nyquist zone `0–15.36 MHz`; firmware permits `1 Hz–30.000 MHz` for second-Nyquist operation up to 10 m with external analog bandpass filtering).
   - TX uses the **8-bit** MS9708 DAC (`30.72 MSPS`) and an **8-bit, 256-entry** NCO cosine/sine LUT (`nco.sv`), setting an inherent quantization and phase-truncation spur floor (~48–50 dB theoretical 8-bit dynamic range, >66 dB opposite-sideband suppression in the digital FDX/DUC paths prior to converter quantization).
4. **Hardware Safety Guards:**
   - Asserting `REF,1` (`GPIO 26 = 1`) blocks `TX,1` so VNA calibration never keys the transmitter.
   - Dropping USB CDC DTR, suspending USB, or exceeding `TXTIMEOUT` (`180 s` default) automatically drops TX and returns `GPIO 28 = 1` (and restores `ddc_sdr_rx.bin` if in half-duplex mode).
   - In `FDX` mode, `fpga_int` (ADC OTR auto-attenuation) is masked while `tx_enable=1` so AGC does not step the RX PGA mid-PureSignal calibration.
