`timescale 1ns/1ps

//=============================================================================
// Module: i2s_tx_loopback_top
// Description: Stage 1 I2S TX-to-RX Loopback Verification Gateware for Dev-iCE.
//              Deserializes i2s_tx_data (Pico GPIO 13 -> Pin 10) via i2s_slave_rx
//              and immediately re-serializes it back onto i2s_rx_data (Pin 11 -> GPIO 14).
//              Supports 48 kHz and 96 kHz via SPI command 0x02.
//=============================================================================

module i2s_tx_loopback_top (
    input  wire       clk,
    output wire       adc_clk,
    output wire       dac_clk,
    input  wire [7:0] adc_data,
    input  wire       adc_otr,
    output wire [7:0] dac_data,
    output wire       spi_miso,
    input  wire       spi_mosi,
    input  wire       spi_sck,
    input  wire       spi_cs,
    output wire       i2s_bck,
    output wire       i2s_ws,
    output wire       i2s_rx_data,
    input  wire       i2s_tx_data,
    output wire       fpga_int,
    input  wire       encoder_a,
    input  wire       encoder_b,
    input  wire       encoder_button,
    input  wire [3:0] pmod,
    output wire       led_red,
    output wire       led_yellow,
    output wire       led_green
);
    reg [7:0] por_cnt = 8'd0;
    wire internal_rst_n = (por_cnt == 8'hFF);
    always @(posedge clk) begin
        if (por_cnt != 8'hFF)
            por_cnt <= por_cnt + 1'b1;
    end

    wire        cmd_freq_valid;
    wire [31:0] cmd_freq_val;
    wire        cmd_rate_valid;
    wire [31:0] cmd_rate_val;
    wire        cmd_clear_otr;
    wire        cmd_tx_ctrl_valid;
    wire [31:0] cmd_tx_ctrl_val;
    wire        cmd_tx_gain_valid;
    wire [31:0] cmd_tx_gain_val;
    wire        unused_r, unused_y, unused_g;

    reg rate_select_reg = 1'b0;
    reg [23:0] spi_led_timer = 24'd0;

    always @(posedge clk or negedge internal_rst_n) begin
        if (!internal_rst_n) begin
            rate_select_reg <= 1'b0;
            spi_led_timer   <= 24'd0;
        end else begin
            if (cmd_rate_valid)
                rate_select_reg <= (cmd_rate_val == 32'd96000 || cmd_rate_val == 32'd1);
            if (cmd_freq_valid || cmd_rate_valid || cmd_tx_ctrl_valid || cmd_tx_gain_valid)
                spi_led_timer <= 24'hFFFFFF;
            else if (spi_led_timer != 24'd0)
                spi_led_timer <= spi_led_timer - 1'b1;
        end
    end

    spi_cmd_parser parser (
        .clk_30m           (clk),
        .reset_n           (internal_rst_n),
        .spi_sck           (spi_sck),
        .spi_csn           (spi_cs),
        .spi_mosi          (spi_mosi),
        .spi_miso          (spi_miso),
        .cmd_freq_valid    (cmd_freq_valid),
        .cmd_freq_val      (cmd_freq_val),
        .cmd_rate_valid    (cmd_rate_valid),
        .cmd_rate_val      (cmd_rate_val),
        .cmd_clear_otr     (cmd_clear_otr),
        .cmd_tx_ctrl_valid (cmd_tx_ctrl_valid),
        .cmd_tx_ctrl_val   (cmd_tx_ctrl_val),
        .cmd_tx_gain_valid (cmd_tx_gain_valid),
        .cmd_tx_gain_val   (cmd_tx_gain_val),
        .led_red           (unused_r),
        .led_yellow        (unused_y),
        .led_green         (unused_g)
    );

    i2s_clock_master u_clock_master (
        .clk_30m (clk),
        .reset_n (internal_rst_n),
        .rate_96 (rate_select_reg),
        .i2s_bck (i2s_bck),
        .i2s_ws  (i2s_ws)
    );

    wire signed [23:0] rx_i, rx_q;
    wire               rx_valid;

    i2s_slave_rx u_slave_rx (
        .clk_30m      (clk),
        .reset_n      (internal_rst_n),
        .i2s_bck      (i2s_bck),
        .i2s_ws       (i2s_ws),
        .i2s_tx_data  (i2s_tx_data),
        .sample_i     (rx_i),
        .sample_q     (rx_q),
        .sample_valid (rx_valid)
    );

    wire unused_req;
    i2s_serializer u_serializer (
        .clk_30m      (clk),
        .reset_n      (internal_rst_n),
        .i2s_bck      (i2s_bck),
        .i2s_ws       (i2s_ws),
        .sample_i     (rx_i),
        .sample_q     (rx_q),
        .sample_valid (rx_valid),
        .sample_req   (unused_req),
        .i2s_data     (i2s_rx_data)
    );

    assign adc_clk    = 1'b0;
    assign dac_clk    = 1'b0;
    assign dac_data   = 8'h80;
    assign fpga_int   = 1'b0;
    assign led_green  = ~internal_rst_n;
    assign led_yellow = ~(spi_led_timer != 24'd0);
    assign led_red    = 1'b1;

endmodule
