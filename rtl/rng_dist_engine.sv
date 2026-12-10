// ============================================================================
// rng_dist_engine.sv — Unified 8-Distribution Hardware Random Variate Engine
// ============================================================================
// Iteration 1 Enhancement:
//   - Replaced multiply-high ranged Uniform with exact zero-bias CLZ bitmask
//     rejection sampling (u & mask < span): eliminates ALL modulo/scaling bias
//     for arbitrary spans up to 2^32 - 1 AND removes a 32x32 DSP multiplier!
// ============================================================================
`timescale 1ns/1ps
`include "rng_defs.svh"

module rng_dist_engine (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        enable,
    input  logic        flush,
    input  logic [2:0]  dist_mode,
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
    output logic [2:0]  out_mode,
    output logic        busy
);
    // ------------------------------------------------------------------------
    // 0. Exact Zero-Bias Ranged Uniform (CLZ Bitmask Rejection, Zero Multiplier)
    //    For span B >= 2: mask = (2^ceil(log2(B))) - 1 = 32'hFFFF_FFFF >> clz32(B - 1)
    //    Accept cand = ca_rand32 & mask iff cand < B (acceptance prob > 0.5 always)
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
    // 1. Gaussian AWGN (N(mu, sigma^2), S16.16)
    // ------------------------------------------------------------------------
    logic signed [19:0] gauss_z_unused;
    logic signed [31:0] gauss_out;

    rng_dist_gaussian u_gauss (
        .u_in       (ca_rand32),
        .mu_q16     ($signed(param_a)),
        .sigma_q16  (param_b),
        .z_unit_q16 (gauss_z_unused),
        .gauss_q16  (gauss_out)
    );

    // ------------------------------------------------------------------------
    // 2 & 7 (and shared with 5). Exponential -ln(U) & Laplace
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

    // ------------------------------------------------------------------------
    // 3. Bernoulli(p)
    // ------------------------------------------------------------------------
    logic        bern_hit;
    logic [31:0] bern_out;
    assign bern_hit = (ca_rand32 < param_a);
    assign bern_out = {31'd0, bern_hit};

    // ------------------------------------------------------------------------
    // Multi-cycle FSM for Binomial, Poisson, Geometric & Ranged Uniform Rejection
    // ------------------------------------------------------------------------
    localparam logic [2:0] ST_IDLE     = 3'd0;
    localparam logic [2:0] ST_BINOM    = 3'd1;
    localparam logic [2:0] ST_POISSON  = 3'd2;
    localparam logic [2:0] ST_GEOM     = 3'd3;
    localparam logic [2:0] ST_UNIF_REJ = 3'd4;

    localparam logic [31:0] POIS_LAMBDA_MAX = 32'h0040_0000;
    localparam logic [15:0] POIS_COUNT_MAX  = 16'd255;

    logic [2:0]  state_q      = ST_IDLE;
    logic [15:0] acc_cnt_q    = 16'd0;
    logic [7:0]  iter_cnt_q   = 8'd0;
    logic [7:0]  binom_n_q    = 8'd16;
    logic [31:0] latched_p_q  = 32'h8000_0000; // Latched p, lambda, or ranged-uniform span B
    logic [31:0] latched_a_q  = 32'd0;         // Latched ranged-uniform min A
    logic [31:0] unif_mask_q  = 32'hFFFF_FFFF; // Latched power-of-two rejection mask
    logic [15:0] geom_max_q   = 16'd1023;
    logic [31:0] pois_sum_q   = 32'd0;

    logic        out_valid_q  = 1'b0;
    logic [31:0] out_data_q   = 32'd0;
    logic [2:0]  out_mode_q   = `DIST_UNIFORM;

    logic [7:0]  n_eff;
    logic [31:0] lambda_eff;
    logic [15:0] geom_max_eff;

    assign n_eff        = (param_b[7:0] == 8'd0) ? 8'd1 : param_b[7:0];
    assign lambda_eff   = (param_a > POIS_LAMBDA_MAX) ? POIS_LAMBDA_MAX : param_a;
    assign geom_max_eff = (param_b[15:0] == 16'd0) ? 16'd1023 : param_b[15:0];

    logic out_can_load;
    assign out_can_load = !out_valid_q || out_ready;

    // Combinational next-step decisions for multi-cycle states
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

    always @(*) begin
        ca_step_en = 1'b0;
        if (enable && !flush) begin
            case (state_q)
                ST_IDLE: begin
                    if (out_can_load) begin
                        ca_step_en = 1'b1;
                    end
                end
                ST_BINOM: begin
                    if (!binom_done_now || out_can_load) begin
                        ca_step_en = 1'b1;
                    end
                end
                ST_POISSON: begin
                    if (!pois_done_now || out_can_load) begin
                        ca_step_en = 1'b1;
                    end
                end
                ST_GEOM: begin
                    if (!geom_done_now || out_can_load) begin
                        ca_step_en = 1'b1;
                    end
                end
                ST_UNIF_REJ: begin
                    if (!unif_rej_done || out_can_load) begin
                        ca_step_en = 1'b1;
                    end
                end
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
