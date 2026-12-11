// ============================================================================
// rng_inv_sqrt.sv — Division-Free CLZ Piecewise-Linear 1/sqrt(x) (U16.16)
// ============================================================================
// Computes 1 / sqrt(x) in U16.16 for unsigned U16.16 input x (clamping 0 -> 1),
// using 128-entry rng_inv_sqrt_lut (max relative error 0.000047).
// Used by the Student-t(nu) engine: T = Z * inv_sqrt(chi2_nu / nu).
// ============================================================================
`timescale 1ns/1ps

module rng_inv_sqrt (
    input  logic [31:0] x_q16,
    output logic [31:0] inv_sqrt_q16
);
    logic [31:0] x_safe;
    logic [4:0]  lz;
    logic [4:0]  exp_e;
    logic        parity;
    logic [3:0]  k_half;
    logic [31:0] norm;
    logic [5:0]  sub_idx;
    logic [11:0] frac;
    logic [6:0]  lut_idx;

    logic [16:0] y0_q16;
    logic [8:0]  dy_q16;
    logic [20:0] interp_prod;
    logic [21:0] interp_rnd;
    logic [16:0] base_q16;

    assign x_safe  = (x_q16 == 32'd0) ? 32'd1 : x_q16;

    rng_clz32 u_clz (
        .x  (x_safe),
        .lz (lz)
    );

    assign exp_e   = 5'd31 - lz;
    assign parity  = exp_e[0];
    assign k_half  = exp_e[4:1];
    assign norm    = x_safe << lz;
    assign sub_idx = norm[30:25];
    assign frac    = norm[24:13];
    assign lut_idx = {parity, sub_idx};

    rng_inv_sqrt_lut u_lut (
        .idx    (lut_idx),
        .y0_q16 (y0_q16),
        .dy_q16 (dy_q16)
    );

    assign interp_prod = dy_q16 * frac;
    assign interp_rnd  = {1'b0, interp_prod} + 22'd2048;
    assign base_q16    = (y0_q16 >= {7'd0, interp_rnd[21:12]})
                       ? (y0_q16 - {7'd0, interp_rnd[21:12]})
                       : 17'd0;

    // 1 / sqrt(x_val) = 2^(8 - k_half) / sqrt(2^parity * m)
    always @(*) begin
        if (k_half <= 4'd8) begin
            inv_sqrt_q16 = {15'd0, base_q16} << (4'd8 - k_half);
        end else begin
            inv_sqrt_q16 = {15'd0, base_q16} >> (k_half - 4'd8);
        end
    end

endmodule
