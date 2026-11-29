#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bsp/board_api.h"
#include "tusb.h"

#include "hardware/clocks.h"
#include "hardware/dma.h"
#include "hardware/gpio.h"
#include "hardware/irq.h"
#include "hardware/pio.h"
#include "hardware/spi.h"
#include "hardware/sync.h"
#include "hardware/vreg.h"
#include "pico/stdlib.h"
#include "pico/bootrom.h"

#include "boards.h"
#include "agc_control.h"
#include "ddc_protocol.h"
#include "ice_cram.h"
#include "ice_fpga.h"
#include "ice_fpga_data.h"
#include "ice_spi.h"
#include "ice_usb.h"
#include "i2s_rx.pio.h"
#include "i2s_tx.pio.h"
#ifdef DDC_HAS_STORED_RX
#include "fpga_bitstream_rx.h"
#endif
#ifdef DDC_HAS_STORED_TX
#include "fpga_bitstream_tx.h"
#endif
#ifdef DDC_HAS_STORED_FDX
#include "fpga_bitstream_fdx.h"
#endif

#define DDC_I2S_DATA_PIN 14
#define DDC_I2S_TX_PIN 13
#define DDC_I2S_BCK_PIN 15
#define DDC_I2S_WS_PIN 16
#define DDC_TR_PIN 28
#define DDC_REF_PIN 26
#define DDC_FPGA_INT_PIN 0
#define DDC_PGA_GPIO_BASE 8
#define DDC_PGA_GPIO_COUNT 4
#define DDC_DEFAULT_SAMPLE_RATE 48000u
#define DDC_RUNTIME_SPI_BAUD_HZ 10000000u
#define DDC_MAX_WORDS_PER_BUFFER 192u
#define DDC_AUDIO_CAPTURE_INTERFACE 3u
#define DDC_AUDIO_PLAYBACK_INTERFACE 4u
#define DDC_AUDIO_CAPTURE_FU_ID 0x02u
#define DDC_AUDIO_PLAYBACK_FU_ID 0x12u
#define DDC_LINE_BUFFER_SIZE 80u
#define DDC_DEFAULT_TX_TIMEOUT_MS 180000u

typedef enum {
    DDC_FPGA_IMAGE_RX,
    DDC_FPGA_IMAGE_TX,
    DDC_FPGA_IMAGE_FDX,
    DDC_FPGA_IMAGE_DFU,
} ddc_fpga_image_t;

typedef struct {
    const uint8_t *data;
    size_t size;
} ddc_fpga_bitstream_t;

/* RX ping-pong DMA buffers */
static uint32_t audio_buffer_a[DDC_MAX_WORDS_PER_BUFFER];
static uint32_t audio_buffer_b[DDC_MAX_WORDS_PER_BUFFER];

/* TX ping-pong DMA buffers (mirrors RX) + zeroed silence fallback */
static uint32_t tx_audio_buffer_a[DDC_MAX_WORDS_PER_BUFFER];
static uint32_t tx_audio_buffer_b[DDC_MAX_WORDS_PER_BUFFER];
static uint32_t tx_silence_buffer[DDC_MAX_WORDS_PER_BUFFER];

static uint g_pio_offset;
static uint g_tx_pio_offset;
static int dma_channel_a = -1;
static int dma_channel_b = -1;
static int tx_dma_channel_a = -1;
static int tx_dma_channel_b = -1;
static dma_channel_config rx_dma_cfg_a;
static dma_channel_config rx_dma_cfg_b;
static dma_channel_config tx_dma_cfg_a;
static dma_channel_config tx_dma_cfg_b;

static volatile uint32_t words_per_buffer = 96u;
static volatile uint32_t ready_buffers;
static volatile bool tx_buf_a_full;
static volatile bool tx_buf_b_full;
static volatile bool tx_a_playing_audio;
static volatile bool tx_b_playing_audio;
static volatile uint32_t tx_dma_completions;
static volatile uint32_t tx_underflows;

static bool i2s_running;
static bool tx_running;
static bool runtime_spi_ready;
static bool fpga_ready;
static bool update_prepared;
static ddc_fpga_image_t active_fpga_image = DDC_FPGA_IMAGE_DFU;
static uint32_t sample_rate = DDC_DEFAULT_SAMPLE_RATE;
static volatile bool fpga_interrupt_pending;
static ddc_agc_state_t agc_state;

/* Half-duplex TX / PTT state */
static bool ptt_active;
static uint32_t tx_frequency_hz; /* 0 = follow RX last_frequency_hz */
static uint8_t tx_gain = DDC_TX_GAIN_MAX;
static uint8_t tx_mode = DDC_TX_MODE_IQ;
static bool cw_key_down;
static uint32_t tx_timeout_ms = DDC_DEFAULT_TX_TIMEOUT_MS;
static uint64_t tx_started_ms;

static uint8_t capture_alt;
static uint8_t playback_alt;
static uint32_t audio_requested_rate = DDC_DEFAULT_SAMPLE_RATE;
static uint8_t rx_mute[3];
static uint8_t tx_mute[3];

static char line_buffer[DDC_LINE_BUFFER_SIZE];
static uint8_t line_length;
static bool ready_message_sent;
static uint32_t last_frequency_hz;
static uint32_t freq_cmd_count;

static bool fpga_write_command(uint8_t command, uint32_t value);
static bool ptt_set(bool enable);

static bool fpga_get_stored_image(ddc_fpga_image_t image,
                                  ddc_fpga_bitstream_t *bitstream)
{
    if (bitstream == NULL) {
        return false;
    }

    switch (image) {
    case DDC_FPGA_IMAGE_RX:
#ifdef DDC_HAS_STORED_RX
        bitstream->data = ddc_fpga_rx_bitstream;
        bitstream->size = DDC_FPGA_RX_BITSTREAM_SIZE;
        return true;
#else
        return false;
#endif
    case DDC_FPGA_IMAGE_TX:
#ifdef DDC_HAS_STORED_TX
        bitstream->data = ddc_fpga_tx_bitstream;
        bitstream->size = DDC_FPGA_TX_BITSTREAM_SIZE;
        return true;
#else
        return false;
#endif
    case DDC_FPGA_IMAGE_FDX:
#ifdef DDC_HAS_STORED_FDX
        bitstream->data = ddc_fpga_fdx_bitstream;
        bitstream->size = DDC_FPGA_FDX_BITSTREAM_SIZE;
        return true;
#else
        return false;
#endif
    default:
        return false;
    }
}

static const char *fpga_image_name(ddc_fpga_image_t image)
{
    switch (image) {
    case DDC_FPGA_IMAGE_RX:
        return "RX";
    case DDC_FPGA_IMAGE_TX:
        return "TX";
    case DDC_FPGA_IMAGE_FDX:
        return "FDX";
    default:
        return "DFU";
    }
}

static const char *tx_mode_name(uint8_t mode)
{
    switch (mode) {
    case DDC_TX_MODE_CW:
        return "CW";
    case DDC_TX_MODE_TONE:
        return "TONE";
    default:
        return "IQ";
    }
}

static void tr_set_receive(bool receive)
{
    gpio_put(DDC_TR_PIN, receive ? 1u : 0u);
}

static void pga_set_code(uint8_t code)
{
    code &= DDC_PGA_MAX_CODE;
    for (uint gpio = DDC_PGA_GPIO_BASE;
         gpio < DDC_PGA_GPIO_BASE + DDC_PGA_GPIO_COUNT;
         gpio++) {
        gpio_put(gpio, (code >> (gpio - DDC_PGA_GPIO_BASE)) & 1u);
    }
}

static void fpga_interrupt_handler(uint gpio, uint32_t events)
{
    (void)gpio;
    (void)events;
    if (ptt_active) {
        return;
    }
    fpga_interrupt_pending = true;
}

