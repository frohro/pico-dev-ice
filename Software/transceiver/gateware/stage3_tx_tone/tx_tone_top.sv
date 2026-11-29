`timescale 1ns/1ps

//=============================================================================
// Module: tx_tone_top
// Description: Stage 3 RF Analog Bring-Up Gateware for Dev-iCE.
//              Drives MS9708 8-bit 30.72 MSPS DAC via SPI-controlled NCO,
//              TX_GAIN scaling, and TX_CTRL enable gating (0x80 midscale when idle).
//              Also keeps I2S BCK/WS running (zeros on RX_DATA) for USB stability.
//=============================================================================

module tx_tone_top (
    input  wire       clk,
    output wire       adc_clk,
    output wire       dac_clk,
    input  wire [7:0] adc_data,
    input  wire       adc_otr,
    output reg  [7:0] dac_data,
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

    reg        rate_select_reg = 1'b0;
    reg        tx_en_reg       = 1'b0;
    reg [1:0]  tx_mode_reg     = 2'd0;
    reg        cw_key_reg      = 1'b0;
    reg [7:0]  tx_gain_reg     = 8'hFF;
    reg [23:0] spi_led_timer   = 24'd0;

    always @(posedge clk or negedge internal_rst_n) begin
        if (!internal_rst_n) begin
            rate_select_reg <= 1'b0;
            tx_en_reg       <= 1'b0;
            tx_mode_reg     <= 2'd0;
            cw_key_reg      <= 1'b0;
            tx_gain_reg     <= 8'hFF;
            spi_led_timer   <= 24'd0;
        end else begin
            if (cmd_rate_valid)
                rate_select_reg <= (cmd_rate_val == 32'd96000 || cmd_rate_val == 32'd1);
            if (cmd_tx_ctrl_valid) begin
                tx_en_reg   <= cmd_tx_ctrl_val[0];
                tx_mode_reg <= cmd_tx_ctrl_val[2:1];
                cw_key_reg  <= cmd_tx_ctrl_val[3];
            end
            if (cmd_tx_gain_valid)
                tx_gain_reg <= cmd_tx_gain_val[7:0];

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

    wire signed [7:0] sine_out;
    wire signed [7:0] cosine_out;
    nco oscillator (
        .clk_30m     (clk),
        .reset_n     (internal_rst_n),
        .tuning_word (cmd_freq_val),
        .sine_out    (sine_out),
        .cosine_out  (cosine_out)
    );

    wire tone_active = tx_en_reg && ((tx_mode_reg != 2'd1) || cw_key_reg);
    reg signed [16:0] scaled_prod;
    wire signed [8:0] scaled_round = (scaled_prod + 17'sd128) >>> 8;
    wire signed [7:0] dac_signed = (scaled_round > 9'sd127) ? 8'sd127 :
                                   (scaled_round < -9'sd127) ? -8'sd127 :
                                   $signed(scaled_round[7:0]);

    always @(posedge clk or negedge internal_rst_n) begin
        if (!internal_rst_n) begin
            scaled_prod <= 17'sd0;
            dac_data    <= 8'h80;
        end else begin
            scaled_prod <= $signed(cosine_out) * $signed({1'b0, tx_gain_reg});
            dac_data    <= tone_active ? {~dac_signed[7], dac_signed[6:0]} : 8'h80;
        end
    end

    SB_IO #(
        .PIN_TYPE(6'b010000)
    ) dac_clock_driver (
        .PACKAGE_PIN  (dac_clk),
        .OUTPUT_CLK   (clk),
        .CLOCK_ENABLE (1'b1),
        .OUTPUT_ENABLE(1'b1),
        .D_OUT_0      (1'b0),
        .D_OUT_1      (1'b1)
    );

    assign led_green   = ~internal_rst_n;
    assign led_yellow  = ~(spi_led_timer != 24'd0);
    assign led_red     = ~tone_active;
    assign adc_clk     = 1'b0;
    assign i2s_rx_data = 1'b0;
    assign fpga_int    = 1'b0;

endmodule
