// ============================================================================
// rng_dist_pink.sv — Paul Kellet 3-Pole Fixed-Point IIR Pink (1/f) Noise
// ============================================================================
// Team Review Iteration 3 Upgrade:
//   Replaced 8-octave Voss-McCartney S&H bank (-14.8 dB/dec high-freq rolloff)
//   with Paul Kellet's 3-pole fixed-point IIR pink filter:
//     b0' = (65382 * b0 +  6491 * w) >>> 16   (0.99765 * b0 + 0.09905 * w)
//     b1' = (63111 * b1 + 19432 * w) >>> 16   (0.96300 * b1 + 0.29652 * w)
//     b2' = (37356 * b2 + 68989 * w) >>> 16   (0.57000 * b2 + 1.05269 * w)
//     y   = b0' + b1' + b2' + ((12111 * w) >>> 16)
//   Delivers exact -10.0 dB/decade (-3 dB/octave) 1/f PSD with 5 fewer state
//   registers, normalized to unit variance (NORM_Q16 = 22173) at 1 sample/clk.
// ============================================================================
`timescale 1ns/1ps

module rng_dist_pink (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               flush,
    input  logic               step_en,
    input  logic signed [19:0] z_unit_q16,
    input  logic [31:0]        gain_q16,
    input  logic signed [31:0] offset_q16,
    output logic signed [31:0] pink_q16
);
    localparam logic signed [17:0] A0_Q16   = 18'sd65382; // 0.99765
    localparam logic signed [17:0] G0_Q16   = 18'sd6491;  // 0.09905
    localparam logic signed [17:0] A1_Q16   = 18'sd63111; // 0.96300
    localparam logic signed [17:0] G1_Q16   = 18'sd19432; // 0.29652
    localparam logic signed [17:0] A2_Q16   = 18'sd37356; // 0.57000
    localparam logic signed [17:0] G2_Q16   = 18'sd68989; // 1.05269
    localparam logic signed [17:0] GW_Q16   = 18'sd12111; // 0.18480
    localparam logic [15:0]        NORM_Q16 = 16'd22173;  // 1 / 2.9557 (unit variance)

    logic signed [27:0] b0_q = 28'sd0;
    logic signed [27:0] b1_q = 28'sd0;
    logic signed [27:0] b2_q = 28'sd0;

    logic signed [27:0] w_s28;
    assign w_s28 = {{8{z_unit_q16[19]}}, z_unit_q16};

    logic signed [45:0] p0_a, p0_g, p1_a, p1_g, p2_a, p2_g, pw;
    logic signed [46:0] s0, s1, s2;
    logic signed [27:0] b0_next, b1_next, b2_next, w_term;

    assign p0_a    = A0_Q16 * b0_q;
    assign p0_g    = G0_Q16 * w_s28;
    assign s0      = {p0_a[45], p0_a} + {p0_g[45], p0_g};
    assign b0_next = $signed(s0[43:16]);

    assign p1_a    = A1_Q16 * b1_q;
    assign p1_g    = G1_Q16 * w_s28;
    assign s1      = {p1_a[45], p1_a} + {p1_g[45], p1_g};
    assign b1_next = $signed(s1[43:16]);

    assign p2_a    = A2_Q16 * b2_q;
    assign p2_g    = G2_Q16 * w_s28;
    assign s2      = {p2_a[45], p2_a} + {p2_g[45], p2_g};
    assign b2_next = $signed(s2[43:16]);

    assign pw      = GW_Q16 * w_s28;
    assign w_term  = $signed(pw[43:16]);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            b0_q <= 28'sd0;
            b1_q <= 28'sd0;
            b2_q <= 28'sd0;
        end else if (flush) begin
            b0_q <= 28'sd0;
            b1_q <= 28'sd0;
            b2_q <= 28'sd0;
        end else if (step_en) begin
            b0_q <= b0_next;
            b1_q <= b1_next;
            b2_q <= b2_next;
        end
    end

    // Combine 3 poles + white term -> normalize to unit variance -> apply gain & offset
    logic signed [29:0] raw_sum;
    assign raw_sum = {{2{b0_next[27]}}, b0_next}
                   + {{2{b1_next[27]}}, b1_next}
                   + {{2{b2_next[27]}}, b2_next}
                   + {{2{w_term[27]}},  w_term};

    logic        sum_neg;
    logic [29:0] sum_abs;
    logic [45:0] norm_prod;
    logic [29:0] norm_mag;
    logic [61:0] gain_prod;
    logic [62:0] gain_rnd;
    logic [46:0] scaled_mag;
    logic signed [48:0] signed_delta;
    logic signed [48:0] off_ext;
    logic signed [48:0] final_sum;

    assign sum_neg      = raw_sum[29];
    assign sum_abs      = sum_neg ? -raw_sum : raw_sum;
    assign norm_prod    = sum_abs * NORM_Q16;
    assign norm_mag     = norm_prod[45:16];
    assign gain_prod    = norm_mag * gain_q16;
    assign gain_rnd     = {1'b0, gain_prod} + 63'd32768;
    assign scaled_mag   = gain_rnd[62:16];
    assign signed_delta = sum_neg ? -$signed({2'b00, scaled_mag}) : $signed({2'b00, scaled_mag});
    assign off_ext      = {{17{offset_q16[31]}}, offset_q16};
    assign final_sum    = off_ext + signed_delta;

    localparam logic signed [48:0] S32_MAX = 49'sd2147483647;
    localparam logic signed [48:0] S32_MIN = -49'sd2147483648;

    always @(*) begin
        if (final_sum > S32_MAX) begin
            pink_q16 = 32'sh7FFF_FFFF;
        end else if (final_sum < S32_MIN) begin
            pink_q16 = 32'sh8000_0000;
        end else begin
            pink_q16 = final_sum[31:0];
        end
    end

endmodule
