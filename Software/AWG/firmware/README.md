# AWG firmware

The AWG firmware is CDC-only and intentionally does not depend on SDR audio streaming.

## Build

The project uses the Raspberry Pi Pico SDK checked out under
`Software/pico-ice-sdk/lib/pico-sdk` and selects the `pico_dev_ice` board.
From a fresh clone, initialize the SDK's nested dependencies first:

```sh
git submodule update --init --recursive
```

```sh
cd Software/AWG/firmware
cmake -S . -B build -DPICO_BOARD=pico_dev_ice
cmake --build build -j
```

The resulting UF2 image is `build/awg_firmware.uf2`. To use a different Pico SDK
checkout, pass its location when configuring:

```sh
cmake -S . -B build \
  -DPICO_BOARD=pico_dev_ice \
  -DPICO_SDK_PATH=/path/to/pico-sdk
```

Build requirements are CMake, Ninja or Make, and the Arm GNU toolchain.

## Current state

- Implemented: TinyUSB CDC command parser, safe output-off behavior, 32-bit frequency FCW conversion, waveform/amplitude/output/test registers, runtime SPI framing, and disconnect-safe output disable.
- Requires integration: load the AWG FPGA `.bin` from stored firmware or DFU and set `fpga_ready=true` after successful CRAM programming.
- Included: Pico SDK CMake wiring, a CDC/CRAM-DFU USB device descriptor, and UF2 output generation.
- Not included: automatic embedding of the FPGA `.bin`; program the FPGA through CRAM DFU first.

## SPI pins

- GPIO 4 / Pico `SPI0_RX`
- GPIO 5 / `ICE_SSN`
- GPIO 6 / `SPI0_CLK`
- GPIO 7 / `SPI0_TX`

## CDC protocol

See `../README.md` for the complete command contract.

## Safe startup

`fpga_ready` starts false and `output_enabled` starts false. The CDC task must not enable output until the AWG FPGA image is loaded and verified.

## Board integration sequence

1. Build and synthesize `../gateware/awg.bin`.
2. Add the `.bin` to a Pico-Dev-iCE firmware build or load it with DFU.
3. Set `fpga_ready=true` only after the FPGA reports loaded/readiness.
4. Program output=0, test mode midscale, zero or known frequency, and amplitude=255.
5. Query `STATUS` from CDC.
6. Enable only after a scope-safe bench connection is confirmed.