static void handle_fpga_interrupt(void)
{
    if (ptt_active || !fpga_interrupt_pending || !fpga_ready || !runtime_spi_ready) {
        return;
    }

    fpga_interrupt_pending = false;
    if (ddc_agc_on_otr(&agc_state))
        pga_set_code(agc_state.pga_code);
    fpga_write_command(DDC_FPGA_CMD_CLEAR_OTR, 1u);
}

static void agc_task(void)
{
    bool fpga_int_high;
    uint64_t now_ms;

    if (ptt_active || !fpga_ready || update_prepared)
        return;

    fpga_int_high = gpio_get(DDC_FPGA_INT_PIN);
    now_ms = time_us_64() / 1000u;
    if (ddc_agc_tick(&agc_state, fpga_int_high, now_ms))
        pga_set_code(agc_state.pga_code);
}

static void cdc_write(const char *text)
{
    tud_cdc_write_str(text);
    tud_cdc_write_flush();
}

static void dma_handler(void)
{
    uint32_t status = dma_hw->ints0;

    if (status & (1u << dma_channel_a)) {
        dma_hw->ints0 = 1u << dma_channel_a;
        dma_channel_set_write_addr(dma_channel_a, audio_buffer_a, false);
        dma_channel_set_trans_count(dma_channel_a, words_per_buffer, false);
        ready_buffers |= 1u;
    }
    if (status & (1u << dma_channel_b)) {
        dma_hw->ints0 = 1u << dma_channel_b;
        dma_channel_set_write_addr(dma_channel_b, audio_buffer_b, false);
        dma_channel_set_trans_count(dma_channel_b, words_per_buffer, false);
        ready_buffers |= 2u;
    }

    if (tx_dma_channel_a >= 0 && (status & (1u << tx_dma_channel_a))) {
        dma_hw->ints0 = 1u << tx_dma_channel_a;
        tx_dma_completions++;
        if (tx_a_playing_audio) {
            tx_buf_a_full = false;
            tx_a_playing_audio = false;
            dma_channel_set_read_addr(tx_dma_channel_a, tx_silence_buffer, false);
        } else if (tx_buf_a_full) {
            tx_a_playing_audio = true;
            dma_channel_set_read_addr(tx_dma_channel_a, tx_audio_buffer_a, false);
        } else {
            if (ptt_active) {
                tx_underflows++;
            }
            dma_channel_set_read_addr(tx_dma_channel_a, tx_silence_buffer, false);
        }
        dma_channel_set_trans_count(tx_dma_channel_a, words_per_buffer, false);
    }

    if (tx_dma_channel_b >= 0 && (status & (1u << tx_dma_channel_b))) {
        dma_hw->ints0 = 1u << tx_dma_channel_b;
        tx_dma_completions++;
        if (tx_b_playing_audio) {
            tx_buf_b_full = false;
            tx_b_playing_audio = false;
            dma_channel_set_read_addr(tx_dma_channel_b, tx_silence_buffer, false);
        } else if (tx_buf_b_full) {
            tx_b_playing_audio = true;
            dma_channel_set_read_addr(tx_dma_channel_b, tx_audio_buffer_b, false);
        } else {
            if (ptt_active) {
                tx_underflows++;
            }
            dma_channel_set_read_addr(tx_dma_channel_b, tx_silence_buffer, false);
        }
        dma_channel_set_trans_count(tx_dma_channel_b, words_per_buffer, false);
    }
}

/* Shared I2S pins configured once with stable pulls to avoid RX/TX glitches */
static void i2s_pins_configure_once(void)
{
    pio_gpio_init(pio0, DDC_I2S_TX_PIN);
    pio_gpio_init(pio0, DDC_I2S_DATA_PIN);
    pio_gpio_init(pio0, DDC_I2S_BCK_PIN);
    pio_gpio_init(pio0, DDC_I2S_WS_PIN);
    gpio_pull_up(DDC_I2S_DATA_PIN);
    gpio_pull_up(DDC_I2S_BCK_PIN);
    gpio_pull_up(DDC_I2S_WS_PIN);
    gpio_disable_pulls(DDC_I2S_TX_PIN);
}

static void i2s_configure(void)
{
    pio_sm_set_consecutive_pindirs(pio0, 0, DDC_I2S_DATA_PIN, 3, false);

    pio_sm_config config = i2s_rx_program_get_default_config(g_pio_offset);
    sm_config_set_in_pins(&config, DDC_I2S_DATA_PIN);
    sm_config_set_in_shift(&config, false, true, 32);
    sm_config_set_clkdiv(&config, 1.0f);
    pio_sm_init(pio0, 0, g_pio_offset, &config);
}

static void dma_stop_pair(int ch_a, int ch_b)
{
    uint32_t mask;

    if (ch_a < 0 || ch_b < 0) {
        return;
    }
    mask = (1u << (uint)ch_a) | (1u << (uint)ch_b);

    /* Break ping-pong chaining and disable triggers before aborting (RP2040-E13 safe). */
    dma_set_irq0_channel_mask_enabled(mask, false);
    hw_write_masked(&dma_hw->ch[ch_a].al1_ctrl,
                    ((uint32_t)ch_a << DMA_CH0_CTRL_TRIG_CHAIN_TO_LSB),
                    DMA_CH0_CTRL_TRIG_CHAIN_TO_BITS | DMA_CH0_CTRL_TRIG_EN_BITS);
    hw_write_masked(&dma_hw->ch[ch_b].al1_ctrl,
                    ((uint32_t)ch_b << DMA_CH0_CTRL_TRIG_CHAIN_TO_LSB),
                    DMA_CH0_CTRL_TRIG_CHAIN_TO_BITS | DMA_CH0_CTRL_TRIG_EN_BITS);

    dma_hw->abort = mask;
    while ((dma_hw->ch[ch_a].ctrl_trig | dma_hw->ch[ch_b].ctrl_trig) &
           DMA_CH0_CTRL_TRIG_BUSY_BITS) {
        tight_loop_contents();
    }
    hw_set_bits(&dma_hw->ch[ch_a].al1_ctrl,
                DMA_CH0_CTRL_TRIG_WRITE_ERROR_BITS | DMA_CH0_CTRL_TRIG_READ_ERROR_BITS);
    hw_set_bits(&dma_hw->ch[ch_b].al1_ctrl,
                DMA_CH0_CTRL_TRIG_WRITE_ERROR_BITS | DMA_CH0_CTRL_TRIG_READ_ERROR_BITS);
    dma_hw->intr = mask;
}

static void i2s_stop(void)
{
    uint32_t saved_interrupts;

    if (dma_channel_a < 0 || dma_channel_b < 0) {
        return;
    }

    saved_interrupts = save_and_disable_interrupts();
    pio_sm_set_enabled(pio0, 0, false);
    dma_stop_pair(dma_channel_a, dma_channel_b);
    pio_sm_clear_fifos(pio0, 0);
    ready_buffers = 0;
    i2s_running = false;
    if (!tx_running) {
        irq_set_enabled(DMA_IRQ_0, false);
    }
    restore_interrupts(saved_interrupts);
}

static void i2s_start(void)
{
    uint32_t saved_interrupts;
    uint32_t mask;

    if (i2s_running || !fpga_ready || capture_alt == 0) {
        return;
    }

    saved_interrupts = save_and_disable_interrupts();
    i2s_configure();
    mask = (1u << (uint)dma_channel_a) | (1u << (uint)dma_channel_b);
    dma_channel_configure(dma_channel_a, &rx_dma_cfg_a, audio_buffer_a,
                          &pio0->rxf[0], words_per_buffer, false);
    dma_channel_configure(dma_channel_b, &rx_dma_cfg_b, audio_buffer_b,
                          &pio0->rxf[0], words_per_buffer, false);
    dma_hw->intr = mask;
    dma_set_irq0_channel_mask_enabled(mask, true);
    pio_sm_restart(pio0, 0);
    pio_sm_exec(pio0, 0, pio_encode_jmp(g_pio_offset));
    pio_sm_set_enabled(pio0, 0, true);
    ready_buffers = 0;
    i2s_running = true;
    irq_set_enabled(DMA_IRQ_0, true);
    dma_channel_start(dma_channel_a);
    restore_interrupts(saved_interrupts);
}

