module nco (
    input  wire             clk_30m,
    input  wire             reset_n,
    input  wire [31:0]      tuning_word,
    output reg  signed [7:0] sine_out,
    output reg  signed [7:0] cosine_out
);
    reg [31:0] phase_acc;
    reg signed [7:0] sine_rom [0:255];
    reg signed [7:0] cosine_rom [0:255];

    initial begin
        $readmemh("nco_sine.mem", sine_rom);
        $readmemh("nco_cosine.mem", cosine_rom);
    end

    always @(posedge clk_30m or negedge reset_n) begin
        if (!reset_n) begin
            phase_acc <= 32'h00000000;
            sine_out <= 8'sd0;
            cosine_out <= 8'sd0;
        end else begin
            phase_acc <= phase_acc + tuning_word;
            sine_out <= sine_rom[phase_acc[31:24]];
            cosine_out <= cosine_rom[phase_acc[31:24]];
        end
    end
endmodule
