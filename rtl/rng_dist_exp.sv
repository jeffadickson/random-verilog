// ============================================================================
// rng_dist_exp.sv — High-Accuracy Hardware -ln(U) Exponential & Laplace Unit
// ============================================================================
// Computes unit exponential E = -ln(U) in U5.16 fixed-point using CLZ
// normalization and a 64-entry piecewise-linear ln(2/m) ROM.
//
// Iteration 1 Enhancements (Statistician + Verilog Dev Review):
//   - Upgraded ln(2) constant to Q0.20 (726817) with rounded shift >> 4,
//     cutting far-tail octave accumulation error from 2.90 LSB to 1.15 LSB
//   - Round-to-nearest (+0.5 LSB) on LUT interpolation, Exponential scaling,
//     and Laplace magnitude scaling (zero systematic truncation bias)
// ============================================================================
`timescale 1ns/1ps

module rng_dist_exp (
    input  logic [31:0]        u_in,
    input  logic               sign_in,
    input  logic [31:0]        exp_scale_q16,  // Mean 1/lambda for Exponential (U16.16)
    input  logic signed [31:0] lap_mu_q16,     // Location mu for Laplace (S16.16)
    input  logic [31:0]        lap_scale_q16,  // Scale b for Laplace (U16.16)
    output logic [20:0]        unit_exp_q16,   // -ln(U) in U5.16 (0 .. ~22.18)
    output logic [31:0]        exp_q16,        // Exponential(1/exp_scale_q16) in U16.16
    output logic signed [31:0] laplace_q16     // Laplace(lap_mu_q16, lap_scale_q16) in S16.16
);
    localparam logic [19:0] LN2_Q20 = 20'd726817; // round(ln(2) * 2^20)

    logic [31:0] u_safe;
    logic [4:0]  lz;
    logic [31:0] norm;
    logic [5:0]  sub_idx;
    logic [11:0] frac;

    logic [15:0] y0_q16;
    logic [10:0] dy_q16;
    logic [22:0] interp_prod;
    logic [23:0] interp_rnd;
    logic [15:0] mant_ln_q16;
    logic [24:0] oct_ln_q20;
    logic [25:0] oct_ln_rnd;
    logic [20:0] oct_ln_q16;

    assign u_safe  = (u_in == 32'd0) ? 32'd1 : u_in;

    rng_clz32 u_clz (
        .x  (u_safe),
        .lz (lz)
    );

    assign norm    = u_safe << lz;
    assign sub_idx = norm[30:25];
    assign frac    = norm[24:13];

    rng_exp_lut u_lut (
        .idx    (sub_idx),
        .y0_q16 (y0_q16),
        .dy_q16 (dy_q16)
    );

    // Round-to-nearest interpolation & high-precision octave term
    assign interp_prod  = dy_q16 * frac;
    assign interp_rnd   = {1'b0, interp_prod} + 24'd2048;
    assign mant_ln_q16  = (y0_q16 >= {4'd0, interp_rnd[23:12]})
                        ? (y0_q16 - {4'd0, interp_rnd[23:12]})
                        : 16'd0;
    assign oct_ln_q20   = {20'd0, lz} * {5'd0, LN2_Q20};
    assign oct_ln_rnd   = {1'b0, oct_ln_q20} + 26'd8;
    assign oct_ln_q16   = oct_ln_rnd[24:4];
    assign unit_exp_q16 = oct_ln_q16 + {5'd0, mant_ln_q16};

    // Scaled Exponential with round-to-nearest: clamp_u32(round((unit_exp_q16 * exp_scale_q16) / 65536))
    logic [52:0] exp_prod;
    logic [53:0] exp_prod_rnd;
    assign exp_prod     = unit_exp_q16 * exp_scale_q16;
    assign exp_prod_rnd = {1'b0, exp_prod} + 54'd32768;
    assign exp_q16      = (|exp_prod_rnd[53:48]) ? 32'hFFFF_FFFF : exp_prod_rnd[47:16];

    // Scaled Laplace with symmetric round-to-nearest before sign application
    logic [52:0]        lap_prod;
    logic [53:0]        lap_prod_rnd;
    logic [37:0]        lap_mag;
    logic signed [39:0] lap_signed_mag;
    logic signed [39:0] lap_mu_ext;
    logic signed [39:0] lap_sum;

    assign lap_prod       = unit_exp_q16 * lap_scale_q16;
    assign lap_prod_rnd   = {1'b0, lap_prod} + 54'd32768;
    assign lap_mag        = lap_prod_rnd[53:16];
    assign lap_signed_mag = sign_in ? -$signed({2'b00, lap_mag}) : $signed({2'b00, lap_mag});
    assign lap_mu_ext     = {{8{lap_mu_q16[31]}}, lap_mu_q16};
    assign lap_sum        = lap_mu_ext + lap_signed_mag;

    localparam logic signed [39:0] S32_MAX = 40'sd2147483647;
    localparam logic signed [39:0] S32_MIN = -40'sd2147483648;

    always @(*) begin
        if (lap_sum > S32_MAX) begin
            laplace_q16 = 32'sh7FFF_FFFF;
        end else if (lap_sum < S32_MIN) begin
            laplace_q16 = 32'sh8000_0000;
        end else begin
            laplace_q16 = lap_sum[31:0];
        end
    end

endmodule