static void tx_configure(void)
{
    pio_sm_set_consecutive_pindirs(pio0, 1, DDC_I2S_DATA_PIN, 3, false);
    pio_sm_set_consecutive_pindirs(pio0, 1, DDC_I2S_TX_PIN, 1, true);

    pio_sm_config config = i2s_tx_program_get_default_config(g_tx_pio_offset);
    sm_config_set_in_pins(&config, DDC_I2S_DATA_PIN);
    sm_config_set_out_pins(&config, DDC_I2S_TX_PIN, 1);
    sm_config_set_out_shift(&config, false, true, 32);
    sm_config_set_fifo_join(&config, PIO_FIFO_JOIN_TX);
    sm_config_set_clkdiv(&config, 1.0f);
    pio_sm_init(pio0, 1, g_tx_pio_offset, &config);
}

static void tx_stop(void)
{
    uint32_t saved_interrupts = save_and_disable_interrupts();

    pio_sm_set_enabled(pio0, 1, false);
    dma_stop_pair(tx_dma_channel_a, tx_dma_channel_b);
    pio_sm_clear_fifos(pio0, 1);
    tx_buf_a_full = false;
    tx_buf_b_full = false;
    tx_a_playing_audio = false;
    tx_b_playing_audio = false;
    tx_running = false;
    if (!i2s_running) {
        irq_set_enabled(DMA_IRQ_0, false);
    }
    restore_interrupts(saved_interrupts);
}

static void tx_fill_buffer_from_usb(uint32_t *dst, uint32_t words)
{
    uint8_t packet[CFG_TUD_AUDIO_FUNC_1_EP_OUT_SZ_MAX];
    uint16_t needed_bytes = (uint16_t)(words * 2u);
    uint16_t received = tud_audio_read(packet, needed_bytes);
    uint32_t out_idx = 0;

    received -= (uint16_t)(received % 4u);
    for (uint16_t offset = 0; offset < received && (out_idx + 1u) < words; offset += 4u) {
        uint32_t left = (uint32_t)packet[offset]
                      | ((uint32_t)packet[offset + 1u] << 8);
        uint32_t right = (uint32_t)packet[offset + 2u]
                       | ((uint32_t)packet[offset + 3u] << 8);
        if (tx_mute[0] || tx_mute[1]) {
            left = 0u;
        }
        if (tx_mute[0] || tx_mute[2]) {
            right = 0u;
        }
        dst[out_idx++] = left << 16;
        dst[out_idx++] = right << 16;
    }
    while (out_idx < words) {
        dst[out_idx++] = 0u;
    }
}

static void tx_start(void)
{
    uint32_t bytes_needed = words_per_buffer * 2u;
    const void *read_a;
    const void *read_b;
    uint32_t saved_interrupts;
    uint32_t mask;

    if (tx_running || !fpga_ready || (playback_alt == 0 && !ptt_active)) {
        return;
    }

    tx_buf_a_full = false;
    tx_buf_b_full = false;

    if (playback_alt != 0 && tud_audio_mounted() && tud_audio_available() >= bytes_needed) {
        tx_fill_buffer_from_usb(tx_audio_buffer_a, words_per_buffer);
        tx_a_playing_audio = true;
        read_a = tx_audio_buffer_a;
    } else {
        tx_a_playing_audio = false;
        read_a = tx_silence_buffer;
    }

    if (playback_alt != 0 && tud_audio_mounted() && tud_audio_available() >= bytes_needed) {
        tx_fill_buffer_from_usb(tx_audio_buffer_b, words_per_buffer);
        tx_b_playing_audio = true;
        read_b = tx_audio_buffer_b;
    } else {
        tx_b_playing_audio = false;
        read_b = tx_silence_buffer;
    }

    saved_interrupts = save_and_disable_interrupts();
    tx_configure();
    mask = (1u << (uint)tx_dma_channel_a) | (1u << (uint)tx_dma_channel_b);
    dma_channel_configure(tx_dma_channel_a, &tx_dma_cfg_a, &pio0->txf[1],
                          read_a, words_per_buffer, false);
    dma_channel_configure(tx_dma_channel_b, &tx_dma_cfg_b, &pio0->txf[1],
                          read_b, words_per_buffer, false);
    dma_hw->intr = mask;
    dma_set_irq0_channel_mask_enabled(mask, true);
    pio_sm_restart(pio0, 1);
    pio_sm_exec(pio0, 1, pio_encode_jmp(g_tx_pio_offset));
    pio_sm_set_enabled(pio0, 1, true);
    tx_running = true;
    irq_set_enabled(DMA_IRQ_0, true);
    dma_channel_start(tx_dma_channel_a);
    restore_interrupts(saved_interrupts);
}

static void tx_task(void)
{
    uint32_t bytes_needed = words_per_buffer * 2u;

    if (!tx_running || playback_alt == 0 || !tud_audio_mounted()) {
        return;
    }

    if (!tx_buf_a_full && !dma_channel_is_busy(tx_dma_channel_a) &&
        tud_audio_available() >= bytes_needed) {
        tx_fill_buffer_from_usb(tx_audio_buffer_a, words_per_buffer);
        uint32_t saved_interrupts = save_and_disable_interrupts();
        tx_buf_a_full = true;
        if (!dma_channel_is_busy(tx_dma_channel_a) &&
            !(dma_hw->ints0 & (1u << tx_dma_channel_b))) {
            tx_a_playing_audio = true;
            dma_channel_set_read_addr(tx_dma_channel_a, tx_audio_buffer_a, false);
        }
        restore_interrupts(saved_interrupts);
    }

    if (!tx_buf_b_full && !dma_channel_is_busy(tx_dma_channel_b) &&
        tud_audio_available() >= bytes_needed) {
        tx_fill_buffer_from_usb(tx_audio_buffer_b, words_per_buffer);
        uint32_t saved_interrupts = save_and_disable_interrupts();
        tx_buf_b_full = true;
        if (!dma_channel_is_busy(tx_dma_channel_b) &&
            !(dma_hw->ints0 & (1u << tx_dma_channel_a))) {
            tx_b_playing_audio = true;
            dma_channel_set_read_addr(tx_dma_channel_b, tx_audio_buffer_b, false);
        }
        restore_interrupts(saved_interrupts);
    }
}

static void runtime_spi_stop(void)
{
    if (!runtime_spi_ready) {
        return;
    }

    ice_spi_chip_deselect(FPGA_DATA.bus.CS_cram);
    ice_spi_deinit();
    runtime_spi_ready = false;
}

static bool fpga_runtime_init(void)
{
    if (runtime_spi_ready) {
        return true;
    }

    ice_spi_init_cs_pin(FPGA_DATA.bus.CS_cram, false);
    runtime_spi_ready = ice_spi_init(FPGA_DATA.bus);
    if (runtime_spi_ready)
        spi_set_baudrate(FPGA_DATA.bus.peripheral, DDC_RUNTIME_SPI_BAUD_HZ);
    return runtime_spi_ready;
}

static bool fpga_write_command(uint8_t command, uint32_t value)
{
    uint8_t frame[DDC_FPGA_FRAME_HEADER_LEN + 4u];

    if (!runtime_spi_ready) {
        return false;
    }

    ddc_make_u32_command(frame, command, value);
    ice_spi_chip_select(FPGA_DATA.bus.CS_cram);
    ice_spi_write_blocking(frame, sizeof(frame));
    ice_spi_chip_deselect(FPGA_DATA.bus.CS_cram);
    return true;
}

static bool fpga_set_sample_rate(uint32_t rate)
{
    return fpga_write_command(DDC_FPGA_CMD_SET_SAMPLE_RATE, rate);
}

