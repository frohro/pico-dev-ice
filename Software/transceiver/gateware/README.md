# Dev-iCE iCE40UP5K-SG48 TX & Test Gateware

SystemVerilog gateware for the **Lattice iCE40UP5K-SG48** FPGA on the **Pico Dev-iCE** board, implementing Stage 1 I2S verification, Stage 3 NCO tone bring-up, and the full Stage 3 Digital Upconverter (DUC) HF transmitter (`ddc_sdr_tx.bin`).

*(The companion DDC receiver `firmware/bitstreams/ddc_sdr_rx.bin` is included as a prebuilt verified binary.)*

---

## Directory & Module Inventory

```text
gateware/
├── README.md                           # This file
├── build_gateware.sh                   # Icarus Verilog sim + Yosys / nextpnr-ice40 / icepack build
├── common/
│   ├── flat_response.pcf               # Physical pin constraints for iCE40UP5K-SG48
│   ├── spi_cmd_parser.sv               # 8-byte SPI command decoder & clock-domain synchronizer
│   ├── i2s_clock_master.sv             # 48 kHz (3.072 MHz BCK) & 96 kHz (6.144 MHz BCK) master
│   ├── i2s_slave_rx.sv                 # Deserializes 24-bit I/Q from RP2040 (i2s_tx.pio)
│   ├── i2s_serializer.sv               # Serializes 24-bit I/Q to RP2040 (used in Stage 1 loopback)
│   ├── nco.sv                          # 32-bit phase accumulator + 256-entry 8-bit sin/cos ROM
│   ├── nco_sine.mem / nco_cosine.mem   # Signed 8-bit quarter/full-wave LUT initialization files
├── stage1_loopback/
│   ├── i2s_tx_loopback_top.sv          # Bit-exact I2S TX -> RX loopback top module
│   └── i2s_tx_loopback_tb.sv           # Self-checking 48 kHz & 96 kHz I2S loopback testbench
├── stage3_tx_tone/
│   ├── tx_tone_top.sv                  # Standalone NCO + TX_GAIN + DAC bring-up top module
│   └── tx_tone_tb.sv                   # Self-checking idle clamp, gain scaling, & NCO testbench
├── stage3_ddc_tx/
│   ├── ddc_tx_top.sv                   # Production DUC TX top module (ddc_sdr_tx.bin)
│   ├── tx_fir_interpolator.sv          # 19-tap symmetric 2x CIC-compensating FIR (1 SB_MAC16)
│   ├── tx_cic_interpolator.sv          # Dual-rate 3-stage CIC (R=320 / R=160) with 5/4 gain norm
│   ├── tx_upconverter.sv               # IQ/CW/TONE mux, 2.55 ms CW ramp, quadrature mixer, DAC
│   ├── ddc_tx_top_tb.sv                # Full RTL testbench verifying USB (+67 dB) & LSB (+68 dB)
│   └── tx_duc_model.py                 # Bit-exact Python golden reference model for Stage 0 tests
└── full_duplex/
    ├── ddc_fdx_top.sv                  # Full-duplex DDC RX + DUC TX top (ddc_sdr_fdx.bin)
    ├── rx_cic_decimator.sv             # Pipelined 41-bit shared-comb 3-stage RX CIC decimator
    ├── rx_fir_decimator.sv             # EBR-backed 19-tap symmetric 2x RX FIR (1 SB_MAC16)
    └── ddc_fdx_top_tb.sv               # PureSignal coherent & split TX->RX loopback testbench
```

---

## Synthesized Images & Resource Utilization (`iCE40UP5K-SG48`)

All designs target `clk = 30.720 MHz` (`flat_response.pcf`) and pass `nextpnr-ice40 --freq 30.72` timing closure:

