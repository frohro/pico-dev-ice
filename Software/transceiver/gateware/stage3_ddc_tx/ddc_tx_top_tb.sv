`timescale 1ns/1ps

`ifndef SYNTHESIS
module SB_IO #(
    parameter [5:0] PIN_TYPE = 6'b000000
) (
    output wire PACKAGE_PIN,
    input  wire OUTPUT_CLK,
    input  wire CLOCK_ENABLE,
    input  wire OUTPUT_ENABLE,
    input  wire D_OUT_0,
    input  wire D_OUT_1
);
    assign PACKAGE_PIN = OUTPUT_ENABLE ? (OUTPUT_CLK ? D_OUT_0 : D_OUT_1) : 1'bz;
endmodule
`endif

module ddc_tx_top_tb;

    reg clk = 1'b0;
    always #16.276 clk = ~clk;

    wire       adc_clk, dac_clk;
    reg  [7:0] adc_data = 8'h80;
    reg        adc_otr = 1'b0;
    wire [7:0] dac_data;
    wire       spi_miso;
    reg        spi_mosi = 1'b0, spi_sck = 1'b0, spi_cs = 1'b1;
    wire       i2s_bck, i2s_ws, i2s_rx_data, fpga_int;
    reg        i2s_tx_data = 1'b0;
    reg        encoder_a = 1'b0, encoder_b = 1'b0, encoder_button = 1'b0;
    reg  [3:0] pmod = 4'd0;
    wire       led_red, led_yellow, led_green;

    ddc_tx_top dut (
        .clk(clk), .adc_clk(adc_clk), .dac_clk(dac_clk),
        .adc_data(adc_data), .adc_otr(adc_otr), .dac_data(dac_data),
        .spi_miso(spi_miso), .spi_mosi(spi_mosi), .spi_sck(spi_sck), .spi_cs(spi_cs),
        .i2s_bck(i2s_bck), .i2s_ws(i2s_ws),
        .i2s_rx_data(i2s_rx_data), .i2s_tx_data(i2s_tx_data),
        .fpga_int(fpga_int),
        .encoder_a(encoder_a), .encoder_b(encoder_b), .encoder_button(encoder_button),
        .pmod(pmod), .led_red(led_red), .led_yellow(led_yellow), .led_green(led_green)
    );

    localparam integer PERIOD_SAMPLES = 16;
    reg signed [23:0] cos_lut [0:PERIOD_SAMPLES-1];
    reg signed [23:0] sin_lut [0:PERIOD_SAMPLES-1];
    integer sample_idx = 0;
    reg lsb_mode = 1'b0;

    integer tx_bit = 31;
    reg [31:0] tx_word = 32'd0;
    reg signed [23:0] qv = 24'sd0;
    reg prev_ws = 1'b1;

    always @(negedge i2s_bck) begin
        if (i2s_ws != prev_ws) begin
            prev_ws <= i2s_ws;
            if (!i2s_ws) begin
                tx_word = {cos_lut[sample_idx % PERIOD_SAMPLES], 8'h00};
            end else begin
                qv = lsb_mode ? -sin_lut[sample_idx % PERIOD_SAMPLES]
                              :  sin_lut[sample_idx % PERIOD_SAMPLES];
                tx_word = {qv, 8'h00};
                sample_idx = sample_idx + 1;
            end
            i2s_tx_data <= tx_word[31];
            tx_bit <= 30;
        end else begin
            i2s_tx_data <= tx_word[tx_bit];
            if (tx_bit != 0)
                tx_bit <= tx_bit - 1;
        end
    end

    task spi_send_cmd(input [7:0] cmd, input [31:0] val);
        reg [63:0] frame;
        integer i;
        begin
            frame = {8'hD5, 8'h01, cmd, 8'h04,
                     val[7:0], val[15:8], val[23:16], val[31:24]};
            spi_cs = 1'b0;
            #40;
            for (i = 63; i >= 0; i = i - 1) begin
                spi_mosi = frame[i];
                #40 spi_sck = 1'b1;
                #40 spi_sck = 1'b0;
            end
            #40 spi_cs = 1'b1;
            #300;
        end
    endtask

    task measure_sidebands(input integer num_cycles, output real p_usb, output real p_lsb);
        integer k;
        real acc_u_i, acc_u_q, acc_l_i, acc_l_q;
        real t_sec, ph_u, ph_l, v;
        real fc, fbb;
        begin
            fc = 1000000.0;
            fbb = 3000.0;
            acc_u_i = 0.0; acc_u_q = 0.0;
            acc_l_i = 0.0; acc_l_q = 0.0;
            for (k = 0; k < num_cycles; k = k + 1) begin
                @(posedge clk);
                t_sec = k / 30720000.0;
                v = ($itor(dac_data) - 128.0);
                ph_u = 2.0 * 3.141592653589793 * (fc + fbb) * t_sec;
                ph_l = 2.0 * 3.141592653589793 * (fc - fbb) * t_sec;
                acc_u_i = acc_u_i + v * $cos(ph_u);
                acc_u_q = acc_u_q + v * $sin(ph_u);
                acc_l_i = acc_l_i + v * $cos(ph_l);
                acc_l_q = acc_l_q + v * $sin(ph_l);
            end
            p_usb = acc_u_i * acc_u_i + acc_u_q * acc_u_q;
            p_lsb = acc_l_i * acc_l_i + acc_l_q * acc_l_q;
        end
    endtask

    real usb_p, lsb_p, ratio_db;
    integer idx;

    initial begin
        for (idx = 0; idx < PERIOD_SAMPLES; idx = idx + 1) begin
            cos_lut[idx] = $rtoi(7500000.0 * $cos(2.0 * 3.141592653589793 * idx / PERIOD_SAMPLES));
            sin_lut[idx] = $rtoi(7500000.0 * $sin(2.0 * 3.141592653589793 * idx / PERIOD_SAMPLES));
        end

        #10000;
        if (dac_data !== 8'h80) begin
            $display("FAIL: Idle DAC must be 0x80, got %h", dac_data);
            $fatal(1);
        end

        spi_send_cmd(8'h01, 32'h08555555);
        spi_send_cmd(8'h06, 32'd255);
        spi_send_cmd(8'h05, 32'd1);

        #400000;
        measure_sidebands(10240, usb_p, lsb_p);
        ratio_db = 10.0 * $log10((usb_p + 1e-9) / (lsb_p + 1e-9));
        $display("USB test (+3 kHz): USB/LSB suppression = %0.2f dB", ratio_db);
        if (ratio_db < 35.0) begin
            $display("FAIL: Insufficient USB sideband suppression: %0.2f dB", ratio_db);
            $fatal(1);
        end

        lsb_mode = 1'b1;
        #400000;
        measure_sidebands(10240, usb_p, lsb_p);
        ratio_db = 10.0 * $log10((lsb_p + 1e-9) / (usb_p + 1e-9));
        $display("LSB test (-3 kHz): LSB/USB suppression = %0.2f dB", ratio_db);
        if (ratio_db < 35.0) begin
            $display("FAIL: Insufficient LSB sideband suppression: %0.2f dB", ratio_db);
            $fatal(1);
        end

        spi_send_cmd(8'h05, 32'd0);
        #1000;
        if (dac_data !== 8'h80) begin
            $display("FAIL: Disabled DAC must return to 0x80, got %h", dac_data);
            $fatal(1);
        end

        $display("PASS: Full DUC TX USB/LSB sideband synthesis and idle gating verified");
        $finish;
    end

endmodule
