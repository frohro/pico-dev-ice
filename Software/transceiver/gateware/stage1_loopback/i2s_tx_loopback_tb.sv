`timescale 1ns/1ps

module i2s_tx_loopback_tb;

    reg clk = 1'b0;
    always #16.276 clk = ~clk; // ~30.720 MHz

    wire       adc_clk, dac_clk;
    reg  [7:0] adc_data = 8'h80;
    reg        adc_otr = 1'b0;
    wire [7:0] dac_data;
    wire       spi_miso;
    reg        spi_mosi = 1'b0;
    reg        spi_sck = 1'b0;
    reg        spi_cs = 1'b1;
    wire       i2s_bck, i2s_ws, i2s_rx_data;
    reg        i2s_tx_data = 1'b0;
    wire       fpga_int;
    reg        encoder_a = 1'b0, encoder_b = 1'b0, encoder_button = 1'b0;
    reg  [3:0] pmod = 4'd0;
    wire       led_red, led_yellow, led_green;

    i2s_tx_loopback_top dut (
        .clk(clk), .adc_clk(adc_clk), .dac_clk(dac_clk),
        .adc_data(adc_data), .adc_otr(adc_otr), .dac_data(dac_data),
        .spi_miso(spi_miso), .spi_mosi(spi_mosi), .spi_sck(spi_sck), .spi_cs(spi_cs),
        .i2s_bck(i2s_bck), .i2s_ws(i2s_ws),
        .i2s_rx_data(i2s_rx_data), .i2s_tx_data(i2s_tx_data),
        .fpga_int(fpga_int),
        .encoder_a(encoder_a), .encoder_b(encoder_b), .encoder_button(encoder_button),
        .pmod(pmod), .led_red(led_red), .led_yellow(led_yellow), .led_green(led_green)
    );

    localparam integer NUM_VECTORS = 6;
    reg signed [23:0] vec_i [0:NUM_VECTORS-1];
    reg signed [23:0] vec_q [0:NUM_VECTORS-1];

    integer tx_idx = 0;
    integer tx_bit = 31;
    reg [31:0] tx_word = 32'd0;
    reg prev_tx_ws = 1'b1;

    always @(negedge i2s_bck) begin
        if (i2s_ws != prev_tx_ws) begin
            prev_tx_ws <= i2s_ws;
            if (!i2s_ws) begin
                tx_word = {vec_i[tx_idx % NUM_VECTORS], 8'h00};
            end else begin
                tx_word = {vec_q[tx_idx % NUM_VECTORS], 8'h00};
                tx_idx = tx_idx + 1;
            end
            i2s_tx_data <= tx_word[31];
            tx_bit <= 30;
        end else begin
            i2s_tx_data <= tx_word[tx_bit];
            if (tx_bit != 0)
                tx_bit <= tx_bit - 1;
        end
    end

    reg prev_rx_ws = 1'b1;
    reg [31:0] rx_shift = 32'd0;
    reg signed [23:0] cap_i = 24'sd0;
    reg signed [23:0] cap_q = 24'sd0;
    integer rx_frames = 0;
    integer match_count = 0;
    integer exp_idx = 0;

    always @(posedge i2s_bck) begin
        rx_shift = {rx_shift[30:0], i2s_rx_data};
        if (i2s_ws != prev_rx_ws) begin
            if (!prev_rx_ws) begin
                cap_i = $signed(rx_shift[31:8]);
            end else begin
                cap_q = $signed(rx_shift[31:8]);
                rx_frames = rx_frames + 1;
                if (rx_frames >= 4) begin
                    exp_idx = (rx_frames - 3) % NUM_VECTORS;
                    if (cap_i !== vec_i[exp_idx] || cap_q !== vec_q[exp_idx]) begin
                        $display("FAIL frame %0d: expected (%h, %h), got (%h, %h)",
                                 rx_frames, vec_i[exp_idx], vec_q[exp_idx], cap_i, cap_q);
                        $fatal(1);
                    end else begin
                        match_count = match_count + 1;
                    end
                end
            end
            prev_rx_ws = i2s_ws;
            rx_shift = 32'd0;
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
            #200;
        end
    endtask

    initial begin
        vec_i[0] = 24'sh55AA55; vec_q[0] = 24'shAA55AA;
        vec_i[1] = 24'sh123456; vec_q[1] = -24'sh123456;
        vec_i[2] = 24'sh7FFFFF; vec_q[2] = -24'sh800000;
        vec_i[3] = 24'sh000001; vec_q[3] = -24'sh000001;
        vec_i[4] = 24'sh3F8001; vec_q[4] = 24'shC07FFF;
        vec_i[5] = 24'sh2468AC; vec_q[5] = 24'sh13579B;

        wait (match_count >= 6);
        $display("PASS: 48 kHz I2S loopback matched %0d frames bit-exact", match_count);

        spi_send_cmd(8'h02, 32'd96000);
        begin : bck_check
            time t0, t1;
            @(posedge i2s_bck);
            t0 = $time;
            @(posedge i2s_bck);
            t1 = $time;
            if ((t1 - t0) > 200) begin
                $display("FAIL: Expected 96 kHz BCK period (~162 ns), got %0t ns", (t1 - t0));
                $fatal(1);
            end
        end
        match_count = 0;
        wait (match_count >= 6);
        $display("PASS: 96 kHz I2S loopback matched %0d frames bit-exact", match_count);
        $finish;
    end

    initial begin
        #2000000;
        $display("FAIL: Timeout waiting for loopback match");
        $fatal(1);
    end

endmodule