static bool fpga_set_frequency(uint32_t frequency_hz)
{
    if (frequency_hz == 0 || frequency_hz > DDC_FPGA_MAX_FREQUENCY_HZ) {
        return false;
    }
    return fpga_write_command(DDC_FPGA_CMD_SET_FREQUENCY,
                              ddc_frequency_to_fcw(frequency_hz));
}

static bool fpga_uses_split_tx_nco(void)
{
    return active_fpga_image == DDC_FPGA_IMAGE_FDX ||
           active_fpga_image == DDC_FPGA_IMAGE_DFU;
}

static void fpga_sync_tx_params(bool enable_rf)
{
    if (fpga_uses_split_tx_nco()) {
        if (last_frequency_hz != 0u) {
            fpga_set_frequency(last_frequency_hz);
        }
        fpga_write_command(DDC_FPGA_CMD_SET_TX_FREQUENCY,
                           (tx_frequency_hz != 0u)
                               ? ddc_frequency_to_fcw(tx_frequency_hz)
                               : 0u);
    } else {
        uint32_t active_tx_freq =
            (tx_frequency_hz != 0u) ? tx_frequency_hz : last_frequency_hz;
        if (active_tx_freq != 0u) {
            fpga_set_frequency(active_tx_freq);
        }
    }
    fpga_write_command(DDC_FPGA_CMD_SET_TX_GAIN, (uint32_t)tx_gain);
    fpga_write_command(DDC_FPGA_CMD_SET_TX_CTRL,
                       ddc_make_tx_ctrl_value(enable_rf, tx_mode,
                                              enable_rf && cw_key_down));
}

static void pga_configure(void)
{
    ddc_agc_init(&agc_state);
    for (uint gpio = DDC_PGA_GPIO_BASE;
         gpio < DDC_PGA_GPIO_BASE + DDC_PGA_GPIO_COUNT;
         gpio++) {
        gpio_init(gpio);
        gpio_set_dir(gpio, GPIO_OUT);
    }
    pga_set_code(agc_state.pga_code);
}

static void fpga_interrupt_configure(void)
{
    gpio_init(DDC_FPGA_INT_PIN);
    gpio_set_dir(DDC_FPGA_INT_PIN, GPIO_IN);
    gpio_pull_down(DDC_FPGA_INT_PIN);
    gpio_set_irq_enabled_with_callback(DDC_FPGA_INT_PIN,
                                        GPIO_IRQ_EDGE_RISE,
                                        true,
                                        fpga_interrupt_handler);
}

static bool configure_fpga_bitstream(const uint8_t *bitstream, size_t size)
{
    ice_fpga_init(FPGA_DATA, 48);
    ice_fpga_stop(FPGA_DATA);
    if (!ice_cram_open(FPGA_DATA)) {
        return false;
    }
    if (ice_cram_write(bitstream, size) < 0) {
        ice_cram_close();
        return false;
    }
    return ice_cram_close();
}

static bool configure_stored_fpga(ddc_fpga_image_t image)
{
    ddc_fpga_bitstream_t bitstream;

    if (!fpga_get_stored_image(image, &bitstream)) {
        return false;
    }
    return configure_fpga_bitstream(bitstream.data, bitstream.size);
}

static bool restore_fpga_runtime(void)
{
    if (!fpga_runtime_init()) {
        return false;
    }

    fpga_ready = true;
    fpga_set_sample_rate(sample_rate);
    if (last_frequency_hz != 0u) {
        fpga_set_frequency(last_frequency_hz);
    }
    fpga_write_command(DDC_FPGA_CMD_SET_TX_FREQUENCY,
                       (tx_frequency_hz != 0u)
                           ? ddc_frequency_to_fcw(tx_frequency_hz)
                           : 0u);
    fpga_write_command(DDC_FPGA_CMD_SET_TX_GAIN, (uint32_t)tx_gain);
    fpga_write_command(DDC_FPGA_CMD_SET_TX_CTRL,
                       ddc_make_tx_ctrl_value(false, tx_mode, false));
    fpga_write_command(DDC_FPGA_CMD_CLEAR_OTR, 1u);
    pga_set_code(agc_state.pga_code);
    fpga_interrupt_pending = false;
    i2s_start();
    tx_start();
    return true;
}

static bool apply_sample_rate(uint32_t rate)
{
    bool was_running;
    bool was_tx_running;

    if (rate != 48000u && rate != 96000u) {
        return false;
    }
    if (!fpga_ready) {
        return false;
    }
    if (rate == sample_rate) {
        return true;
    }

    was_running = i2s_running;
    was_tx_running = tx_running;
    if (was_running) {
        i2s_stop();
    }
    if (was_tx_running) {
        tx_stop();
    }
    if (!fpga_set_sample_rate(rate)) {
        if (was_running) {
            i2s_start();
        }
        if (was_tx_running) {
            tx_start();
        }
        return false;
    }

    sample_rate = rate;
    words_per_buffer = rate == 96000u ? 192u : 96u;
    if (was_running) {
        i2s_start();
    }
    if (was_tx_running) {
        tx_start();
    }
    return true;
}

static bool prepare_fpga_update(void)
{
    if (ptt_active) {
        ptt_set(false);
    }
    if (update_prepared) {
        return true;
    }

    tr_set_receive(true);
    i2s_stop();
    tx_stop();
    runtime_spi_stop();
    fpga_ready = false;
    update_prepared = true;
    return true;
}

static void complete_fpga_update(bool success)
{
    update_prepared = false;
    fpga_ready = false;
    tr_set_receive(true);

    if (!success || !restore_fpga_runtime()) {
        active_fpga_image = DDC_FPGA_IMAGE_DFU;
        return;
    }
    active_fpga_image = DDC_FPGA_IMAGE_DFU;
}

static bool cancel_fpga_update(void)
{
    if (!update_prepared) {
        return true;
    }

    update_prepared = false;
    tr_set_receive(true);
    if (!restore_fpga_runtime()) {
        fpga_ready = false;
        active_fpga_image = DDC_FPGA_IMAGE_DFU;
        return false;
    }

    return true;
}

static bool switch_stored_fpga(ddc_fpga_image_t image)
{
    bool success;
    ddc_fpga_bitstream_t bitstream;

    if (image == DDC_FPGA_IMAGE_DFU ||
        !fpga_get_stored_image(image, &bitstream)) {
        return false;
    }
    if (!prepare_fpga_update()) {
        return false;
    }

    success = configure_stored_fpga(image);
    complete_fpga_update(success);
    if (success && fpga_ready) {
        active_fpga_image = image;
    }
    return success && fpga_ready;
}

