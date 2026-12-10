// ============================================================================
// rng_dist_engine.sv — Unified 8-Distribution Hardware Random Variate Engine
// ============================================================================
// Generates random variates from a 32-bit uniform CA-90/150 stream across
// 8 canonical probability distributions with strict valid/ready handshaking:
//   0: Uniform     (U32 full-range or unbiased ranged [PARAM_A, PARAM_A+PARAM_B))
//   1: Gaussian    (AWGN N(mu, sigma^2), S16.16 via 512-entry CLZ ICDF ROM)
//   2: Exponential (Exp(lambda), mean=1/lambda=PARAM_A, U16.16 via -ln(U) ROM)
//   3: Bernoulli   (Bernoulli(p), p=PARAM_A Q0.32, output in {0, 1})
//   4: Binomial    (Binomial(n, p), p=PARAM_A Q0.32, n=PARAM_B[7:0] in 1..255)
//   5: Poisson     (Poisson(lambda), lambda=PARAM_A U16.16, Knuth/renewal sum)
//   6: Geometric   (Geometric(p), p=PARAM_A Q0.32, failures before 1st success)
//   7: Laplace     (Laplace(mu, b), mu=PARAM_A S16.16, b=PARAM_B U16.16)
//
// Backpressure invariance:
//   When out_valid && !out_ready, the output register and internal FSM stall
//   together with ca_step_en = 0, guaranteeing both AMBA handshake stability
//   and bit-exact reproducibility independent of downstream backpressure.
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
    // Combinational single-cycle distribution datapaths
    // ------------------------------------------------------------------------

    // 0. Uniform (full 32-bit or Lemire-style multiply-high ranged [A, A+B))
    logic [63:0] unif_mul;
    logic [31:0] unif_ranged;
    logic [31:0] unif_out;

    assign unif_mul    = {32'd0, ca_rand32} * {32'd0, param_b};
    assign unif_ranged = param_a + unif_mul[63:32];
    assign unif_out    = (range_en && (param_b != 32'd0)) ? unif_ranged : ca_rand32;

    // 1. Gaussian AWGN (N(mu, sigma^2), S16.16)
    logic signed [19:0] gauss_z_unused;
    logic signed [31:0] gauss_out;

    rng_dist_gaussian u_gauss (
        .u_in       (ca_rand32),
        .mu_q16     ($signed(param_a)),
        .sigma_q16  (param_b),
        .z_unit_q16 (gauss_z_unused),
        .gauss_q16  (gauss_out)
    );

    // 2 & 7 (and shared with 5). Exponential -ln(U) & Laplace
    // In Laplace mode, use disjoint bit slices (u[30:0] magnitude, u[31] sign)
    // to guarantee exact sign/magnitude statistical independence.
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

    // 3. Bernoulli(p)
    logic        bern_hit;
    logic [31:0] bern_out;
    assign bern_hit = (ca_rand32 < param_a);
    assign bern_out = {31'd0, bern_hit};

    // ------------------------------------------------------------------------
    // Multi-cycle FSM for Binomial, Poisson, and Geometric distributions
    // ------------------------------------------------------------------------
    localparam logic [1:0] ST_IDLE    = 2'd0;
    localparam logic [1:0] ST_BINOM   = 2'd1;
    localparam logic [1:0] ST_POISSON = 2'd2;
    localparam logic [1:0] ST_GEOM    = 2'd3;

    // Cap Poisson lambda at 64.0 (U16.16 = 0x0040_0000) and count at 255
    localparam logic [31:0] POIS_LAMBDA_MAX = 32'h0040_0000;
    localparam logic [15:0] POIS_COUNT_MAX  = 16'd255;

    logic [1:0]  state_q     = ST_IDLE;
    logic [15:0] acc_cnt_q   = 16'd0;     // Success / arrival / failure accumulator
    logic [7:0]  iter_cnt_q  = 8'd0;      // Binomial trial index
    logic [7:0]  binom_n_q   = 8'd16;     // Latched trial count n (1..255)
    logic [31:0] latched_p_q = 32'h8000_0000; // Latched probability p or lambda
    logic [15:0] geom_max_q  = 16'd1023;  // Latched max geometric count
    logic [31:0] pois_sum_q  = 32'd0;     // Cumulative sum of Exp(1) inter-arrivals (U16.16)

    logic        out_valid_q = 1'b0;
    logic [31:0] out_data_q  = 32'd0;
    logic [2:0]  out_mode_q  = `DIST_UNIFORM;

    // Effective parameters for launching multi-cycle ops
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

    // Determine whether we consume a CA step on this cycle
    always @(*) begin
        ca_step_en = 1'b0;
        if (enable && !flush) begin
            case (state_q)
                ST_IDLE: begin
                    // Always consume 1 CA draw when starting/producing a sample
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
            geom_max_q  <= 16'd1023;
            pois_sum_q  <= 32'd0;
            out_valid_q <= 1'b0;
            out_data_q  <= 32'd0;
            out_mode_q  <= `DIST_UNIFORM;
        end else begin
            // Retire accepted output if not overwritten below
            if (out_valid_q && out_ready) begin
                out_valid_q <= 1'b0;
            end

            if (flush) begin
                // Flush cancels in-flight multi-cycle work, while strictly preserving
                // any stalled out_valid_q beat (AMBA handshake stability).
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
                                    out_valid_q <= 1'b1;
                                    out_data_q  <= unif_out;
                                    out_mode_q  <= `DIST_UNIFORM;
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
