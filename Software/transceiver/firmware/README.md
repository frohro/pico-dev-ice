# Dev-iCE RP2040 Unified Transceiver Firmware (`DDC SDR 0.3`)

This directory contains the C, PIO assembly, TinyUSB descriptors, host flashing/DFU utilities, and embedded FPGA bitstreams for the **Pico Dev-iCE** half-duplex HF transceiver running on the **RP2040**.

---

## Directory & File Inventory

| File | Purpose |
| --- | --- |
| `main.c` | Core firmware loop: USB UAC1 capture/playback + async feedback, ping-pong RX/TX DMA, PIO control, dynamic RX/TX iCE40 CRAM swap, break-before-make PTT sequencer, TX watchdog, RX AGC, and CDC CLI |
| `usb_descriptors.c` | Composite USB device configuration descriptor (`CDC` + `UAC1 Capture` + `UAC1 Async Playback + FB` + `DFU`) |
| `tusb_config.h` | TinyUSB endpoint/FIFO sizing (`CONFIG_TOTAL_LEN = 396`, `4656`-byte SW audio FIFOs, `1024`-byte CDC TX FIFO) |
| `ddc_protocol.h` | Shared RP2040 ↔ FPGA 8-byte SPI framing (`0xD5` sync, opcodes `0x01..0x07`), 32-bit FCW math, TX mode & PGA step helpers |
| `agc_control.h` | RX ADC overload (`OTR`) stepped PGA attenuator (`0x0 -> 0x1 -> 0x3 -> 0xF`) and `2000 ms` quiet recovery timer |
| `i2s_rx.pio` | RP2040 PIO0 SM0 program receiving 24-bit I/Q (`WS=0` I, `WS=1` Q) from FPGA (`GPIO 14/15/16`) |
| `i2s_tx.pio` | RP2040 PIO0 SM1 program transmitting 24-bit I/Q (`WS=0` I, `WS=1` Q) to FPGA (`GPIO 13/15/16`) |
| `CMakeLists.txt` / `build.sh` | CMake + `pico-sdk` + `pico-ice-sdk` + TinyUSB build scripts producing `build/ddc_sdr.uf2` |
| `bitstreams/ddc_sdr_rx.bin` | Prebuilt DDC receiver FPGA bitstream embedded when `FPGA_BOOT_MODE=STORED` |
| `bitstreams/ddc_sdr_tx.bin` | Synthesized DUC transmitter FPGA bitstream (`gateware/build/ddc_sdr_tx.bin`) |
| `bitstreams/ddc_sdr_fdx.bin` | Synthesized full-duplex DDC RX + DUC TX bitstream (`gateware/build/ddc_sdr_fdx.bin`) |
| `tools/bin2header.py` | Converts `.bin` FPGA bitstreams into C `uint8_t[]` headers during build |
| `tools/dfu_fpga.py` | Sends `DFU,PREPARE` over CDC and loads a temporary bitstream via `dfu-util` |
| `tools/flash_rp2040.py` | Headless SSH UF2 flasher (`BOOTSEL` CDC / 1200-bps touch $\rightarrow$ `picotool` or `RPI-RP2`) |
| `tools/99-ddc-sdr.rules` | Linux udev permissions for `1209:b1c0` (CDC/DFU) and `2e8a:0003` (RP2040 BOOTSEL) |

---

## Architecture Deep Dive

### 1. USB Composite Device & UAC1 Descriptors (`usb_descriptors.c`, `tusb_config.h`)

The firmware enumerates as VID:PID **`1209:b1c0`** (`Manufacturer: "WWU CPTR 480"`, `Product: "DDC SDR 2026"`) with 6 USB interfaces (`CONFIG_TOTAL_LEN = 396`, `_Static_assert`-checked at compile time):