| Bitstream (`build/*.bin`) | Top Module | LCs (`5280`) | EBR RAM (`30`) | DSP `SB_MAC16` (`8`) | `clk` $F_{\max}$ | `spi_sck` $F_{\max}$ | Purpose |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `i2s_tx_loopback.bin` | `i2s_tx_loopback_top` | `469` (8%) | `0` (0%) | `0` (0%) | `50.11 MHz` | `67.83 MHz` | Stage 1 bit-exact USB $\leftrightarrow$ PIO $\leftrightarrow$ FPGA I2S loopback |
| `tx_tone.bin` | `tx_tone_top` | `389` (7%) | `1` (3%) | `1` (12%) | `45.61 MHz` | `64.54 MHz` | Stage 3 analog DAC / NCO / `TXGAIN` bring-up |
| `ddc_sdr_tx.bin` | `ddc_tx_top` | `2403` (45%) | `2` (6%) | `4` (50%) | `35.64 MHz` | `62.60 MHz` | Production HF SSB/CW/TONE DUC transmitter |
| `ddc_sdr_fdx.bin` | `ddc_fdx_top` | `4183` (79%) | `5` (16%) | `7` (87%) | `31.95 MHz` | `60.35 MHz` | Full-duplex DDC RX + DUC TX (PureSignal + split) |

---

## FPGA Pinout (`common/flat_response.pcf`)

| Signal Group | Pin(s) | Notes |
| --- | --- | --- |
| Master Clock (`clk`) | `37` (`GBIN`) | `30.720 MHz` master oscillator |
| MS9280 ADC (`adc_clk`, `adc_data[7:0]`, `adc_otr`) | `23`, `25–28,31–35`, `36` | Used by `ddc_sdr_rx.bin`; `adc_clk = 0` in all TX/loopback images |
| MS9708 DAC (`dac_clk`, `dac_data[7:0]`) | `6`, `4,3,2,48,47,46,45,44` | `dac_clk` driven via `SB_IO` DDR (`D_OUT_0=0, D_OUT_1=1`); `0x80` idle midscale |
| Pico SPI0 (`spi_miso/mosi/sck/cs`) | `14, 17, 15, 16` | `10 MHz` runtime SPI control (`spi_miso` held `0`) |
| I2S (`i2s_bck`, `i2s_ws`, `i2s_rx_data`, `i2s_tx_data`) | `12, 9, 11, 10` | Maps to Pico GPIOs `15, 16, 14, 13` respectively |
| `fpga_int` | `13` | Maps to Pico `GPIO 0` (OTR IRQ in RX; tied `0` in TX/loopback) |
| Rotary Encoder (`a`, `b`, `button`) | `38, 42, 43` | Declared on top ports; reserved/unused in TX images |
| PMOD Header (`pmod[3:0]`) | `21, 19, 18, 20` | Declared on top ports; reserved/unused in TX images |
| Tri-Color RGB LED (`red`, `yellow`, `green`) | `39, 40, 41` | Active-low: green=reset, yellow=SPI activity pulse, red=`rf_active` |

---

## Detailed Module Descriptions

### Common Infrastructure (`common/`)

1. **`spi_cmd_parser.sv`**
   - Parses 8-byte SPI frames (`0xD5` sync, `0x01` version, `command`, `0x04` length, 4-byte LE payload) on `posedge spi_sck` with active-low `spi_csn` async reset.
   - Safely crosses from `spi_sck` to `clk_30m` using a toggle handshake (`spi_commit_toggle` $\rightarrow$ 2-FF synchronizer `commit_sync_1/2` $\rightarrow$ edge detect), emitting single-cycle `*_valid` strobes for:
     - `0x01`: `cmd_freq_val` (32-bit NCO FCW)
     - `0x02`: `cmd_rate_val` (`96000` or `1` sets `rate_select_reg = 1`)
     - `0x04`: `cmd_clear_otr`
     - `0x05`: `cmd_tx_ctrl_val` (`[0]=tx_enable`, `[2:1]=tx_mode`, `[3]=cw_key`)
     - `0x06`: `cmd_tx_gain_val` (`[7:0]=tx_gain`)
     - `0x07`: `cmd_tx_freq_val` (32-bit split TX NCO FCW; `0` locks TX to shared RX NCO)