/* PTT Sequencer: instantaneous (no CRAM swap) in FDX; break-before-make swap in RX/TX */
static bool ptt_set(bool enable)
{
    ddc_fpga_bitstream_t bitstream;

    if (enable == ptt_active) {
        return true;
    }

    if (enable) {
        bool has_stored_tx = fpga_get_stored_image(DDC_FPGA_IMAGE_TX, &bitstream);

        if (!fpga_ready || update_prepared) {
            return false;
        }
        /* Reject transmit when VNA reference mux is active */
        if (gpio_get(DDC_REF_PIN) != 0) {
            return false;
        }
        /* Half-duplex RX -> TX CRAM swap (skipped in full-duplex FDX or DFU test bitstreams) */
        if (active_fpga_image == DDC_FPGA_IMAGE_RX) {
            if (!has_stored_tx) {
                return false;
            }
            tr_set_receive(true);
            i2s_stop();
            tx_stop();
            runtime_spi_stop();
            fpga_ready = false;
            fpga_interrupt_pending = false;

            if (!configure_stored_fpga(DDC_FPGA_IMAGE_TX)) {
                tr_set_receive(true);
                if (configure_stored_fpga(DDC_FPGA_IMAGE_RX) && restore_fpga_runtime()) {
                    active_fpga_image = DDC_FPGA_IMAGE_RX;
                } else {
                    active_fpga_image = DDC_FPGA_IMAGE_DFU;
                }
                return false;
            }
            if (!fpga_runtime_init()) {
                active_fpga_image = DDC_FPGA_IMAGE_DFU;
                return false;
            }
            fpga_ready = true;
            active_fpga_image = DDC_FPGA_IMAGE_TX;
            fpga_set_sample_rate(sample_rate);
        }

        fpga_interrupt_pending = false;
        fpga_sync_tx_params(false); /* Hold DAC at midscale 0x80 */
        ptt_active = true;
        tx_started_ms = time_us_64() / 1000u;

        /* Keep I2S capture & playback active across PTT (uninterrupted in FDX mode) */
        i2s_start();
        tx_start();
        sleep_ms(2);

        tr_set_receive(false); /* Switch antenna relay / T/R to TX (GPIO 28 = 0) */
        fpga_sync_tx_params(true); /* Enable DAC modulation */
        return true;
    }

    /* Returning to RX: clamp DAC first, wait RF decay, release T/R */
    if (fpga_ready && runtime_spi_ready) {
        fpga_write_command(DDC_FPGA_CMD_SET_TX_CTRL,
                           ddc_make_tx_ctrl_value(false, tx_mode, false));
    }
    sleep_ms(2);
    tr_set_receive(true);
    ptt_active = false;

    if (active_fpga_image == DDC_FPGA_IMAGE_TX &&
        fpga_get_stored_image(DDC_FPGA_IMAGE_RX, &bitstream)) {
        i2s_stop();
        tx_stop();
        runtime_spi_stop();
        fpga_ready = false;

        if (!configure_stored_fpga(DDC_FPGA_IMAGE_RX) || !fpga_runtime_init()) {
            active_fpga_image = DDC_FPGA_IMAGE_DFU;
            return false;
        }
        fpga_ready = true;
        active_fpga_image = DDC_FPGA_IMAGE_RX;
        fpga_set_sample_rate(sample_rate);
        if (last_frequency_hz != 0u) {
            fpga_set_frequency(last_frequency_hz);
        }
        fpga_write_command(DDC_FPGA_CMD_CLEAR_OTR, 1u);
        pga_set_code(agc_state.pga_code);
        fpga_interrupt_pending = false;
        i2s_start();
        tx_start();
    } else {
        if (fpga_ready && runtime_spi_ready) {
            fpga_write_command(DDC_FPGA_CMD_CLEAR_OTR, 1u);
        }
        pga_set_code(agc_state.pga_code);
        fpga_interrupt_pending = false;
        if (playback_alt == 0) {
            tx_stop();
        }
    }
    return true;
}

static void tx_watchdog_task(void)
{
    uint64_t now_ms;

    if (!ptt_active || tx_timeout_ms == 0u) {
        return;
    }
    now_ms = time_us_64() / 1000u;
    if ((now_ms - tx_started_ms) >= tx_timeout_ms) {
        ptt_set(false);
    }
}

static void audio_task(void)
{
    uint32_t mask;
    const uint32_t *source;
    uint32_t words;
    uint32_t saved_interrupts;
    tu_fifo_t *fifo;
    static uint8_t packed[DDC_MAX_WORDS_PER_BUFFER * 2u];

    if (!i2s_running || !tud_audio_mounted()) {
        return;
    }

    mask = ready_buffers;
    if (mask == 0) {
        return;
    }

    words = words_per_buffer;
    fifo = tud_audio_get_ep_in_ff();
    if (fifo == NULL || tu_fifo_remaining(fifo) < words * 2u) {
        return;
    }

    source = (mask & 1u) ? audio_buffer_a : audio_buffer_b;

    for (uint32_t index = 0; index < words; index++) {
        uint32_t word = source[index];
        if (rx_mute[0] || ((index & 1u) == 0u && rx_mute[1]) ||
            ((index & 1u) != 0u && rx_mute[2])) {
            word = 0u;
        }
        packed[2u * index] = (uint8_t)(word >> 16);
        packed[2u * index + 1u] = (uint8_t)(word >> 24);
    }
    tud_audio_write(packed, (uint16_t)(words * 2u));

    saved_interrupts = save_and_disable_interrupts();
    ready_buffers &= ~(mask & 1u ? 1u : 2u);
    restore_interrupts(saved_interrupts);
}