| Interface | Function | Endpoints | Notes |
| --- | --- | --- | --- |
| `0`, `1` | USB CDC-ACM (`"SDR Control"`) | `0x83` (notif, 8 B), `0x04` (OUT, 64 B), `0x84` (IN, 64 B) | `115200` baud CLI; `1200` baud line-coding triggers `reset_usb_boot(0, 0)` |
| `2` | Audio Control (`UAC 1.0`) | — | Dual topology: Capture (`Mic 0x01 -> FU 0x02 -> USB 0x03`) & Playback (`USB 0x11 -> FU 0x12 -> Spk 0x13`) |
| `3` | AudioStreaming Capture | `0x81` (Isochronous Async IN) | Alt 0 idle; Alt 1 `48 kHz` S24_3LE stereo (`294 B`); Alt 2 `96 kHz` (`582 B`) |
| `4` | AudioStreaming Playback | `0x01` (Isochronous Async OUT), `0x82` (Feedback IN, `bInterval=4`) | Alt 0 idle; Alt 1 `48 kHz` (`294 B`); Alt 2 `96 kHz` (`582 B`) |
| `5` | DFU (`"iCE40 DFU (CRAM)"`) | Control EP0 | `DFU_ATTR_CAN_DOWNLOAD`, `256 B` transfer size |

**Asynchronous Clock Locking:** The FPGA crystal (`30.720 MHz`) is not phase-locked to the USB host SOF (`1 kHz`). Playback uses `AUDIO_FEEDBACK_METHOD_FIFO_COUNT` via `tud_audio_feedback_params_cb()` so TinyUSB reports the exact FIFO-derived sample rate on `EP 0x82` (`10.14` UAC1 format), preventing buffer drift over long transmissions.

**USB 1.1 Full-Speed Bandwidth Constraint:**
- At **48 kHz** (`294 B/ms` IN + `294 B/ms` OUT = `588 B/ms`), full-duplex audio runs comfortably within the 12 Mbps Full-Speed frame.
- At **96 kHz**, a single direction (`582 B/ms`) works in half-duplex (`arecord` alone or `aplay` alone), but simultaneous 96 kHz capture + playback (`1164 B/ms` + USB framing/bit-stuffing $\approx 11.5\text{ Mbps}$) exceeds the 90% (`10.8 Mbps`) USB 1.1 periodic transfer budget (`tud_audio_set_itf_cb` permits matching rates, but the host xHCI scheduler rejects the second stream with `-ENOSPC`).

---

### 2. PIO I2S Engine (`i2s_rx.pio`, `i2s_tx.pio`)

The iCE40UP5K is always the I2S clock master (`BCK` on `GPIO 15`, `WS` on `GPIO 16`). Framing is **Left-Justified bit timing with Philips channel order**:
- `WS = 0`: Left channel (**I**, 32 BCK cycles, 24-bit signed audio in MSB `[31:8]`)
- `WS = 1`: Right channel (**Q**, 32 BCK cycles, 24-bit signed audio in MSB `[31:8]`)
- Both PIO state machines run on `pio0` (`SM0` = RX, `SM1` = TX) at `clkdiv = 1.0` (`125 MHz` RP2040 system clock, `set_sys_clock_khz(125000, true)` at `1.10 V` VREG).

**Critical Startup Sync Anchor:** Both `.pio` programs execute `wait 1 pin 2` **before `.wrap_target`** (one-time startup sync) rather than inside the loop:
```pio
    wait 1 pin 2            ; One-time sync anchor: ensure WS starts HIGH
.wrap_target
    wait 0 pin 2            ; Wait for Left / I channel (WS = 0)
    ...
    wait 1 pin 2            ; Wait for Right / Q channel (WS = 1)
    ...
.wrap
```
Because the FPGA's `i2s_clock_master.sv` transitions `WS` (`1 -> 0`) on the exact rising `BCK` edge of bit 63, placing `wait 1 pin 2` inside `.wrap_target` would see `WS` already `0` after bit 63 and stall for a full wasted frame (halving the sample rate to 24 kHz).

---

### 3. Ping-Pong DMA & Audio Packing (`main.c`)

