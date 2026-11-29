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
    reg signed [7:0] sine_rom [0:255];
    wire [7:0] phase = phase_acc[31:24];
    reg signed [7:0] waveform_signed;
    reg signed [15:0] scaled;

    initial begin
        $readmemh("awg_sine.mem", sine_rom);
    end

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            phase_acc <= 32'd0;
        end else if (reset_phase) begin
            phase_acc <= 32'd0;
        end else begin
            phase_acc <= phase_acc + frequency_fcw;
        end
    end

    always @* begin
        case (waveform)
            2'd0: begin
                waveform_signed = sine_rom[phase];
            end
            2'd1: begin
                waveform_signed = phase[7] ? -8'sd127 : 8'sd127;
            end
            2'd2: begin
                if (!phase[7])
                    waveform_signed = $signed({1'b0, phase[6:0]}) * 2 - 127;
                else
                    waveform_signed = 127 - $signed({1'b0, phase[6:0]}) * 2;
            end
            2'd3: begin
                waveform_signed = $signed({1'b0, phase}) - 128;
            end
            default: waveform_signed = 8'sd0;
        endcase

        scaled = ($signed(waveform_signed) * $signed({1'b0, amplitude})) >>> 8;
        if (scaled > 127)
            dac_signed = 8'sd127;
        else if (scaled < -127)
            dac_signed = -8'sd127;
        else
            dac_signed = $signed(scaled[7:0]);
    end
endmodule