static void handle_line(const char *line, uint8_t length)
{
    char reply[320];

    if (length == 0) {
        return;
    }

    if (strncmp(line, "VER", 3) == 0) {
        cdc_write("VER,DDC SDR 0.3\r\nOK\r\n");
        return;
    }
    if (strncmp(line, "XTAL", 4) == 0) {
        cdc_write("XTAL,30720000\r\nOK\r\n");
        return;
    }
    if (strncmp(line, "MODE", 4) == 0) {
        cdc_write("MODE,DDC\r\nOK\r\n");
        return;
    }
    if (strcmp(line, "FPGA,STATUS") == 0) {
        snprintf(reply, sizeof(reply), "FPGA,%s\r\nOK\r\n",
                 fpga_image_name(active_fpga_image));
        cdc_write(reply);
        return;
    }
    if (strcmp(line, "FPGA,LOAD,RX") == 0) {
        if (ptt_active) {
            ptt_set(false);
        }
        cdc_write(switch_stored_fpga(DDC_FPGA_IMAGE_RX)
                      ? "FPGA,RX\r\nOK\r\n"
                      : "ERROR,RX image unavailable\r\n");
        return;
    }
    if (strcmp(line, "FPGA,LOAD,TX") == 0) {
        if (ptt_active) {
            ptt_set(false);
        }
        cdc_write(switch_stored_fpga(DDC_FPGA_IMAGE_TX)
                      ? "FPGA,TX\r\nOK\r\n"
                      : "ERROR,TX image unavailable\r\n");
        return;
    }
    if (strcmp(line, "FPGA,LOAD,FDX") == 0) {
        if (ptt_active) {
            ptt_set(false);
        }
        cdc_write(switch_stored_fpga(DDC_FPGA_IMAGE_FDX)
                      ? "FPGA,FDX\r\nOK\r\n"
                      : "ERROR,FDX image unavailable\r\n");
        return;
    }
    if (strcmp(line, "TX") == 0) {
        snprintf(reply, sizeof(reply), "TX,%u\r\nOK\r\n", ptt_active ? 1u : 0u);
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "TX,", 3) == 0) {
        uint8_t val = (uint8_t)strtoul(line + 3, NULL, 10);
        if (ptt_set(val != 0u)) {
            snprintf(reply, sizeof(reply), "TX,%u\r\nOK\r\n", ptt_active ? 1u : 0u);
            cdc_write(reply);
        } else {
            cdc_write("ERROR,TX rejected\r\n");
        }
        return;
    }
    if (strcmp(line, "TXFREQ") == 0 || strcmp(line, "TXFREQ,") == 0) {
        uint32_t f = (tx_frequency_hz != 0u) ? tx_frequency_hz : last_frequency_hz;
        snprintf(reply, sizeof(reply), "%lu\r\nOK\r\n", (unsigned long)f);
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "TXFREQ,", 7) == 0) {
        uint32_t freq = (uint32_t)strtoul(line + 7, NULL, 10);
        if (freq == 0u) {
            tx_frequency_hz = 0u;
            if (fpga_ready && runtime_spi_ready) {
                if (fpga_uses_split_tx_nco()) {
                    fpga_write_command(DDC_FPGA_CMD_SET_TX_FREQUENCY, 0u);
                } else if (ptt_active && last_frequency_hz != 0u) {
                    fpga_set_frequency(last_frequency_hz);
                }
            }
            cdc_write("0\r\nOK\r\n");
        } else if (freq <= DDC_FPGA_MAX_FREQUENCY_HZ) {
            tx_frequency_hz = freq;
            if (fpga_ready && runtime_spi_ready) {
                if (fpga_uses_split_tx_nco()) {
                    fpga_write_command(DDC_FPGA_CMD_SET_TX_FREQUENCY,
                                       ddc_frequency_to_fcw(tx_frequency_hz));
                } else if (ptt_active) {
                    fpga_set_frequency(tx_frequency_hz);
                }
            }
            snprintf(reply, sizeof(reply), "%lu\r\nOK\r\n",
                     (unsigned long)tx_frequency_hz);
            cdc_write(reply);
        } else {
            cdc_write("ERROR,TX frequency rejected\r\n");
        }
        return;
    }
    if (strcmp(line, "TXGAIN") == 0) {
        snprintf(reply, sizeof(reply), "TXGAIN,%u\r\nOK\r\n", tx_gain);
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "TXGAIN,", 7) == 0) {
        uint32_t g = (uint32_t)strtoul(line + 7, NULL, 10);
        if (g > DDC_TX_GAIN_MAX) {
            cdc_write("ERROR,TX gain out of range\r\n");
            return;
        }
        tx_gain = (uint8_t)g;
        if (fpga_ready && runtime_spi_ready &&
            (ptt_active || active_fpga_image == DDC_FPGA_IMAGE_TX ||
             fpga_uses_split_tx_nco())) {
            fpga_write_command(DDC_FPGA_CMD_SET_TX_GAIN, (uint32_t)tx_gain);
        }
        snprintf(reply, sizeof(reply), "TXGAIN,%u\r\nOK\r\n", tx_gain);
        cdc_write(reply);
        return;
    }
    if (strcmp(line, "TXMODE") == 0) {
        snprintf(reply, sizeof(reply), "TXMODE,%s\r\nOK\r\n", tx_mode_name(tx_mode));
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "TXMODE,", 7) == 0) {
        const char *m = line + 7;
        if (strcmp(m, "IQ") == 0) {
            tx_mode = DDC_TX_MODE_IQ;
        } else if (strcmp(m, "CW") == 0) {
            tx_mode = DDC_TX_MODE_CW;
        } else if (strcmp(m, "TONE") == 0) {
            tx_mode = DDC_TX_MODE_TONE;
        } else {
            cdc_write("ERROR,TXMODE must be IQ, CW, or TONE\r\n");
            return;
        }
        if (ptt_active && fpga_ready && runtime_spi_ready) {
            fpga_write_command(DDC_FPGA_CMD_SET_TX_CTRL,
                               ddc_make_tx_ctrl_value(true, tx_mode, cw_key_down));
        }
        snprintf(reply, sizeof(reply), "TXMODE,%s\r\nOK\r\n", tx_mode_name(tx_mode));
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "CWKEY,", 6) == 0) {
        cw_key_down = (strtoul(line + 6, NULL, 10) != 0u);
        if (ptt_active && fpga_ready && runtime_spi_ready) {
            fpga_write_command(DDC_FPGA_CMD_SET_TX_CTRL,
                               ddc_make_tx_ctrl_value(true, tx_mode, cw_key_down));
        }
        snprintf(reply, sizeof(reply), "CWKEY,%u\r\nOK\r\n", cw_key_down ? 1u : 0u);
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "TXTIMEOUT,", 10) == 0) {
        tx_timeout_ms = (uint32_t)strtoul(line + 10, NULL, 10);
        snprintf(reply, sizeof(reply), "TXTIMEOUT,%lu\r\nOK\r\n",
                 (unsigned long)tx_timeout_ms);
        cdc_write(reply);
        return;
    }
    if (strcmp(line, "FREQ,") == 0 || strcmp(line, "FREQ") == 0) {
        snprintf(reply, sizeof(reply), "%lu\r\nOK\r\n",
                 (unsigned long)last_frequency_hz);
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "FREQ,", 5) == 0) {
        uint32_t frequency_hz = (uint32_t)strtoul(line + 5, NULL, 10);
        if (frequency_hz > 0u && frequency_hz <= DDC_FPGA_MAX_FREQUENCY_HZ) {
            bool ok = true;
            last_frequency_hz = frequency_hz;
            freq_cmd_count++;
            /* In FDX/DFU, 0x01 only tunes RX (and coherent TX); in half-duplex, skip if TX split is active */
            if (fpga_ready &&
                (fpga_uses_split_tx_nco() || !ptt_active || tx_frequency_hz == 0u)) {
                ok = fpga_set_frequency(frequency_hz);
            }
            if (ok) {
                snprintf(reply, sizeof(reply), "%lu\r\nOK\r\n",
                         (unsigned long)frequency_hz);
                cdc_write(reply);
            } else {
                cdc_write("ERROR,frequency rejected\r\n");
            }
        } else {
            cdc_write("ERROR,frequency rejected\r\n");
        }
        return;
    }
    if (strncmp(line, "RATE,", 5) == 0) {
        uint32_t rate = (uint32_t)strtoul(line + 5, NULL, 10);
        if (apply_sample_rate(rate)) {
            freq_cmd_count++;
            snprintf(reply, sizeof(reply), "RATE,%lu\r\nOK\r\n",
                     (unsigned long)rate);
            cdc_write(reply);
        } else {
            cdc_write("ERROR,sample rate rejected\r\n");
        }
        return;
    }
    if (strcmp(line, "DFU,PREPARE") == 0) {
        if (prepare_fpga_update()) {
            cdc_write("DFU,READY\r\nOK\r\n");
        } else {
            cdc_write("ERROR,DFU busy\r\n");
        }
        return;
    }
    if (strcmp(line, "DFU,CANCEL") == 0) {
        cdc_write(cancel_fpga_update() ? "DFU,CANCELLED\r\nOK\r\n"
                                       : "ERROR,FPGA unavailable\r\n");
        return;
    }
    if (strcmp(line, "DFU,STATUS") == 0) {
        cdc_write(update_prepared ? "DFU,READY\r\nOK\r\n"
                                  : (fpga_ready ? "DFU,RUNNING\r\nOK\r\n"
                                                : "DFU,WAITING\r\nOK\r\n"));
        return;
    }
    if (strcmp(line, "DEBUG") == 0) {
        snprintf(reply, sizeof(reply),
                 "DEBUG: ready=%d, img=%s, cap_alt=%d, play_alt=%d, tx=%d, "
                 "tx_mode=%s, tx_gain=%u, freq=%lu, txfreq=%lu, "
                 "tx_cnt=%lu, tx_uf=%lu, g13=%d, g14=%d, g15=%d, g16=%d, g28=%d, ref=%d\r\nOK\r\n",
                 fpga_ready, fpga_image_name(active_fpga_image),
                 capture_alt, playback_alt, ptt_active ? 1 : 0,
                 tx_mode_name(tx_mode), tx_gain,
                 (unsigned long)last_frequency_hz, (unsigned long)tx_frequency_hz,
                 (unsigned long)tx_dma_completions, (unsigned long)tx_underflows,
                 gpio_get(13), gpio_get(14), gpio_get(15), gpio_get(16),
                 gpio_get(DDC_TR_PIN), gpio_get(DDC_REF_PIN));
        cdc_write(reply);
        return;
    }
    if (strcmp(line, "REF") == 0) {
        snprintf(reply, sizeof(reply), "REF,%d\r\nOK\r\n", gpio_get(DDC_REF_PIN));
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "REF,", 4) == 0) {
        uint8_t ref_val = (uint8_t)strtoul(line + 4, NULL, 10);
        if (ref_val && ptt_active) {
            cdc_write("ERROR,cannot assert REF while TX active\r\n");
            return;
        }
        gpio_put(DDC_REF_PIN, ref_val ? 1u : 0u);
        snprintf(reply, sizeof(reply), "REF,%d\r\nOK\r\n", gpio_get(DDC_REF_PIN));
        cdc_write(reply);
        return;
    }
    if (strcmp(line, "PGA") == 0) {
        snprintf(reply, sizeof(reply), "PGA,%u\r\nOK\r\n", agc_state.pga_code);
        cdc_write(reply);
        return;
    }
    if (strncmp(line, "PGA,", 4) == 0) {
        uint8_t code = (uint8_t)strtoul(line + 4, NULL, 10);
        agc_state.pga_code = code;
        pga_set_code(code);
        snprintf(reply, sizeof(reply), "PGA,%u\r\nOK\r\n", code);
        cdc_write(reply);
        return;
    }
    if (strcmp(line, "BOOTSEL") == 0 || strcmp(line, "RESET,BOOTSEL") == 0) {
        if (ptt_active) {
            ptt_set(false);
        }
        cdc_write("REBOOTING_BOOTSEL\r\nOK\r\n");
        reset_usb_boot(0, 0);
        return;
    }
    if (strcmp(line, "HELP") == 0 || strcmp(line, "?") == 0) {
        cdc_write("Commands:\r\n"
                  "  VER               - Show firmware version\r\n"
                  "  MODE              - Show SDR mode (DDC)\r\n"
                  "  XTAL              - Show master clock (30.72 MHz)\r\n"
                  "  FPGA,STATUS       - Show FPGA gateware status\r\n"
                  "  FPGA,LOAD,<RX|TX|FDX> - Load stored FPGA CRAM bitstream\r\n"
                  "  FREQ,<hz>         - Set RX NCO frequency in Hz\r\n"
                  "  TXFREQ,<hz>       - Set split TX frequency (0=coherent track RX)\r\n"
                  "  TX,<0|1>          - Key/unkey half-duplex transmit PTT\r\n"
                  "  TXGAIN,<0..255>   - Set TX output scale\r\n"
                  "  TXMODE,<IQ|CW|TONE>- Select TX modulator mode\r\n"
                  "  CWKEY,<0|1>       - Key CW carrier while in TXMODE,CW\r\n"
                  "  TXTIMEOUT,<ms>    - Set TX watchdog timeout (0=disable)\r\n"
                  "  RATE,<hz>         - Set audio sample rate (48000|96000)\r\n"
                  "  REF,<0|1>         - Set REF mux (0=SDR RF RX, 1=VNA)\r\n"
                  "  PGA,<0..15>       - Set attenuator code (0=max gain)\r\n"
                  "  DEBUG             - Show DMA / clock / TX diagnostics\r\n"
                  "  BOOTSEL           - Reboot Pico to BOOTSEL flash mode\r\n"
                  "OK\r\n");
        return;
    }
    cdc_write("ERR\r\n");
}