- **Buffer sizing (`DDC_MAX_WORDS_PER_BUFFER = 192`):** `words_per_buffer = 96` (48 stereo frames = 1 ms @ 48 kHz) or `192` (96 stereo frames = 1 ms @ 96 kHz).
- **RX path (DMA channels `dma_channel_a` $\leftrightarrow$ `dma_channel_b`):**
  - PIO shifts 32-bit MSB-first words (`sm_config_set_in_shift(..., false, true, 32)`).
  - `dma_handler()` sets `ready_buffers` flags; `audio_task()` packs bits `[31:8]` into 24-bit little-endian (`S24_3LE`) bytes (`word >> 8`, `word >> 16`, `word >> 24`), applying `rx_mute[0..2]`, and pushes them into TinyUSB's IN FIFO.
- **TX path (DMA channels `tx_dma_channel_a` $\leftrightarrow$ `tx_dma_channel_b`):**
  - `tx_task()` reads `words_per_buffer * 3` bytes from TinyUSB's OUT FIFO whenever a ping-pong buffer is idle, unpacks 24-bit LE samples, applies `tx_mute[0..2]`, and left-aligns `sample << 8` into `tx_audio_buffer_a/b` for `i2s_tx.pio` (`sm_config_set_out_shift(..., false, true, 32)`).
  - If no new USB buffer is ready when DMA swaps channels, `dma_handler()` automatically chains to `tx_silence_buffer` (all zeros) and increments `tx_underflows` while `ptt_active == true`, preventing stale audio loops.

---

### 4. FPGA CRAM Swapping, Runtime SPI & PTT Sequencer

#### Embedded Bitstreams & Boot Modes (`CMakeLists.txt`)
- `FPGA_BOOT_MODE`: Defaults to `STORED` if `bitstreams/ddc_sdr_{rx,tx,fdx}.bin` exists (otherwise `DFU`).
- `FPGA_DEFAULT_IMAGE`: `FDX` (auto-selected when `ddc_sdr_fdx.bin` is present), `RX`, or `TX`. At boot, `main()` pulses `CRESET_B` (`GPIO 22`) and retries `configure_stored_fpga()` up to 5 times before bringing up USB (`ice_usb_init()`).

#### Runtime SPI Protocol (`ddc_protocol.h`, `10 MHz` SPI0)
Shared pins with boot CRAM configuration (`runtime_spi_stop()` releases CS and de-inits SPI0 before any CRAM upload). Every command is 8 bytes:

| Byte | Field | Value |
| --- | --- | --- |
| `0` | Sync | `0xD5` (`DDC_FPGA_SYNC`) |
| `1` | Version | `0x01` (`DDC_FPGA_PROTOCOL_VERSION`) |
| `2` | Command | `0x01` RX/Shared Freq, `0x02` Sample Rate, `0x03` Status, `0x04` Clear OTR, `0x05` TX Ctrl, `0x06` TX Gain, `0x07` Split TX Freq (`0` = shared RX NCO) |
| `3` | Length | `0x04` |
| `4..7` | Payload | `uint32_t` little-endian |

Frequency Control Word calculation:
$$\text{FCW} = \left\lfloor \frac{f_{\text{Hz}} \cdot 2^{32} + f_{\text{clk}}/2}{30{,}720{,}000} \right\rfloor$$
`TX_CTRL` (`0x05`) bitfield: `bit 0 = tx_enable`, `bits [2:1] = tx_mode` (`0: IQ`, `1: CW`, `2: TONE`), `bit 3 = cw_key`.

