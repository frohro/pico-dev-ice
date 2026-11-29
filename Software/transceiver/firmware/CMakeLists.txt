cmake_minimum_required(VERSION 3.13)

if(NOT DEFINED PICO_ICE_SDK_PATH OR PICO_ICE_SDK_PATH STREQUAL "")
    if(DEFINED ENV{PICO_ICE_SDK_PATH} AND NOT "$ENV{PICO_ICE_SDK_PATH}" STREQUAL "")
        set(PICO_ICE_SDK_PATH "$ENV{PICO_ICE_SDK_PATH}")
    elseif(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../pico-ice-sdk/cmake/preinit_pico_ice_sdk.cmake")
        set(PICO_ICE_SDK_PATH "${CMAKE_CURRENT_SOURCE_DIR}/../pico-ice-sdk")
    elseif(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../../pico-ice-sdk/cmake/preinit_pico_ice_sdk.cmake")
        set(PICO_ICE_SDK_PATH "${CMAKE_CURRENT_SOURCE_DIR}/../../pico-ice-sdk")
    elseif(EXISTS "/opt/devtools/pico-ice-sdk/cmake/preinit_pico_ice_sdk.cmake")
        set(PICO_ICE_SDK_PATH "/opt/devtools/pico-ice-sdk")
    else()
        set(PICO_ICE_SDK_PATH "${CMAKE_CURRENT_SOURCE_DIR}/../pico-ice-sdk")
    endif()
endif()

if(NOT EXISTS "${PICO_ICE_SDK_PATH}/cmake/preinit_pico_ice_sdk.cmake")
    message(FATAL_ERROR
        "PICO_ICE_SDK_PATH must point to a Dev-iCE SDK checkout containing "
        "cmake/preinit_pico_ice_sdk.cmake")
endif()

if(NOT DEFINED PICO_SDK_PATH OR PICO_SDK_PATH STREQUAL "")
    if(DEFINED ENV{PICO_SDK_PATH} AND NOT "$ENV{PICO_SDK_PATH}" STREQUAL "")
        set(PICO_SDK_PATH "$ENV{PICO_SDK_PATH}")
    elseif(EXISTS "${PICO_ICE_SDK_PATH}/lib/pico-sdk/external/pico_sdk_import.cmake")
        set(PICO_SDK_PATH "${PICO_ICE_SDK_PATH}/lib/pico-sdk")
    elseif(EXISTS "/opt/devtools/pico-sdk/external/pico_sdk_import.cmake")
        set(PICO_SDK_PATH "/opt/devtools/pico-sdk")
    else()
        set(PICO_SDK_PATH "${PICO_ICE_SDK_PATH}/lib/pico-sdk")
    endif()
endif()

if(NOT DEFINED PICO_TINYUSB_PATH AND DEFINED ENV{PICO_TINYUSB_PATH})
    set(PICO_TINYUSB_PATH "$ENV{PICO_TINYUSB_PATH}" CACHE PATH
        "Path to the TinyUSB checkout used by the DDC firmware")
elseif(NOT DEFINED PICO_TINYUSB_PATH AND DEFINED ENV{HOME}
       AND EXISTS "$ENV{HOME}/tinyusb/src/tusb.h"
       AND EXISTS "$ENV{HOME}/tinyusb/hw/bsp/rp2040")
    set(PICO_TINYUSB_PATH "$ENV{HOME}/tinyusb" CACHE PATH
        "Path to the TinyUSB checkout used by the DDC firmware")
elseif(NOT DEFINED PICO_TINYUSB_PATH
       AND EXISTS "/opt/devtools/tinyusb/src/tusb.h"
       AND EXISTS "/opt/devtools/tinyusb/hw/bsp/rp2040")
    set(PICO_TINYUSB_PATH "/opt/devtools/tinyusb" CACHE PATH
        "Path to the TinyUSB checkout used by the DDC firmware")
endif()

include(${PICO_ICE_SDK_PATH}/cmake/preinit_pico_ice_sdk.cmake)
include(${PICO_SDK_PATH}/external/pico_sdk_import.cmake)

project(ddc_sdr C CXX ASM)
set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)

pico_sdk_init()
add_subdirectory(${PICO_ICE_SDK_PATH} pico-ice-sdk)

set(FPGA_BITSTREAM_BIN "" CACHE FILEPATH
    "Legacy packed iCE40 bitstream (.bin), used as the stored RX image")
set(_default_rx_bin "")
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/bitstreams/ddc_sdr_rx.bin")
    set(_default_rx_bin "${CMAKE_CURRENT_SOURCE_DIR}/bitstreams/ddc_sdr_rx.bin")
endif()
set(_default_tx_bin "")
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/bitstreams/ddc_sdr_tx.bin")
    set(_default_tx_bin "${CMAKE_CURRENT_SOURCE_DIR}/bitstreams/ddc_sdr_tx.bin")
endif()
set(_default_fdx_bin "")
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/bitstreams/ddc_sdr_fdx.bin")
    set(_default_fdx_bin "${CMAKE_CURRENT_SOURCE_DIR}/bitstreams/ddc_sdr_fdx.bin")
endif()

set(FPGA_RX_BITSTREAM_BIN "${_default_rx_bin}" CACHE FILEPATH
    "Packed iCE40 RX bitstream (.bin) to embed in the RP2040 firmware")
set(FPGA_TX_BITSTREAM_BIN "${_default_tx_bin}" CACHE FILEPATH
    "Packed iCE40 TX bitstream (.bin) to embed in the RP2040 firmware")
set(FPGA_FDX_BITSTREAM_BIN "${_default_fdx_bin}" CACHE FILEPATH
    "Packed iCE40 full-duplex bitstream (.bin) to embed in the RP2040 firmware")
set(_fpga_boot_mode_default "DFU")
if(FPGA_BITSTREAM_BIN OR FPGA_RX_BITSTREAM_BIN OR FPGA_TX_BITSTREAM_BIN OR FPGA_FDX_BITSTREAM_BIN)
    set(_fpga_boot_mode_default "STORED")
endif()
set(FPGA_BOOT_MODE "${_fpga_boot_mode_default}" CACHE STRING
    "FPGA boot source: STORED loads an embedded image, DFU waits for dfu-util")
set_property(CACHE FPGA_BOOT_MODE PROPERTY STRINGS STORED DFU)
if(NOT FPGA_BOOT_MODE STREQUAL "STORED" AND NOT FPGA_BOOT_MODE STREQUAL "DFU")
    message(FATAL_ERROR "FPGA_BOOT_MODE must be STORED or DFU")
endif()
set(_fpga_default_image_init "RX")
if(FPGA_FDX_BITSTREAM_BIN)
    set(_fpga_default_image_init "FDX")
endif()
set(FPGA_DEFAULT_IMAGE "${_fpga_default_image_init}" CACHE STRING
    "Stored FPGA image selected at boot: RX, TX, or FDX")
set_property(CACHE FPGA_DEFAULT_IMAGE PROPERTY STRINGS RX TX FDX)
if(NOT FPGA_DEFAULT_IMAGE STREQUAL "RX" AND NOT FPGA_DEFAULT_IMAGE STREQUAL "TX"
   AND NOT FPGA_DEFAULT_IMAGE STREQUAL "FDX")
    message(FATAL_ERROR "FPGA_DEFAULT_IMAGE must be RX, TX, or FDX")
endif()

if(FPGA_BITSTREAM_BIN AND FPGA_RX_BITSTREAM_BIN)
    message(FATAL_ERROR
        "Use FPGA_RX_BITSTREAM_BIN instead of the legacy FPGA_BITSTREAM_BIN")
endif()
if(FPGA_BITSTREAM_BIN)
    set(FPGA_RX_BITSTREAM_BIN "${FPGA_BITSTREAM_BIN}")
endif()

set(DDC_GENERATED_INCLUDES)
set(DDC_BITSTREAM_HEADERS)
function(ddc_add_bitstream_header input_file output_file symbol definition)
    if(NOT EXISTS "${input_file}")
        message(FATAL_ERROR "Configured FPGA bitstream file does not exist: ${input_file}")
    endif()
    find_package(Python3 COMPONENTS Interpreter REQUIRED)
    set(header_path ${CMAKE_CURRENT_BINARY_DIR}/${output_file})
    add_custom_command(
        OUTPUT ${header_path}
        COMMAND ${Python3_EXECUTABLE}
                ${CMAKE_CURRENT_SOURCE_DIR}/tools/bin2header.py
                ${input_file}
                ${header_path}
                ${symbol}
        DEPENDS ${input_file}
                ${CMAKE_CURRENT_SOURCE_DIR}/tools/bin2header.py
        VERBATIM
        )
    list(APPEND DDC_BITSTREAM_HEADERS ${header_path})
    set(DDC_BITSTREAM_HEADERS ${DDC_BITSTREAM_HEADERS} PARENT_SCOPE)
    set(${definition} 1 PARENT_SCOPE)
endfunction()

if(FPGA_RX_BITSTREAM_BIN)
    ddc_add_bitstream_header(${FPGA_RX_BITSTREAM_BIN}
        fpga_bitstream_rx.h ddc_fpga_rx_bitstream DDC_HAS_STORED_RX)
endif()
if(FPGA_TX_BITSTREAM_BIN)
    ddc_add_bitstream_header(${FPGA_TX_BITSTREAM_BIN}
        fpga_bitstream_tx.h ddc_fpga_tx_bitstream DDC_HAS_STORED_TX)
endif()
if(FPGA_FDX_BITSTREAM_BIN)
    ddc_add_bitstream_header(${FPGA_FDX_BITSTREAM_BIN}
        fpga_bitstream_fdx.h ddc_fpga_fdx_bitstream DDC_HAS_STORED_FDX)
endif()
if(DDC_BITSTREAM_HEADERS)
    add_custom_target(ddc_fpga_bitstream_headers DEPENDS ${DDC_BITSTREAM_HEADERS})
    set(DDC_GENERATED_INCLUDES ${CMAKE_CURRENT_BINARY_DIR})
endif()

if(FPGA_BOOT_MODE STREQUAL "STORED" AND NOT DDC_BITSTREAM_HEADERS)
    message(FATAL_ERROR
        "FPGA_BOOT_MODE=STORED requires FPGA_RX_BITSTREAM_BIN, FPGA_TX_BITSTREAM_BIN, or FPGA_FDX_BITSTREAM_BIN")
endif()
if(FPGA_BOOT_MODE STREQUAL "STORED" AND FPGA_DEFAULT_IMAGE STREQUAL "RX"
   AND NOT FPGA_RX_BITSTREAM_BIN)
    message(FATAL_ERROR
        "FPGA_DEFAULT_IMAGE=RX requires FPGA_RX_BITSTREAM_BIN in STORED mode")
endif()
if(FPGA_BOOT_MODE STREQUAL "STORED" AND FPGA_DEFAULT_IMAGE STREQUAL "TX"
   AND NOT FPGA_TX_BITSTREAM_BIN)
    message(FATAL_ERROR
        "FPGA_DEFAULT_IMAGE=TX requires FPGA_TX_BITSTREAM_BIN in STORED mode")
endif()
if(FPGA_BOOT_MODE STREQUAL "STORED" AND FPGA_DEFAULT_IMAGE STREQUAL "FDX"
   AND NOT FPGA_FDX_BITSTREAM_BIN)
    message(FATAL_ERROR
        "FPGA_DEFAULT_IMAGE=FDX requires FPGA_FDX_BITSTREAM_BIN in STORED mode")
endif()
if(NOT DDC_BITSTREAM_HEADERS)
    message(STATUS
        "No stored FPGA bitstream set; firmware will wait for a DFU-loaded FPGA")
endif()

add_executable(${CMAKE_PROJECT_NAME}
    main.c
    usb_descriptors.c
    )
pico_generate_pio_header(${CMAKE_PROJECT_NAME}
    ${CMAKE_CURRENT_SOURCE_DIR}/i2s_rx.pio
    )
pico_generate_pio_header(${CMAKE_PROJECT_NAME}
    ${CMAKE_CURRENT_SOURCE_DIR}/i2s_tx.pio
    )
if(DDC_BITSTREAM_HEADERS)
    add_dependencies(${CMAKE_PROJECT_NAME} ddc_fpga_bitstream_headers)
endif()
if(DDC_HAS_STORED_RX)
    target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE DDC_HAS_STORED_RX=1)