static void cdc_task(void)
{
    while (tud_cdc_available()) {
        uint8_t byte;
        tud_cdc_read(&byte, 1);
        if (byte == 0x03) {
            line_length = 0;
            cdc_write("^C\r\n");
        } else if (byte == 0x04) {
            line_length = 0;
            cdc_write("SDR ready\r\n");
        } else if (byte == '\r' || byte == '\n') {
            if (line_length > 0) {
                line_buffer[line_length] = '\0';
                handle_line(line_buffer, line_length);
                line_length = 0;
            }
        } else if (byte == 0x08 || byte == 0x7F) {
            if (line_length > 0) {
                line_length--;
            }
        } else if (line_length < DDC_LINE_BUFFER_SIZE - 1u) {
            line_buffer[line_length++] = (char)byte;
        }
    }
}

void tud_cdc_line_state_cb(uint8_t itf, bool dtr, bool rts)
{
    (void)itf;
    (void)rts;
    if (dtr && !ready_message_sent) {
        cdc_write("SDR ready\r\n");
        ready_message_sent = true;
    }
    if (!dtr) {
        ready_message_sent = false;
        line_length = 0;
        if (ptt_active) {
            ptt_set(false);
        }
    }
}

void tud_suspend_cb(bool remote_wakeup_en)
{
    (void)remote_wakeup_en;
    if (ptt_active) {
        ptt_set(false);
    }
}

void tud_cdc_line_coding_cb(uint8_t itf, cdc_line_coding_t const* p_line_coding)
{
    (void)itf;
    if (p_line_coding->bit_rate == 1200) {
        if (ptt_active) {
            ptt_set(false);
        }
        reset_usb_boot(0, 0);
    }
}

void tud_cdc_rx_cb(uint8_t itf)
{
    (void)itf;
}

void tud_audio_feedback_params_cb(uint8_t func_id, uint8_t alt_itf,
                                  audio_feedback_params_t *feedback_param)
{
    (void)func_id;
    feedback_param->method = AUDIO_FEEDBACK_METHOD_FIFO_COUNT;
    feedback_param->sample_freq = (alt_itf == 2u) ? 96000u : 48000u;
}

bool tud_audio_set_itf_cb(uint8_t rhport,
                          tusb_control_request_t const *request)
{
    static const uint32_t rates[] = {0u, 48000u, 96000u};
    uint8_t alt = (uint8_t)(request->wValue & 0xffu);
    uint8_t interface = (uint8_t)(request->wIndex & 0xffu);

    (void)rhport;
    if (alt > 2u || (interface != DDC_AUDIO_CAPTURE_INTERFACE &&
                     interface != DDC_AUDIO_PLAYBACK_INTERFACE)) {
        return false;
    }
    if (alt != 0u &&
        ((interface == DDC_AUDIO_CAPTURE_INTERFACE && playback_alt != 0u) ||
         (interface == DDC_AUDIO_PLAYBACK_INTERFACE && capture_alt != 0u)) &&
        rates[alt] != sample_rate) {
        return false;
    }

    if (interface == DDC_AUDIO_CAPTURE_INTERFACE) {
        capture_alt = alt;
        if (alt == 0u) {
            i2s_stop();
            return true;
        }
        audio_requested_rate = rates[alt];
        if (!apply_sample_rate(audio_requested_rate)) {
            capture_alt = 0;
            i2s_stop();
            return false;
        }
        i2s_start();
    } else {
        playback_alt = alt;
        if (alt == 0u) {
            if (!ptt_active) {
                tx_stop();
            }
            return true;
        }
        audio_requested_rate = rates[alt];
        if (!apply_sample_rate(audio_requested_rate)) {
            playback_alt = 0;
            if (!ptt_active) {
                tx_stop();
            }
            return false;
        }
        tx_start();
    }
    return true;
}

bool tud_audio_set_itf_close_ep_cb(uint8_t rhport,
                                   tusb_control_request_t const *request)
{
    (void)rhport;
    if ((request->wIndex & 0xffu) == DDC_AUDIO_CAPTURE_INTERFACE) {
        capture_alt = 0;
        i2s_stop();
    } else if ((request->wIndex & 0xffu) == DDC_AUDIO_PLAYBACK_INTERFACE) {
        playback_alt = 0;
        if (!ptt_active) {
            tx_stop();
        }
    }
    return true;
}

bool tud_audio_set_req_ep_cb(uint8_t rhport,
                             tusb_control_request_t const *request,
                             uint8_t *buffer)
{
    (void)rhport;
    if ((request->wValue >> 8) == AUDIO10_EP_CTRL_SAMPLING_FREQ) {
        audio_requested_rate = (uint32_t)buffer[0]
                             | ((uint32_t)buffer[1] << 8)
                             | ((uint32_t)buffer[2] << 16);
    }
    return true;
}

bool tud_audio_get_req_ep_cb(uint8_t rhport,
                             tusb_control_request_t const *request)
{
    uint8_t frequency[3];

    if ((request->wValue >> 8) != AUDIO10_EP_CTRL_SAMPLING_FREQ) {
        return false;
    }
    frequency[0] = (uint8_t)audio_requested_rate;
    frequency[1] = (uint8_t)(audio_requested_rate >> 8);
    frequency[2] = (uint8_t)(audio_requested_rate >> 16);
    return tud_audio_buffer_and_schedule_control_xfer(rhport, request,
                                                        frequency, sizeof(frequency));
}

