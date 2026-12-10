// ============================================================================
// rng_clz32.sv — Synthesis-Optimal Balanced O(log N) 32-Bit Leading Zero Counter
// ============================================================================
// 5-stage binary-tree CLZ (replaces 32-deep behavioral priority loops).
// Formally proved bit-exact equivalent to behavioral priority-loop CLZ for
// all 2^32 - 1 non-zero inputs via VeloFormal SLEC (`veloformal equiv`).
// For x == 0, outputs 5'd31 (callers guarantee x >= 1 before CLZ).
// ============================================================================
`timescale 1ns/1ps

module rng_clz32 (
    input  logic [31:0] x,
    output logic [4:0]  lz
);
    logic        z16;
    logic [15:0] v16;
    logic        z8;
    logic [7:0]  v8;
    logic        z4;
    logic [3:0]  v4;
    logic        z2;
    logic [1:0]  v2;
    logic        z1;

    assign z16 = (x[31:16] == 16'd0);
    assign v16 = z16 ? x[15:0] : x[31:16];

    assign z8  = (v16[15:8] == 8'd0);
    assign v8  = z8 ? v16[7:0] : v16[15:8];

    assign z4  = (v8[7:4] == 4'd0);
    assign v4  = z4 ? v8[3:0] : v8[7:4];

    assign z2  = (v4[3:2] == 2'd0);
    assign v2  = z2 ? v4[1:0] : v4[3:2];

    assign z1  = !v2[1];

    assign lz  = {z16, z8, z4, z2, z1};
endmodule
