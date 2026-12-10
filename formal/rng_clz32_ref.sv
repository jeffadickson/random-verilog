// Reference behavioral CLZ for VeloFormal SLEC equivalence check against rng_clz32
`timescale 1ns/1ps
module rng_clz32_ref (
    input  logic [31:0] x,
    output logic [4:0]  lz
);
    always @(*) begin
        logic [4:0] cnt;
        int i;
        cnt = 5'd31;
        for (i = 0; i < 32; i = i + 1) begin
            if (x[i]) begin
                cnt = 5'(31 - i);
            end
        end
        lz = cnt;
    end
endmodule
