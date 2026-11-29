#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${ROOT_DIR}/build"
mkdir -p "${OUT_DIR}"
TARGET="${1:-all}"

sim() {
    cd "${ROOT_DIR}"
    iverilog -g2012 -o "${OUT_DIR}/awg.vvp" awg_tb.sv awg_spi_parser.sv awg_presets.sv awg_top.sv
    vvp "${OUT_DIR}/awg.vvp"
}

synth() {
    cd "${ROOT_DIR}"
    yosys -q -p "read_verilog -sv awg_spi_parser.sv awg_presets.sv awg_top.sv; synth_ice40 -top awg_top -json ${OUT_DIR}/awg.json; stat" > "${OUT_DIR}/awg_synth.log" 2>&1
    nextpnr-ice40 -q --up5k --package sg48 --pcf awg.pcf --json "${OUT_DIR}/awg.json" --asc "${OUT_DIR}/awg.asc" --freq 30.72 --log "${OUT_DIR}/awg_pnr.log"
    icepack "${OUT_DIR}/awg.asc" "${OUT_DIR}/awg.bin"
    echo "Packed: ${OUT_DIR}/awg.bin"
}

case "${TARGET}" in
    sim) sim ;;
    synth) synth ;;
    all) sim; synth ;;
    *) echo "Usage: $0 [sim|synth|all]" >&2; exit 2 ;;
esac
