`timescale 1ns/1ps

//=============================================================================
// Module: tx_cic_interpolator
// Description: Compact 3-Stage Dual-Rate CIC Interpolating Filter
//              Input rate: 2*fs (96 kHz for 48k mode, 192 kHz for 96k mode)
//              Output rate: 30.720 MHz (R=320 for 48k mode, R=160 for 96k mode)
//              Exact-width combs (16->17->18->19 bits) + 34-bit integrators
//              with 5/4 gain normalization so full-scale 16-bit input maps
//              to 0.97656 of signed 16-bit full scale in both rate modes.
//=============================================================================

module tx_cic_interpolator #(
    parameter integer INTERNAL_WIDTH = 34
) (
    input  wire               clk_30m,
    input  wire               reset_n,
    input  wire               rate_select, // 0: R=320 (48k), 1: R=160 (96k)
    input  wire signed [15:0] data_in,
    input  wire               valid_in,
    output reg  signed [15:0] data_out
);
    reg signed [15:0] comb_d1;
    reg signed [16:0] comb_1, comb_d2;
    reg signed [17:0] comb_2, comb_d3;
    reg signed [18:0] comb_3;
    reg [1:0]         comb_pipe;
    reg               stuff_strobe;

    reg signed [INTERNAL_WIDTH-1:0] integ_1, integ_2, integ_3;

    wire signed [INTERNAL_WIDTH-1:0] stuffed_input =
        stuff_strobe ? {{(INTERNAL_WIDTH-19){comb_3[18]}}, comb_3} : {INTERNAL_WIDTH{1'b0}};

    /* Bit-exact amplitude alignment across R=320 (>>17) and R=160 (>>15), plus 5/4 boost */
    wire signed [15:0] raw_slice = rate_select ? integ_3[30 -: 16] : integ_3[32 -: 16];
    wire signed [16:0] norm_17 = $signed({raw_slice[15], raw_slice}) +
                                 $signed({{3{raw_slice[15]}}, raw_slice[15:2]});
    wire signed [15:0] sat_16 = (norm_17 > 17'sd32767)  ?  16'sd32767 :
                                (norm_17 < -17'sd32768) ? -16'sd32768 :
                                $signed(norm_17[15:0]);

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            comb_d1      <= 16'sd0;
            comb_1       <= 17'sd0;
            comb_d2      <= 17'sd0;
            comb_2       <= 18'sd0;
            comb_d3      <= 18'sd0;
            comb_3       <= 19'sd0;
            comb_pipe    <= 2'd0;
            stuff_strobe <= 1'b0;
            integ_1      <= {INTERNAL_WIDTH{1'b0}};
            integ_2      <= {INTERNAL_WIDTH{1'b0}};
            integ_3      <= {INTERNAL_WIDTH{1'b0}};
            data_out     <= 16'sd0;
        end else begin
            stuff_strobe <= 1'b0;

            if (valid_in) begin
                comb_1    <= $signed({data_in[15], data_in}) - $signed({comb_d1[15], comb_d1});
                comb_d1   <= data_in;
                comb_pipe <= 2'd1;
            end else begin
                case (comb_pipe)
                    2'd1: begin
                        comb_2    <= $signed({comb_1[16], comb_1}) - $signed({comb_d2[16], comb_d2});
                        comb_d2   <= comb_1;
                        comb_pipe <= 2'd2;
                    end
                    2'd2: begin
                        comb_3       <= $signed({comb_2[17], comb_2}) - $signed({comb_d3[17], comb_d3});
                        comb_d3      <= comb_2;
                        stuff_strobe <= 1'b1;
                        comb_pipe    <= 2'd0;
                    end
                    default: begin
                        comb_pipe <= 2'd0;
                    end
                endcase
            end

            /* Zero-stuffed 30.720 MHz integrators */
            integ_1  <= integ_1 + stuffed_input;
            integ_2  <= integ_2 + integ_1;
            integ_3  <= integ_3 + integ_2;
            data_out <= sat_16;
        end
    end

endmodule
