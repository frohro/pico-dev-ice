`timescale 1ns/1ps

//=============================================================================
// Module: i2s_slave_rx
// Description: Deserializes Dev-iCE I2S TX_DATA from RP2040 PIO (i2s_tx.pio).
//              Protocol: Left-Justified bit timing with Philips channel order.
//                - WS = 0: Left (I), WS = 1: Right (Q)
//                - WS transitions on BCK rising edge (at LSB bit 0 of closing slot)
//                - MSB (bit 31) is driven on next BCK falling edge and sampled on
//                  the immediately following BCK rising edge (zero dummy delay bit)
//                - 24-bit signed sample extracted from bits [31:8]
//=============================================================================

module i2s_slave_rx (
    input  wire               clk_30m,
    input  wire               reset_n,
    input  wire               i2s_bck,
    input  wire               i2s_ws,
    input  wire               i2s_tx_data,
    output reg  signed [23:0] sample_i,
    output reg  signed [23:0] sample_q,
    output reg                sample_valid
);
    /* Two-stage synchronizer on external i2s_tx_data matched with equal delay
       on internal i2s_bck and i2s_ws so phase alignment is preserved to 0 cycles. */
    reg data_s1, data_s2;
    reg bck_d1, bck_d2, bck_d3;
    reg ws_d1, ws_d2;

    reg        prev_ws;
    reg        synced;
    reg [4:0]  bit_cnt;
    reg [31:0] shift_reg;
    reg signed [23:0] left_latch;

    wire bck_rising = bck_d2 && !bck_d3;
    wire [31:0] next_word = {shift_reg[30:0], data_s2};

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            data_s1      <= 1'b0;
            data_s2      <= 1'b0;
            bck_d1       <= 1'b0;
            bck_d2       <= 1'b0;
            bck_d3       <= 1'b0;
            ws_d1        <= 1'b0;
            ws_d2        <= 1'b0;
            prev_ws      <= 1'b0;
            synced       <= 1'b0;
            bit_cnt      <= 5'd0;
            shift_reg    <= 32'd0;
            left_latch   <= 24'sd0;
            sample_i     <= 24'sd0;
            sample_q     <= 24'sd0;
            sample_valid <= 1'b0;
        end else begin
            data_s1      <= i2s_tx_data;
            data_s2      <= data_s1;
            bck_d1       <= i2s_bck;
            bck_d2       <= bck_d1;
            bck_d3       <= bck_d2;
            ws_d1        <= i2s_ws;
            ws_d2        <= ws_d1;
            sample_valid <= 1'b0;

            if (bck_rising) begin
                if (ws_d2 != prev_ws) begin
                    /* Final (32nd) bit of the closing channel arrives on the
                       exact BCK rising edge where WS transitions. */
                    if (synced && (bit_cnt == 5'd31)) begin
                        if (!prev_ws) begin
                            left_latch <= $signed(next_word[31:8]);
                        end else begin
                            sample_i     <= left_latch;
                            sample_q     <= $signed(next_word[31:8]);
                            sample_valid <= 1'b1;
                        end
                    end
                    prev_ws   <= ws_d2;
                    synced    <= 1'b1;
                    bit_cnt   <= 5'd0;
                    shift_reg <= 32'd0;
                end else begin
                    shift_reg <= next_word;
                    if (bit_cnt != 5'd31) begin
                        bit_cnt <= bit_cnt + 5'd1;
                    end
                end
            end
        end
    end

endmodule
