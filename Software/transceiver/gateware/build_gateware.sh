#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON="${ROOT_DIR}/common"
OUT_DIR="${ROOT_DIR}/build"
mkdir -p "${OUT_DIR}"

TARGET="${1:-all}"

build_image() {
    local name="$1"
    local top="$2"
    shift 2
    local srcs=("$@")

    echo "=== Building ${name} (top: ${top}) ==="
    yosys -q -p "read_verilog -sv ${srcs[*]}; synth_ice40 -dsp -top ${top} -json ${OUT_DIR}/${name}.json; stat" \
        > "${OUT_DIR}/${name}_synth.log" 2>&1
    nextpnr-ice40 -q --up5k --package sg48 \
        --pcf "${COMMON}/flat_response.pcf" \
        --json "${OUT_DIR}/${name}.json" \
        --asc "${OUT_DIR}/${name}.asc" \
        --freq 30.72 \
        --log "${OUT_DIR}/${name}_pnr.log"
    icepack "${OUT_DIR}/${name}.asc" "${OUT_DIR}/${name}.bin"
    echo "Packed: ${OUT_DIR}/${name}.bin"
}

sim_tb() {
    local name="$1"
    local tb="$2"
    shift 2
    local srcs=("$@")
    echo "=== Simulating ${name} ==="
    iverilog -g2012 -o "${OUT_DIR}/${name}.vvp" "${srcs[@]}" "${tb}"
    vvp "${OUT_DIR}/${name}.vvp"
}

cd "${COMMON}" # ensures $readmemh("nco_*.mem") resolves in simulation & synthesis

if [[ "${TARGET}" == "sim" || "${TARGET}" == "all" ]]; then
    sim_tb "stage1_loopback" \
        "${ROOT_DIR}/stage1_loopback/i2s_tx_loopback_tb.sv" \
        "${COMMON}/spi_cmd_parser.sv" \
        "${COMMON}/i2s_clock_master.sv" \
        "${COMMON}/i2s_slave_rx.sv" \
        "${COMMON}/i2s_serializer.sv" \
        "${ROOT_DIR}/stage1_loopback/i2s_tx_loopback_top.sv"

    sim_tb "stage3_tx_tone" \
        "${ROOT_DIR}/stage3_tx_tone/tx_tone_tb.sv" \
        "${COMMON}/spi_cmd_parser.sv" \
        "${COMMON}/nco.sv" \
        "${COMMON}/i2s_clock_master.sv" \
        "${ROOT_DIR}/stage3_tx_tone/tx_tone_top.sv"

    sim_tb "stage3_ddc_tx" \
        "${ROOT_DIR}/stage3_ddc_tx/ddc_tx_top_tb.sv" \
        "${COMMON}/spi_cmd_parser.sv" \
        "${COMMON}/i2s_clock_master.sv" \
        "${COMMON}/i2s_slave_rx.sv" \
        "${COMMON}/nco.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_fir_interpolator.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_cic_interpolator.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_upconverter.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/ddc_tx_top.sv"

    sim_tb "full_duplex" \
        "${ROOT_DIR}/full_duplex/ddc_fdx_top_tb.sv" \
        "${COMMON}/spi_cmd_parser.sv" \
        "${COMMON}/i2s_clock_master.sv" \
        "${COMMON}/i2s_slave_rx.sv" \
        "${COMMON}/i2s_serializer.sv" \
        "${COMMON}/nco.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_fir_interpolator.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_cic_interpolator.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_upconverter.sv" \
        "${ROOT_DIR}/full_duplex/rx_cic_decimator.sv" \
        "${ROOT_DIR}/full_duplex/rx_fir_decimator.sv" \
        "${ROOT_DIR}/full_duplex/ddc_fdx_top.sv"
fi

if [[ "${TARGET}" == "synth" || "${TARGET}" == "all" ]]; then
    build_image "i2s_tx_loopback" "i2s_tx_loopback_top" \
        "${COMMON}/spi_cmd_parser.sv" \
        "${COMMON}/i2s_clock_master.sv" \
        "${COMMON}/i2s_slave_rx.sv" \
        "${COMMON}/i2s_serializer.sv" \
        "${ROOT_DIR}/stage1_loopback/i2s_tx_loopback_top.sv"

    build_image "tx_tone" "tx_tone_top" \
        "${COMMON}/spi_cmd_parser.sv" \
        "${COMMON}/nco.sv" \
        "${COMMON}/i2s_clock_master.sv" \
        "${ROOT_DIR}/stage3_tx_tone/tx_tone_top.sv"

    build_image "ddc_sdr_tx" "ddc_tx_top" \
        "${COMMON}/spi_cmd_parser.sv" \
        "${COMMON}/i2s_clock_master.sv" \
        "${COMMON}/i2s_slave_rx.sv" \
        "${COMMON}/nco.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_fir_interpolator.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_cic_interpolator.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_upconverter.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/ddc_tx_top.sv"

    build_image "ddc_sdr_fdx" "ddc_fdx_top" \
        "${COMMON}/spi_cmd_parser.sv" \
        "${COMMON}/i2s_clock_master.sv" \
        "${COMMON}/i2s_slave_rx.sv" \
        "${COMMON}/i2s_serializer.sv" \
        "${COMMON}/nco.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_fir_interpolator.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_cic_interpolator.sv" \
        "${ROOT_DIR}/stage3_ddc_tx/tx_upconverter.sv" \
        "${ROOT_DIR}/full_duplex/rx_cic_decimator.sv" \
        "${ROOT_DIR}/full_duplex/rx_fir_decimator.sv" \
        "${ROOT_DIR}/full_duplex/ddc_fdx_top.sv"
fi
