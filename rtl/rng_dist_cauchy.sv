// ============================================================================
// rng_dist_cauchy.sv — Heavy-Tailed Cauchy / Lorentzian(x0, gamma) Generator
// ============================================================================
// Computes C = clamp_s32(x0 +/- gamma * cot(pi * p)) in S16.16 at 1 sample/clk
// using a 256-entry CLZ logarithmic piecewise-linear cot(pi * p) ROM
// (16 octaves x 16 sub-segments, lz >= 16 saturates cleanly to +/- S32_MAX).
// ============================================================================
`timescale 1ns/1ps

module rng_dist_cauchy (
    input  logic [31:0]        u_in,
    input  logic signed [31:0] x0_q16,     // Location parameter x0 (S16.16)
    input  logic [31:0]        gamma_q16,  // Scale parameter gamma (U16.16)
    output logic signed [31:0] cauchy_q16  // Cauchy(x0, gamma) in S16.16
);
    logic        sign_bit;
    logic [31:0] x32;
    logic [4:0]  lz;
    logic [31:0] norm;
    logic [3:0]  sub_idx;
    logic [11:0] frac;
    logic [7:0]  lut_idx;

    logic [30:0] y0_q16;
    logic [26:0] dy_q16;
    logic [38:0] interp_prod;
    logic [39:0] interp_rnd;
    logic [30:0] mag_q16;
    logic        far_tail;

    assign sign_bit = u_in[31];
    assign x32      = {u_in[30:0], 1'b1};

    rng_clz32 u_clz (
        .x  (x32),
        .lz (lz)
    );

    assign far_tail = lz[4]; // lz >= 16 => cot(pi*p) > 41721 > 32767.99
    assign norm     = x32 << lz;
    assign sub_idx  = norm[30:27];
    assign frac     = norm[26:15];
    assign lut_idx  = {lz[3:0], sub_idx};

    rng_cauchy_lut u_lut (
        .idx    (lut_idx),
        .y0_q16 (y0_q16),
        .dy_q16 (dy_q16)
    );

    assign interp_prod = dy_q16 * frac;
    assign interp_rnd  = {1'b0, interp_prod} + 40'd2048;
    assign mag_q16     = far_tail ? 31'h7FFF_FFFF
                       : ((y0_q16 >= {3'd0, interp_rnd[39:12]})
                          ? (y0_q16 - {3'd0, interp_rnd[39:12]})
                          : 31'd0);

    // Symmetric unsigned scaling before sign application + S32 saturation
    logic [62:0]        mag_prod;
    logic [63:0]        mag_rnd;
    logic [47:0]        mag_scaled;
    logic signed [49:0] signed_delta;
    logic signed [49:0] x0_ext;
    logic signed [49:0] sum_s50;

    assign mag_prod     = mag_q16 * gamma_q16;
    assign mag_rnd      = {1'b0, mag_prod} + 64'd32768;
    assign mag_scaled   = mag_rnd[63:16];
    assign signed_delta = sign_bit ? -$signed({2'b00, mag_scaled})
                                   :  $signed({2'b00, mag_scaled});
    assign x0_ext       = {{18{x0_q16[31]}}, x0_q16};
    assign sum_s50      = x0_ext + signed_delta;

    localparam logic signed [49:0] S32_MAX = 50'sd2147483647;
    localparam logic signed [49:0] S32_MIN = -50'sd2147483648;

    always @(*) begin
        if (gamma_q16 == 32'd0) begin
            cauchy_q16 = x0_q16;
        end else if (sum_s50 > S32_MAX) begin
            cauchy_q16 = 32'sh7FFF_FFFF;
        end else if (sum_s50 < S32_MIN) begin
            cauchy_q16 = 32'sh8000_0000;
        end else begin
            cauchy_q16 = sum_s50[31:0];
        end
    end

endmodule
