# Pico-Dev-iCE Arbitrary Waveform Generator

This project adds a dedicated MS9708 AWG image and host controls under `Software/AWG`. It is independent of the SDR/DDC firmware and USB audio path.

## Scope

The first implementation provides:

- FPGA-generated sine, square, triangle, and sawtooth presets;
- fixed 30.720 MHz DAC sample rate;
- 32-bit tuning-word frequency control;
- amplitude scaling;
- output enable and phase reset controls;
- midscale, ramp, fixed-code, and preset DAC test modes;
- a CDC/serial protocol plan;
- an offline protocol library and GUI skeleton;
- oscilloscope and spectrum-analyzer test procedures.

The first arbitrary-sample upload implementation is intentionally deferred until DAC hardware is verified.

## Reuse

The implementation reuses the course Lab 06 NCO concepts:

- 32-bit phase accumulator;
- `phase_acc[31:24]` 256-entry sine lookup;
- 30.72 MHz clock;
- signed-byte to offset-binary DAC conversion;
- `0x80` idle/midscale code.

The MS9708 data and clock pins come from the production board contract:

- DAC clock: pin 6;
- DAC data: pins 4, 3, 2, 48, 47, 46, 45, 44;
- SPI: pins 14, 17, 15, 16;
- master clock: pin 37.

Do not combine this PCF with the Lab 10 I2S pin mapping.

## Gateware files

- `gateware/awg_top.sv` — DAC top-level, test modes, enable clamp, and DDR clock.
- `gateware/awg_presets.sv` — sine/square/triangle/sawtooth sample engine.
- `gateware/awg_spi_parser.sv` — CDC-to-FPGA SPI command parser.
- `gateware/awg_sine.mem` — 256-entry sine LUT.
- `gateware/awg.pcf` — iCE40UP5K/SG48 pin constraints.
- `gateware/awg_tb.sv` — idle, ramp, sine, fixed-code, and disable testbench.
- `gateware/build.sh` — simulation and synthesis entry point.

## Host files

- `awg_protocol.py` — FCW conversion, bounds, frame construction, and status parsing.
- `gui/awg_serial.py` — CDC device discovery and line protocol.
- `gui/awg_gui.py` — PySide6/PyQt-style control GUI and ideal waveform preview.
- `tests/test_awg_protocol.py` — offline protocol tests.

## Build gateware

```sh
cd Software/AWG/gateware
./build.sh sim
./build.sh synth
```

Simulation requires Icarus Verilog. Synthesis requires Yosys, nextpnr-ice40, and icepack.

## Install GUI dependencies

```sh
python3 -m pip install --user pyserial PySide6 pyqtgraph
python3 Software/AWG/gui/awg_gui.py
```

## CDC protocol

The firmware should implement the following ASCII commands at 115200 baud:

- `VER` — firmware/version identification;
- `STATUS` — selected state and FPGA readiness;
- `WAVE,sine|square|triangle|sawtooth` — preset selection;
- `FREQ,<Hz>` — frequency in Hz;
- `FCW,<32-bit>` — direct FCW for engineering/debug use;
- `AMP,<0..255>` — output amplitude code;
- `PHASE,RESET` — reset phase accumulator;
- `OUTPUT,0|1` — safe output gate;
- `TEST,MIDSCALE|RAMP|FIXED|PRESET` — bring-up test mode.

Responses use payload lines followed by `OK`. Failures use `ERROR,<reason>`.

Recommended status format:

```text
freq=1000000
wave=0
amp=255
out=0
test=3
OK
```

Waveform IDs:

- 0 sine;
- 1 square;
- 2 triangle;
- 3 sawtooth.

Test mode IDs:

- 0 midscale;
- 1 ramp;
- 2 fixed high code;
- 3 preset waveform.

## FPGA SPI opcodes

All frames use the board protocol: `D5 01 <opcode> 04 <LE32 payload>`.

- `0x01` — 32-bit frequency tuning word;
- `0x10` — waveform ID;
- `0x11` — amplitude code;
- `0x12` — output enable;
- `0x13` — phase reset;
- `0x14` — test mode.

## DAC safety

1. Confirm whether `AWG_OUT/J5` is populated. If it is absent, use scope probe points only after resolving the actual DAC/transformer net names.
2. Confirm the MS9708 input setup/hold convention and clock polarity before analog conclusions.
3. Always start disabled. Reset and unkeyed states must be `0x80` offset-binary.
4. Validate one DAC pin and the clock at low amplitude before enabling AWG_OUT.
5. Connect the scope with an appropriate high-impedance or 50-ohm setup and never short a DAC test point.
6. The current sine LUT is 127-count amplitude. No analog amplitude calibration is claimed until hardware measurement.

## Bench validation

### First digital test

1. Flash a gateware image that starts in midscale mode.
2. Verify every DAC data pin changes only as the test code specifies.
3. Verify DAC clock frequency and edge relationship with a scope.
4. Verify midscale drives the DAC code `0x80`.
5. Verify ramp increments monotonically and wraps from `0xff` to `0x00`.
6. Verify fixed-code `0xff` and output disable `0x80`.

### Analog test

1. Enable output at low amplitude.
2. Measure DC offset and peak-to-peak voltage at the DAC test point and AWG_OUT.
3. Test 1 kHz sine, square, triangle, and sawtooth.
4. Verify square duty cycle and triangle/saw linearity.
5. Sweep low, audio, and RF frequencies while watching clipping and spurs.
6. Measure harmonic content with a spectrum analyzer or SDR.
7. Record each measured calibration limit before increasing GUI ranges.

## Known implementation gate

The gateware preset engine is present, but its SPI parser and testbench must be validated with an actual SPI frame or corrected parser simulation before synthesis is accepted as complete. The parser in `awg_spi_parser.sv` must be checked against the Lab 04 8-byte SPI timing; no board voltage or waveform claims should be made until that gate passes.
