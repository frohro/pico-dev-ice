# AWG firmware

The AWG firmware is CDC-only and intentionally does not depend on SDR audio streaming.

## Current state

- Implemented: TinyUSB CDC command parser, safe output-off behavior, 32-bit frequency FCW conversion, waveform/amplitude/output/test registers, runtime SPI framing, and disconnect-safe output disable.
- Requires integration: load the AWG FPGA `.bin` from stored firmware or DFU and set `fpga_ready=true` after successful CRAM programming.
- Not included in this first shell: a USB descriptor/binary build, DFU image embedding, and board SDK CMake wiring.

The Pico SDK/pico-ice-sdk availability in this checkout is incomplete for direct firmware compilation, so build integration should reuse the known paths in `Software/transceiver/firmware` once a local SDK checkout is confirmed.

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
