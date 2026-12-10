// ============================================================================
// rng_dist_gaussian.sv — High-Accuracy Piecewise-Linear ICDF Gaussian (AWGN)
// ============================================================================
// Transforms a 32-bit uniform random input into a Gaussian variate N(mu, sigma^2)
// in signed Q16.16 fixed-point format with 1-sample/clock throughput.
//
// Method:
//   - Bit 31 selects sign (+ / -)
//   - Bits [30:0] form odd 32-bit tail probability x32 = {u[30:0], 1'b1},
//     representing p = x32 / 2^33 in (0, 0.5)
//   - Leading-zero count (CLZ) provides logarithmic zoom across 32 octaves
//     out to +/- 6.338 sigma, with 16 linear sub-segments per octave (512 ROM entries)
//   - Maximum absolute error vs exact Phi^-1: 0.000155 sigma
//   - Final affine transform: out = clamp_s32(mu_q16 + (sigma_q16 * z_q16) >>> 16)
// ============================================================================
`timescale 1ns/1ps

module rng_dist_gaussian (
    input  logic [31:0]        u_in,
    input  logic signed [31:0] mu_q16,
    input  logic [31:0]        sigma_q16,
    output logic signed [19:0] z_unit_q16,
    output logic signed [31:0] gauss_q16
);
    // 32-bit Leading Zero Counter (x32 is always odd -> always >= 1 -> lz in 0..31)
    function automatic logic [4:0] clz32(input logic [31:0] x);
        logic [4:0] cnt;
        int i;
        begin
            cnt = 5'd31;
            for (i = 0; i < 32; i = i + 1) begin
                if (x[i]) begin
                    cnt = 5'(31 - i);
                end
            end
            clz32 = cnt;
        end
    endfunction

    logic        sign_bit;
    logic [31:0] x32;
    logic [4:0]  lz;
    logic [31:0] norm;
    logic [3:0]  sub_idx;
    logic [11:0] frac;
    logic [8:0]  lut_idx;

    logic [18:0] y0_q16;
    logic [11:0] dy_q16;
    logic [23:0] interp_prod;
    logic [18:0] mag_q16;

    assign sign_bit = u_in[31];
    assign x32      = {u_in[30:0], 1'b1};
    assign lz       = clz32(x32);
    assign norm     = x32 << lz;
    assign sub_idx  = norm[30:27];
    assign frac     = norm[26:15];
    assign lut_idx  = {lz, sub_idx};

    rng_gauss_lut u_lut (
        .idx    (lut_idx),
        .y0_q16 (y0_q16),
        .dy_q16 (dy_q16)
    );

    assign interp_prod = dy_q16 * frac;
    // y0_q16 >= (dy_q16 * frac) >> 12 always holds because dy_q16 <= y0_q16 and frac < 4096
    assign mag_q16     = y0_q16 - {7'd0, interp_prod[23:12]};

    // Signed unit Gaussian z ~ N(0, 1) in S3.16 (range [-6.338, +6.338])
    logic signed [19:0] mag_s20;
    assign mag_s20    = $signed({1'b0, mag_q16});
    assign z_unit_q16 = sign_bit ? -mag_s20 : mag_s20;

    // Affine scaling: mu + (sigma * z) >>> 16 with signed 32-bit saturation
    logic signed [32:0] sigma_s33;
    logic signed [31:0] z_s32;
    logic signed [64:0] prod_s65;
    logic signed [49:0] scaled_s50;
    logic signed [49:0] mu_s50;
    logic signed [49:0] sum_s50;

    assign sigma_s33  = $signed({1'b0, sigma_q16});
    assign z_s32      = {{12{z_unit_q16[19]}}, z_unit_q16};
    assign prod_s65   = sigma_s33 * z_s32;
    assign scaled_s50 = {prod_s65[64], prod_s65[64:16]};
    assign mu_s50     = {{18{mu_q16[31]}}, mu_q16};
    assign sum_s50    = mu_s50 + scaled_s50;

    localparam logic signed [49:0] S32_MAX = 50'sd2147483647;
    localparam logic signed [49:0] S32_MIN = -50'sd2147483648;

    always @(*) begin
        if (sum_s50 > S32_MAX) begin
            gauss_q16 = 32'sh7FFF_FFFF;
        end else if (sum_s50 < S32_MIN) begin
            gauss_q16 = 32'sh8000_0000;
        end else begin
            gauss_q16 = sum_s50[31:0];
        end
    end

endmodule
