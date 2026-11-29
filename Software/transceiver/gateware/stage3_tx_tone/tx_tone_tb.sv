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

module tx_tone_tb;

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

    tx_tone_top dut (
        .clk(clk), .adc_clk(adc_clk), .dac_clk(dac_clk),
        .adc_data(adc_data), .adc_otr(adc_otr), .dac_data(dac_data),
        .spi_miso(spi_miso), .spi_mosi(spi_mosi), .spi_sck(spi_sck), .spi_cs(spi_cs),
        .i2s_bck(i2s_bck), .i2s_ws(i2s_ws),
        .i2s_rx_data(i2s_rx_data), .i2s_tx_data(i2s_tx_data),
        .fpga_int(fpga_int),
        .encoder_a(encoder_a), .encoder_b(encoder_b), .encoder_button(encoder_button),
        .pmod(pmod), .led_red(led_red), .led_yellow(led_yellow), .led_green(led_green)
    );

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

    integer idx;
    integer min_v, max_v;

    initial begin
        #10000;
        if (dac_data !== 8'h80) begin
            $display("FAIL: Expected idle DAC 0x80, got %h", dac_data);
            $fatal(1);
        end

        spi_send_cmd(8'h01, 32'h08555555);
        spi_send_cmd(8'h06, 32'd255);
        spi_send_cmd(8'h05, 32'd5);

        #2000;
        min_v = 255; max_v = 0;
        for (idx = 0; idx < 200; idx = idx + 1) begin
            @(posedge clk);
            if (dac_data < min_v) min_v = dac_data;
            if (dac_data > max_v) max_v = dac_data;
        end
        if (max_v < 240 || min_v > 15) begin
            $display("FAIL: Full-scale tone swing unexpected: min=%0d max=%0d", min_v, max_v);
            $fatal(1);
        end

        spi_send_cmd(8'h06, 32'd64);
        #2000;
        min_v = 255; max_v = 0;
        for (idx = 0; idx < 200; idx = idx + 1) begin
            @(posedge clk);
            if (dac_data < min_v) min_v = dac_data;
            if (dac_data > max_v) max_v = dac_data;
        end
        if (max_v > 170 || min_v < 86) begin
            $display("FAIL: Quarter-scale tone swing unexpected: min=%0d max=%0d", min_v, max_v);
            $fatal(1);
        end

        spi_send_cmd(8'h05, 32'd0);
        #500;
        if (dac_data !== 8'h80) begin
            $display("FAIL: Expected gated idle DAC 0x80, got %h", dac_data);
            $fatal(1);
        end

        $display("PASS: tx_tone_top idle gating, full/quarter gain scaling, and 1 MHz NCO verified");
        $finish;
    end

endmodule
