// ============================================================================
// rng_dist_exp.sv — High-Accuracy Hardware -ln(U) Exponential & Laplace Unit
// ============================================================================
// Computes unit exponential E = -ln(U) in U5.16 fixed-point using CLZ
// normalization and a 64-entry piecewise-linear ln(2/m) ROM:
//   - For U = u_safe / 2^32 = 2^(-(lz+1)) * m, m in [1, 2):
//     -ln(U) = lz * ln(2) + ln(2 / m)
//   - Maximum absolute error across all 32 octaves: 0.000046
//   - Also provides scaled Exponential (U16.16) and signed Laplace (S16.16)
//     and exports unit_exp_q16 for the Poisson inter-arrival renewal engine.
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
    localparam logic [15:0] LN2_Q16 = 16'd45426; // round(ln(2) * 65536)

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

    logic [31:0] u_safe;
    logic [4:0]  lz;
    logic [31:0] norm;
    logic [5:0]  sub_idx;
    logic [11:0] frac;

    logic [15:0] y0_q16;
    logic [10:0] dy_q16;
    logic [22:0] interp_prod;
    logic [15:0] mant_ln_q16;
    logic [20:0] oct_ln_q16;

    assign u_safe  = (u_in == 32'd0) ? 32'd1 : u_in;
    assign lz      = clz32(u_safe);
    assign norm    = u_safe << lz;
    assign sub_idx = norm[30:25];
    assign frac    = norm[24:13];

    rng_exp_lut u_lut (
        .idx    (sub_idx),
        .y0_q16 (y0_q16),
        .dy_q16 (dy_q16)
    );

    assign interp_prod = dy_q16 * frac;
    assign mant_ln_q16 = y0_q16 - {5'd0, interp_prod[22:12]};
    assign oct_ln_q16  = {16'd0, lz} * {5'd0, LN2_Q16};
    assign unit_exp_q16 = oct_ln_q16 + {5'd0, mant_ln_q16};

    // Scaled Exponential: clamp_u32((unit_exp_q16 * exp_scale_q16) >> 16)
    logic [52:0] exp_prod;
    assign exp_prod = unit_exp_q16 * exp_scale_q16;
    assign exp_q16  = (|exp_prod[52:48]) ? 32'hFFFF_FFFF : exp_prod[47:16];

    // Scaled Laplace: clamp_s32(lap_mu_q16 +/- ((unit_exp_q16 * lap_scale_q16) >> 16))
    logic [52:0]        lap_prod;
    logic [36:0]        lap_mag;
    logic signed [38:0] lap_signed_mag;
    logic signed [38:0] lap_mu_ext;
    logic signed [38:0] lap_sum;

    assign lap_prod       = unit_exp_q16 * lap_scale_q16;
    assign lap_mag        = lap_prod[52:16];
    assign lap_signed_mag = sign_in ? -$signed({2'b00, lap_mag}) : $signed({2'b00, lap_mag});
    assign lap_mu_ext     = {{7{lap_mu_q16[31]}}, lap_mu_q16};
    assign lap_sum        = lap_mu_ext + lap_signed_mag;

    localparam logic signed [38:0] S32_MAX = 39'sd2147483647;
    localparam logic signed [38:0] S32_MIN = -39'sd2147483648;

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