#### PTT Sequencer (`ptt_set`) & Safety Guards
1. **Interlocks:** `TX,1` is rejected (`ERROR,TX rejected`) if `!fpga_ready`, `update_prepared`, `GPIO 26` (`DDC_REF_PIN`) is high, or `DDC_FPGA_IMAGE_RX` is active with no `DDC_HAS_STORED_TX`.
2. **Full-Duplex `FDX` Entry/Exit (No CRAM Swap, ~2–4 ms):** Leaves `i2s_running` and `tx_running` running continuously, syncs `FREQ`/`TXFREQ` (`0x07`)/`TXGAIN`/`TX_CTRL(en=0)`, waits 2 ms, switches `GPIO 28 = 0`, and asserts `TX_CTRL(en=1)`. On `TX,0`, clamps `TX_CTRL(en=0)`, waits 2 ms, restores `GPIO 28 = 1`, clears OTR, and restores PGA code.
3. **Half-Duplex `RX`/`TX` Entry/Exit (~994 ms CRAM Swap):** Stops I2S/SPI $\rightarrow$ loads `ddc_sdr_tx.bin` into CRAM $\rightarrow$ syncs TX params $\rightarrow$ switches `GPIO 28 = 0` $\rightarrow$ enables DAC; reverses back to `ddc_sdr_rx.bin` on `TX,0`.
4. **Watchdog:** `tx_watchdog_task()` auto-calls `ptt_set(false)` after `tx_timeout_ms` (`180000 ms` default; configurable via `TXTIMEOUT,<ms>`).

---

### 5. RX Overload AGC (`agc_control.h`)

Active only during RX (`!ptt_active && fpga_ready && !update_prepared`):
- Rising edges on `GPIO 0` (`DDC_FPGA_INT_PIN`) trigger `fpga_interrupt_handler()`, which steps `pga_code` along verified states `0x0 -> 0x1 -> 0x3 -> 0xF` on `GPIO 8..11` and issues `DDC_FPGA_CMD_CLEAR_OTR`.
- `agc_task()` checks `GPIO 0` and steps back down (`0xF -> 0x3 -> 0x1 -> 0x0`) every `DDC_AGC_DECAY_MS` (`2000 ms`) of continuous quiet signal.

---

## Building & Flashing

### Build Script (`build.sh`)
`build.sh` auto-discovers `PICO_ICE_SDK_PATH`, `PICO_SDK_PATH`, `PICO_TINYUSB_PATH`, `arm-none-eabi-gcc`, and `bitstreams/ddc_sdr_{rx,tx,fdx}.bin`:
```bash
cd firmware
./build.sh
```
Optional CMake overrides (`ENV` or `-D`):
- `FPGA_BOOT_MODE=STORED|DFU`
- `FPGA_DEFAULT_IMAGE=FDX|RX|TX`
- `FPGA_RX_BITSTREAM_BIN=/path/to/rx.bin`
- `FPGA_TX_BITSTREAM_BIN=/path/to/tx.bin`
- `FPGA_FDX_BITSTREAM_BIN=/path/to/fdx.bin`

### Headless Flashing (`tools/flash_rp2040.py`) & DFU (`tools/dfu_fpga.py`)
```bash
# Install udev rules once (recommended):
sudo cp tools/99-ddc-sdr.rules /etc/udev/rules.d/ && sudo udevadm control --reload-rules && sudo udevadm trigger

# Flash UF2 remotely over SSH without touching the BOOTSEL button:
python3 tools/flash_rp2040.py build/ddc_sdr.uf2
python3 tools/flash_rp2040.py --sudo build/ddc_sdr.uf2   # if udisksctl mount requires root over SSH

# Upload a temporary FPGA bitstream into CRAM via USB DFU (e.g. Stage 1 loopback or Stage 3 tone):
python3 tools/dfu_fpga.py ../gateware/build/i2s_tx_loopback.bin
```
How `flash_rp2040.py` enters BOOTSEL without the button:
1. Sends `BOOTSEL\r\n` over CDC (supported by both legacy `DDC SDR 0.2` and `0.3`).
2. Falls back to opening CDC at `1200` baud (`tud_cdc_line_coding_cb` triggers `reset_usb_boot(0, 0)`).
3. Waits for USB `2e8a:0003`, probes `picotool help load` for USB support, and falls back to mounting `/dev/disk/by-label/RPI-RP2` (or `*-part1`, never raw unpartitioned disks).

