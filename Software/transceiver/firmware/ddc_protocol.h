#ifndef DDC_PROTOCOL_H_
#define DDC_PROTOCOL_H_

#include <stddef.h>
#include <stdint.h>

#define DDC_FPGA_SYNC 0xD5u
#define DDC_FPGA_PROTOCOL_VERSION 1u
#define DDC_FPGA_FRAME_HEADER_LEN 4u
#define DDC_FPGA_CLOCK_HZ 30720000u
#define DDC_FPGA_MAX_FREQUENCY_HZ 30000000u
#define DDC_PGA_MAX_CODE 0x0fu
#define DDC_TX_GAIN_MAX 0xffu

enum ddc_fpga_command {
    DDC_FPGA_CMD_SET_FREQUENCY = 0x01,
    DDC_FPGA_CMD_SET_SAMPLE_RATE = 0x02,
    DDC_FPGA_CMD_GET_STATUS = 0x03,
    DDC_FPGA_CMD_CLEAR_OTR = 0x04,
    DDC_FPGA_CMD_SET_TX_CTRL = 0x05,
    DDC_FPGA_CMD_SET_TX_GAIN = 0x06,
    DDC_FPGA_CMD_SET_TX_FREQUENCY = 0x07
};

enum ddc_tx_mode {
    DDC_TX_MODE_IQ = 0u,
    DDC_TX_MODE_CW = 1u,
    DDC_TX_MODE_TONE = 2u
};

/* The automatic overload path uses only verified gain states. */
static inline uint8_t ddc_pga_next_otr_code(uint8_t pga_code)
{
    switch (pga_code & DDC_PGA_MAX_CODE) {
    case 0x0u:
        return 0x1u;
    case 0x1u:
        return 0x3u;
    case 0x3u:
        return 0xfu;
    default:
        return 0xfu;
    }
}

static inline uint8_t ddc_pga_previous_otr_code(uint8_t pga_code)
{
    switch (pga_code & DDC_PGA_MAX_CODE) {
    case 0x1u:
        return 0x0u;
    case 0x3u:
        return 0x1u;
    case 0xfu:
        return 0x3u;
    default:
        return 0x0u;
    }
}

static inline void ddc_put_le32(uint8_t *dst, uint32_t value)
{
    dst[0] = (uint8_t)value;
    dst[1] = (uint8_t)(value >> 8);
    dst[2] = (uint8_t)(value >> 16);
    dst[3] = (uint8_t)(value >> 24);
}

static inline uint32_t ddc_get_le32(const uint8_t *src)
{
    return (uint32_t)src[0]
         | ((uint32_t)src[1] << 8)
         | ((uint32_t)src[2] << 16)
         | ((uint32_t)src[3] << 24);
}

static inline uint32_t ddc_frequency_to_fcw(uint32_t frequency_hz)
{
    uint64_t scaled_frequency = (uint64_t)frequency_hz * (UINT64_C(1) << 32);
    return (uint32_t)((scaled_frequency + DDC_FPGA_CLOCK_HZ / 2u)
                    / DDC_FPGA_CLOCK_HZ);
}

static inline uint32_t ddc_make_tx_ctrl_value(bool tx_enable,
                                              uint8_t tx_mode,
                                              bool cw_key)
{
    return (tx_enable ? 1u : 0u)
         | (((uint32_t)(tx_mode & 0x03u)) << 1)
         | (cw_key ? (1u << 3) : 0u);
}

static inline size_t ddc_make_u32_command(uint8_t *frame,
                                          uint8_t command,
                                          uint32_t value)
{
    frame[0] = DDC_FPGA_SYNC;
    frame[1] = DDC_FPGA_PROTOCOL_VERSION;
    frame[2] = command;
    frame[3] = 4u;
    ddc_put_le32(frame + DDC_FPGA_FRAME_HEADER_LEN, value);
    return DDC_FPGA_FRAME_HEADER_LEN + 4u;
}

#endif