2. **`i2s_clock_master.sv`**
   - Generates `i2s_bck` and `i2s_ws` from `30.720 MHz`:
     - **48 kHz (`rate_96 = 0`):** `half_limit = 4` $\rightarrow$ 5 cycles low, 5 cycles high = `3.072 MHz` `BCK` (50% duty cycle, `64 * 48 kHz`).
     - **96 kHz (`rate_96 = 1`):** `half_limit = i2s_bck ? 1 : 2` $\rightarrow$ 3 cycles low, 2 cycles high = `6.144 MHz` `BCK` (60/40% duty cycle, `64 * 96 kHz`).
   - Toggles `i2s_ws` cleanly on `BCK` rising edges at `bit_cnt == 31` (`0 -> 1`) and `bit_cnt == 63` (`1 -> 0`).

3. **`i2s_slave_rx.sv` & `i2s_serializer.sv`**
   - Implements Dev-iCE **Left-Justified bit timing with Philips channel order**: `WS = 0` is Left (**I**), `WS = 1` is Right (**Q**); MSB (bit 31) is driven on the falling `BCK` edge immediately after `WS` transitions and sampled on the very next rising `BCK` edge (zero dummy delay bit).
   - `i2s_slave_rx.sv` matches a 2-stage external `i2s_tx_data` synchronizer (`data_s1/s2`) with identical 2-cycle pipeline delays on `i2s_bck` and `i2s_ws`, preserving 0-cycle phase alignment at both 48 kHz and 96 kHz, and latches `sample_i` / `sample_q` (`bits [31:8]`) once all 32 bits of both slots are verified.

4. **`nco.sv`**
   - 32-bit phase accumulator clocked at `30.720 MHz` ($\Delta f = 30{,}720{,}000 / 2^{32} \approx 0.00715\text{ Hz}$).
   - Indexes 256-entry 8-bit signed LUTs (`nco_sine.mem`, `nco_cosine.mem`) using `phase_acc[31:24]`.

---

### Stage 3 Production DUC Pipeline (`stage3_ddc_tx/`)

```text
i2s_tx_data (48 / 96 kHz, 24-bit I/Q)
  │
  ▼ [i2s_slave_rx]
sample_i, sample_q (24-bit signed @ Fs)
  │
  ▼ [tx_fir_interpolator] ── 19-tap symmetric Q2.14 2x Polyphase FIR + CIC³ droop comp
i_out, q_out (16-bit signed @ 2*Fs = 96 / 192 kHz)
  │
  ▼ [tx_cic_interpolator x2] ── 3-stage CIC (R=320 @ 48k, R=160 @ 96k) + 5/4 gain norm
cic_i, cic_q (16-bit signed @ 30.720 MHz)
  │
  ▼ [tx_upconverter + nco] ── IQ/CW/TONE mux, 2.55 ms CW ramp, I*cos - Q*sin, TX_GAIN
dac_data[7:0] (offset binary @ 30.720 MSPS), dac_clk (DDR SB_IO)
```

1. **`tx_fir_interpolator.sv` (1 `SB_MAC16`)**
   - Rounds 24-bit I/Q inputs symmetrically to 16-bit signed (`i_q16`, `q_q16`).
   - Computes a **19-tap symmetric half-band & CIC³-droop-compensating FIR** with Q2.14 coefficients:
     `H0=18070, H1=10770, H2=-987, H3=-3714, H4=176, H5=1582, H6=-29, H7=-613, H8=-3, H9=167`.
   - Uses `half_sum16(a, b)` so symmetric pre-sums never overflow 16 bits, allowing Yosys to pack the entire dual-channel filter into **one time-multiplexed `SB_MAC16`** (`16` clock cycles per I/Q output pair, `<10%` of the 30.72 MHz budget even at 96 kHz).
   - Emits even phase immediately on `valid_in` and odd phase exactly `half_period` (`320` cycles @ 48 kHz, `160` cycles @ 96 kHz) later, yielding DC unity (`16384`), passband flatness **$\le 0.08\text{ dB}$** over $0\text{–}0.35 F_s$, and stopband rejection **$< -48\text{ dB}$** over $0.65\text{–}1.0 F_s$.

