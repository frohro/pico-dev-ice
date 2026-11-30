module awg_presets (
    input  wire         clk,
    input  wire         reset_n,
    input  wire [31:0]  frequency_fcw,
    input  wire [1:0]   waveform,
    input  wire [7:0]   amplitude,
    input  wire         reset_phase,
    output reg  signed [7:0] dac_signed
);
    reg [31:0] phase_acc;
    reg [7:0] phase_pipe;
    reg signed [7:0] sine_rom [0:255];
    reg signed [7:0] waveform_signed;
    reg signed [7:0] waveform_pipe;
    reg signed [15:0] scaled;
    reg signed [15:0] scaled_pipe;
    reg [7:0] amplitude_pipe;
    wire [31:0] next_phase = phase_acc + frequency_fcw;

    initial begin
        $readmemh("awg_sine.mem", sine_rom);
    end

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            phase_acc <= 32'd0;
            phase_pipe <= 8'd0;
            scaled_pipe <= 16'd0;
            amplitude_pipe <= 8'hFF;
            waveform_pipe <= 8'sd0;
            dac_signed <= 8'sd0;
        end else if (reset_phase) begin
            phase_acc <= 32'd0;
            phase_pipe <= 8'd0;
            scaled_pipe <= 16'd0;
            amplitude_pipe <= 8'hFF;
            waveform_pipe <= 8'sd0;
            dac_signed <= 8'sd0;
        end else begin
            phase_acc <= next_phase;
            phase_pipe <= next_phase[31:24];
            amplitude_pipe <= amplitude;
            waveform_pipe <= waveform_signed;
            scaled_pipe <= scaled;
            if (scaled_pipe > 127)
                dac_signed <= 8'sd127;
            else if (scaled_pipe < -127)
                dac_signed <= -8'sd127;
            else
                dac_signed <= $signed(scaled_pipe[7:0]);
        end
    end

    always @* begin
        case (waveform)
            2'd0: begin
                waveform_signed = sine_rom[phase_pipe];
            end
            2'd1: begin
                waveform_signed = phase_pipe[7] ? -8'sd127 : 8'sd127;
            end
            2'd2: begin
                if (!phase_pipe[7])
                    waveform_signed = $signed({1'b0, phase_pipe[6:0]}) * 2 - 127;
                else
                    waveform_signed = 127 - $signed({1'b0, phase_pipe[6:0]}) * 2;
            end
            2'd3: begin
                waveform_signed = $signed({1'b0, phase_pipe}) - 128;
            end
            default: waveform_signed = 8'sd0;
        endcase

        scaled = ($signed(waveform_pipe) * $signed({1'b0, amplitude_pipe})) >>> 8;
    end
endmodule
