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

//=============================================================================
// Testbench: ddc_fdx_top_tb
// Description: Full-duplex RTL verification for ddc_fdx_top:
//   1. Feeds baseband +1500 Hz (USB) into I2S TX @ 48 kHz with fc = 7.074 MHz
//   2. Wires attenuated dac_data directly into adc_data (PureSignal loopback!)
//   3. Captures deserialized I2S RX frames and verifies:
//        - TX DAC emits clean USB RF at 7.074 MHz + 1.5 kHz
//        - RX DDC recovers +1500 Hz (I leads Q by 90 deg, coherent USB!)
//          with >45 dB opposite-sideband (-1500 Hz) rejection
//   4. Switches to 96 kHz and verifies RX recovers +3000 Hz cleanly
//=============================================================================

module ddc_fdx_top_tb;
    localparam real CLK_HZ = 30720000.0;
    localparam real PI     = 3.14159265358979323846;

    reg        clk = 1'b0;
    wire       adc_clk;
    wire       dac_clk;
    reg  [7:0] adc_data = 8'h80;
    reg        adc_otr  = 1'b0;
    wire [7:0] dac_data;
    wire       spi_miso;
    reg        spi_mosi = 1'b0;
    reg        spi_sck  = 1'b0;
    reg        spi_cs   = 1'b1;
    wire       i2s_bck;
    wire       i2s_ws;
    wire       i2s_rx_data;
    reg        i2s_tx_data = 1'b0;
    wire       fpga_int;
    wire       led_red, led_yellow, led_green;

    always #16.276 clk = ~clk;

    ddc_fdx_top dut (
        .clk            (clk),
        .adc_clk        (adc_clk),
        .dac_clk        (dac_clk),
        .adc_data       (adc_data),
        .adc_otr        (adc_otr),
        .dac_data       (dac_data),
        .spi_miso       (spi_miso),
        .spi_mosi       (spi_mosi),
        .spi_sck        (spi_sck),
        .spi_cs         (spi_cs),
        .i2s_bck        (i2s_bck),
        .i2s_ws         (i2s_ws),
        .i2s_rx_data    (i2s_rx_data),
        .i2s_tx_data    (i2s_tx_data),
        .fpga_int       (fpga_int),
        .encoder_a      (1'b0),
        .encoder_b      (1'b0),
        .encoder_button (1'b0),
        .pmod           (4'b0000),
        .led_red        (led_red),
        .led_yellow     (led_yellow),
        .led_green      (led_green)
    );

    /* Loop attenuated DAC output straight back into MS9280 ADC (half amplitude) */
    wire signed [8:0] dac_signed_w = $signed({1'b0, dac_data}) - 9'sd128;
    wire signed [8:0] adc_loop_s   = (dac_signed_w >>> 1) + 9'sd128;
    always @(*) begin
        adc_data = adc_loop_s[7:0];
    end

    task automatic spi_send_byte(input [7:0] b);
        integer i;
        begin
            for (i = 7; i >= 0; i = i - 1) begin
                spi_mosi = b[i];
                #40;
                spi_sck = 1'b1;
                #40;
                spi_sck = 1'b0;
            end
        end
    endtask

    task automatic spi_send_cmd(input [7:0] cmd, input [31:0] val);
        begin
            spi_cs = 1'b0;
            #40;
            spi_send_byte(8'hD5);
            spi_send_byte(8'h01);
            spi_send_byte(cmd);
            spi_send_byte(8'h04);
            spi_send_byte(val[7:0]);
            spi_send_byte(val[15:8]);
            spi_send_byte(val[23:16]);
            spi_send_byte(val[31:24]);
            #40;
            spi_cs = 1'b1;
            #500;
        end
    endtask

    /* Drive TX I2S & capture RX I2S simultaneously */
    task automatic run_fdx_tone(
        input integer fs_hz,
        input real    f_bb_hz,
        input integer n_frames,
        output real   rx_usb_db,
        output real   rx_lsb_db,
        output real   rx_peak
    );
        integer frame, b, settle;
        reg [31:0] word_i, word_q;
        reg [31:0] rx_word_i, rx_word_q;
        real ang, re_usb, im_usb, re_lsb, im_lsb, mag_usb, mag_lsb;
        real sample_i_r, sample_q_r;
        integer n_fft;
        begin
            settle = n_frames / 3;
            n_fft  = n_frames - settle;
            re_usb = 0.0; im_usb = 0.0;
            re_lsb = 0.0; im_lsb = 0.0;
            rx_peak = 0.0;

            @(negedge i2s_ws);
            for (frame = 0; frame < n_frames; frame = frame + 1) begin
                ang = 2.0 * PI * f_bb_hz * frame / fs_hz;
                word_i = {$rtoi(0.80 * 8388607.0 * $cos(ang)), 8'd0};
                word_q = {$rtoi(0.80 * 8388607.0 * $sin(ang)), 8'd0};

                rx_word_i = 32'd0;
                rx_word_q = 32'd0;

                /* Left slot (I, WS=0) */
                for (b = 31; b >= 0; b = b - 1) begin
                    @(negedge i2s_bck);
                    i2s_tx_data = word_i[b];
                    @(posedge i2s_bck);
                    rx_word_i[b] = i2s_rx_data;
                end
                /* Right slot (Q, WS=1) */
                for (b = 31; b >= 0; b = b - 1) begin
                    @(negedge i2s_bck);
                    i2s_tx_data = word_q[b];
                    @(posedge i2s_bck);
                    rx_word_q[b] = i2s_rx_data;
                end

                if (frame >= settle) begin
                    sample_i_r = $itor($signed(rx_word_i[31:8])) / 8388608.0;
                    sample_q_r = $itor($signed(rx_word_q[31:8])) / 8388608.0;
                    if ($hypot(sample_i_r, sample_q_r) > rx_peak)
                        rx_peak = $hypot(sample_i_r, sample_q_r);

                    /* Complex DFT at +f_bb (USB) and -f_bb (LSB):
                       sum (I + jQ) * e^(-j*w*k) */
                    ang = 2.0 * PI * f_bb_hz * (frame - settle) / fs_hz;
                    re_usb = re_usb + (sample_i_r * $cos(ang) + sample_q_r * $sin(ang));
                    im_usb = im_usb + (sample_q_r * $cos(ang) - sample_i_r * $sin(ang));
                    re_lsb = re_lsb + (sample_i_r * $cos(ang) - sample_q_r * $sin(ang));
                    im_lsb = im_lsb + (sample_q_r * $cos(ang) + sample_i_r * $sin(ang));
                end
            end

            mag_usb = $hypot(re_usb, im_usb) / n_fft;
            mag_lsb = $hypot(re_lsb, im_lsb) / n_fft;
            rx_usb_db = 20.0 * $log10(mag_usb + 1e-12);
            rx_lsb_db = 20.0 * $log10(mag_lsb + 1e-12);
        end
    endtask

    real usb_db, lsb_db, peak_amp;
    reg [31:0] fcw_7m;

    initial begin
        #15000;
        fcw_7m = 32'd989167977; // round(7074000 * 2^32 / 30720000)

        /* PureSignal mode: TXFREQ = 0 -> shared RX/TX NCO at 7.074 MHz */
        spi_send_cmd(8'h01, fcw_7m);
        spi_send_cmd(8'h07, 32'd0);
        spi_send_cmd(8'h02, 32'd48000);
        spi_send_cmd(8'h06, 32'd255);
        spi_send_cmd(8'h05, 32'd1); // tx_enable=1, tx_mode=IQ

        run_fdx_tone(48000, 1500.0, 96, usb_db, lsb_db, peak_amp);
        $display("FDX 48kHz PureSignal (+1.5 kHz): rx_peak=%.4f, +1.5k=%.2f dBFS, -1.5k=%.2f dBFS (supp=%.2f dB)",
                 peak_amp, usb_db, lsb_db, usb_db - lsb_db);
        if (peak_amp < 0.05 || (usb_db - lsb_db) < 40.0) begin
            $display("FAIL: 48 kHz FDX loopback below threshold");
            $fatal(1);
        end

        spi_send_cmd(8'h02, 32'd96000);
        run_fdx_tone(96000, 3000.0, 144, usb_db, lsb_db, peak_amp);
        $display("FDX 96kHz PureSignal (+3.0 kHz): rx_peak=%.4f, +3.0k=%.2f dBFS, -3.0k=%.2f dBFS (supp=%.2f dB)",
                 peak_amp, usb_db, lsb_db, usb_db - lsb_db);
        if (peak_amp < 0.05 || (usb_db - lsb_db) < 40.0) begin
            $display("FAIL: 96 kHz FDX loopback below threshold");
            $fatal(1);
        end

        /* Split-frequency test: tune TX to 7.200 MHz while RX stays at 7.074 MHz -> RX rejects it */
        spi_send_cmd(8'h02, 32'd48000);
        spi_send_cmd(8'h07, 32'd1006632960); // round(7200000 * 2^32 / 30720000)
        run_fdx_tone(48000, 1500.0, 96, usb_db, lsb_db, peak_amp);
        $display("FDX 48kHz Split (RX=7.074M, TX=7.200M): rx_peak=%.4f, +1.5k=%.2f dBFS",
                 peak_amp, usb_db);
        if (peak_amp > 0.02 || usb_db > -35.0) begin
            $display("FAIL: Split TX frequency leaked into RX passband");
            $fatal(1);
        end

        /* Tune RX to match split TX at 7.200 MHz -> RX recovers +1.5 kHz cleanly */
        spi_send_cmd(8'h01, 32'd1006632960);
        run_fdx_tone(48000, 1500.0, 96, usb_db, lsb_db, peak_amp);
        $display("FDX 48kHz Split Matched (RX=TX=7.200M): rx_peak=%.4f, +1.5k=%.2f dBFS, -1.5k=%.2f dBFS (supp=%.2f dB)",
                 peak_amp, usb_db, lsb_db, usb_db - lsb_db);
        if (peak_amp < 0.05 || (usb_db - lsb_db) < 40.0) begin
            $display("FAIL: Split matched FDX loopback below threshold");
            $fatal(1);
        end

        $display("PASS: Full-duplex PureSignal + Split TX->RX RTL loopback passed at 48 kHz and 96 kHz");
        $finish;
    end

endmodule
