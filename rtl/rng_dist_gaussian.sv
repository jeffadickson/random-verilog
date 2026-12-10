// ============================================================================
// rng_dist_gaussian.sv — High-Accuracy Piecewise-Linear ICDF Gaussian (AWGN)
// ============================================================================
// Transforms a 32-bit uniform random input into a Gaussian variate N(mu, sigma^2)
// in signed Q16.16 fixed-point format with 1-sample/clock throughput.
//
// Iteration 1 Enhancements (Statistician + Verilog Dev Review):
//   - Round-to-nearest (+0.5 LSB) on piecewise-linear ROM interpolation
//   - Unsigned magnitude scaling (32u x 19u -> 51b) with symmetric round-half-up
//     before sign application: eliminates -0.5 LSB two's-complement shift bias,
//     guarantees exact odd symmetry z(-u) == -z(+u) at mu=0, and shrinks DSP width
// ============================================================================
`timescale 1ns/1ps

module rng_dist_gaussian (
    input  logic [31:0]        u_in,
    input  logic signed [31:0] mu_q16,
    input  logic [31:0]        sigma_q16,
    output logic signed [19:0] z_unit_q16,
    output logic signed [31:0] gauss_q16
);
    // Balanced 5-level binary-tree CLZ (proved equivalent via VeloFormal SLEC)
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
    logic [24:0] interp_round;
    logic [18:0] mag_q16;

    assign sign_bit = u_in[31];
    assign x32      = {u_in[30:0], 1'b1};

    rng_clz32 u_clz (
        .x  (x32),
        .lz (lz)
    );

    assign norm     = x32 << lz;
    assign sub_idx  = norm[30:27];
    assign frac     = norm[26:15];
    assign lut_idx  = {lz, sub_idx};

    rng_gauss_lut u_lut (
        .idx    (lut_idx),
        .y0_q16 (y0_q16),
        .dy_q16 (dy_q16)
    );

    // Round-to-nearest interpolation: round((dy_q16 * frac) / 4096)
    assign interp_prod  = dy_q16 * frac;
    assign interp_round = {1'b0, interp_prod} + 25'd2048;
    assign mag_q16      = (y0_q16 >= {6'd0, interp_round[24:12]})
                        ? (y0_q16 - {6'd0, interp_round[24:12]})
                        : 19'd0;

    // Signed unit Gaussian z ~ N(0, 1) in S3.16 (range [-6.338, +6.338])
    logic signed [19:0] mag_s20;
    assign mag_s20    = $signed({1'b0, mag_q16});
    assign z_unit_q16 = sign_bit ? -mag_s20 : mag_s20;

    // Exact symmetric affine scaling:
    //   mag_scaled = round((sigma_q16 * mag_q16) / 65536)  [unsigned, 32u x 19u]
    //   gauss_q16  = clamp_s32(mu_q16 + (sign_bit ? -mag_scaled : +mag_scaled))
    logic [50:0]        mag_prod;
    logic [51:0]        mag_prod_rnd;
    logic [35:0]        mag_scaled_u36;
    logic signed [37:0] signed_delta;
    logic signed [37:0] mu_ext;
    logic signed [37:0] sum_s38;

    assign mag_prod       = sigma_q16 * mag_q16;
    assign mag_prod_rnd   = {1'b0, mag_prod} + 52'd32768;
    assign mag_scaled_u36 = mag_prod_rnd[51:16];
    assign signed_delta   = sign_bit ? -$signed({2'b00, mag_scaled_u36})
                                     :  $signed({2'b00, mag_scaled_u36});
    assign mu_ext         = {{6{mu_q16[31]}}, mu_q16};
    assign sum_s38        = mu_ext + signed_delta;

    localparam logic signed [37:0] S32_MAX = 38'sd2147483647;
    localparam logic signed [37:0] S32_MIN = -38'sd2147483648;

    always @(*) begin
        if (sum_s38 > S32_MAX) begin
            gauss_q16 = 32'sh7FFF_FFFF;
        end else if (sum_s38 < S32_MIN) begin
            gauss_q16 = 32'sh8000_0000;
        end else begin
            gauss_q16 = sum_s38[31:0];
        end
    end

endmodule
