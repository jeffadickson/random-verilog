// ============================================================================
// rng_dist_rayleigh.sv — High-Accuracy Rayleigh(sigma) Envelope Generator
// ============================================================================
// Computes R = sigma * sqrt(2 * (-ln U)) in U16.16 fixed-point at 1 sample/clk
// reusing unit_exp_q16 = -ln(U) from rng_dist_exp and the 128-entry CLZ
// piecewise-linear rng_sqrt_lut (max error 0.000030 before scaling).
// ============================================================================
`timescale 1ns/1ps

module rng_dist_rayleigh (
    input  logic [20:0] unit_exp_q16,  // -ln(U) in U5.16 (0 .. ~22.18)
    input  logic [31:0] sigma_q16,     // Rayleigh scale sigma in U16.16
    output logic [18:0] unit_ray_q16,  // sqrt(2 * (-ln U)) in U3.16 (0 .. ~6.66)
    output logic [31:0] rayleigh_q16   // sigma * unit_ray_q16 in U16.16 (clamped)
);
    logic [31:0] x32;
    logic [4:0]  lz;
    logic [4:0]  exp_e;
    logic        parity;
    logic [3:0]  k_half;
    logic [31:0] norm;
    logic [5:0]  sub_idx;
    logic [11:0] frac;
    logic [6:0]  lut_idx;

    logic [17:0] y0_q16;
    logic [9:0]  dy_q16;
    logic [21:0] interp_prod;
    logic [22:0] interp_rnd;
    logic [18:0] base_q16;
    logic [21:0] shifted_q16;

    assign x32     = (unit_exp_q16 == 21'd0) ? 32'd1 : {11'd0, unit_exp_q16};

    rng_clz32 u_clz (
        .x  (x32),
        .lz (lz)
    );

    assign exp_e   = 5'd31 - lz;
    assign parity  = exp_e[0];
    assign k_half  = exp_e[4:1];
    assign norm    = x32 << lz;
    assign sub_idx = norm[30:25];
    assign frac    = norm[24:13];
    assign lut_idx = {parity, sub_idx};

    rng_sqrt_lut u_lut (
        .idx    (lut_idx),
        .y0_q16 (y0_q16),
        .dy_q16 (dy_q16)
    );

    assign interp_prod = dy_q16 * frac;
    assign interp_rnd  = {1'b0, interp_prod} + 23'd2048;
    assign base_q16    = {1'b0, y0_q16} + {8'd0, interp_rnd[22:12]};

    // Shift by (k_half - 8): k_half in 0..10 (since unit_exp_q16 <= 21 bits -> exp_e <= 20)
    always @(*) begin
        if (unit_exp_q16 == 21'd0) begin
            shifted_q16 = 22'd0;
        end else if (k_half >= 4'd8) begin
            shifted_q16 = {3'd0, base_q16} << (k_half - 4'd8);
        end else begin
            shifted_q16 = {3'd0, base_q16} >> (4'd8 - k_half);
        end
    end

    assign unit_ray_q16 = (|shifted_q16[21:19]) ? 19'h7FFFF : shifted_q16[18:0];

    // Scaled Rayleigh: clamp_u32(round((unit_ray_q16 * sigma_q16) / 65536))
    logic [50:0] ray_prod;
    logic [51:0] ray_rnd;
    assign ray_prod     = unit_ray_q16 * sigma_q16;
    assign ray_rnd      = {1'b0, ray_prod} + 52'd32768;
    assign rayleigh_q16 = (|ray_rnd[51:48]) ? 32'hFFFF_FFFF : ray_rnd[47:16];

endmodule
