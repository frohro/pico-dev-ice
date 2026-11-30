#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tusb.h"
#include "hardware/spi.h"
#include "pico/bootrom.h"
#include "pico/stdlib.h"

#include "ice_usb.h"

#include "awg_protocol.h"

#define AWG_RUNTIME_SPI_BAUD_HZ 10000000u
#define AWG_SPI_TX_PIN 7
#define AWG_SPI_RX_PIN 4
#define AWG_SPI_CLK_PIN 6
#define AWG_SPI_CS_PIN 5
#define AWG_TR_PIN 28
#define AWG_REF_PIN 26
#define AWG_LINE_BUFFER_SIZE 80u

static char line_buffer[AWG_LINE_BUFFER_SIZE];
static uint8_t line_length;
static bool ready_message_sent;
static bool fpga_ready;
static bool update_prepared;
static bool output_enabled;
static uint32_t frequency_hz = 1000u;
static uint32_t frequency_fcw;
static uint8_t waveform_id;
static uint8_t amplitude = 255u;
static uint8_t test_mode = 3u;

static void cdc_write(const char *text)
{
    while (*text) {
        tud_cdc_write_char(*text++);
        if (tud_cdc_write_available() == 0)
            tud_cdc_write_flush();
    }
    tud_cdc_write_flush();
}

static bool fpga_write_command(uint8_t command, uint32_t value)
{
    uint8_t frame[8];
    awg_make_u32_frame(frame, command, value);

    if (!fpga_ready)
        return false;

    gpio_put(AWG_SPI_CS_PIN, 0);
    busy_wait_us_32(1);
    spi_write_blocking(spi0, frame, sizeof(frame));
    busy_wait_us_32(1);
    gpio_put(AWG_SPI_CS_PIN, 1);
    return true;
}

static void output_set(bool enabled)
{
    enabled = enabled && fpga_ready;
    output_enabled = enabled;
    fpga_write_command(AWG_FPGA_CMD_SET_OUTPUT, enabled ? 1u : 0u);
    if (enabled) {
        gpio_put(AWG_TR_PIN, 0);
    } else {
        sleep_ms(2);
        gpio_put(AWG_TR_PIN, 1);
    }
}

static bool runtime_spi_init(void)
{
    gpio_init(AWG_SPI_CS_PIN);
    gpio_set_dir(AWG_SPI_CS_PIN, GPIO_OUT);
    gpio_put(AWG_SPI_CS_PIN, 1);
    spi_init(spi0, AWG_RUNTIME_SPI_BAUD_HZ);
    gpio_set_function(AWG_SPI_CLK_PIN, GPIO_FUNC_SPI);
    gpio_set_function(AWG_SPI_TX_PIN, GPIO_FUNC_SPI);
    gpio_set_function(AWG_SPI_RX_PIN, GPIO_FUNC_SPI);
    return true;
}

static bool prepare_fpga_update(void)
{
    output_set(false);
    fpga_ready = false;
    if (!update_prepared) {
        spi_deinit(spi0);
        update_prepared = true;
    }
    return true;
}

static void complete_fpga_update(bool success)
{
    update_prepared = false;
    if (!success || !runtime_spi_init()) {
        fpga_ready = false;
        return;
    }

    fpga_ready = true;
    output_enabled = false;
    fpga_write_command(AWG_FPGA_CMD_SET_OUTPUT, 0u);
    fpga_write_command(AWG_FPGA_CMD_SET_TEST_MODE, test_mode);
    fpga_write_command(AWG_FPGA_CMD_SET_FREQUENCY, frequency_fcw);
    fpga_write_command(AWG_FPGA_CMD_SET_WAVEFORM, waveform_id);
    fpga_write_command(AWG_FPGA_CMD_SET_AMPLITUDE, amplitude);
}

