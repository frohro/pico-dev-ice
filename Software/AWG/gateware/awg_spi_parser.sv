module awg_spi_parser (
    input  wire clk_30m,
    input  wire reset_n,
    input  wire spi_sck,
    input  wire spi_csn,
    input  wire spi_mosi,
    output wire spi_miso,
    output reg cmd_frequency_valid,
    output reg [31:0] cmd_frequency,
    output reg cmd_wave_valid,
    output reg [1:0] cmd_wave,
    output reg cmd_amplitude_valid,
    output reg [7:0] cmd_amplitude,
    output reg cmd_output_valid,
    output reg cmd_output,
    output reg cmd_phase_reset,
    output reg cmd_test_valid,
    output reg [1:0] cmd_test
);
    reg [7:0] spi_shift = 8'd0;
    reg [2:0] bit_count = 3'd0;
    reg [2:0] byte_count = 3'd0;
    reg frame_ok = 1'b1;
    reg frame_done = 1'b0;
    reg [7:0] spi_command = 8'd0;
    reg [31:0] spi_value = 32'd0;
    reg [7:0] shadow_command = 8'd0;
    reg [31:0] shadow_value = 32'd0;
    reg spi_commit_toggle = 1'b0;
    reg commit_sync_1 = 1'b0;
    reg commit_sync_2 = 1'b0;
    reg commit_seen = 1'b0;

    wire [7:0] received_byte = {spi_shift[6:0], spi_mosi};
    assign spi_miso = 1'b0;

    always @(posedge spi_sck or negedge reset_n) begin
        if (!reset_n) begin
            spi_shift <= 0; bit_count <= 0; byte_count <= 0;
            frame_ok <= 1; frame_done <= 0;
            spi_command <= 0; spi_value <= 0;
        end else if (!spi_csn && frame_done) begin
            spi_shift <= received_byte;
            bit_count <= 1;
            byte_count <= 0;
            frame_ok <= 1;
            frame_done <= 0;
            spi_command <= 0;
            spi_value <= 0;
        end else if (!spi_csn && !frame_done) begin
            spi_shift <= received_byte;
            if (bit_count == 7) begin
                case (byte_count)
                    0: if (received_byte != 8'hD5) frame_ok <= 0;
                    1: if (received_byte != 8'h01) frame_ok <= 0;
                    2: spi_command <= received_byte;
                    3: if (received_byte != 8'h04) frame_ok <= 0;
                    4: spi_value[7:0] <= received_byte;
                    5: spi_value[15:8] <= received_byte;
                    6: spi_value[23:16] <= received_byte;
                    7: begin
                        frame_done <= 1;
                        if (frame_ok) begin
                            shadow_command <= spi_command;
                            shadow_value <= {received_byte, spi_value[23:0]};
                            spi_commit_toggle <= ~spi_commit_toggle;
                        end
                    end
                endcase
                bit_count <= 0;
                if (byte_count != 7) byte_count <= byte_count + 1;
            end else bit_count <= bit_count + 1;
        end
    end

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            commit_sync_1 <= 0; commit_sync_2 <= 0; commit_seen <= 0;
            cmd_frequency_valid <= 0; cmd_frequency <= 0;
            cmd_wave_valid <= 0; cmd_wave <= 0;
            cmd_amplitude_valid <= 0; cmd_amplitude <= 8'hff;
            cmd_output_valid <= 0; cmd_output <= 0;
            cmd_phase_reset <= 0;
            cmd_test_valid <= 0; cmd_test <= 0;
        end else begin
            commit_sync_1 <= spi_commit_toggle;
            commit_sync_2 <= commit_sync_1;
            cmd_frequency_valid <= 0; cmd_wave_valid <= 0;
            cmd_amplitude_valid <= 0; cmd_output_valid <= 0;
            cmd_phase_reset <= 0; cmd_test_valid <= 0;
            if (commit_sync_2 != commit_seen) begin
                commit_seen <= commit_sync_2;
                case (shadow_command)
                    8'h01: begin cmd_frequency <= shadow_value; cmd_frequency_valid <= 1; end
                    8'h10: begin cmd_wave <= shadow_value[1:0]; cmd_wave_valid <= 1; end
                    8'h11: begin cmd_amplitude <= shadow_value[7:0]; cmd_amplitude_valid <= 1; end
                    8'h12: begin cmd_output <= shadow_value[0]; cmd_output_valid <= 1; end
                    8'h13: cmd_phase_reset <= 1;
                    8'h14: begin cmd_test <= shadow_value[1:0]; cmd_test_valid <= 1; end
                endcase
            end
        end
    end
endmodule