2. **`tx_cic_interpolator.sv` (Logic-Only Comb/Integrator)**
   - Two parallel instances (I and Q) interpolate from $2 F_s$ (`96 kHz` or `192 kHz`) to `30.720 MHz`:
     - Exact-width 3-stage comb (`16 -> 17 -> 18 -> 19` bits) stepped sequentially over 3 clock cycles.
     - 3-stage `34`-bit zero-stuffed integrators running continuously at `30.720 MHz`.
     - Rate-matched output bit slicing (`integ_3[32 -: 16]` for $R=320$ vs `integ_3[30 -: 16]` for $R=160$) plus hardware `+1/4` (`5/4` exact normalization) so full-scale 16-bit input maps to `0.97656` of full scale in both 48 kHz and 96 kHz modes.

3. **`tx_upconverter.sv` (3 `SB_MAC16`)**
   - **Mode Mux (`tx_mode`):**
     - `0` (`IQ`): Uses `i_baseband`, `q_baseband` from the CIC interpolators.
     - `1` (`CW`): Uses `q_stage = 0` and an internal 8-bit envelope `cw_env` that ramps linearly over **`255 * 307` cycles $\approx 2.55\text{ ms}$** on `cw_key` edges to eliminate key clicks.
     - `2` (`TONE`): Uses `i_stage = 32000`, `q_stage = 0` for clean carrier bring-up independent of USB audio.
   - **Quadrature Mixer & Scaling:** Computes `I*cos - Q*sin` (`2x SB_MAC16`), extracts `rf_sum[23:8]`, multiplies by 8-bit unsigned `tx_gain` (`1x SB_MAC16`), rounds/saturates to signed 8-bit, and converts to MS9708 offset binary (`{~dac_sat[7], dac_sat[6:0]}`), clamping strictly to **`0x80`** whenever `!rf_active`.

---

## Simulation & Synthesis

Run from the repository root (`cd common` inside `build_gateware.sh` ensures `$readmemh("nco_*.mem")` resolves cleanly):

```bash
# Run all 3 Icarus Verilog testbenches (stage1_loopback, stage3_tx_tone, stage3_ddc_tx):
./gateware/build_gateware.sh sim

# Synthesize, place-and-route (30.72 MHz constraint), and pack all 3 .bin files:
./gateware/build_gateware.sh synth

# Copy updated TX bitstream into firmware/bitstreams/ before building RP2040 UF2:
cp gateware/build/ddc_sdr_tx.bin firmware/bitstreams/ddc_sdr_tx.bin
```

### Full-Duplex DDC + DUC Architecture (`full_duplex/`)

- **`ddc_fdx_top.sv`**: Combines the complete `tx_fir_interpolator` $\rightarrow$ `2x tx_cic_interpolator` $\rightarrow$ `tx_upconverter` TX path with a complete MS9280 ADC $\rightarrow$ complex quadrature mixer $\rightarrow$ `rx_cic_decimator` $\rightarrow$ `rx_fir_decimator` $\rightarrow$ `i2s_serializer` RX path, driving DDR `SB_IO` clocks for both `adc_clk` and `dac_clk`.
- **Coherent PureSignal vs. Split LO:** When `cmd_tx_freq_val == 0` (or equals `cmd_freq_val`), TX and RX wire-share `u_rx_nco` (`rx_nco_sin/cos`) for exact zero-drift phase coherence; otherwise TX switches to `u_tx_nco` (`0x07`). Changing sample rates (`RATE,48000` $\leftrightarrow$ `96000`) pulses `dsp_rst_n` to flush CIC/FIR state cleanly.
- **`rx_cic_decimator.sv`**: 3-stage `41`-bit dual-rate CIC decimator ($R=320$ / $R=160$) using a 2-cycle-per-stage pipelined shared subtractor (`6` comb stages total) so the 41-bit carry path meets `>31.9 MHz` timing with `~79%` LC usage.
- **`rx_fir_decimator.sv`**: Dual-channel 19-tap symmetric 2x CIC-droop-compensating RX FIR sharing one `256x16` EBR circular delay line and one time-multiplexed `SB_MAC16` (`68` cycles out of `160` @ `96 kHz`).

