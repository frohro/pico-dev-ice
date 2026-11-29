`timescale 1ns/1ps

//=============================================================================
// Module: rx_cic_decimator
// Description: Dual-Channel (I & Q) 3-Stage Dual-Rate CIC Decimator.
//              Input:  30.720 MHz 16-bit signed mixer outputs (|x| <= 16384)
//              Output: 2*Fs (96 kHz @ R=320, 192 kHz @ R=160), 16-bit signed
//              Shares ONE pipelined 41-bit subtractor across all 6 comb stages
//              (2 cycles per stage = 13 cycles total per 2*Fs tick, breaking
//              the comb mux out of the 41-bit carry path for >40 MHz Fmax).
//=============================================================================

module rx_cic_decimator (
    input  wire               clk_30m,
    input  wire               reset_n,
    input  wire               rate_select,   // 0: R=320 (48k), 1: R=160 (96k)
    input  wire               decim_strobe,  // 1-cycle strobe every 320 or 160 clks
    input  wire signed [15:0] i_in,
    input  wire signed [15:0] q_in,
    output reg  signed [15:0] i_out,
    output reg  signed [15:0] q_out,
    output reg                valid_out
);
    localparam integer W = 41;

    reg signed [W-1:0] integ_i1, integ_i2, integ_i3;
    reg signed [W-1:0] integ_q1, integ_q2, integ_q3;

    reg signed [W-1:0] prev_i1, prev_i2, prev_i3;
    reg signed [W-1:0] prev_q1, prev_q2, prev_q3;

    reg [2:0]          comb_state;
    reg                comb_step;
    reg signed [W-1:0] pipe_val;
    reg signed [W-1:0] sub_b_reg;
    reg signed [W-1:0] i_hold;
    reg signed [W-1:0] q_hold;

    wire signed [W-1:0] diff_val = pipe_val - sub_b_reg;

    /* Bit-exact amplitude alignment across R=320 (>>24) and R=160 (>>21):
       max |comb_3| = 16384 * 320^3 < 2^39, so [39 -: 16] = [39:24] maps
       full-scale ADC*NCO smoothly into signed 16-bit without clipping. */
    wire signed [15:0] scaled_i = rate_select ? i_hold[36 -: 16] : i_hold[39 -: 16];
    wire signed [15:0] scaled_q = rate_select ? q_hold[36 -: 16] : q_hold[39 -: 16];

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            integ_i1   <= {W{1'b0}};
            integ_i2   <= {W{1'b0}};
            integ_i3   <= {W{1'b0}};
            integ_q1   <= {W{1'b0}};
            integ_q2   <= {W{1'b0}};
            integ_q3   <= {W{1'b0}};
            prev_i1    <= {W{1'b0}};
            prev_i2    <= {W{1'b0}};
            prev_i3    <= {W{1'b0}};
            prev_q1    <= {W{1'b0}};
            prev_q2    <= {W{1'b0}};
            prev_q3    <= {W{1'b0}};
            comb_state <= 3'd0;
            comb_step  <= 1'b0;
            pipe_val   <= {W{1'b0}};
            sub_b_reg  <= {W{1'b0}};
            i_hold     <= {W{1'b0}};
            q_hold     <= {W{1'b0}};
            i_out      <= 16'sd0;
            q_out      <= 16'sd0;
            valid_out  <= 1'b0;
        end else begin
            valid_out <= 1'b0;

            /* 30.720 MHz 3-stage integrators */
            integ_i1 <= integ_i1 + {{(W-16){i_in[15]}}, i_in};
            integ_i2 <= integ_i2 + integ_i1;
            integ_i3 <= integ_i3 + integ_i2;

            integ_q1 <= integ_q1 + {{(W-16){q_in[15]}}, q_in};
            integ_q2 <= integ_q2 + integ_q1;
            integ_q3 <= integ_q3 + integ_q2;

            /* Pipelined shared 41-bit comb FSM (2 cycles per comb stage) */
            if (decim_strobe) begin
                pipe_val   <= integ_i3;
                comb_state <= 3'd1;
                comb_step  <= 1'b0;
            end else if (comb_state == 3'd7) begin
                i_out      <= scaled_i;
                q_out      <= scaled_q;
                valid_out  <= 1'b1;
                comb_state <= 3'd0;
                comb_step  <= 1'b0;
            end else if (comb_state != 3'd0) begin
                if (!comb_step) begin
                    case (comb_state)
                        3'd1: begin sub_b_reg <= prev_i1; prev_i1 <= pipe_val; end
                        3'd2: begin sub_b_reg <= prev_i2; prev_i2 <= pipe_val; end
                        3'd3: begin sub_b_reg <= prev_i3; prev_i3 <= pipe_val; end
                        3'd4: begin sub_b_reg <= prev_q1; prev_q1 <= pipe_val; end
                        3'd5: begin sub_b_reg <= prev_q2; prev_q2 <= pipe_val; end
                        3'd6: begin sub_b_reg <= prev_q3; prev_q3 <= pipe_val; end
                        default: ;
                    endcase
                    comb_step <= 1'b1;
                end else begin
                    comb_step <= 1'b0;
                    case (comb_state)
                        3'd3: begin
                            i_hold     <= diff_val;
                            pipe_val   <= integ_q3;
                            comb_state <= 3'd4;
                        end
                        3'd6: begin
                            q_hold     <= diff_val;
                            comb_state <= 3'd7;
                        end
                        default: begin
                            pipe_val   <= diff_val;
                            comb_state <= comb_state + 3'd1;
                        end
                    endcase
                end
            end
        end
    end

endmodule
