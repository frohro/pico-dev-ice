#!/usr/bin/env bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"

# Resolve SDK & TinyUSB paths across user home, sibling checkout, or /opt/devtools
if [ -z "${PICO_ICE_SDK_PATH:-}" ]; then
    if [ -f "${SCRIPT_DIR}/../pico-ice-sdk/cmake/preinit_pico_ice_sdk.cmake" ]; then
        export PICO_ICE_SDK_PATH="${SCRIPT_DIR}/../pico-ice-sdk"
    elif [ -f "${SCRIPT_DIR}/../../pico-ice-sdk/cmake/preinit_pico_ice_sdk.cmake" ]; then
        export PICO_ICE_SDK_PATH="${SCRIPT_DIR}/../../pico-ice-sdk"
    elif [ -f "/opt/devtools/pico-ice-sdk/cmake/preinit_pico_ice_sdk.cmake" ]; then
        export PICO_ICE_SDK_PATH="/opt/devtools/pico-ice-sdk"
    else
        export PICO_ICE_SDK_PATH="${SCRIPT_DIR}/../pico-ice-sdk"
    fi
fi

if [ -z "${PICO_SDK_PATH:-}" ]; then
    if [ -d "${HOME}/Projects/pico-sdk" ]; then
        export PICO_SDK_PATH="${HOME}/Projects/pico-sdk"
    elif [ -d "${HOME}/.pico-sdk/sdk/2.1.1" ]; then
        export PICO_SDK_PATH="${HOME}/.pico-sdk/sdk/2.1.1"
    elif [ -d "/opt/devtools/pico-sdk" ]; then
        export PICO_SDK_PATH="/opt/devtools/pico-sdk"
    fi
fi

# If arm-none-eabi-gcc is not in PATH, check common local toolchain locations
if ! command -v arm-none-eabi-gcc >/dev/null 2>&1; then
    if [ -d "${HOME}/.bin/arm-gnu-toolchain/bin" ]; then
        export PICO_TOOLCHAIN_PATH="${PICO_TOOLCHAIN_PATH:-${HOME}/.bin/arm-gnu-toolchain/bin}"
        export PATH="${HOME}/.bin/arm-gnu-toolchain/bin:${HOME}/.bin:${PATH}"
    elif [ -x "${HOME}/.bin/arm-none-eabi-gcc" ]; then
        export PATH="${HOME}/.bin:${PATH}"
    fi
fi

# Ensure pico-ice-sdk submodules (like tinyuf2) are initialized
if [ -d "${PICO_ICE_SDK_PATH}/.git" ] || [ -f "${PICO_ICE_SDK_PATH}/.git" ]; then
    if [ ! -f "${PICO_ICE_SDK_PATH}/lib/tinyuf2/src/uf2.h" ]; then
        echo "Initializing pico-ice-sdk tinyuf2 submodule..."
        git -C "${PICO_ICE_SDK_PATH}" submodule update --init --recursive lib/tinyuf2 || true
    fi
fi

# If the folder was moved or renamed, clear stale CMake cache
if [ -f "${BUILD_DIR}/CMakeCache.txt" ]; then
    cached_source_dir=$(grep "^CMAKE_HOME_DIRECTORY:INTERNAL=" "${BUILD_DIR}/CMakeCache.txt" 2>/dev/null | cut -d= -f2 || true)
    if [ -n "${cached_source_dir}" ] && [ "${cached_source_dir}" != "${SCRIPT_DIR}" ]; then
        echo "Detected moved/renamed directory. Clearing stale CMake cache..."
        rm -rf "${BUILD_DIR}/CMakeCache.txt" "${BUILD_DIR}/CMakeFiles"
    fi
fi

mkdir -p "${BUILD_DIR}"
cd "${BUILD_DIR}"

# Auto-discover RX and TX bitstreams from firmware/bitstreams/ or ../gateware/build/
RX_BITSTREAM="${FPGA_RX_BITSTREAM_BIN:-}"
if [ -z "${RX_BITSTREAM}" ]; then
    if [ -f "${SCRIPT_DIR}/bitstreams/ddc_sdr_rx.bin" ]; then
        RX_BITSTREAM="${SCRIPT_DIR}/bitstreams/ddc_sdr_rx.bin"
    elif [ -f "${SCRIPT_DIR}/../gateware/build/ddc_sdr_rx.bin" ]; then
        RX_BITSTREAM="${SCRIPT_DIR}/../gateware/build/ddc_sdr_rx.bin"
    fi
fi

