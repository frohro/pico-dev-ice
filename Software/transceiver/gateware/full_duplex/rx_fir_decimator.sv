`timescale 1ns/1ps

//=============================================================================
// Module: rx_fir_decimator
// Description: Shared Dual-Channel (I & Q) 19-Tap Symmetric 2x Decimating
//              & CIC^3-Droop-Compensating FIR.
//              Input rate:  2*Fs (96 kHz or 192 kHz), 16-bit signed
//              Output rate: Fs   (48 kHz or 96 kHz),  24-bit signed
//              Stores both 19-tap delay lines in a single 256x16 EBR ring
//              buffer (saving ~600 FFs and large mux trees on iCE40UP5K) and
//              time-multiplexes ONE SB_MAC16 across I and Q (~68 cycles total
//              out of 160 cycles between 96k half-periods).
//              Uses the exact Q2.14 coefficients from tx_fir_interpolator:
//                H0=18070, H1=10770, H2=-987, H3=-3714, H4=176,
//                H5=1582,  H6=-29,   H7=-613, H8=-3,    H9=167
//=============================================================================

module rx_fir_decimator (
    input  wire               clk_30m,
    input  wire               reset_n,
    input  wire signed [15:0] i_in,
    input  wire signed [15:0] q_in,
    input  wire               valid_in,
    input  wire               emit_phase,  // 1 on every 2nd valid_in (e.g. WS rising)
    output reg  signed [23:0] i_out,
    output reg  signed [23:0] q_out,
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

    localparam [2:0] ST_CLEAR   = 3'd0;
    localparam [2:0] ST_IDLE    = 3'd1;
    localparam [2:0] ST_WR_I    = 3'd2;
    localparam [2:0] ST_WR_Q    = 3'd3;
    localparam [2:0] ST_RUN     = 3'd4;
    localparam [2:0] ST_DRAIN_0 = 3'd5;
    localparam [2:0] ST_DRAIN_1 = 3'd6;
    localparam [2:0] ST_DRAIN_2 = 3'd7;

    /* 256x16 EBR ring buffer: [5]=channel (0=I, 1=Q), [4:0]=32-entry ring */
    reg signed [15:0] delay_ram [0:255];
    reg signed [15:0] ram_rdata;
    integer init_i;
    initial begin
        for (init_i = 0; init_i < 256; init_i = init_i + 1)
            delay_ram[init_i] = 16'sd0;
    end

    reg [2:0]         state;
    reg [5:0]         clr_addr;
    reg [4:0]         wr_ptr;
    reg [4:0]         base_ptr;
    reg               ch;
    reg               emit_req;
    reg [3:0]         tap;
    reg [1:0]         sub;

    reg signed [15:0] i_hold_in;
    reg signed [15:0] q_hold_in;
    reg signed [15:0] sample_a;
    reg signed [15:0] pre_adder;
    reg signed [15:0] coeff;
    reg signed [31:0] mult_reg;
    reg signed [35:0] acc;
    reg signed [23:0] i_hold_out;

    reg               ram_we;
    reg [7:0]         ram_waddr;
    reg signed [15:0] ram_wdata;

    wire [4:0] idx_a = base_ptr - (5'd9 - {1'b0, tap});
    wire [4:0] idx_b = base_ptr - (5'd9 + {1'b0, tap});
    wire [7:0] ram_raddr = (sub == 2'd0) ? {2'b00, ch, idx_a} : {2'b00, ch, idx_b};

    /* EBR synchronous read & write (no async reset on RAM block) */
    always @(posedge clk_30m) begin
        if (ram_we)
            delay_ram[ram_waddr] <= ram_wdata;
        ram_rdata <= delay_ram[ram_raddr];
    end

    /* Combinational coefficient LUT */
    reg signed [15:0] tap_coeff;
    always @(*) begin
        case (tap)
            4'd0:    tap_coeff = H0;
            4'd1:    tap_coeff = H1;
            4'd2:    tap_coeff = H2;
            4'd3:    tap_coeff = H3;
            4'd4:    tap_coeff = H4;
            4'd5:    tap_coeff = H5;
            4'd6:    tap_coeff = H6;
            4'd7:    tap_coeff = H7;
            4'd8:    tap_coeff = H8;
            default: tap_coeff = H9;
        endcase
    end

    /* Halved symmetric pre-add fits exact signed 16-bit for SB_MAC16 */
    function automatic signed [15:0] half_sum16(input signed [15:0] a, input signed [15:0] b);
        reg signed [16:0] s;
        begin
            s = $signed({a[15], a}) + $signed({b[15], b});
            half_sum16 = s[16:1];
        end
    endfunction

    /* DC sum with halved pre-adds is x_dc * 2^14; scale to 24-bit (acc >>> 6) */
    wire signed [35:0] rounded_acc = acc + 36'sd32;
    wire signed [29:0] scaled_24   = rounded_acc[35:6];
    wire pos_ovf = (~scaled_24[29]) && (|scaled_24[28:23]);
    wire neg_ovf = (scaled_24[29])  && (~&scaled_24[28:23]);
    wire signed [23:0] sat_24 = pos_ovf ?  24'sd8388607 :
                                neg_ovf ? -24'sd8388608 :
                                $signed(scaled_24[23:0]);

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            state      <= ST_CLEAR;
            clr_addr   <= 6'd0;
            wr_ptr     <= 5'd0;
            base_ptr   <= 5'd0;
            ch         <= 1'b0;
            emit_req   <= 1'b0;
            tap        <= 4'd0;
            sub        <= 2'd0;
            i_hold_in  <= 16'sd0;
            q_hold_in  <= 16'sd0;
            sample_a   <= 16'sd0;
            pre_adder  <= 16'sd0;
            coeff      <= 16'sd0;
            mult_reg   <= 32'sd0;
            acc        <= 36'sd0;
            i_hold_out <= 24'sd0;
            i_out      <= 24'sd0;
            q_out      <= 24'sd0;
            valid_out  <= 1'b0;
            ram_we     <= 1'b0;
            ram_waddr  <= 8'd0;
            ram_wdata  <= 16'sd0;
        end else begin
            valid_out <= 1'b0;
            ram_we    <= 1'b0;
            mult_reg  <= pre_adder * coeff;

            case (state)
                ST_CLEAR: begin
                    ram_we    <= 1'b1;
                    ram_waddr <= {2'b00, clr_addr};
                    ram_wdata <= 16'sd0;
                    if (clr_addr == 6'd63)
                        state <= ST_IDLE;
                    else
                        clr_addr <= clr_addr + 6'd1;
                end

                ST_IDLE: begin
                    if (valid_in) begin
                        i_hold_in <= i_in;
                        q_hold_in <= q_in;
                        emit_req  <= emit_phase;
                        state     <= ST_WR_I;
                    end
                end

                ST_WR_I: begin
                    ram_we    <= 1'b1;
                    ram_waddr <= {2'b00, 1'b0, wr_ptr};
                    ram_wdata <= i_hold_in;
                    state     <= ST_WR_Q;
                end

                ST_WR_Q: begin
                    ram_we    <= 1'b1;
                    ram_waddr <= {2'b00, 1'b1, wr_ptr};
                    ram_wdata <= q_hold_in;
                    base_ptr  <= wr_ptr;
                    wr_ptr    <= wr_ptr + 5'd1;
                    ch        <= 1'b0;
                    tap       <= 4'd0;
                    sub       <= 2'd0;
                    pre_adder <= 16'sd0;
                    coeff     <= 16'sd0;
                    acc       <= 36'sd0;
                    state     <= emit_req ? ST_RUN : ST_IDLE;
                end

                ST_RUN: begin
                    case (sub)
                        2'd0: begin
                            sub <= 2'd1;
                        end
                        2'd1: begin
                            sample_a <= ram_rdata;
                            if (tap != 4'd0)
                                acc <= acc + $signed({{4{mult_reg[31]}}, mult_reg});
                            sub <= 2'd2;
                        end
                        2'd2: begin
                            pre_adder <= (tap == 4'd0) ? (sample_a >>> 1)
                                                       : half_sum16(sample_a, ram_rdata);
                            coeff     <= tap_coeff;
                            sub       <= 2'd0;
                            if (tap == 4'd9)
                                state <= ST_DRAIN_0;
                            else
                                tap <= tap + 4'd1;
                        end
                        default: begin
                            sub <= 2'd0;
                        end
                    endcase
                end

                ST_DRAIN_0: begin
                    /* Wait for mult_reg <= pre_adder * coeff (tap 9) */
                    state <= ST_DRAIN_1;
                end

                ST_DRAIN_1: begin
                    acc   <= acc + $signed({{4{mult_reg[31]}}, mult_reg});
                    state <= ST_DRAIN_2;
                end

                ST_DRAIN_2: begin
                    if (!ch) begin
                        i_hold_out <= sat_24;
                        ch         <= 1'b1;
                        tap        <= 4'd0;
                        sub        <= 2'd0;
                        pre_adder  <= 16'sd0;
                        coeff      <= 16'sd0;
                        acc        <= 36'sd0;
                        state      <= ST_RUN;
                    end else begin
                        i_out     <= i_hold_out;
                        q_out     <= sat_24;
                        valid_out <= 1'b1;
                        state     <= ST_IDLE;
                    end
                end

                default: begin
                    state <= ST_IDLE;
                end
            endcase
        end
    end

endmodule
