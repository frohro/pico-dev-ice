`timescale 1ns/1ps

//=============================================================================
// Module: ddc_tx_top
// Description: Complete Dev-iCE iCE40UP5K Digital Upconverter (DUC) TX Gateware.
//              Mirrors flat_response_top pinout & SPI/I2S protocol:
//                I2S Slave RX (BCK=12, WS=9, TX_DATA=10) -> 2x Comp FIR ->
//                Dual-Rate CIC Interp (R=320/160) -> NCO + Quadrature Mixer ->
//                MS9708 8-bit 30.72 MSPS DAC + SB_IO DDR dac_clk.
//=============================================================================

module ddc_tx_top (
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

    wire signed [23:0] i2s_i, i2s_q;
    wire               i2s_sample_valid;

    i2s_slave_rx u_slave_rx (
        .clk_30m      (clk),
        .reset_n      (internal_rst_n),
        .i2s_bck      (i2s_bck),
        .i2s_ws       (i2s_ws),
        .i2s_tx_data  (i2s_tx_data),
        .sample_i     (i2s_i),
        .sample_q     (i2s_q),
        .sample_valid (i2s_sample_valid)
    );

    wire signed [15:0] fir_i, fir_q;
    wire               fir_valid;

    tx_fir_interpolator u_fir (
        .clk_30m     (clk),
        .reset_n     (internal_rst_n),
        .rate_select (rate_select_reg),
        .i_in        (i2s_i),
        .q_in        (i2s_q),
        .valid_in    (i2s_sample_valid),
        .i_out       (fir_i),
        .q_out       (fir_q),
        .valid_out   (fir_valid)
    );

    wire signed [15:0] cic_i, cic_q;

    tx_cic_interpolator u_cic_i (
        .clk_30m     (clk),
        .reset_n     (internal_rst_n),
        .rate_select (rate_select_reg),
        .data_in     (fir_i),
        .valid_in    (fir_valid),
        .data_out    (cic_i)
    );

    tx_cic_interpolator u_cic_q (
        .clk_30m     (clk),
        .reset_n     (internal_rst_n),
        .rate_select (rate_select_reg),
        .data_in     (fir_q),
        .valid_in    (fir_valid),
        .data_out    (cic_q)
    );

    wire signed [7:0] nco_sin, nco_cos;
    nco oscillator (
        .clk_30m     (clk),
        .reset_n     (internal_rst_n),
        .tuning_word (cmd_freq_val),
        .sine_out    (nco_sin),
        .cosine_out  (nco_cos)
    );

    wire rf_active;
    tx_upconverter u_upconverter (
        .clk_30m    (clk),
        .reset_n    (internal_rst_n),
        .tx_enable  (tx_en_reg),
        .tx_mode    (tx_mode_reg),
        .cw_key     (cw_key_reg),
        .tx_gain    (tx_gain_reg),
        .i_baseband (cic_i),
        .q_baseband (cic_q),
        .nco_cos    (nco_cos),
        .nco_sin    (nco_sin),
        .dac_data   (dac_data),
        .rf_active  (rf_active)
    );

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
    assign led_red     = ~rf_active;
    assign adc_clk     = 1'b0;
    assign i2s_rx_data = 1'b0;
    assign fpga_int    = 1'b0;

endmodule
