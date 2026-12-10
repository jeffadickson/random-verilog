// ============================================================================
// rng_defs.svh — Shared Constants, Distribution Modes & AXI4-Lite Register Map
// ============================================================================
`ifndef RNG_DEFS_SVH
`define RNG_DEFS_SVH

// Distribution Mode Encodings (DIST_MODE[2:0] and m_axis_tuser[2:0])
`define DIST_UNIFORM     3'd0
`define DIST_GAUSSIAN    3'd1
`define DIST_EXPONENTIAL 3'd2
`define DIST_BERNOULLI   3'd3
`define DIST_BINOMIAL    3'd4
`define DIST_POISSON     3'd5
`define DIST_GEOMETRIC   3'd6
`define DIST_LAPLACE     3'd7

// Verified Maximal-Length Rule 90/150 LHCA Primitive Masks (Period = 2^N - 1)
// Balanced 64-bit mask (30 Rule-150 cells, charpoly = 0x102777DAF575A5FDD, primitive over GF(2))
`define CA64_MASK_BALANCED 64'h4797_B2C9_5720_7246
// Minimal-cost weight-2 64-bit mask (2 Rule-150 cells, charpoly = 0x103F300F3000000F3)
`define CA64_MASK_MINCOST  64'h0000_0000_0000_0014
// Minimal-cost weight-2 32-bit mask (charpoly = 0x139818007)
`define CA32_MASK_MINCOST  32'h0000_4001
// Minimal-cost weight-2 16-bit mask (charpoly = 0x13707, exhaustively verified period 65535)
`define CA16_MASK_MINCOST  16'h4001

// Default Non-Zero 64-bit Seed
`define CA64_DEFAULT_SEED  64'hCAFE_BABE_DEAD_BEEF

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

`define RNG_IP_VERSION   16'h0100

// AXI4-Lite Response Codes
`define AXI_RESP_OKAY    2'b00
`define AXI_RESP_SLVERR  2'b10

`endif
