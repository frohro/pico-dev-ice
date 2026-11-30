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

module awg_tb;
    reg clk = 1'b0;
    always #16.276 clk = ~clk;

    wire dac_clk;
    wire [7:0] dac_data;
    wire spi_miso;
    reg spi_mosi = 0;
    reg spi_sck = 0;
    reg spi_cs = 1;
    wire led_red, led_yellow, led_green;

    awg_top dut (
        .clk(clk), .dac_clk(dac_clk), .dac_data(dac_data),
        .spi_miso(spi_miso), .spi_mosi(spi_mosi),
        .spi_sck(spi_sck), .spi_cs(spi_cs),
        .led_red(led_red), .led_yellow(led_yellow), .led_green(led_green)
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

    integer i;
    integer min_v, max_v;

    initial begin
        #10000;
        if (dac_data !== 8'h80) begin
            $display("FAIL: reset/output-off DAC must be 0x80, got %h", dac_data);
            $fatal(1);
        end

        spi_send_cmd(8'h14, 32'd1);
        #2000;
        spi_send_cmd(8'h12, 32'd1);
        #2000;
        min_v = 255;
        max_v = 0;
        for (i = 0; i < 300; i = i + 1) begin
            @(posedge clk);
            if (dac_data < min_v) min_v = dac_data;
            if (dac_data > max_v) max_v = dac_data;
        end
        if (min_v > 8 || max_v < 247) begin
            $display("FAIL: ramp span unexpected: min=%0d max=%0d", min_v, max_v);
            $fatal(1);
        end

        spi_send_cmd(8'h14, 32'd3);
        spi_send_cmd(8'h01, 32'h08555555);
        spi_send_cmd(8'h11, 32'd255);
        spi_send_cmd(8'h10, 32'd0);
        #1000;
        min_v = 255;
        max_v = 0;
        for (i = 0; i < 300; i = i + 1) begin
            @(posedge clk);
            if (dac_data < min_v) min_v = dac_data;
            if (dac_data > max_v) max_v = dac_data;
        end
        if (max_v < 240 || min_v > 15) begin
            $display("FAIL: sine swing unexpected: min=%0d max=%0d", min_v, max_v);
            $fatal(1);
        end

        spi_send_cmd(8'h01, 32'd139810);
        spi_send_cmd(8'h13, 32'd1);
        #1000;
        min_v = 255;
        max_v = 0;
        for (i = 0; i < 31000; i = i + 1) begin
            @(posedge clk);
            if (dac_data < min_v) min_v = dac_data;
            if (dac_data > max_v) max_v = dac_data;
        end
        if (max_v < 240 || min_v > 15) begin
            $display("FAIL: 1 kHz sine swing unexpected: min=%0d max=%0d", min_v, max_v);
            $fatal(1);
        end

        spi_send_cmd(8'h12, 32'd0);
        #500;
        if (dac_data !== 8'h80) begin
            $display("FAIL: output disable did not clamp to 0x80, got %h", dac_data);
            $fatal(1);
        end

        spi_send_cmd(8'h14, 32'd2);
        spi_send_cmd(8'h12, 32'd1);
        #500;
        if (dac_data !== 8'hFF) begin
            $display("FAIL: fixed-code test mode did not produce 0xff, got %h", dac_data);
            $fatal(1);
        end

        $display("PASS: AWG reset, ramp, sine, fixed-code, and disabled-clamp checks passed");
        $finish;
    end
endmodule
