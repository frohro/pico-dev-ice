#ifndef AWG_PROTOCOL_H_
#define AWG_PROTOCOL_H_

#include <stddef.h>
#include <stdint.h>

#define AWG_FPGA_SYNC 0xD5u
#define AWG_FPGA_PROTOCOL_VERSION 1u
#define AWG_FPGA_CLOCK_HZ 30720000u
#define AWG_MAX_FREQUENCY_HZ 15360000u

enum awg_fpga_command {
    AWG_FPGA_CMD_SET_FREQUENCY = 0x01,
    AWG_FPGA_CMD_SET_WAVEFORM = 0x10,
    AWG_FPGA_CMD_SET_AMPLITUDE = 0x11,
    AWG_FPGA_CMD_SET_OUTPUT = 0x12,
    AWG_FPGA_CMD_RESET_PHASE = 0x13,
    AWG_FPGA_CMD_SET_TEST_MODE = 0x14,
};

enum awg_waveform {
    AWG_WAVE_SINE = 0,
    AWG_WAVE_SQUARE = 1,
    AWG_WAVE_TRIANGLE = 2,
    AWG_WAVE_SAWTOOTH = 3,
};

static inline uint32_t awg_frequency_to_fcw(uint32_t frequency_hz)
{
    if (frequency_hz > AWG_MAX_FREQUENCY_HZ)
        frequency_hz = AWG_MAX_FREQUENCY_HZ;
    uint64_t scaled = (uint64_t)frequency_hz * (UINT64_C(1) << 32);
    return (uint32_t)((scaled + AWG_FPGA_CLOCK_HZ / 2u) / AWG_FPGA_CLOCK_HZ);
}

static inline void awg_put_le32(uint8_t *dst, uint32_t value)
{
    dst[0] = (uint8_t)value;
    dst[1] = (uint8_t)(value >> 8);
    dst[2] = (uint8_t)(value >> 16);
    dst[3] = (uint8_t)(value >> 24);
}

static inline size_t awg_make_u32_frame(uint8_t *frame,
                                        uint8_t command,
                                        uint32_t value)
{
    frame[0] = AWG_FPGA_SYNC;
    frame[1] = AWG_FPGA_PROTOCOL_VERSION;
    frame[2] = command;
    frame[3] = 4u;
    awg_put_le32(frame + 4u, value);
    return 8u;
}

#endif