### Verified Simulation Metrics
- **`stage1_loopback` (`i2s_tx_loopback_tb.sv`):** Bit-exact 24-bit I/Q match across 6 frames at both `48 kHz` and `96 kHz`.
- **`stage3_tx_tone` (`tx_tone_tb.sv`):** Verifies `0x80` idle clamp, `TX_GAIN` proportionality, and `1 MHz` NCO carrier peak.
- **`stage3_ddc_tx` (`ddc_tx_top_tb.sv`):** Verifies `0x80` idle clamp, `+3 kHz` USB emission (`67.20 dB` opposite-sideband suppression), and `-3 kHz` LSB emission (`68.02 dB` opposite-sideband suppression) at `7.074 MHz` carrier, cross-checked against `tx_duc_model.py`.
- **`full_duplex` (`ddc_fdx_top_tb.sv`):** Loops attenuated `dac_data` directly back into `adc_data` and verifies PureSignal recovery (`60.67 dB` supp @ 48 kHz, `54.90 dB` supp @ 96 kHz), split-LO isolation (`-96.91 dBFS`), and split-matched recovery (`60.99 dB` supp).

---

## Gateware Limitations & Constraints

1. **DSP Resource Headroom (`79%` LCs, `7/8` `SB_MAC16` in `ddc_sdr_fdx.bin`):**
   `ddc_fdx_top` uses `4183/5280` LCs, `7/8` DSP multipliers (`3` in TX upconverter + `1` TX FIR + `1` RX FIR + `2` in NCOs / mixers), `5/30` EBRs, and `8/8` `SB_GB` global buffers, closing timing at `31.95 MHz` (`30.72 MHz` target).
2. **8-Bit ADC/DAC & 256-Entry NCO Resolution:**
   Because the MS9280 ADC, MS9708 DAC, and `nco.sv` LUTs are 8-bit (`256` phase addresses, `8`-bit signed values), RF quantization noise and phase-truncation spurs follow an 8-bit converter floor after analog reconstruction, even though internal FIR/CIC datapaths are 16-to-41-bit wide.
3. **Asymmetric 96 kHz `i2s_bck` Duty Cycle:**
   Dividing `30.720 MHz` by 5 for `6.144 MHz` (`96 kHz` mode) produces a `3`-cycle low / `2`-cycle high `BCK` waveform (`60/40%`). Both `i2s_slave_rx.sv` and RP2040 PIO (`125 MHz` sampling) handle this cleanly with margin, though external test equipment probing `BCK` at 96 kHz will observe a 60/40 duty cycle.
4. **Unused Board Peripherals:**
   `encoder_a`, `encoder_b`, `encoder_button`, and `pmod[3:0]` are routed in `flat_response.pcf` and declared on all top modules, but have no active logic in these images.
5. **Prebuilt Half-Duplex RX Companion:**
   All loopback, TX-only, and full-duplex (`ddc_sdr_fdx.bin`) gateware sources live in `gateware/`; `firmware/bitstreams/ddc_sdr_rx.bin` is retained as a prebuilt binary for classic half-duplex `FPGA,LOAD,RX` operation.
