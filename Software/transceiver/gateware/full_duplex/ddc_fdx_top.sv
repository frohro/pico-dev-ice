`timescale 1ns/1ps

//=============================================================================
// Module: ddc_fdx_top
// Description: Full-Duplex Dev-iCE iCE40UP5K Transceiver Gateware (DDC RX + DUC TX).
//              Simultaneously runs:
//                - TX Path: I2S Slave RX (GPIO 13) -> 2x FIR -> Dual-Rate CIC ->
//                           Quadrature Upconverter -> MS9708 8-bit DAC + DDR dac_clk
//                - RX Path: MS9280 8-bit ADC + DDR adc_clk -> Quadrature Mixer ->
//                           Dual-Rate CIC Decimator -> 2x FIR Decimator ->
//                           I2S Serializer (GPIO 14)
//              NCO Architecture:
//                - When cmd_tx_freq_val == 0 (PureSignal default) or equals
//                  cmd_freq_val, RX and TX share the EXACT same NCO phase
//                  accumulator & LUT outputs for zero-drift phase coherence.
//                - When cmd_tx_freq_val != 0 and != cmd_freq_val, TX uses an
//                  independent second NCO for true full-duplex split operation.
//=============================================================================

module ddc_fdx_top (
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
    output reg        fpga_int,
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

    /* SPI control registers */
    wire        cmd_freq_valid;
    wire [31:0] cmd_freq_val;
    wire        cmd_rate_valid;
    wire [31:0] cmd_rate_val;
    wire        cmd_clear_otr;
    wire        cmd_tx_ctrl_valid;
    wire [31:0] cmd_tx_ctrl_val;
    wire        cmd_tx_gain_valid;
    wire [31:0] cmd_tx_gain_val;
    wire        cmd_tx_freq_valid;
    wire [31:0] cmd_tx_freq_val;
    wire        unused_r, unused_y, unused_g;

    reg        rate_select_reg = 1'b0;
    reg        rate_change_rst = 1'b0;
    reg        tx_en_reg       = 1'b0;
    reg [1:0]  tx_mode_reg     = 2'd0;
    reg        cw_key_reg      = 1'b0;
    reg [7:0]  tx_gain_reg     = 8'hFF;
    reg [23:0] spi_led_timer   = 24'd0;

    wire dsp_rst_n = internal_rst_n && !rate_change_rst;

    /* MS9280 ADC input capture + OTR latch */
    reg signed [7:0] adc_signed = 8'sd0;
    reg              adc_otr_d1 = 1'b0;
    reg              adc_otr_d2 = 1'b0;

    always @(posedge clk or negedge internal_rst_n) begin
        if (!internal_rst_n) begin
            rate_select_reg <= 1'b0;
            rate_change_rst <= 1'b0;
            tx_en_reg       <= 1'b0;
            tx_mode_reg     <= 2'd0;
            cw_key_reg      <= 1'b0;
            tx_gain_reg     <= 8'hFF;
            spi_led_timer   <= 24'd0;
            adc_signed      <= 8'sd0;
            adc_otr_d1      <= 1'b0;
            adc_otr_d2      <= 1'b0;
            fpga_int        <= 1'b0;
        end else begin
            rate_change_rst <= 1'b0;
            if (cmd_rate_valid) begin
                if ((cmd_rate_val == 32'd96000 || cmd_rate_val == 32'd1) != rate_select_reg)
                    rate_change_rst <= 1'b1;
                rate_select_reg <= (cmd_rate_val == 32'd96000 || cmd_rate_val == 32'd1);
            end
            if (cmd_tx_ctrl_valid) begin
                tx_en_reg   <= cmd_tx_ctrl_val[0];
                tx_mode_reg <= cmd_tx_ctrl_val[2:1];
                cw_key_reg  <= cmd_tx_ctrl_val[3];
            end
            if (cmd_tx_gain_valid)
                tx_gain_reg <= cmd_tx_gain_val[7:0];

            if (cmd_freq_valid || cmd_rate_valid || cmd_tx_ctrl_valid ||
                cmd_tx_gain_valid || cmd_tx_freq_valid)
                spi_led_timer <= 24'hFFFFFF;
            else if (spi_led_timer != 24'd0)
                spi_led_timer <= spi_led_timer - 1'b1;

            /* MS9280 outputs unsigned offset binary: 0x80 = 0 */
            adc_signed <= $signed({~adc_data[7], adc_data[6:0]});
            adc_otr_d1 <= adc_otr;
            adc_otr_d2 <= adc_otr_d1;
            if (cmd_clear_otr || tx_en_reg)
                fpga_int <= 1'b0;
            else if (adc_otr_d2)
                fpga_int <= 1'b1;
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
        .cmd_tx_freq_valid (cmd_tx_freq_valid),
        .cmd_tx_freq_val   (cmd_tx_freq_val),
        .led_red           (unused_r),
        .led_yellow        (unused_y),
        .led_green         (unused_g)
    );

    /* Shared I2S Master Clocks */
    i2s_clock_master u_clock_master (
        .clk_30m (clk),
        .reset_n (dsp_rst_n),
        .rate_96 (rate_select_reg),
        .i2s_bck (i2s_bck),
        .i2s_ws  (i2s_ws)
    );

    /* Shared RX/TX NCOs (phase-locked shared LO when tx_freq == 0 or == rx_freq) */
    wire signed [7:0] rx_nco_sin, rx_nco_cos;
    nco u_rx_nco (
        .clk_30m     (clk),
        .reset_n     (internal_rst_n),
        .tuning_word (cmd_freq_val),
        .sine_out    (rx_nco_sin),
        .cosine_out  (rx_nco_cos)
    );

    wire signed [7:0] tx_split_sin, tx_split_cos;
    nco u_tx_nco (
        .clk_30m     (clk),
        .reset_n     (internal_rst_n),
        .tuning_word ((cmd_tx_freq_val != 32'd0) ? cmd_tx_freq_val : cmd_freq_val),
        .sine_out    (tx_split_sin),
        .cosine_out  (tx_split_cos)
    );

    wire use_shared_nco = (cmd_tx_freq_val == 32'd0) || (cmd_tx_freq_val == cmd_freq_val);
    wire signed [7:0] tx_nco_sin = use_shared_nco ? rx_nco_sin : tx_split_sin;
    wire signed [7:0] tx_nco_cos = use_shared_nco ? rx_nco_cos : tx_split_cos;

    /* =========================================================================
       TRANSMIT PATH (DUC): I2S -> 2x FIR -> Dual-Rate CIC -> Quadrature Mixer
       ========================================================================= */
    wire signed [23:0] tx_i2s_i, tx_i2s_q;
    wire               tx_i2s_valid;

    i2s_slave_rx u_slave_rx (
        .clk_30m      (clk),
        .reset_n      (dsp_rst_n),
        .i2s_bck      (i2s_bck),
        .i2s_ws       (i2s_ws),
        .i2s_tx_data  (i2s_tx_data),
        .sample_i     (tx_i2s_i),
        .sample_q     (tx_i2s_q),
        .sample_valid (tx_i2s_valid)
    );

    wire signed [15:0] tx_fir_i, tx_fir_q;
    wire               tx_fir_valid;

    tx_fir_interpolator u_tx_fir (
        .clk_30m     (clk),
        .reset_n     (dsp_rst_n),
        .rate_select (rate_select_reg),
        .i_in        (tx_i2s_i),
        .q_in        (tx_i2s_q),
        .valid_in    (tx_i2s_valid),
        .i_out       (tx_fir_i),
        .q_out       (tx_fir_q),
        .valid_out   (tx_fir_valid)
    );

    wire signed [15:0] tx_cic_i, tx_cic_q;

    tx_cic_interpolator u_tx_cic_i (
        .clk_30m     (clk),
        .reset_n     (dsp_rst_n),
        .rate_select (rate_select_reg),
        .data_in     (tx_fir_i),
        .valid_in    (tx_fir_valid),
        .data_out    (tx_cic_i)
    );

    tx_cic_interpolator u_tx_cic_q (
        .clk_30m     (clk),
        .reset_n     (dsp_rst_n),
        .rate_select (rate_select_reg),
        .data_in     (tx_fir_q),
        .valid_in    (tx_fir_valid),
        .data_out    (tx_cic_q)
    );

    wire rf_active;
    tx_upconverter u_upconverter (
        .clk_30m    (clk),
        .reset_n    (dsp_rst_n),
        .tx_enable  (tx_en_reg),
        .tx_mode    (tx_mode_reg),
        .cw_key     (cw_key_reg),
        .tx_gain    (tx_gain_reg),
        .i_baseband (tx_cic_i),
        .q_baseband (tx_cic_q),
        .nco_cos    (tx_nco_cos),
        .nco_sin    (tx_nco_sin),
        .dac_data   (dac_data),
        .rf_active  (rf_active)
    );

    /* =========================================================================
       RECEIVE PATH (DDC): ADC -> Mixer -> 3-stage CIC -> 2x FIR -> I2S
       ========================================================================= */
    reg signed [15:0] rx_mix_i = 16'sd0;
    reg signed [15:0] rx_mix_q = 16'sd0;
    reg               ws_prev  = 1'b1;
    reg               emit_phase_latched = 1'b0;

    wire ws_rising  = !ws_prev && i2s_ws;
    wire ws_falling = ws_prev && !i2s_ws;
    wire ws_edge    = ws_rising || ws_falling;

    always @(posedge clk or negedge dsp_rst_n) begin
        if (!dsp_rst_n) begin
            rx_mix_i           <= 16'sd0;
            rx_mix_q           <= 16'sd0;
            ws_prev            <= 1'b1;
            emit_phase_latched <= 1'b0;
        end else begin
            /* Complex downconversion: v(t) * (cos - j*sin) */
            rx_mix_i <= adc_signed * rx_nco_cos;
            rx_mix_q <= -(adc_signed * rx_nco_sin);
            ws_prev  <= i2s_ws;
            if (ws_edge)
                emit_phase_latched <= ws_rising;
        end
    end

    wire signed [15:0] rx_cic_i, rx_cic_q;
    wire               rx_cic_valid;

    rx_cic_decimator u_rx_cic (
        .clk_30m      (clk),
        .reset_n      (dsp_rst_n),
        .rate_select  (rate_select_reg),
        .decim_strobe (ws_edge),
        .i_in         (rx_mix_i),
        .q_in         (rx_mix_q),
        .i_out        (rx_cic_i),
        .q_out        (rx_cic_q),
        .valid_out    (rx_cic_valid)
    );

    wire signed [23:0] rx_fir_i, rx_fir_q;
    wire               rx_fir_valid;

    rx_fir_decimator u_rx_fir (
        .clk_30m    (clk),
        .reset_n    (dsp_rst_n),
        .i_in       (rx_cic_i),
        .q_in       (rx_cic_q),
        .valid_in   (rx_cic_valid),
        .emit_phase (emit_phase_latched),
        .i_out      (rx_fir_i),
        .q_out      (rx_fir_q),
        .valid_out  (rx_fir_valid)
    );

    /* Hold latest RX FIR output and commit cleanly right at WS 1->0 boundary */
    reg signed [23:0] rx_hold_i = 24'sd0;
    reg signed [23:0] rx_hold_q = 24'sd0;

    always @(posedge clk or negedge dsp_rst_n) begin
        if (!dsp_rst_n) begin
            rx_hold_i <= 24'sd0;
            rx_hold_q <= 24'sd0;
        end else if (rx_fir_valid) begin
            rx_hold_i <= rx_fir_i;
            rx_hold_q <= rx_fir_q;
        end
    end

    wire unused_req;
    i2s_serializer u_serializer (
        .clk_30m      (clk),
        .reset_n      (dsp_rst_n),
        .i2s_bck      (i2s_bck),
        .i2s_ws       (i2s_ws),
        .sample_i     (rx_hold_i),
        .sample_q     (rx_hold_q),
        .sample_valid (ws_falling),
        .sample_req   (unused_req),
        .i2s_data     (i2s_rx_data)
    );

    /* DDR Clock Drivers for MS9280 ADC and MS9708 DAC */
    SB_IO #(
        .PIN_TYPE(6'b010000)
    ) adc_clock_driver (
        .PACKAGE_PIN  (adc_clk),
        .OUTPUT_CLK   (clk),
        .CLOCK_ENABLE (1'b1),
        .OUTPUT_ENABLE(1'b1),
        .D_OUT_0      (1'b0),
        .D_OUT_1      (1'b1)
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

    assign led_green  = ~internal_rst_n;
    assign led_yellow = ~(spi_led_timer != 24'd0);
    assign led_red    = ~rf_active;

endmodule
