`timescale 1ns/1ps

//=============================================================================
// Module: tx_upconverter
// Description: Quadrature Upconverter for Dev-iCE DUC TX:
//              v(t) = Re[(I(t) + j Q(t)) * e^(j 2 pi fc t)]
//                   = I(t)*cos(2*pi*fc*t) - Q(t)*sin(2*pi*fc*t)
//              All 3 multipliers sized <= 16x16 signed so Yosys packs each
//              cleanly into one iCE40UP5K SB_MAC16 DSP block.
//=============================================================================

module tx_upconverter (
    input  wire               clk_30m,
    input  wire               reset_n,
    input  wire               tx_enable,
    input  wire [1:0]         tx_mode,    // 0: IQ, 1: CW, 2: TONE
    input  wire               cw_key,
    input  wire [7:0]         tx_gain,
    input  wire signed [15:0] i_baseband,
    input  wire signed [15:0] q_baseband,
    input  wire signed [7:0]  nco_cos,
    input  wire signed [7:0]  nco_sin,
    output reg  [7:0]         dac_data,
    output wire               rf_active
);
    /* Smooth ~2.5 ms linear CW key-shaping ramp (255 steps * 307 cycles = 2.55 ms) */
    reg [8:0] cw_tick;
    reg [7:0] cw_env;
    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            cw_tick <= 9'd0;
            cw_env  <= 8'd0;
        end else if (!tx_enable || tx_mode != 2'd1) begin
            cw_tick <= 9'd0;
            cw_env  <= 8'd0;
        end else if (cw_tick >= 9'd306) begin
            cw_tick <= 9'd0;
            if (cw_key && cw_env != 8'hFF)
                cw_env <= cw_env + 8'd1;
            else if (!cw_key && cw_env != 8'd0)
                cw_env <= cw_env - 8'd1;
        end else begin
            cw_tick <= cw_tick + 9'd1;
        end
    end

    reg signed [15:0] i_stage, q_stage;
    reg signed [7:0]  cos_stage, sin_stage;
    reg signed [23:0] prod_i, prod_q;
    reg signed [24:0] rf_sum;
    reg signed [24:0] gain_prod;

    wire signed [15:0] cw_amp   = $signed({1'b0, cw_env, 7'd0});
    wire signed [15:0] tone_amp = 16'sd32000;

    /* 16-bit signed RF slice so gain stage maps into 1x SB_MAC16 (16x9 <= 16x16) */
    wire signed [15:0] rf_top    = $signed(rf_sum[23:8]);
    wire signed [10:0] dac_round = (gain_prod + 25'sd16384) >>> 15;
    wire signed [7:0]  dac_sat   = (dac_round > 11'sd127)  ?  8'sd127 :
                                   (dac_round < -11'sd127) ? -8'sd127 :
                                   $signed(dac_round[7:0]);

    assign rf_active = tx_enable && ((tx_mode != 2'd1) || (cw_env != 8'd0));

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            i_stage   <= 16'sd0;
            q_stage   <= 16'sd0;
            cos_stage <= 8'sd0;
            sin_stage <= 8'sd0;
            prod_i    <= 24'sd0;
            prod_q    <= 24'sd0;
            rf_sum    <= 25'sd0;
            gain_prod <= 25'sd0;
            dac_data  <= 8'h80;
        end else begin
            /* Stage 0: Mode Mux & NCO register */
            case (tx_mode)
                2'd1: begin
                    i_stage <= cw_amp;
                    q_stage <= 16'sd0;
                end
                2'd2: begin
                    i_stage <= tone_amp;
                    q_stage <= 16'sd0;
                end
                default: begin
                    i_stage <= i_baseband;
                    q_stage <= q_baseband;
                end
            endcase
            cos_stage <= nco_cos;
            sin_stage <= nco_sin;

            /* Stage 1: Quadrature Multiplies */
            prod_i <= $signed(i_stage) * $signed(cos_stage);
            prod_q <= $signed(q_stage) * $signed(sin_stage);

            /* Stage 2: I*cos - Q*sin */
            rf_sum <= $signed({prod_i[23], prod_i}) - $signed({prod_q[23], prod_q});

            /* Stage 3: TX_GAIN Scale (16x9 fits in 1 SB_MAC16) */
            gain_prod <= $signed(rf_top) * $signed({1'b0, tx_gain});

            /* Stage 4: MS9708 Offset Binary Output (0x80 midscale when unkeyed) */
            dac_data <= rf_active ? {~dac_sat[7], dac_sat[6:0]} : 8'h80;
        end
    end

endmodule
