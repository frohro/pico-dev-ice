module awg_top (
    input  wire       clk,
    output wire       dac_clk,
    output reg  [7:0] dac_data,
    output wire       spi_miso,
    input  wire       spi_mosi,
    input  wire       spi_sck,
    input  wire       spi_cs,
    output wire       led_red,
    output wire       led_yellow,
    output wire       led_green
);
    reg [7:0] por_cnt = 8'd0;
    wire internal_rst_n = por_cnt == 8'hFF;

    always @(posedge clk) begin
        if (por_cnt != 8'hFF)
            por_cnt <= por_cnt + 1'b1;
    end

    wire cmd_frequency_valid, cmd_wave_valid, cmd_amplitude_valid;
    wire cmd_output_valid, cmd_test_valid;
    wire [31:0] cmd_frequency;
    wire [1:0] cmd_wave, cmd_test;
    wire [7:0] cmd_amplitude;
    wire cmd_output;
    wire cmd_phase_reset;

    awg_spi_parser parser (
        .clk_30m(clk), .reset_n(internal_rst_n),
        .spi_sck(spi_sck), .spi_csn(spi_cs), .spi_mosi(spi_mosi),
        .spi_miso(spi_miso),
        .cmd_frequency_valid(cmd_frequency_valid), .cmd_frequency(cmd_frequency),
        .cmd_wave_valid(cmd_wave_valid), .cmd_wave(cmd_wave),
        .cmd_amplitude_valid(cmd_amplitude_valid), .cmd_amplitude(cmd_amplitude),
        .cmd_output_valid(cmd_output_valid), .cmd_output(cmd_output),
        .cmd_phase_reset(cmd_phase_reset),
        .cmd_test_valid(cmd_test_valid), .cmd_test(cmd_test)
    );

    reg [31:0] frequency_fcw = 32'd0;
    reg [1:0] waveform = 2'd0;
    reg [7:0] amplitude = 8'hFF;
    reg output_enable = 1'b0;
    reg [1:0] test_mode = 2'd0;
    reg [7:0] ramp_code = 8'h80;

    always @(posedge clk or negedge internal_rst_n) begin
        if (!internal_rst_n) begin
            frequency_fcw <= 32'd0;
            waveform <= 2'd0;
            amplitude <= 8'hFF;
            output_enable <= 1'b0;
            test_mode <= 2'd0;
        end else begin
            if (cmd_frequency_valid) frequency_fcw <= cmd_frequency;
            if (cmd_wave_valid) waveform <= cmd_wave;
            if (cmd_amplitude_valid) amplitude <= cmd_amplitude;
            if (cmd_output_valid) output_enable <= cmd_output;
            if (cmd_test_valid) test_mode <= cmd_test;
        end
    end

    always @(posedge clk or negedge internal_rst_n) begin
        if (!internal_rst_n)
            ramp_code <= 8'h80;
        else if (test_mode == 2'd1)
            ramp_code <= ramp_code + 1'b1;
    end

    wire signed [7:0] preset_signed;
    awg_presets presets (
        .clk(clk), .reset_n(internal_rst_n),
        .frequency_fcw(frequency_fcw), .waveform(waveform),
        .amplitude(amplitude), .reset_phase(cmd_phase_reset),
        .dac_signed(preset_signed)
    );

    wire [7:0] preset_offset = {~preset_signed[7], preset_signed[6:0]};

    always @(posedge clk or negedge internal_rst_n) begin
        if (!internal_rst_n)
            dac_data <= 8'h80;
        else if (!output_enable)
            dac_data <= 8'h80;
        else begin
            case (test_mode)
                2'd0: dac_data <= 8'h80;
                2'd1: dac_data <= ramp_code;
                2'd2: dac_data <= 8'hFF;
                default: dac_data <= preset_offset;
            endcase
        end
    end

    SB_IO #(.PIN_TYPE(6'b010000)) dac_clock_driver (
        .PACKAGE_PIN(dac_clk), .OUTPUT_CLK(clk),
        .CLOCK_ENABLE(1'b1), .OUTPUT_ENABLE(1'b1),
        .D_OUT_0(1'b0), .D_OUT_1(1'b1)
    );

    assign led_green = ~internal_rst_n;
    assign led_yellow = ~output_enable;
    assign led_red = ~output_enable;
endmodule