TX_BITSTREAM="${FPGA_TX_BITSTREAM_BIN:-}"
if [ -z "${TX_BITSTREAM}" ]; then
    if [ -f "${SCRIPT_DIR}/bitstreams/ddc_sdr_tx.bin" ]; then
        TX_BITSTREAM="${SCRIPT_DIR}/bitstreams/ddc_sdr_tx.bin"
    elif [ -f "${SCRIPT_DIR}/../gateware/build/ddc_sdr_tx.bin" ]; then
        TX_BITSTREAM="${SCRIPT_DIR}/../gateware/build/ddc_sdr_tx.bin"
    fi
fi

FDX_BITSTREAM="${FPGA_FDX_BITSTREAM_BIN:-}"
if [ -z "${FDX_BITSTREAM}" ]; then
    if [ -f "${SCRIPT_DIR}/bitstreams/ddc_sdr_fdx.bin" ]; then
        FDX_BITSTREAM="${SCRIPT_DIR}/bitstreams/ddc_sdr_fdx.bin"
    elif [ -f "${SCRIPT_DIR}/../gateware/build/ddc_sdr_fdx.bin" ]; then
        FDX_BITSTREAM="${SCRIPT_DIR}/../gateware/build/ddc_sdr_fdx.bin"
    fi
fi

if [ -n "${FPGA_DEFAULT_IMAGE:-}" ]; then
    DEFAULT_IMAGE="${FPGA_DEFAULT_IMAGE}"
elif [ -n "${FDX_BITSTREAM}" ]; then
    DEFAULT_IMAGE="FDX"
else
    DEFAULT_IMAGE="RX"
fi

BOOT_MODE="${FPGA_BOOT_MODE:-}"
if [ -z "${BOOT_MODE}" ]; then
    if [ -n "${RX_BITSTREAM}" ] || [ -n "${TX_BITSTREAM}" ] || [ -n "${FDX_BITSTREAM}" ]; then
        BOOT_MODE="STORED"
    else
        BOOT_MODE="DFU"
        echo "Notice: No stored RX/TX/FDX bitstreams found; building DFU-only firmware."
    fi
fi

TINYUSB_ARG=""
if [ -n "${PICO_TINYUSB_PATH:-}" ]; then
    TINYUSB_ARG="-DPICO_TINYUSB_PATH=${PICO_TINYUSB_PATH}"
elif [ -d "${HOME}/tinyusb/src" ]; then
    TINYUSB_ARG="-DPICO_TINYUSB_PATH=${HOME}/tinyusb"
elif [ -d "/opt/devtools/tinyusb/src" ]; then
    TINYUSB_ARG="-DPICO_TINYUSB_PATH=/opt/devtools/tinyusb"
fi

PICO_ICE_SDK_ARG=""
if [ -n "${PICO_ICE_SDK_PATH:-}" ]; then
    PICO_ICE_SDK_ARG="-DPICO_ICE_SDK_PATH=${PICO_ICE_SDK_PATH}"
fi

PICOTOOL_ARG=""
if [ -f "${SCRIPT_DIR}/../ddc_sdr_firmware/build-picow/_deps/picotool/picotool" ]; then
    PICOTOOL_ARG="-DPICOTOOL_EXECUTABLE=${SCRIPT_DIR}/../ddc_sdr_firmware/build-picow/_deps/picotool/picotool"
elif [ -n "${PICO_NO_PICOTOOL:-}" ]; then
    PICOTOOL_ARG="-DPICO_NO_PICOTOOL=${PICO_NO_PICOTOOL}"
fi

cmake .. \
    -DPICO_BOARD=pico_dev_ice \
    -DPICO_DEV_ICE=1 \
    -DCMAKE_BUILD_TYPE=Release \
    -DFPGA_BOOT_MODE="${BOOT_MODE}" \
    -DFPGA_DEFAULT_IMAGE="${DEFAULT_IMAGE}" \
    -DFPGA_RX_BITSTREAM_BIN="${RX_BITSTREAM}" \
    -DFPGA_TX_BITSTREAM_BIN="${TX_BITSTREAM}" \
    -DFPGA_FDX_BITSTREAM_BIN="${FDX_BITSTREAM}" \
    ${TINYUSB_ARG} \
    ${PICO_ICE_SDK_ARG} \
    ${PICOTOOL_ARG}

make -j"$(nproc)"

echo ""
echo "=== Build Complete! ==="
if [ -f "${BUILD_DIR}/ddc_sdr.uf2" ]; then
    echo "Firmware UF2: ${BUILD_DIR}/ddc_sdr.uf2"
    ls -lh "${BUILD_DIR}/ddc_sdr.uf2"
else
    echo "Firmware ELF: ${BUILD_DIR}/ddc_sdr.elf"
    ls -lh "${BUILD_DIR}/ddc_sdr.elf"
fi
