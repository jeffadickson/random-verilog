// ============================================================================
// rng_dist_engine.sv — Unified 14-Distribution Hardware Random Variate Engine
// ============================================================================
// Generates random variates from a 32-bit uniform CA-90/150 stream across
// 14 canonical probability distributions with strict valid/ready handshaking:
//   0: Uniform     (U32 full-range or exact zero-bias CLZ bitmask ranged [A, A+B))
//   1: Gaussian    (AWGN N(mu, sigma^2), S16.16 via 512-entry CLZ ICDF ROM)
//   2: Exponential (Exp(lambda), mean=1/lambda=PARAM_A, U16.16 via -ln(U) ROM)
//   3: Bernoulli   (Bernoulli(p), p=PARAM_A Q0.32, output in {0, 1})
//   4: Binomial    (Binomial(n, p), p=PARAM_A Q0.32, n=PARAM_B[7:0] in 1..255)
//   5: Poisson     (Poisson(lambda), lambda=PARAM_A U16.16, Knuth/renewal sum)
//   6: Geometric   (Geometric(p), p=PARAM_A Q0.32, failures before 1st success)
//   7: Laplace     (Laplace(mu, b), mu=PARAM_A S16.16, b=PARAM_B U16.16)
//   8: Rayleigh    (Rayleigh(sigma), sigma=PARAM_A U16.16 via sqrt(2*(-ln U)))
//   9: Chi-Square  (ChiSq(k), k=PARAM_A[7:0] in 1..64 via sum Z_i^2, U16.16)
//  10: Gamma       (Gamma/Erlang(k, theta), k=PARAM_A[7:0] 1..64, theta=PARAM_B U16.16)
//  11: Cauchy      (Cauchy(x0, gamma), x0=PARAM_A S16.16, gamma=PARAM_B U16.16)
//  12: Student-t   (Student-t(nu), nu=PARAM_A[7:0] in 1..64, Z/sqrt(Chi2/nu), S16.16)
//  13: Pink Noise  (Voss-McCartney 8-octave 1/f noise, gain=PARAM_A, off=PARAM_B, S16.16)
// ============================================================================
`timescale 1ns/1ps
`include "rng_defs.svh"

