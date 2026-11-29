`timescale 1ns/1ps

//=============================================================================
// Module: i2s_clock_master
// Description: Generates I2S BCK and WS from 30.720 MHz master oscillator.
//              Matches Dev-iCE Left-Justified-with-Philips-Channel-Order contract:
//                - WS = 0: Left (I), WS = 1: Right (Q)
//                - WS toggles on BCK rising edge at bit 31 (0->1) and bit 63 (1->0)
//                - 48 kHz (rate_96=0): BCK = 3.072 MHz (5 low, 5 high = 10 cycles)
//                - 96 kHz (rate_96=1): BCK = 6.144 MHz (3 low, 2 high = 5 cycles)
//=============================================================================

module i2s_clock_master (
    input  wire clk_30m,
    input  wire reset_n,
    input  wire rate_96,
    output reg  i2s_bck,
    output reg  i2s_ws
);
    reg [2:0] bck_div;
    reg [5:0] bit_cnt;

    wire [2:0] half_limit = rate_96 ? (i2s_bck ? 3'd1 : 3'd2) : 3'd4;

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            bck_div <= 3'd0;
            bit_cnt <= 6'd63;
            i2s_bck <= 1'b0;
            i2s_ws  <= 1'b1;
        end else begin
            if (bck_div >= half_limit) begin
                bck_div <= 3'd0;
                if (!i2s_bck) begin
                    /* BCK rising edge */
                    i2s_bck <= 1'b1;
                    if (bit_cnt == 6'd31) begin
                        i2s_ws  <= 1'b1;
                        bit_cnt <= 6'd32;
                    end else if (bit_cnt == 6'd63) begin
                        i2s_ws  <= 1'b0;
                        bit_cnt <= 6'd0;
                    end else begin
                        bit_cnt <= bit_cnt + 6'd1;
                    end
                end else begin
                    /* BCK falling edge */
                    i2s_bck <= 1'b0;
                end
            end else begin
                bck_div <= bck_div + 3'd1;
            end
        end
    end

endmodule