bool tud_audio_set_req_entity_cb(uint8_t rhport,
                                 tusb_control_request_t const *request,
                                 uint8_t *buffer)
{
    uint8_t channel = (uint8_t)(request->wValue & 0xffu);
    uint8_t control = (uint8_t)(request->wValue >> 8);
    uint8_t entity_id = (uint8_t)(request->wIndex >> 8);

    (void)rhport;
    if (control == AUDIO10_FU_CTRL_MUTE && channel < 3u) {
        if (entity_id == DDC_AUDIO_PLAYBACK_FU_ID) {
            tx_mute[channel] = buffer[0];
            return true;
        }
        if (entity_id == DDC_AUDIO_CAPTURE_FU_ID) {
            rx_mute[channel] = buffer[0];
            return true;
        }
    }
    return false;
}

bool tud_audio_get_req_entity_cb(uint8_t rhport,
                                 tusb_control_request_t const *request)
{
    uint8_t channel = (uint8_t)(request->wValue & 0xffu);
    uint8_t control = (uint8_t)(request->wValue >> 8);
    uint8_t entity_id = (uint8_t)(request->wIndex >> 8);
    uint8_t value = 0u;

    if (control != AUDIO10_FU_CTRL_MUTE || channel >= 3u) {
        return false;
    }
    if (entity_id == DDC_AUDIO_PLAYBACK_FU_ID) {
        value = tx_mute[channel];
    } else if (entity_id == DDC_AUDIO_CAPTURE_FU_ID) {
        value = rx_mute[channel];
    } else {
        return false;
    }
    return tud_audio_buffer_and_schedule_control_xfer(rhport, request, &value, 1);
}

int main(void)
{
    board_init();
    memset(tx_silence_buffer, 0, sizeof(tx_silence_buffer));

    gpio_init(25);
    gpio_set_dir(25, GPIO_OUT);
    gpio_put(25, 1);

    gpio_init(DDC_TR_PIN);
    gpio_set_dir(DDC_TR_PIN, GPIO_OUT);
    tr_set_receive(true);

    gpio_init(DDC_REF_PIN);
    gpio_set_dir(DDC_REF_PIN, GPIO_OUT);
    gpio_put(DDC_REF_PIN, 0);

    // Hardware FPGA Reset: hold CRESET_B (GPIO 22) low to allow power rails to settle
    gpio_init(22);
    gpio_set_dir(22, GPIO_OUT);
    gpio_put(22, 0);
    sleep_ms(30);
    gpio_put(22, 1);
    sleep_ms(15);

    // CDONE pin (GPIO 21)
    gpio_init(21);
    gpio_set_dir(21, GPIO_IN);
    gpio_pull_up(21);

    vreg_set_voltage(VREG_VOLTAGE_1_10);
    set_sys_clock_khz(125000, true);

    i2s_pins_configure_once();
    g_pio_offset = pio_add_program(pio0, &i2s_rx_program);
    g_tx_pio_offset = pio_add_program(pio0, &i2s_tx_program);
    pga_configure();
    fpga_interrupt_configure();

    dma_channel_a = dma_claim_unused_channel(true);
    dma_channel_b = dma_claim_unused_channel(true);

    rx_dma_cfg_a = dma_channel_get_default_config(dma_channel_a);
    channel_config_set_transfer_data_size(&rx_dma_cfg_a, DMA_SIZE_32);
    channel_config_set_read_increment(&rx_dma_cfg_a, false);
    channel_config_set_write_increment(&rx_dma_cfg_a, true);
    channel_config_set_dreq(&rx_dma_cfg_a, pio_get_dreq(pio0, 0, false));
    channel_config_set_chain_to(&rx_dma_cfg_a, dma_channel_b);
    dma_channel_configure(dma_channel_a, &rx_dma_cfg_a, audio_buffer_a,
                          &pio0->rxf[0], words_per_buffer, false);

    rx_dma_cfg_b = dma_channel_get_default_config(dma_channel_b);
    channel_config_set_transfer_data_size(&rx_dma_cfg_b, DMA_SIZE_32);
    channel_config_set_read_increment(&rx_dma_cfg_b, false);
    channel_config_set_write_increment(&rx_dma_cfg_b, true);
    channel_config_set_dreq(&rx_dma_cfg_b, pio_get_dreq(pio0, 0, false));
    channel_config_set_chain_to(&rx_dma_cfg_b, dma_channel_a);
    dma_channel_configure(dma_channel_b, &rx_dma_cfg_b, audio_buffer_b,
                          &pio0->rxf[0], words_per_buffer, false);

    dma_channel_set_irq0_enabled(dma_channel_a, true);
    dma_channel_set_irq0_enabled(dma_channel_b, true);

    tx_dma_channel_a = dma_claim_unused_channel(true);
    tx_dma_channel_b = dma_claim_unused_channel(true);

    tx_dma_cfg_a = dma_channel_get_default_config(tx_dma_channel_a);
    channel_config_set_transfer_data_size(&tx_dma_cfg_a, DMA_SIZE_32);
    channel_config_set_read_increment(&tx_dma_cfg_a, true);
    channel_config_set_write_increment(&tx_dma_cfg_a, false);
    channel_config_set_dreq(&tx_dma_cfg_a, pio_get_dreq(pio0, 1, true));
    channel_config_set_chain_to(&tx_dma_cfg_a, tx_dma_channel_b);
    dma_channel_configure(tx_dma_channel_a, &tx_dma_cfg_a, &pio0->txf[1],
                          tx_silence_buffer, words_per_buffer, false);

    tx_dma_cfg_b = dma_channel_get_default_config(tx_dma_channel_b);
    channel_config_set_transfer_data_size(&tx_dma_cfg_b, DMA_SIZE_32);
    channel_config_set_read_increment(&tx_dma_cfg_b, true);
    channel_config_set_write_increment(&tx_dma_cfg_b, false);
    channel_config_set_dreq(&tx_dma_cfg_b, pio_get_dreq(pio0, 1, true));
    channel_config_set_chain_to(&tx_dma_cfg_b, tx_dma_channel_a);
    dma_channel_configure(tx_dma_channel_b, &tx_dma_cfg_b, &pio0->txf[1],
                          tx_silence_buffer, words_per_buffer, false);

    dma_channel_set_irq0_enabled(tx_dma_channel_a, true);
    dma_channel_set_irq0_enabled(tx_dma_channel_b, true);

    irq_set_exclusive_handler(DMA_IRQ_0, dma_handler);

#ifdef DDC_FPGA_BOOT_FROM_STORED
#ifdef DDC_DEFAULT_FPGA_FDX
    active_fpga_image = DDC_FPGA_IMAGE_FDX;
#elif defined(DDC_DEFAULT_FPGA_TX)
    active_fpga_image = DDC_FPGA_IMAGE_TX;
#else
    active_fpga_image = DDC_FPGA_IMAGE_RX;
#endif
    fpga_ready = false;
    for (int retry = 0; retry < 5; retry++) {
        gpio_put(22, 0);
        sleep_ms(10);
        gpio_put(22, 1);
        sleep_ms(10);
        if (configure_stored_fpga(active_fpga_image)) {
            if (restore_fpga_runtime()) {
                fpga_ready = true;
                break;
            }
        }
        sleep_ms(50);
    }
    if (!fpga_ready) {
        active_fpga_image = DDC_FPGA_IMAGE_DFU;
    }
#else
    fpga_ready = false;
    active_fpga_image = DDC_FPGA_IMAGE_DFU;
#endif

    ice_usb_set_dfu_callbacks(prepare_fpga_update, complete_fpga_update);
    ice_usb_init();

    while (true) {
        tud_task();
        cdc_task();
        handle_fpga_interrupt();
        agc_task();
        audio_task();
        tx_task();
        tx_watchdog_task();
    }
}