---

## CDC Command Reference

Commands are ASCII lines (`max 79 chars`, `DDC_LINE_BUFFER_SIZE = 80`), terminated with `\r` or `\n`. Ctrl-C (`0x03`) clears the line buffer; Ctrl-D (`0x04`) prints `SDR ready`.

- `VER` $\rightarrow$ `VER,DDC SDR 0.3`
- `MODE` $\rightarrow$ `MODE,DDC`
- `XTAL` $\rightarrow$ `XTAL,30720000`
- `FPGA,STATUS` $\rightarrow$ `FPGA,<RX|TX|FDX|DFU>`
- `FPGA,LOAD,<RX|TX|FDX>` $\rightarrow$ Switches stored FPGA bitstream cleanly (unkeying TX first)
- `FREQ,<hz>` / `FREQ` $\rightarrow$ Set/get RX frequency (`1..30000000`)
- `TXFREQ,<hz>` / `TXFREQ` $\rightarrow$ Set/get split TX frequency (`0` tracks RX `FREQ`)
- `TX,<0|1>` / `TX` $\rightarrow$ Key/unkey half-duplex PTT
- `TXMODE,<IQ|CW|TONE>` / `TXMODE` $\rightarrow$ Select modulator mode
- `CWKEY,<0|1>` $\rightarrow$ Key/unkey CW envelope (`TXMODE,CW`)
- `TXGAIN,<0..255>` / `TXGAIN` $\rightarrow$ Set/get TX scale
- `TXTIMEOUT,<ms>` $\rightarrow$ Set TX watchdog timeout (`0` disables)
- `RATE,<48000|96000>` $\rightarrow$ Switch I2S/DMA/FPGA sample rate
- `REF,<0|1>` / `REF` $\rightarrow$ Set/get `GPIO 26` VNA mux
- `PGA,<0..15>` / `PGA` $\rightarrow$ Set/get 4-bit PGA attenuator
- `DFU,PREPARE` / `DFU,CANCEL` / `DFU,STATUS` $\rightarrow$ Prepare/abort/query DFU CRAM update state
- `DEBUG` $\rightarrow$ Returns `ready`, `img`, `cap_alt`, `play_alt`, `tx`, `tx_mode`, `tx_gain`, `freq`, `txfreq`, `tx_cnt`, `tx_uf`, `g13`, `g14`, `g15`, `g16`, `g28`, `ref`
- `BOOTSEL` / `RESET,BOOTSEL` $\rightarrow$ Unkey TX and enter ROM BOOTSEL

---

## Firmware Limitations & Notes

1. **Line Buffer & Reply Limits:** Input commands are limited to `79` characters (`DDC_LINE_BUFFER_SIZE = 80`); `handle_line()` uses a `320`-byte reply buffer and TinyUSB uses a `1024`-byte CDC TX FIFO (`CFG_TUD_CDC_TX_BUFSIZE`) so `DEBUG` and `HELP` replies never truncate.
2. **Simultaneous Capture & Playback Rate Lock:** `tud_audio_set_itf_cb()` enforces that if Capture and Playback are both open (`alt != 0`), they must use the same sample rate (`48000` or `96000`). Note that USB 1.1 Full-Speed physically limits simultaneous full-duplex streaming to `48 kHz`.
3. **CRAM Swap Latency:** `configure_stored_fpga()` writes ~104 KB to the iCE40 over SPI (`~994 ms` round-trip measured in `test_stage2_ptt_cdc.py`). During that swap, `i2s_running` and `tx_running` are stopped cleanly and restarted once configuration finishes.
4. **Silent Frame Counter (`tx_uf`):** `tx_underflows` counts 1 ms DMA frames transferred from `tx_silence_buffer` whenever `ptt_active` is `1` and no host audio buffer is queued (including the brief ~300 ms window if `TX,1` is sent before `aplay` opens the USB playback interface).