module rng_dist_engine (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        enable,
    input  logic        flush,
    input  logic [3:0]  dist_mode,
    input  logic        range_en,
    input  logic [31:0] param_a,
    input  logic [31:0] param_b,

    // Interface to CA-90/150 PRNG core
    input  logic [31:0] ca_rand32,
    output logic        ca_step_en,

    // Handshake output
    output logic        out_valid,
    input  logic        out_ready,
    output logic [31:0] out_data,
    output logic [3:0]  out_mode,
    output logic        busy
);
    // Exact 1/k lookup in U0.16 (k = 1..64) for division-free Student-t scaling
    function automatic logic [16:0] inv_k_q16(input logic [6:0] k);
        case (k)
            7'd1:  inv_k_q16 = 17'd65536; 7'd2:  inv_k_q16 = 17'd32768; 7'd3:  inv_k_q16 = 17'd21845; 7'd4:  inv_k_q16 = 17'd16384;
            7'd5:  inv_k_q16 = 17'd13107; 7'd6:  inv_k_q16 = 17'd10923; 7'd7:  inv_k_q16 = 17'd9362;  7'd8:  inv_k_q16 = 17'd8192;
            7'd9:  inv_k_q16 = 17'd7282;  7'd10: inv_k_q16 = 17'd6554;  7'd11: inv_k_q16 = 17'd5958;  7'd12: inv_k_q16 = 17'd5461;
            7'd13: inv_k_q16 = 17'd5041;  7'd14: inv_k_q16 = 17'd4681;  7'd15: inv_k_q16 = 17'd4369;  7'd16: inv_k_q16 = 17'd4096;
            7'd17: inv_k_q16 = 17'd3855;  7'd18: inv_k_q16 = 17'd3641;  7'd19: inv_k_q16 = 17'd3449;  7'd20: inv_k_q16 = 17'd3277;
            7'd21: inv_k_q16 = 17'd3121;  7'd22: inv_k_q16 = 17'd2979;  7'd23: inv_k_q16 = 17'd2849;  7'd24: inv_k_q16 = 17'd2731;
            7'd25: inv_k_q16 = 17'd2621;  7'd26: inv_k_q16 = 17'd2521;  7'd27: inv_k_q16 = 17'd2427;  7'd28: inv_k_q16 = 17'd2341;
            7'd29: inv_k_q16 = 17'd2260;  7'd30: inv_k_q16 = 17'd2185;  7'd31: inv_k_q16 = 17'd2114;  7'd32: inv_k_q16 = 17'd2048;
            7'd33: inv_k_q16 = 17'd1986;  7'd34: inv_k_q16 = 17'd1928;  7'd35: inv_k_q16 = 17'd1872;  7'd36: inv_k_q16 = 17'd1820;
            7'd37: inv_k_q16 = 17'd1771;  7'd38: inv_k_q16 = 17'd1725;  7'd39: inv_k_q16 = 17'd1680;  7'd40: inv_k_q16 = 17'd1638;
            7'd41: inv_k_q16 = 17'd1598;  7'd42: inv_k_q16 = 17'd1560;  7'd43: inv_k_q16 = 17'd1524;  7'd44: inv_k_q16 = 17'd1489;
            7'd45: inv_k_q16 = 17'd1456;  7'd46: inv_k_q16 = 17'd1425;  7'd47: inv_k_q16 = 17'd1394;  7'd48: inv_k_q16 = 17'd1365;
            7'd49: inv_k_q16 = 17'd1337;  7'd50: inv_k_q16 = 17'd1311;  7'd51: inv_k_q16 = 17'd1285;  7'd52: inv_k_q16 = 17'd1260;
            7'd53: inv_k_q16 = 17'd1237;  7'd54: inv_k_q16 = 17'd1214;  7'd55: inv_k_q16 = 17'd1192;  7'd56: inv_k_q16 = 17'd1170;
            7'd57: inv_k_q16 = 17'd1150;  7'd58: inv_k_q16 = 17'd1130;  7'd59: inv_k_q16 = 17'd1111;  7'd60: inv_k_q16 = 17'd1092;
            7'd61: inv_k_q16 = 17'd1074;  7'd62: inv_k_q16 = 17'd1057;  7'd63: inv_k_q16 = 17'd1040;  7'd64: inv_k_q16 = 17'd1024;
            default: inv_k_q16 = 17'd65536;
        endcase
    endfunction

    // ------------------------------------------------------------------------
    // 0. Exact Zero-Bias Ranged Uniform (CLZ Bitmask Rejection, Zero Multiplier)
    // ------------------------------------------------------------------------
    logic        unif_ranged_active;
    logic [31:0] unif_span_m1;
    logic [4:0]  unif_lz;
    logic [31:0] unif_mask;
    logic [31:0] unif_cand;
    logic        unif_accept_now;
    logic [31:0] unif_out;

    assign unif_ranged_active = range_en && (param_b != 32'd0);
    assign unif_span_m1       = (param_b > 32'd1) ? (param_b - 32'd1) : 32'd1;

    rng_clz32 u_unif_clz (
        .x  (unif_span_m1),
        .lz (unif_lz)
    );

    assign unif_mask          = (param_b <= 32'd1) ? 32'd0 : (32'hFFFF_FFFF >> unif_lz);
    assign unif_cand          = ca_rand32 & unif_mask;
    assign unif_accept_now    = !unif_ranged_active || (param_b == 32'd1) || (unif_cand < param_b);
    assign unif_out           = unif_ranged_active ? (param_a + unif_cand) : ca_rand32;

    // ------------------------------------------------------------------------
    // 1. Gaussian AWGN (also provides z_unit_q16 for Chi-Square, Student-t, Pink)
    // ------------------------------------------------------------------------
    logic signed [19:0] gauss_z_unit;
    logic signed [31:0] gauss_out;

    rng_dist_gaussian u_gauss (
        .u_in       (ca_rand32),
        .mu_q16     ($signed(param_a)),
        .sigma_q16  (param_b),
        .z_unit_q16 (gauss_z_unit),
        .gauss_q16  (gauss_out)
    );

    // Z^2 in U16.16 (rounded) for Chi-Square and Student-t
    logic [19:0] z_abs;
    logic [39:0] z_sq_prod;
    logic [40:0] z_sq_rnd;
    logic [24:0] z_sq_q16;

    assign z_abs     = gauss_z_unit[19] ? -gauss_z_unit : gauss_z_unit;
    assign z_sq_prod = z_abs * z_abs;
    assign z_sq_rnd  = {1'b0, z_sq_prod} + 41'd32768;
    assign z_sq_q16  = z_sq_rnd[40:16]; // max 6.338^2 = 40.17 in U9.16 (fits 25 bits)

    // ------------------------------------------------------------------------
    // 2, 5, 7, 8, 10. Exponential -ln(U), Laplace & Rayleigh
    // ------------------------------------------------------------------------
    logic [31:0]        exp_u_in;
    logic               exp_sign_in;
    logic [20:0]        unit_exp_q16;
    logic [31:0]        exp_out;
    logic signed [31:0] laplace_out;

    assign exp_u_in    = (dist_mode == `DIST_LAPLACE) ? {ca_rand32[30:0], 1'b1} : ca_rand32;
    assign exp_sign_in = ca_rand32[31];

    rng_dist_exp u_exp (
        .u_in          (exp_u_in),
        .sign_in       (exp_sign_in),
        .exp_scale_q16 (param_a),
        .lap_mu_q16    ($signed(param_a)),
        .lap_scale_q16 (param_b),
        .unit_exp_q16  (unit_exp_q16),
        .exp_q16       (exp_out),
        .laplace_q16   (laplace_out)
    );

    // 8. Rayleigh(sigma = param_a)
    logic [18:0] ray_unit_unused;
    logic [31:0] rayleigh_out;

    rng_dist_rayleigh u_rayleigh (
        .unit_exp_q16 (unit_exp_q16),
        .sigma_q16    (param_a),
        .unit_ray_q16 (ray_unit_unused),
        .rayleigh_q16 (rayleigh_out)
    );

    // 11. Cauchy(x0 = param_a, gamma = param_b)
    logic signed [31:0] cauchy_out;

    rng_dist_cauchy u_cauchy (
        .u_in       (ca_rand32),
        .x0_q16     ($signed(param_a)),
        .gamma_q16  (param_b),
        .cauchy_q16 (cauchy_out)
    );

    // 3. Bernoulli(p)
    logic        bern_hit;
    logic [31:0] bern_out;
    assign bern_hit = (ca_rand32 < param_a);
    assign bern_out = {31'd0, bern_hit};

    // ------------------------------------------------------------------------
    // Multi-Cycle FSM (All 8 States Cleanly Assigned)
    // ------------------------------------------------------------------------
    localparam logic [2:0] ST_IDLE      = 3'd0;
    localparam logic [2:0] ST_BINOM     = 3'd1;
    localparam logic [2:0] ST_POISSON   = 3'd2;
    localparam logic [2:0] ST_GEOM      = 3'd3;
    localparam logic [2:0] ST_UNIF_REJ  = 3'd4;
    localparam logic [2:0] ST_CHISQ     = 3'd5;
    localparam logic [2:0] ST_GAMMA     = 3'd6;
    localparam logic [2:0] ST_STUDENT_T = 3'd7;

    localparam logic [31:0] POIS_LAMBDA_MAX = 32'h0040_0000;
    localparam logic [15:0] POIS_COUNT_MAX  = 16'd255;

    logic [2:0]         state_q      = ST_IDLE;
    logic [15:0]        acc_cnt_q    = 16'd0;
    logic [7:0]         iter_cnt_q   = 8'd0;
    logic [7:0]         binom_n_q    = 8'd16;       // Latched n (Binomial) or k/nu (ChiSq/Gamma/Student-t)
    logic [31:0]        latched_p_q  = 32'h8000_0000;
    logic [31:0]        latched_a_q  = 32'd0;       // Latched min A (Uniform) or theta (Gamma)
    logic [31:0]        unif_mask_q  = 32'hFFFF_FFFF;
    logic [15:0]        geom_max_q   = 16'd1023;
    logic [31:0]        pois_sum_q   = 32'd0;       // Shared Q16.16 accumulator (Poisson, ChiSq, Gamma, Student-t)
    logic signed [19:0] t_num_q      = 20'sd0;      // Latched independent Z numerator for Student-t

    logic        out_valid_q  = 1'b0;
    logic [31:0] out_data_q   = 32'd0;
    logic [3:0]  out_mode_q   = `DIST_UNIFORM;

    logic out_can_load;
    assign out_can_load = !out_valid_q || out_ready;

    // 13. Pink (1/f) Noise — advances strictly on emitted Pink beats
    logic               pink_step_en;
    logic signed [31:0] pink_out;

    assign pink_step_en = enable && !flush && (state_q == ST_IDLE) && out_can_load && (dist_mode == `DIST_PINK);

    rng_dist_pink u_pink (
        .clk        (clk),
        .rst_n      (rst_n),
        .flush      (flush),
        .step_en    (pink_step_en),
        .z_unit_q16 (gauss_z_unit),
        .gain_q16   (param_a),
        .offset_q16 ($signed(param_b)),
        .pink_q16   (pink_out)
    );

    // Effective launch parameters
    logic [7:0]  n_eff;
    logic [6:0]  k64_eff;
    logic [31:0] lambda_eff;
    logic [15:0] geom_max_eff;

    assign n_eff        = (param_b[7:0] == 8'd0) ? 8'd1 : param_b[7:0];
    assign k64_eff      = (param_a[7:0] == 8'd0) ? 7'd1
                        : (param_a[7:0] > 8'd64) ? 7'd64 : param_a[6:0];
    assign lambda_eff   = (param_a > POIS_LAMBDA_MAX) ? POIS_LAMBDA_MAX : param_a;
    assign geom_max_eff = (param_b[15:0] == 16'd0) ? 16'd1023 : param_b[15:0];

    // Combinational next-step helpers for multi-cycle states
    logic        binom_hit_latched;
    logic [15:0] binom_acc_next;
    logic        binom_done_now;

    assign binom_hit_latched = (ca_rand32 < latched_p_q);
    assign binom_acc_next    = acc_cnt_q + {15'd0, binom_hit_latched};
    assign binom_done_now    = (iter_cnt_q + 8'd1 >= binom_n_q);

    logic [32:0] pois_sum_next_ext;
    logic        pois_done_now;
    logic [32:0] pois_init_ext;
    logic        pois_init_done;

    assign pois_sum_next_ext = {1'b0, pois_sum_q} + {12'd0, unit_exp_q16};
    assign pois_done_now     = (pois_sum_next_ext > {1'b0, latched_p_q}) || (acc_cnt_q >= POIS_COUNT_MAX);
    assign pois_init_ext     = {12'd0, unit_exp_q16};
    assign pois_init_done    = (lambda_eff == 32'd0) || (pois_init_ext > {1'b0, lambda_eff});

    logic        geom_hit_latched;
    logic        geom_done_now;
    assign geom_hit_latched  = (ca_rand32 < latched_p_q);
    assign geom_done_now     = geom_hit_latched || (acc_cnt_q >= geom_max_q);

    logic [31:0] unif_rej_cand;
    logic        unif_rej_done;
    assign unif_rej_cand = ca_rand32 & unif_mask_q;
    assign unif_rej_done = (unif_rej_cand < latched_p_q);

    // Chi-Square & Student-t sum-of-squares update
    logic [32:0] chisq_sum_next_ext;
    logic [31:0] chisq_sum_sat;
    logic        iter_done_now;

    assign chisq_sum_next_ext = {1'b0, pois_sum_q} + {8'd0, z_sq_q16};
    assign chisq_sum_sat      = chisq_sum_next_ext[32] ? 32'hFFFF_FFFF : chisq_sum_next_ext[31:0];
    assign iter_done_now      = (iter_cnt_q + 8'd1 >= binom_n_q);

    // Gamma sum-of-exponentials + theta scaling
    logic [32:0] gamma_sum_next_ext;
    logic [31:0] gamma_sum_sat;
    logic [63:0] gamma_prod;
    logic [64:0] gamma_rnd;
    logic [31:0] gamma_scaled_out;
    logic [63:0] gamma_init_prod;
    logic [64:0] gamma_init_rnd;
    logic [31:0] gamma_init_out;

    assign gamma_sum_next_ext = {1'b0, pois_sum_q} + {12'd0, unit_exp_q16};
    assign gamma_sum_sat      = gamma_sum_next_ext[32] ? 32'hFFFF_FFFF : gamma_sum_next_ext[31:0];
    assign gamma_prod         = gamma_sum_sat * latched_a_q;
    assign gamma_rnd          = {1'b0, gamma_prod} + 65'd32768;
    assign gamma_scaled_out   = (|gamma_rnd[64:48]) ? 32'hFFFF_FFFF : gamma_rnd[47:16];

    assign gamma_init_prod    = {11'd0, unit_exp_q16} * param_b;
    assign gamma_init_rnd     = {1'b0, gamma_init_prod} + 65'd32768;
    assign gamma_init_out     = (|gamma_init_rnd[64:48]) ? 32'hFFFF_FFFF : gamma_init_rnd[47:16];

    // Student-t finalizer: T = t_num_q * inv_sqrt(chisq_sum_sat * inv_k_q16(nu) >> 16) >> 16
    logic [16:0] t_inv_nu;
    logic [48:0] t_norm_prod;
    logic [49:0] t_norm_rnd;
    logic [31:0] t_chi2_over_nu;
    logic [31:0] t_inv_sqrt_q16;

    assign t_inv_nu       = inv_k_q16(binom_n_q[6:0]);
    assign t_norm_prod    = chisq_sum_sat * t_inv_nu;
    assign t_norm_rnd     = {1'b0, t_norm_prod} + 50'd32768;
    assign t_chi2_over_nu = (|t_norm_rnd[49:48]) ? 32'hFFFF_FFFF : t_norm_rnd[47:16];

    rng_inv_sqrt u_inv_sqrt (
        .x_q16        (t_chi2_over_nu),
        .inv_sqrt_q16 (t_inv_sqrt_q16)
    );

    logic        t_neg;
    logic [19:0] t_num_abs;
    logic [51:0] t_prod;
    logic [52:0] t_prod_rnd;
    logic [36:0] t_mag;
    logic signed [38:0] t_signed;
    logic signed [31:0] student_t_out;

    assign t_neg      = t_num_q[19];
    assign t_num_abs  = t_neg ? -t_num_q : t_num_q;
    assign t_prod     = t_num_abs * t_inv_sqrt_q16;
    assign t_prod_rnd = {1'b0, t_prod} + 53'd32768;
    assign t_mag      = t_prod_rnd[52:16];
    assign t_signed   = t_neg ? -$signed({2'b00, t_mag}) : $signed({2'b00, t_mag});

    localparam logic signed [38:0] S32_MAX = 39'sd2147483647;
    localparam logic signed [38:0] S32_MIN = -39'sd2147483648;

    always @(*) begin
        if (t_signed > S32_MAX) begin
            student_t_out = 32'sh7FFF_FFFF;
        end else if (t_signed < S32_MIN) begin
            student_t_out = 32'sh8000_0000;
        end else begin
            student_t_out = t_signed[31:0];
        end
    end

    // CA step gating (exact backpressure invariance across all 14 distributions)
    always @(*) begin
        ca_step_en = 1'b0;
        if (enable && !flush) begin
            case (state_q)
                ST_IDLE:      if (out_can_load)                 ca_step_en = 1'b1;
                ST_BINOM:     if (!binom_done_now || out_can_load) ca_step_en = 1'b1;
                ST_POISSON:   if (!pois_done_now  || out_can_load) ca_step_en = 1'b1;
                ST_GEOM:      if (!geom_done_now  || out_can_load) ca_step_en = 1'b1;
                ST_UNIF_REJ:  if (!unif_rej_done  || out_can_load) ca_step_en = 1'b1;
                ST_CHISQ:     if (!iter_done_now  || out_can_load) ca_step_en = 1'b1;
                ST_GAMMA:     if (!iter_done_now  || out_can_load) ca_step_en = 1'b1;
                ST_STUDENT_T: if (!iter_done_now  || out_can_load) ca_step_en = 1'b1;
                default: ca_step_en = 1'b0;
            endcase
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_q     <= ST_IDLE;
            acc_cnt_q   <= 16'd0;
            iter_cnt_q  <= 8'd0;
            binom_n_q   <= 8'd16;
            latched_p_q <= 32'h8000_0000;
            latched_a_q <= 32'd0;
            unif_mask_q <= 32'hFFFF_FFFF;
            geom_max_q  <= 16'd1023;
            pois_sum_q  <= 32'd0;
            t_num_q     <= 20'sd0;
            out_valid_q <= 1'b0;
            out_data_q  <= 32'd0;
            out_mode_q  <= `DIST_UNIFORM;
        end else begin
            if (out_valid_q && out_ready) begin
                out_valid_q <= 1'b0;
            end

            if (flush) begin
                state_q    <= ST_IDLE;
                acc_cnt_q  <= 16'd0;
                iter_cnt_q <= 8'd0;
                pois_sum_q <= 32'd0;
            end else if (enable) begin
                case (state_q)
                    ST_IDLE: begin
                        if (out_can_load) begin
                            case (dist_mode)
                                `DIST_UNIFORM: begin
                                    if (unif_accept_now) begin
                                        out_valid_q <= 1'b1;
                                        out_data_q  <= unif_out;
                                        out_mode_q  <= `DIST_UNIFORM;
                                    end else begin
                                        state_q     <= ST_UNIF_REJ;
                                        latched_a_q <= param_a;
                                        latched_p_q <= param_b;
                                        unif_mask_q <= unif_mask;
                                    end
                                end
                                `DIST_GAUSSIAN: begin
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= gauss_out;
                                    out_mode_q  <= `DIST_GAUSSIAN;
                                end
                                `DIST_EXPONENTIAL: begin
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= exp_out;
                                    out_mode_q  <= `DIST_EXPONENTIAL;
                                end
                                `DIST_BERNOULLI: begin
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= bern_out;
                                    out_mode_q  <= `DIST_BERNOULLI;
                                end
                                `DIST_LAPLACE: begin
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= laplace_out;
                                    out_mode_q  <= `DIST_LAPLACE;
                                end
                                `DIST_RAYLEIGH: begin
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= rayleigh_out;
                                    out_mode_q  <= `DIST_RAYLEIGH;
                                end
                                `DIST_CAUCHY: begin
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= cauchy_out;
                                    out_mode_q  <= `DIST_CAUCHY;
                                end
                                `DIST_PINK: begin
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= pink_out;
                                    out_mode_q  <= `DIST_PINK;
                                end
                                `DIST_BINOMIAL: begin
                                    if (n_eff == 8'd1) begin
                                        out_valid_q <= 1'b1;
                                        out_data_q  <= bern_out;
                                        out_mode_q  <= `DIST_BINOMIAL;
                                    end else begin
                                        state_q     <= ST_BINOM;
                                        acc_cnt_q   <= {15'd0, bern_hit};
                                        iter_cnt_q  <= 8'd1;
                                        binom_n_q   <= n_eff;
                                        latched_p_q <= param_a;
                                    end
                                end
                                `DIST_POISSON: begin
                                    if (pois_init_done) begin
                                        out_valid_q <= 1'b1;
                                        out_data_q  <= 32'd0;
                                        out_mode_q  <= `DIST_POISSON;
                                    end else begin
                                        state_q     <= ST_POISSON;
                                        pois_sum_q  <= {11'd0, unit_exp_q16};
                                        acc_cnt_q   <= 16'd1;
                                        latched_p_q <= lambda_eff;
                                    end
                                end
                                `DIST_GEOMETRIC: begin
                                    if (bern_hit || (geom_max_eff == 16'd0)) begin
                                        out_valid_q <= 1'b1;
                                        out_data_q  <= 32'd0;
                                        out_mode_q  <= `DIST_GEOMETRIC;
                                    end else begin
                                        state_q     <= ST_GEOM;
                                        acc_cnt_q   <= 16'd1;
                                        latched_p_q <= param_a;
                                        geom_max_q  <= geom_max_eff;
                                    end
                                end
                                `DIST_CHISQ: begin
                                    if (k64_eff == 7'd1) begin
                                        out_valid_q <= 1'b1;
                                        out_data_q  <= {7'd0, z_sq_q16};
                                        out_mode_q  <= `DIST_CHISQ;
                                    end else begin
                                        state_q    <= ST_CHISQ;
                                        pois_sum_q <= {7'd0, z_sq_q16};
                                        iter_cnt_q <= 8'd1;
                                        binom_n_q  <= {1'b0, k64_eff};
                                    end
                                end
                                `DIST_GAMMA: begin
                                    if (k64_eff == 7'd1) begin
                                        out_valid_q <= 1'b1;
                                        out_data_q  <= gamma_init_out;
                                        out_mode_q  <= `DIST_GAMMA;
                                    end else begin
                                        state_q     <= ST_GAMMA;
                                        pois_sum_q  <= {11'd0, unit_exp_q16};
                                        iter_cnt_q  <= 8'd1;
                                        binom_n_q   <= {1'b0, k64_eff};
                                        latched_a_q <= param_b;
                                    end
                                end
                                `DIST_STUDENT_T: begin
                                    // Cycle 0 latches independent Z numerator; next nu cycles sum Z_i^2
                                    state_q    <= ST_STUDENT_T;
                                    t_num_q    <= gauss_z_unit;
                                    pois_sum_q <= 32'd0;
                                    iter_cnt_q <= 8'd0;
                                    binom_n_q  <= {1'b0, k64_eff};
                                end
                                default: begin
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= unif_out;
                                    out_mode_q  <= `DIST_UNIFORM;
                                end
                            endcase
                        end
                    end

                    ST_BINOM: begin
                        if (binom_done_now) begin
                            if (out_can_load) begin
                                out_valid_q <= 1'b1;
                                out_data_q  <= {16'd0, binom_acc_next};
                                out_mode_q  <= `DIST_BINOMIAL;
                                state_q     <= ST_IDLE;
                                acc_cnt_q   <= 16'd0;
                                iter_cnt_q  <= 8'd0;
                            end
                        end else begin
                            acc_cnt_q  <= binom_acc_next;
                            iter_cnt_q <= iter_cnt_q + 8'd1;
                        end
                    end

                    ST_POISSON: begin
                        if (pois_done_now) begin
                            if (out_can_load) begin
                                out_valid_q <= 1'b1;
                                out_data_q  <= {16'd0, acc_cnt_q};
                                out_mode_q  <= `DIST_POISSON;
                                state_q     <= ST_IDLE;
                                acc_cnt_q   <= 16'd0;
                                pois_sum_q  <= 32'd0;
                            end
                        end else begin
                            pois_sum_q <= pois_sum_next_ext[31:0];
                            acc_cnt_q  <= acc_cnt_q + 16'd1;
                        end
                    end

                    ST_GEOM: begin
                        if (geom_done_now) begin
                            if (out_can_load) begin
                                out_valid_q <= 1'b1;
                                out_data_q  <= {16'd0, acc_cnt_q};
                                out_mode_q  <= `DIST_GEOMETRIC;
                                state_q     <= ST_IDLE;
                                acc_cnt_q   <= 16'd0;
                            end
                        end else begin
                            acc_cnt_q <= acc_cnt_q + 16'd1;
                        end
                    end

                    ST_UNIF_REJ: begin
                        if (unif_rej_done) begin
                            if (out_can_load) begin
                                out_valid_q <= 1'b1;
                                out_data_q  <= latched_a_q + unif_rej_cand;
                                out_mode_q  <= `DIST_UNIFORM;
                                state_q     <= ST_IDLE;
                            end
                        end
                    end

                    ST_CHISQ: begin
                        if (iter_done_now) begin
                            if (out_can_load) begin
                                out_valid_q <= 1'b1;
                                out_data_q  <= chisq_sum_sat;
                                out_mode_q  <= `DIST_CHISQ;
                                state_q     <= ST_IDLE;
                                pois_sum_q  <= 32'd0;
                                iter_cnt_q  <= 8'd0;
                            end
                        end else begin
                            pois_sum_q <= chisq_sum_sat;
                            iter_cnt_q <= iter_cnt_q + 8'd1;
                        end
                    end

                    ST_GAMMA: begin
                        if (iter_done_now) begin
                            if (out_can_load) begin
                                out_valid_q <= 1'b1;
                                out_data_q  <= gamma_scaled_out;
                                out_mode_q  <= `DIST_GAMMA;
                                state_q     <= ST_IDLE;
                                pois_sum_q  <= 32'd0;
                                iter_cnt_q  <= 8'd0;
                            end
                        end else begin
                            pois_sum_q <= gamma_sum_sat;
                            iter_cnt_q <= iter_cnt_q + 8'd1;
                        end
                    end

                    ST_STUDENT_T: begin
                        if (iter_done_now) begin
                            if (out_can_load) begin
                                out_valid_q <= 1'b1;
                                out_data_q  <= student_t_out;
                                out_mode_q  <= `DIST_STUDENT_T;
                                state_q     <= ST_IDLE;
                                pois_sum_q  <= 32'd0;
                                iter_cnt_q  <= 8'd0;
                            end
                        end else begin
                            pois_sum_q <= chisq_sum_sat;
                            iter_cnt_q <= iter_cnt_q + 8'd1;
                        end
                    end

                    default: begin
                        state_q <= ST_IDLE;
                    end
                endcase
            end
        end
    end

    assign out_valid = out_valid_q;
    assign out_data  = out_data_q;
    assign out_mode  = out_mode_q;
    assign busy      = (state_q != ST_IDLE);

endmodule
