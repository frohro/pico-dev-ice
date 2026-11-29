`timescale 1ns/1ps

//=============================================================================
// Module: tx_fir_interpolator
// Description: Shared Dual-Channel (I & Q) 19-Tap Symmetric 2x Interpolating
//              & CIC^3-Droop-Compensating FIR.
//              Time-multiplexes a single 16x16 signed multiplier (SB_MAC16)
//              across I and Q (16 cycles per output pair, <10% load at 96k).
//              Q2.14 coefficients:
//                H0=18070, H1=10770, H2=-987, H3=-3714, H4=176,
//                H5=1582,  H6=-29,   H7=-613, H8=-3,    H9=167
//=============================================================================

module tx_fir_interpolator (
    input  wire               clk_30m,
    input  wire               reset_n,
    input  wire               rate_select, // 0: 48 kHz (half=320), 1: 96 kHz (half=160)
    input  wire signed [23:0] i_in,
    input  wire signed [23:0] q_in,
    input  wire               valid_in,
    output reg  signed [15:0] i_out,
    output reg  signed [15:0] q_out,
    output reg                valid_out
);
    localparam signed [15:0] H0 =  16'sd18070;
    localparam signed [15:0] H1 =  16'sd10770;
    localparam signed [15:0] H2 = -16'sd987;
    localparam signed [15:0] H3 = -16'sd3714;
    localparam signed [15:0] H4 =  16'sd176;
    localparam signed [15:0] H5 =  16'sd1582;
    localparam signed [15:0] H6 = -16'sd29;
    localparam signed [15:0] H7 = -16'sd613;
    localparam signed [15:0] H8 = -16'sd3;
    localparam signed [15:0] H9 =  16'sd167;

    /* Round 24-bit I2S input to signed 16-bit */
    wire signed [24:0] i_rnd = $signed({i_in[23], i_in}) + 25'sd128;
    wire signed [24:0] q_rnd = $signed({q_in[23], q_in}) + 25'sd128;
    wire signed [15:0] i_q16 = (!i_rnd[24] && i_rnd[23]) ? 16'sd32767 : $signed(i_rnd[23:8]);
    wire signed [15:0] q_q16 = (!q_rnd[24] && q_rnd[23]) ? 16'sd32767 : $signed(q_rnd[23:8]);

    reg signed [15:0] di0, di1, di2, di3, di4, di5, di6, di7, di8, di9;
    reg signed [15:0] dq0, dq1, dq2, dq3, dq4, dq5, dq6, dq7, dq8, dq9;

    reg [3:0]         state;
    reg               ch;          // 0: I channel, 1: Q channel
    reg               odd_phase;
    reg               odd_pending;
    reg [8:0]         half_timer;
    reg signed [15:0] pre_adder;
    reg signed [15:0] coeff;
    reg signed [31:0] mult_reg;
    reg signed [34:0] acc;
    reg signed [15:0] i_hold;

    wire [8:0] half_period = rate_select ? 9'd160 : 9'd320;

    /* Select active channel delay taps */
    wire signed [15:0] d0 = ch ? dq0 : di0;
    wire signed [15:0] d1 = ch ? dq1 : di1;
    wire signed [15:0] d2 = ch ? dq2 : di2;
    wire signed [15:0] d3 = ch ? dq3 : di3;
    wire signed [15:0] d4 = ch ? dq4 : di4;
    wire signed [15:0] d5 = ch ? dq5 : di5;
    wire signed [15:0] d6 = ch ? dq6 : di6;
    wire signed [15:0] d7 = ch ? dq7 : di7;
    wire signed [15:0] d8 = ch ? dq8 : di8;
    wire signed [15:0] d9 = ch ? dq9 : di9;

    /* Halved symmetric pre-adds fit exact signed 16-bit for single SB_MAC16 */
    function automatic signed [15:0] half_sum16(input signed [15:0] a, input signed [15:0] b);
        reg signed [16:0] s;
        begin
            s = $signed({a[15], a}) + $signed({b[15], b});
            half_sum16 = s[16:1];
        end
    endfunction

    /* Symmetrical round-and-saturate from shifted Q2.13 */
    wire signed [34:0] rounded_acc = acc + 35'sd4096;
    wire signed [21:0] scaled_acc  = rounded_acc[34:13];
    wire pos_ovf = (~scaled_acc[21]) && (|scaled_acc[20:15]);
    wire neg_ovf = (scaled_acc[21])  && (~&scaled_acc[20:15]);
    wire signed [15:0] sat_output = pos_ovf ?  16'sd32767 :
                                    neg_ovf ? -16'sd32768 :
                                    $signed(scaled_acc[15:0]);

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            di0 <= 16'sd0; di1 <= 16'sd0; di2 <= 16'sd0; di3 <= 16'sd0; di4 <= 16'sd0;
            di5 <= 16'sd0; di6 <= 16'sd0; di7 <= 16'sd0; di8 <= 16'sd0; di9 <= 16'sd0;
            dq0 <= 16'sd0; dq1 <= 16'sd0; dq2 <= 16'sd0; dq3 <= 16'sd0; dq4 <= 16'sd0;
            dq5 <= 16'sd0; dq6 <= 16'sd0; dq7 <= 16'sd0; dq8 <= 16'sd0; dq9 <= 16'sd0;
            state       <= 4'd0;
            ch          <= 1'b0;
            odd_phase   <= 1'b0;
            odd_pending <= 1'b0;
            half_timer  <= 9'd0;
            pre_adder   <= 16'sd0;
            coeff       <= 16'sd0;
            mult_reg    <= 32'sd0;
            acc         <= 35'sd0;
            i_hold      <= 16'sd0;
            i_out       <= 16'sd0;
            q_out       <= 16'sd0;
            valid_out   <= 1'b0;
        end else begin
            valid_out <= 1'b0;

            if (odd_pending && half_timer != 9'd0) begin
                half_timer <= half_timer - 9'd1;
            end

            case (state)
                4'd0: begin
                    if (valid_in) begin
                        di0 <= i_q16;
                        di1 <= di0; di2 <= di1; di3 <= di2; di4 <= di3;
                        di5 <= di4; di6 <= di5; di7 <= di6; di8 <= di7; di9 <= di8;
                        dq0 <= q_q16;
                        dq1 <= dq0; dq2 <= dq1; dq3 <= dq2; dq4 <= dq3;
                        dq5 <= dq4; dq6 <= dq5; dq7 <= dq6; dq8 <= dq7; dq9 <= dq8;
                        ch          <= 1'b0;
                        odd_phase   <= 1'b0;
                        odd_pending <= 1'b1;
                        half_timer  <= half_period - 9'd1;
                        state       <= 4'd1;
                    end else if (odd_pending && half_timer == 9'd0) begin
                        ch          <= 1'b0;
                        odd_phase   <= 1'b1;
                        odd_pending <= 1'b0;
                        state       <= 4'd1;
                    end
                end

                4'd1: begin
                    pre_adder <= odd_phase ? half_sum16(d4, d5) : (d5 >>> 1);
                    coeff     <= odd_phase ? H1 : H0;
                    state     <= 4'd2;
                end

                4'd2: begin
                    mult_reg  <= pre_adder * coeff;
                    pre_adder <= odd_phase ? half_sum16(d3, d6) : half_sum16(d4, d6);
                    coeff     <= odd_phase ? H3 : H2;
                    state     <= 4'd3;
                end

                4'd3: begin
                    acc       <= $signed({{3{mult_reg[31]}}, mult_reg});
                    mult_reg  <= pre_adder * coeff;
                    pre_adder <= odd_phase ? half_sum16(d2, d7) : half_sum16(d3, d7);
                    coeff     <= odd_phase ? H5 : H4;
                    state     <= 4'd4;
                end

                4'd4: begin
                    acc       <= acc + $signed({{3{mult_reg[31]}}, mult_reg});
                    mult_reg  <= pre_adder * coeff;
                    pre_adder <= odd_phase ? half_sum16(d1, d8) : half_sum16(d2, d8);
                    coeff     <= odd_phase ? H7 : H6;
                    state     <= 4'd5;
                end

                4'd5: begin
                    acc       <= acc + $signed({{3{mult_reg[31]}}, mult_reg});
                    mult_reg  <= pre_adder * coeff;
                    pre_adder <= odd_phase ? half_sum16(d0, d9) : half_sum16(d1, d9);
                    coeff     <= odd_phase ? H9 : H8;
                    state     <= 4'd6;
                end

                4'd6: begin
                    acc       <= acc + $signed({{3{mult_reg[31]}}, mult_reg});
                    mult_reg  <= pre_adder * coeff;
                    state     <= 4'd7;
                end

                4'd7: begin
                    acc   <= acc + $signed({{3{mult_reg[31]}}, mult_reg});
                    state <= 4'd8;
                end

                4'd8: begin
                    if (!ch) begin
                        i_hold <= sat_output;
                        ch     <= 1'b1;
                        state  <= 4'd1;
                    end else begin
                        i_out     <= i_hold;
                        q_out     <= sat_output;
                        valid_out <= 1'b1;
                        state     <= 4'd0;
                    end
                end

                default: begin
                    state <= 4'd0;
                end
            endcase
        end
    end

endmodule
