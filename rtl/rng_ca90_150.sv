// ============================================================================
// rng_ca90_150.sv — Maximal-Length Rule 90 / Rule 150 Cellular Automaton PRNG
// ============================================================================
// Implements a 1-D null-boundary Linear Hybrid Cellular Automaton (LHCA):
//   Cell i with RULE_MASK[i] == 0 (Rule 90):  s'[i] = s[i-1] ^ s[i+1]
//   Cell i with RULE_MASK[i] == 1 (Rule 150): s'[i] = s[i-1] ^ s[i] ^ s[i+1]
//
// Default configuration (WIDTH=64, RULE_MASK=64'h4797_B2C9_5720_7246):
//   - Characteristic polynomial 0x102777DAF575A5FDD is proved primitive over GF(2)
//   - Exact maximal period: 2^64 - 1 = 18,446,744,073,709,551,615
//   - Leapfrog stepping (LEAP_STEPS = 4): gcd(4, 2^64 - 1) = 1 preserves exact
//     maximal period while breaking adjacent-cell lag-1 spatial shift patterns
//   - Optional multiplier-free ARX site-spaced output whitener (whiten_en = 1)
//   - Zero-state lockup protection: reset and zero-seed writes clamp to non-zero
//     DEFAULT_SEED, preserving the formal invariant (state_out != 0) forever.
// ============================================================================
`timescale 1ns/1ps

module rng_ca90_150 #(
    parameter int              WIDTH        = 64,
    parameter logic [WIDTH-1:0] RULE_MASK   = 64'h4797_B2C9_5720_7246,
    parameter logic [WIDTH-1:0] DEFAULT_SEED = 64'hCAFE_BABE_DEAD_BEEF,
    parameter int              LEAP_STEPS   = 4
) (
    input  logic             clk,
    input  logic             rst_n,
    input  logic             step_en,
    input  logic             seed_load,
    input  logic [WIDTH-1:0] seed_in,
    input  logic             whiten_en,
    input  logic             single_step_mode,
    output logic [WIDTH-1:0] state_out,
    output logic [31:0]      rand32_out,
    output logic             sign_bit_out,
    output logic             zero_seed_clamped
);
    // Single-step Rule 90/150 null-boundary transition:
    //   s_next = (s << 1) ^ (s >> 1) ^ (s & RULE_MASK)
    function automatic logic [WIDTH-1:0] ca_step_once(input logic [WIDTH-1:0] s);
        ca_step_once = ({s[WIDTH-2:0], 1'b0}) ^ ({1'b0, s[WIDTH-1:1]}) ^ (s & RULE_MASK);
    endfunction

    function automatic logic [WIDTH-1:0] ca_step_leap(input logic [WIDTH-1:0] s);
        logic [WIDTH-1:0] tmp;
        int k;
        begin
            tmp = s;
            for (k = 0; k < LEAP_STEPS; k = k + 1) begin
                tmp = ca_step_once(tmp);
            end
            ca_step_leap = tmp;
        end
    endfunction

    function automatic logic [31:0] rotr32(input logic [31:0] v, input logic [4:0] r);
        logic [63:0] dbl;
        begin
            dbl = {v, v} >> r;
            rotr32 = dbl[31:0];
        end
    endfunction

    // Non-zero safe fallback seed
    localparam logic [WIDTH-1:0] SAFE_SEED = (DEFAULT_SEED != {WIDTH{1'b0}}) ? DEFAULT_SEED : {{(WIDTH-1){1'b0}}, 1'b1};

    logic [WIDTH-1:0] state_q = SAFE_SEED;
    logic [WIDTH-1:0] state_step_1;
    logic [WIDTH-1:0] state_step_leap;
    logic [WIDTH-1:0] state_next;
    logic             zero_clamped_q = 1'b0;

    assign state_step_1    = ca_step_once(state_q);
    assign state_step_leap = ca_step_leap(state_q);
    assign state_next      = single_step_mode ? state_step_1 : state_step_leap;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_q        <= SAFE_SEED;
            zero_clamped_q <= 1'b0;
        end else if (seed_load) begin
            if (seed_in == {WIDTH{1'b0}}) begin
                state_q        <= SAFE_SEED;
                zero_clamped_q <= 1'b1;
            end else begin
                state_q        <= seed_in;
                zero_clamped_q <= 1'b0;
            end
        end else if (step_en) begin
            state_q <= state_next;
        end
    end

    assign state_out         = state_q;
    assign zero_seed_clamped = zero_clamped_q;

    // Site-spaced extraction (interleaved even/odd lattice cells for WIDTH == 64;
    // gracefully adapts to smaller WIDTHs when parameterized for formal/unit tests)
    logic [31:0] even32;
    logic [31:0] odd32;

    genvar gi;
    generate
        if (WIDTH >= 64) begin : gen_site64
            for (gi = 0; gi < 32; gi = gi + 1) begin : gen_bits
                assign even32[gi] = state_q[2*gi];
                assign odd32[gi]  = state_q[2*gi + 1];
            end
        end else if (WIDTH >= 32) begin : gen_site32
            assign even32 = state_q[31:0];
            assign odd32  = {state_q[15:0], state_q[31:16]};
        end else begin : gen_site_narrow
            assign even32 = {{(32-WIDTH){1'b0}}, state_q};
            assign odd32  = {{(32-WIDTH){1'b0}}, ~state_q};
        end
    endgenerate

    // Multiplier-free ARX non-linear output whitener
    logic [4:0]  rot1;
    logic [4:0]  rot2;
    logic [31:0] arx_a;
    logic [31:0] arx_out;
    logic [31:0] raw_lo32;

    assign rot1    = odd32[31:27] ^ odd32[4:0];
    assign rot2    = even32[31:27] ^ even32[4:0];
    assign arx_a   = rotr32(even32, rot1) + odd32;
    assign arx_out = rotr32(arx_a ^ {16'd0, arx_a[31:16]}, rot2);

    generate
        if (WIDTH >= 32) begin : gen_raw32
            assign raw_lo32 = state_q[31:0];
        end else begin : gen_raw_narrow
            assign raw_lo32 = {{(32-WIDTH){1'b0}}, state_q};
        end
    endgenerate

    // Output selection:
    //   whiten_en == 1                     -> ARX-whitened site-spaced output (highest quality)
    //   whiten_en == 0 && single_step_mode -> Raw contiguous state_q[31:0] (classic 1-step CA)
    //   whiten_en == 0 && !single_step     -> Raw site-spaced even cells (4-step leapfrog CA)
    assign rand32_out   = whiten_en ? arx_out : (single_step_mode ? raw_lo32 : even32);
    assign sign_bit_out = whiten_en ? arx_out[31] : odd32[0];

endmodule