endif()
if(DDC_HAS_STORED_TX)
    target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE DDC_HAS_STORED_TX=1)
endif()
if(DDC_HAS_STORED_FDX)
    target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE DDC_HAS_STORED_FDX=1)
endif()
if(FPGA_BOOT_MODE STREQUAL "STORED")
    target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE DDC_FPGA_BOOT_FROM_STORED=1)
endif()
if(FPGA_DEFAULT_IMAGE STREQUAL "FDX")
    target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE DDC_DEFAULT_FPGA_FDX=1)
elseif(FPGA_DEFAULT_IMAGE STREQUAL "TX")
    target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE DDC_DEFAULT_FPGA_TX=1)
endif()
target_include_directories(${CMAKE_PROJECT_NAME} PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${DDC_GENERATED_INCLUDES}
    ${PICO_TINYUSB_PATH}/hw
    ${PICO_TINYUSB_PATH}/src
    )
target_compile_options(${CMAKE_PROJECT_NAME} PRIVATE
    "$<$<COMPILE_LANGUAGE:C,CXX>:-include;stddef.h>"
    )
target_link_libraries(${CMAKE_PROJECT_NAME}
    pico_ice_preinit_common
    pico_ice_sdk
    pico_ice_usb
    hardware_clocks
    hardware_dma
    hardware_irq
    hardware_pio
    pico_multicore
    pico_stdlib
    tinyusb_device
    tinyusb_board
    )
pico_add_extra_outputs(${CMAKE_PROJECT_NAME})
pico_enable_stdio_usb(${CMAKE_PROJECT_NAME} 0)
pico_enable_stdio_uart(${CMAKE_PROJECT_NAME} 0)