static void handle_line(char *line)
{
    if (strcmp(line, "VER") == 0) {
        cdc_write("Pico-Dev-iCE AWG 0.1\r\nOK\r\n");
    } else if (strcmp(line, "STATUS") == 0) {
        char text[160];
        snprintf(text, sizeof(text),
                 "fpga=%d\nfreq=%lu\nfcw=%lu\nwave=%u\namp=%u\nout=%d\ntest=%u\r\nOK\r\n",
                 fpga_ready, (unsigned long)frequency_hz,
                 (unsigned long)frequency_fcw, waveform_id, amplitude,
                 output_enabled, test_mode);
        cdc_write(text);
    } else if (strcmp(line, "DFU,PREPARE") == 0) {
        if (prepare_fpga_update())
            cdc_write("DFU,READY\r\nOK\r\n");
        else
            cdc_write("ERROR,DFU busy\r\n");
    } else if (strcmp(line, "BOOTSEL") == 0 ||
               strcmp(line, "RESET,BOOTSEL") == 0) {
        output_set(false);
        cdc_write("BOOTSEL\r\nOK\r\n");
        busy_wait_ms(20);
        reset_usb_boot(0, 0);
    } else if (strncmp(line, "FREQ,", 5) == 0) {
        unsigned long value = strtoul(line + 5, NULL, 10);
        if (value > AWG_MAX_FREQUENCY_HZ) {
            cdc_write("ERROR,FREQ out of range\r\n");
            return;
        }
        frequency_hz = (uint32_t)value;
        frequency_fcw = awg_frequency_to_fcw(frequency_hz);
        if (fpga_ready)
            fpga_write_command(AWG_FPGA_CMD_SET_FREQUENCY, frequency_fcw);
        cdc_write("FREQ,OK\r\n");
    } else if (strncmp(line, "FCW,", 4) == 0) {
        uint32_t value = (uint32_t)strtoul(line + 4, NULL, 10);
        frequency_fcw = value;
        if (fpga_ready)
            fpga_write_command(AWG_FPGA_CMD_SET_FREQUENCY, value);
        cdc_write("FCW,OK\r\n");
    } else if (strncmp(line, "WAVE,", 5) == 0) {
        const char *name = line + 5;
        uint8_t id;
        if (strcmp(name, "sine") == 0) id = 0;
        else if (strcmp(name, "square") == 0) id = 1;
        else if (strcmp(name, "triangle") == 0) id = 2;
        else if (strcmp(name, "sawtooth") == 0) id = 3;
        else {
            cdc_write("ERROR,unknown waveform\r\n");
            return;
        }
        waveform_id = id;
        if (fpga_ready)
            fpga_write_command(AWG_FPGA_CMD_SET_WAVEFORM, id);
        cdc_write("WAVE,OK\r\n");
    } else if (strncmp(line, "AMP,", 4) == 0) {
        unsigned long value = strtoul(line + 4, NULL, 10);
        if (value > 255u) {
            cdc_write("ERROR,AMP out of range\r\n");
            return;
        }
        amplitude = (uint8_t)value;
        if (fpga_ready)
            fpga_write_command(AWG_FPGA_CMD_SET_AMPLITUDE, amplitude);
        cdc_write("AMP,OK\r\n");
    } else if (strcmp(line, "PHASE,RESET") == 0) {
        if (fpga_ready)
            fpga_write_command(AWG_FPGA_CMD_RESET_PHASE, 1u);
        cdc_write("PHASE,RESET\r\nOK\r\n");
    } else if (strncmp(line, "OUTPUT,", 7) == 0) {
        char *end;
        long value = strtol(line + 7, &end, 10);
        if (end == line + 7 || (value != 0 && value != 1)) {
            cdc_write("ERROR,OUTPUT must be 0 or 1\r\n");
            return;
        }
        output_set(value == 1);
        cdc_write(value ? "OUTPUT,1\r\nOK\r\n" : "OUTPUT,0\r\nOK\r\n");
    } else if (strncmp(line, "TEST,", 5) == 0) {
        unsigned long value = strtoul(line + 5, NULL, 10);
        if (value > 3u) {
            cdc_write("ERROR,TEST out of range\r\n");
            return;
        }
        test_mode = (uint8_t)value;
        if (fpga_ready)
            fpga_write_command(AWG_FPGA_CMD_SET_TEST_MODE, test_mode);
        cdc_write("TEST,OK\r\n");
    } else {
        cdc_write("ERROR,unknown command\r\n");
    }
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
            cdc_write("AWG ready\r\n");
        } else if (byte == '\r' || byte == '\n') {
            if (line_length) {
                line_buffer[line_length] = '\0';
                handle_line(line_buffer);
                line_length = 0;
            }
        } else if (byte == 0x08 || byte == 0x7f) {
            if (line_length) line_length--;
        } else if (line_length < AWG_LINE_BUFFER_SIZE - 1) {
            line_buffer[line_length++] = (char)byte;
        }
    }
}

void tud_cdc_line_state_cb(uint8_t itf, bool dtr, bool rts)
{
    (void)itf; (void)rts;
    if (dtr && !ready_message_sent) {
        cdc_write("AWG ready\r\n");
        ready_message_sent = true;
    } else if (!dtr) {
        ready_message_sent = false;
        line_length = 0;
        output_set(false);
    }
}

void tud_cdc_rx_cb(uint8_t itf) { (void)itf; }

void tud_cdc_line_coding_cb(uint8_t itf, cdc_line_coding_t const *coding)
{
    (void)itf;
    if (coding->bit_rate == 1200u)
        reset_usb_boot(0, 0);
}

int main(void)
{
    stdio_init_all();
    gpio_init(AWG_TR_PIN);
    gpio_set_dir(AWG_TR_PIN, GPIO_OUT);
    gpio_put(AWG_TR_PIN, 1);
    gpio_init(AWG_REF_PIN);
    gpio_set_dir(AWG_REF_PIN, GPIO_OUT);
    gpio_put(AWG_REF_PIN, 0);
    runtime_spi_init();

    frequency_fcw = awg_frequency_to_fcw(frequency_hz);
    ice_usb_set_dfu_callbacks(prepare_fpga_update, complete_fpga_update);
    ice_usb_init();

    for (;;) {
        tud_task();
        cdc_task();
    }
}
