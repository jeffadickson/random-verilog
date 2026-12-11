// ============================================================================
// rng_defs.svh — Shared Constants, 14 Distribution Modes & AXI4-Lite Reg Map
// ============================================================================
`ifndef RNG_DEFS_SVH
`define RNG_DEFS_SVH

// Distribution Mode Encodings (DIST_MODE[3:0] and m_axis_tuser[3:0])
`define DIST_UNIFORM     4'd0  // Raw U32 or zero-bias ranged [PARAM_A, PARAM_A + PARAM_B)
`define DIST_GAUSSIAN    4'd1  // AWGN N(mu, sigma^2), S16.16
`define DIST_EXPONENTIAL 4'd2  // Exp(lambda), mean = 1/lambda = PARAM_A, U16.16
`define DIST_BERNOULLI   4'd3  // Bernoulli(p), p = PARAM_A (Q0.32), {0, 1}
`define DIST_BINOMIAL    4'd4  // Binomial(n, p), p = PARAM_A (Q0.32), n = PARAM_B[7:0]
`define DIST_POISSON     4'd5  // Poisson(lambda), lambda = PARAM_A (U16.16)
`define DIST_GEOMETRIC   4'd6  // Geometric(p), p = PARAM_A (Q0.32), max_k = PARAM_B[15:0]
`define DIST_LAPLACE     4'd7  // Laplace(mu, b), mu = PARAM_A (S16.16), b = PARAM_B (U16.16)
`define DIST_RAYLEIGH    4'd8  // Rayleigh(sigma), sigma = PARAM_A (U16.16), U16.16
`define DIST_CHISQ       4'd9  // Chi-Square(k), k = PARAM_A[7:0] (1..64), U16.16
`define DIST_GAMMA       4'd10 // Gamma/Erlang(k, theta), k = PARAM_A[7:0] (1..64), theta = PARAM_B (U16.16)
`define DIST_CAUCHY      4'd11 // Cauchy(x0, gamma), x0 = PARAM_A (S16.16), gamma = PARAM_B (U16.16), S16.16
`define DIST_STUDENT_T   4'd12 // Student-t(nu), nu = PARAM_A[7:0] (1..64), S16.16
`define DIST_PINK        4'd13 // Voss-McCartney 8-octave Pink (1/f) noise, gain=PARAM_A, off=PARAM_B, S16.16

// Verified Maximal-Length Rule 90/150 LHCA Primitive Masks (Period = 2^N - 1)
// Balanced 64-bit mask for Channel I (30 Rule-150 cells, charpoly = 0x102777DAF575A5FDD, primitive over GF(2))
`define CA64_MASK_BALANCED   64'h4797_B2C9_5720_7246
// Independent balanced 64-bit mask for Channel Q (34 Rule-150 cells, charpoly = 0x115C6C5D5F18163D5, primitive over GF(2))
`define CA64_MASK_BALANCED_Q 64'hA1F3_AB06_B5FB_045D
// Minimal-cost weight-2 64-bit mask (2 Rule-150 cells, charpoly = 0x103F300F3000000F3)
`define CA64_MASK_MINCOST    64'h0000_0000_0000_0014
// Minimal-cost weight-2 32-bit mask (charpoly = 0x139818007)
`define CA32_MASK_MINCOST    32'h0000_4001
// Minimal-cost weight-2 16-bit mask (charpoly = 0x13707, exhaustively verified period 65535)
`define CA16_MASK_MINCOST    16'h4001

// Default Non-Zero 64-bit Seeds (I and Q channels)
`define CA64_DEFAULT_SEED    64'hCAFE_BABE_DEAD_BEEF
`define CA64_DEFAULT_SEED_Q  64'h9E37_79B9_7F4A_7C15

// AXI4-Lite Register Byte Offsets (32-bit aligned, 0x00 .. 0x2C)
`define REG_CTRL         8'h00
`define REG_STATUS       8'h04
`define REG_DIST_MODE    8'h08
`define REG_SEED_LO      8'h0C
`define REG_SEED_HI      8'h10
`define REG_PARAM_A      8'h14
`define REG_PARAM_B      8'h18
`define REG_FRAME_LEN    8'h1C
`define REG_SAMPLE_DATA  8'h20
`define REG_RAW_CA_LO    8'h24
`define REG_RAW_CA_HI    8'h28
`define REG_SAMPLE_COUNT 8'h2C

`define RNG_IP_VERSION   16'h0200

// AXI4-Lite Response Codes
`define AXI_RESP_OKAY    2'b00
`define AXI_RESP_SLVERR  2'b10

`endif
