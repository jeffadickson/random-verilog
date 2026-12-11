// ============================================================================
// rng_awgn_channel.sv — Inline AXI4-Stream + AXI4-Lite AWGN Channel Injector
// ============================================================================
// Real-time Additive White Gaussian Noise (AWGN) channel IP supporting:
//   - Real Baseband Mode (IQ_MODE = 0):
//       y[k] = sat_s32(s_axis_tdata + n_I[k])   (signed S16.16)
//   - Complex Circularly-Symmetric I/Q Mode (IQ_MODE = 1):
//       s_axis_tdata = {I_in[15:0], Q_in[15:0]} (signed 16-bit I & Q)
//       y_I[k] = sat_s16(I_in + round(n_I[k]))
//       y_Q[k] = sat_s16(Q_in + round(n_Q[k]))
//       Uses TWO independent 64-bit maximal-length Rule 90/150 CA cores with
//       distinct proved primitive characteristic polynomials over GF(2) and
//       two parallel 512-entry CLZ Inverse-CDF Gaussian engines -> 1.0 complex
//       I/Q sample/clock with zero I/Q cross-correlation!
//   - Clean Bit-Exact Bypass Mode (NOISE_EN = 0):
//       m_axis_tdata == s_axis_tdata (zero noise, zero distortion)
//   - Strict AMBA AXI4-Stream pass-through of TKEEP, TLAST, TUSER with full
//     backpressure invariance and saturation telemetry counters.
// ============================================================================
`timescale 1ns/1ps
`include "rng_defs.svh"

module rng_awgn_channel #(
    parameter int          ADDR_W         = 8,
    parameter int          USER_W         = 4,
    parameter logic [63:0] CA_MASK_I      = `CA64_MASK_BALANCED,
    parameter logic [63:0] CA_MASK_Q      = `CA64_MASK_BALANCED_Q,
    parameter logic [63:0] DEFAULT_SEED_I = `CA64_DEFAULT_SEED,
    parameter logic [63:0] DEFAULT_SEED_Q = `CA64_DEFAULT_SEED_Q,
    parameter int          LEAP_STEPS     = 4
) (
    input  logic              aclk,
    input  logic              aresetn,

    // AMBA AXI4-Lite Slave (Channel Configuration & Telemetry)
    input  logic [ADDR_W-1:0] s_axil_awaddr,
    input  logic              s_axil_awvalid,
    output logic              s_axil_awready,

    input  logic [31:0]       s_axil_wdata,
    input  logic [3:0]        s_axil_wstrb,
    input  logic              s_axil_wvalid,
    output logic              s_axil_wready,

    output logic [1:0]        s_axil_bresp,
    output logic              s_axil_bvalid,
    input  logic              s_axil_bready,

    input  logic [ADDR_W-1:0] s_axil_araddr,
    input  logic              s_axil_arvalid,
    output logic              s_axil_arready,

    output logic [31:0]       s_axil_rdata,
    output logic [1:0]        s_axil_rresp,
    output logic              s_axil_rvalid,
    input  logic              s_axil_rready,

    // AMBA AXI4-Stream Slave (Clean Input Signal Stream)
    input  logic [31:0]       s_axis_tdata,
    input  logic [3:0]        s_axis_tkeep,
    input  logic              s_axis_tvalid,
    output logic              s_axis_tready,
    input  logic              s_axis_tlast,
    input  logic [USER_W-1:0] s_axis_tuser,

    // AMBA AXI4-Stream Master (Noisy Output Signal Stream)
    output logic [31:0]       m_axis_tdata,
    output logic [3:0]        m_axis_tkeep,
    output logic              m_axis_tvalid,
    input  logic              m_axis_tready,
    output logic              m_axis_tlast,
    output logic [USER_W-1:0] m_axis_tuser
);
    // ------------------------------------------------------------------------
    // Register Map (0x00 .. 0x24)
    // ------------------------------------------------------------------------
    localparam logic [ADDR_W-1:0] LP_REG_CTRL       = 8'h00; // [0]NOISE_EN [1]IQ_MODE [2]WHITEN [3]RESEED(W1P) [4]SOFT_RST(W1P) [5]WARMUP_EN
    localparam logic [ADDR_W-1:0] LP_REG_STATUS     = 8'h04; // [0]WARMUP_BUSY [1]CA_I_NZ [2]CA_Q_NZ [3]ZERO_CLAMP [4]SAT_STICKY [31:16]VER
    localparam logic [ADDR_W-1:0] LP_REG_SEED_I_LO  = 8'h08;
    localparam logic [ADDR_W-1:0] LP_REG_SEED_I_HI  = 8'h0C;
    localparam logic [ADDR_W-1:0] LP_REG_SEED_Q_LO  = 8'h10;
    localparam logic [ADDR_W-1:0] LP_REG_SEED_Q_HI  = 8'h14;
    localparam logic [ADDR_W-1:0] LP_REG_MU_Q16     = 8'h18; // Signed S16.16 DC mean offset
    localparam logic [ADDR_W-1:0] LP_REG_SIGMA_Q16  = 8'h1C; // Unsigned U16.16 noise std dev
    localparam logic [ADDR_W-1:0] LP_REG_BEAT_COUNT = 8'h20; // RO: Total beats passed
    localparam logic [ADDR_W-1:0] LP_REG_SAT_COUNT  = 8'h24; // RO: Total saturated beats

    // ------------------------------------------------------------------------
    // Control & Configuration Registers
    // ------------------------------------------------------------------------
    logic        rst_released_q   = 1'b0;
    logic        ctrl_noise_en_q  = 1'b1;
    logic        ctrl_iq_mode_q   = 1'b0;
    logic        ctrl_whiten_q    = 1'b1;
    logic        ctrl_warmup_en_q = 1'b1;

    logic [31:0] seed_i_lo_q      = DEFAULT_SEED_I[31:0];
    logic [31:0] seed_i_hi_q      = DEFAULT_SEED_I[63:32];
    logic [31:0] seed_q_lo_q      = DEFAULT_SEED_Q[31:0];
    logic [31:0] seed_q_hi_q      = DEFAULT_SEED_Q[63:32];
    logic [31:0] mu_q16_q         = 32'd0;
    logic [31:0] sigma_q16_q      = 32'h0001_0000;

    logic        reseed_pulse_q   = 1'b0;
    logic        soft_rst_pulse_q = 1'b0;

    logic [31:0] beat_count_q     = 32'd0;
    logic [31:0] sat_count_q      = 32'd0;
    logic        sat_sticky_q     = 1'b0;

    // ------------------------------------------------------------------------
    // Dual Independent Maximal-Length Rule 90/150 CA Cores (I & Q Channels)
    // ------------------------------------------------------------------------
    logic        axis_fire;
    logic        ca_step_i;
    logic        ca_step_q;

    logic        ca_i_ready, ca_q_ready, ca_ready;
    logic [63:0] ca_i_state, ca_q_state;
    logic [31:0] ca_i_rand32, ca_q_rand32;
    logic        ca_i_sign_unused, ca_q_sign_unused;
    logic        ca_i_zero_clamped, ca_q_zero_clamped;
    logic        ca_i_nonzero, ca_q_nonzero;

    assign ca_ready     = ca_i_ready && ca_q_ready;
    assign ca_i_nonzero = (ca_i_state != 64'd0);
    assign ca_q_nonzero = (ca_q_state != 64'd0);

    // Advance CA cores strictly on transferred noisy beats (backpressure-invariant!)
    assign ca_step_i = axis_fire && ctrl_noise_en_q;
    assign ca_step_q = axis_fire && ctrl_noise_en_q && ctrl_iq_mode_q;

    rng_ca90_150 #(
        .WIDTH         (64),
        .RULE_MASK     (CA_MASK_I),
        .DEFAULT_SEED  (DEFAULT_SEED_I),
        .LEAP_STEPS    (LEAP_STEPS),
        .WARMUP_CYCLES (18)
    ) u_ca_i (
        .clk               (aclk),
        .rst_n             (aresetn),
        .step_en           (ca_step_i),
        .seed_load         (reseed_pulse_q),
        .seed_in           ({seed_i_hi_q, seed_i_lo_q}),
        .whiten_en         (ctrl_whiten_q),
        .single_step_mode  (1'b0),
        .warmup_en         (ctrl_warmup_en_q),
        .ready_out         (ca_i_ready),
        .state_out         (ca_i_state),
        .rand32_out        (ca_i_rand32),
        .sign_bit_out      (ca_i_sign_unused),
        .zero_seed_clamped (ca_i_zero_clamped)
    );

    rng_ca90_150 #(
        .WIDTH         (64),
        .RULE_MASK     (CA_MASK_Q),
        .DEFAULT_SEED  (DEFAULT_SEED_Q),
        .LEAP_STEPS    (LEAP_STEPS),
        .WARMUP_CYCLES (18)
    ) u_ca_q (
        .clk               (aclk),
        .rst_n             (aresetn),
        .step_en           (ca_step_q),
        .seed_load         (reseed_pulse_q),
        .seed_in           ({seed_q_hi_q, seed_q_lo_q}),
        .whiten_en         (ctrl_whiten_q),
        .single_step_mode  (1'b0),
        .warmup_en         (ctrl_warmup_en_q),
        .ready_out         (ca_q_ready),
        .state_out         (ca_q_state),
        .rand32_out        (ca_q_rand32),
        .sign_bit_out      (ca_q_sign_unused),
        .zero_seed_clamped (ca_q_zero_clamped)
    );

    // ------------------------------------------------------------------------
    // Dual Parallel High-Accuracy Gaussian Engines (I & Q)
    // ------------------------------------------------------------------------
    logic signed [19:0] z_i_unused, z_q_unused;
    logic signed [31:0] noise_i_q16, noise_q_q16;

    rng_dist_gaussian u_gauss_i (
        .u_in       (ca_i_rand32),
        .mu_q16     ($signed(mu_q16_q)),
        .sigma_q16  (sigma_q16_q),
        .z_unit_q16 (z_i_unused),
        .gauss_q16  (noise_i_q16)
    );

    rng_dist_gaussian u_gauss_q (
        .u_in       (ca_q_rand32),
        .mu_q16     ($signed(mu_q16_q)),
        .sigma_q16  (sigma_q16_q),
        .z_unit_q16 (z_q_unused),
        .gauss_q16  (noise_q_q16)
    );

    // ------------------------------------------------------------------------
    // Saturating Additive Datapath (Real S16.16 OR Complex Packed 16-bit I/Q)
    // ------------------------------------------------------------------------
    // Real S16.16 saturating add
    logic signed [32:0] real_sum_s33;
    logic [31:0]        real_out;
    logic               real_sat;

    assign real_sum_s33 = $signed({s_axis_tdata[31], s_axis_tdata}) + $signed({noise_i_q16[31], noise_i_q16});

    always @(*) begin
        if (real_sum_s33 > 33'sd2147483647) begin
            real_out = 32'h7FFF_FFFF;
            real_sat = 1'b1;
        end else if (real_sum_s33 < -33'sd2147483648) begin
            real_out = 32'h8000_0000;
            real_sat = 1'b1;
        end else begin
            real_out = real_sum_s33[31:0];
            real_sat = 1'b0;
        end
    end

    // Complex I/Q saturating add: round S16.16 noise to signed 16-bit LSBs symmetrically
    function automatic logic signed [16:0] round_q16_to_s17(input logic signed [31:0] val);
        logic signed [32:0] adj;
        begin
            // Symmetric round-half-away-from-zero to eliminate signed shift bias
            adj = (val >= 32'sd0) ? ({val[31], val} + 33'sd32768)
                                  : ({val[31], val} - 33'sd32768);
            // Integer part sits in bits [32:16] (17 signed bits, range [-32768, +32768])
            round_q16_to_s17 = $signed(adj[32:16]);
        end
    endfunction

    logic signed [15:0] iq_in_i, iq_in_q;
    logic signed [16:0] iq_noise_i, iq_noise_q;
    logic signed [17:0] iq_sum_i, iq_sum_q;
    logic [15:0]        iq_out_i, iq_out_q;
    logic               iq_sat_i, iq_sat_q;

    assign iq_in_i    = $signed(s_axis_tdata[31:16]);
    assign iq_in_q    = $signed(s_axis_tdata[15:0]);
    assign iq_noise_i = round_q16_to_s17(noise_i_q16);
    assign iq_noise_q = round_q16_to_s17(noise_q_q16);
    assign iq_sum_i   = $signed({{2{iq_in_i[15]}}, iq_in_i}) + $signed({iq_noise_i[16], iq_noise_i});
    assign iq_sum_q   = $signed({{2{iq_in_q[15]}}, iq_in_q}) + $signed({iq_noise_q[16], iq_noise_q});

    always @(*) begin
        if (iq_sum_i > 18'sd32767) begin
            iq_out_i = 16'h7FFF;
            iq_sat_i = 1'b1;
        end else if (iq_sum_i < -18'sd32768) begin
            iq_out_i = 16'h8000;
            iq_sat_i = 1'b1;
        end else begin
            iq_out_i = iq_sum_i[15:0];
            iq_sat_i = 1'b0;
        end

        if (iq_sum_q > 18'sd32767) begin
            iq_out_q = 16'h7FFF;
            iq_sat_q = 1'b1;
        end else if (iq_sum_q < -18'sd32768) begin
            iq_out_q = 16'h8000;
            iq_sat_q = 1'b1;
        end else begin
            iq_out_q = iq_sum_q[15:0];
            iq_sat_q = 1'b0;
        end
    end

    logic [31:0] noisy_tdata;
    logic        noisy_sat;

    assign noisy_tdata = ctrl_noise_en_q ? (ctrl_iq_mode_q ? {iq_out_i, iq_out_q} : real_out) : s_axis_tdata;
    assign noisy_sat   = ctrl_noise_en_q && (ctrl_iq_mode_q ? (iq_sat_i || iq_sat_q) : real_sat);

    // ------------------------------------------------------------------------
    // Registered AXI4-Stream Pipeline Slice
    // ------------------------------------------------------------------------
    logic              m_valid_q = 1'b0;
    logic [31:0]       m_data_q  = 32'd0;
    logic [3:0]        m_keep_q  = 4'hF;
    logic              m_last_q  = 1'b0;
    logic [USER_W-1:0] m_user_q  = {USER_W{1'b0}};

    logic m_can_load;
    assign m_can_load    = !m_valid_q || m_axis_tready;
    // Backpressure input while warmup is active (when NOISE_EN == 1) or output slice is full
    assign s_axis_tready = rst_released_q && (!ctrl_noise_en_q || ca_ready) && m_can_load;
    assign axis_fire     = s_axis_tvalid && s_axis_tready;

    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            m_valid_q    <= 1'b0;
            m_data_q     <= 32'd0;
            m_keep_q     <= 4'hF;
            m_last_q     <= 1'b0;
            m_user_q     <= {USER_W{1'b0}};
            beat_count_q <= 32'd0;
            sat_count_q  <= 32'd0;
            sat_sticky_q <= 1'b0;
        end else begin
            if (axis_fire) begin
                m_valid_q <= 1'b1;
                m_data_q  <= noisy_tdata;
                m_keep_q  <= s_axis_tkeep;
                m_last_q  <= s_axis_tlast;
                m_user_q  <= s_axis_tuser;
            end else if (m_valid_q && m_axis_tready) begin
                m_valid_q <= 1'b0;
            end

            if (soft_rst_pulse_q) begin
                beat_count_q <= 32'd0;
                sat_count_q  <= 32'd0;
                sat_sticky_q <= 1'b0;
            end else if (axis_fire) begin
                beat_count_q <= beat_count_q + 32'd1;
                if (noisy_sat) begin
                    sat_count_q  <= sat_count_q + 32'd1;
                    sat_sticky_q <= 1'b1;
                end
            end
        end
    end

    assign m_axis_tvalid = m_valid_q;
    assign m_axis_tdata  = m_data_q;
    assign m_axis_tkeep  = m_keep_q;
    assign m_axis_tlast  = m_last_q;
    assign m_axis_tuser  = m_user_q;

    // ------------------------------------------------------------------------
    // AMBA AXI4-Lite Slave (Pure FF-Driven READY, Decoupled AW/W, SLVERR)
    // ------------------------------------------------------------------------
    logic              aw_held_q = 1'b0;
    logic [ADDR_W-1:0] aw_addr_q = {ADDR_W{1'b0}};
    logic              w_held_q  = 1'b0;
    logic [31:0]       w_data_q  = 32'd0;
    logic [3:0]        w_strb_q  = 4'd0;

    logic              bvalid_q  = 1'b0;
    logic [1:0]        bresp_q   = `AXI_RESP_OKAY;

    logic              rvalid_q  = 1'b0;
    logic [31:0]       rdata_q   = 32'd0;
    logic [1:0]        rresp_q   = `AXI_RESP_OKAY;

    assign s_axil_awready = rst_released_q && !aw_held_q && !bvalid_q;
    assign s_axil_wready  = rst_released_q && !w_held_q  && !bvalid_q;
    assign s_axil_arready = rst_released_q && !rvalid_q;

    assign s_axil_bvalid  = bvalid_q;
    assign s_axil_bresp   = bresp_q;
    assign s_axil_rvalid  = rvalid_q;
    assign s_axil_rdata   = rdata_q;
    assign s_axil_rresp   = rresp_q;

    function automatic logic [31:0] apply_wstrb(
        input logic [31:0] old_val,
        input logic [31:0] new_val,
        input logic [3:0]  strb
    );
        logic [31:0] res;
        begin
            res[7:0]   = strb[0] ? new_val[7:0]   : old_val[7:0];
            res[15:8]  = strb[1] ? new_val[15:8]  : old_val[15:8];
            res[23:16] = strb[2] ? new_val[23:16] : old_val[23:16];
            res[31:24] = strb[3] ? new_val[31:24] : old_val[31:24];
            apply_wstrb = res;
        end
    endfunction

    function automatic logic is_valid_reg_addr(input logic [ADDR_W-1:0] addr);
        is_valid_reg_addr = (addr[1:0] == 2'b00) && (addr <= LP_REG_SAT_COUNT);
    endfunction

    logic              aw_fire, w_fire, ar_fire, wr_commit;
    logic [ADDR_W-1:0] wr_addr;
    logic [31:0]       wr_data;
    logic [3:0]        wr_strb;

    assign aw_fire   = s_axil_awvalid && s_axil_awready;
    assign w_fire    = s_axil_wvalid  && s_axil_wready;
    assign ar_fire   = s_axil_arvalid && s_axil_arready;

    assign wr_commit = !bvalid_q && (aw_held_q || aw_fire) && (w_held_q || w_fire);
    assign wr_addr   = aw_held_q ? aw_addr_q : s_axil_awaddr;
    assign wr_data   = w_held_q  ? w_data_q  : s_axil_wdata;
    assign wr_strb   = w_held_q  ? w_strb_q  : s_axil_wstrb;

    logic [31:0] ctrl_word, status_word, ctrl_merged;

    assign ctrl_word = {
        26'd0,
        ctrl_warmup_en_q,
        1'b0,
        1'b0,
        ctrl_whiten_q,
        ctrl_iq_mode_q,
        ctrl_noise_en_q
    };

    assign status_word = {
        `RNG_IP_VERSION,
        11'd0,
        sat_sticky_q,
        (ca_i_zero_clamped || ca_q_zero_clamped),
        ca_q_nonzero,
        ca_i_nonzero,
        !ca_ready
    };

    assign ctrl_merged = apply_wstrb(ctrl_word, wr_data, wr_strb);

    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            rst_released_q   <= 1'b0;
            aw_held_q        <= 1'b0;
            aw_addr_q        <= {ADDR_W{1'b0}};
            w_held_q         <= 1'b0;
            w_data_q         <= 32'd0;
            w_strb_q         <= 4'd0;
            bvalid_q         <= 1'b0;
            bresp_q          <= `AXI_RESP_OKAY;
            rvalid_q         <= 1'b0;
            rdata_q          <= 32'd0;
            rresp_q          <= `AXI_RESP_OKAY;

            ctrl_noise_en_q  <= 1'b1;
            ctrl_iq_mode_q   <= 1'b0;
            ctrl_whiten_q    <= 1'b1;
            ctrl_warmup_en_q <= 1'b1;

            seed_i_lo_q      <= DEFAULT_SEED_I[31:0];
            seed_i_hi_q      <= DEFAULT_SEED_I[63:32];
            seed_q_lo_q      <= DEFAULT_SEED_Q[31:0];
            seed_q_hi_q      <= DEFAULT_SEED_Q[63:32];
            mu_q16_q         <= 32'd0;
            sigma_q16_q      <= 32'h0001_0000;

            reseed_pulse_q   <= 1'b0;
            soft_rst_pulse_q <= 1'b0;
        end else begin
            rst_released_q   <= 1'b1;
            reseed_pulse_q   <= 1'b0;
            soft_rst_pulse_q <= 1'b0;

            if (bvalid_q && s_axil_bready) begin
                bvalid_q <= 1'b0;
            end

            if (wr_commit) begin
                aw_held_q <= 1'b0;
                w_held_q  <= 1'b0;
                bvalid_q  <= 1'b1;
                if (is_valid_reg_addr(wr_addr)) begin
                    bresp_q <= `AXI_RESP_OKAY;
                    case (wr_addr)
                        LP_REG_CTRL: begin
                            ctrl_noise_en_q  <= ctrl_merged[0];
                            ctrl_iq_mode_q   <= ctrl_merged[1];
                            ctrl_whiten_q    <= ctrl_merged[2];
                            reseed_pulse_q   <= wr_strb[0] && wr_data[3];
                            soft_rst_pulse_q <= wr_strb[0] && wr_data[4];
                            ctrl_warmup_en_q <= ctrl_merged[5];
                        end
                        LP_REG_SEED_I_LO: seed_i_lo_q <= apply_wstrb(seed_i_lo_q, wr_data, wr_strb);
                        LP_REG_SEED_I_HI: seed_i_hi_q <= apply_wstrb(seed_i_hi_q, wr_data, wr_strb);
                        LP_REG_SEED_Q_LO: seed_q_lo_q <= apply_wstrb(seed_q_lo_q, wr_data, wr_strb);
                        LP_REG_SEED_Q_HI: seed_q_hi_q <= apply_wstrb(seed_q_hi_q, wr_data, wr_strb);
                        LP_REG_MU_Q16:    mu_q16_q    <= apply_wstrb(mu_q16_q, wr_data, wr_strb);
                        LP_REG_SIGMA_Q16: sigma_q16_q <= apply_wstrb(sigma_q16_q, wr_data, wr_strb);
                        default: ;
                    endcase
                end else begin
                    bresp_q <= `AXI_RESP_SLVERR;
                end
            end else begin
                if (aw_fire) begin
                    aw_held_q <= 1'b1;
                    aw_addr_q <= s_axil_awaddr;
                end
                if (w_fire) begin
                    w_held_q <= 1'b1;
                    w_data_q <= s_axil_wdata;
                    w_strb_q <= s_axil_wstrb;
                end
            end

            if (rvalid_q && s_axil_rready) begin
                rvalid_q <= 1'b0;
            end
            if (ar_fire) begin
                rvalid_q <= 1'b1;
                if (is_valid_reg_addr(s_axil_araddr)) begin
                    rresp_q <= `AXI_RESP_OKAY;
                    case (s_axil_araddr)
                        LP_REG_CTRL:       rdata_q <= ctrl_word;
                        LP_REG_STATUS:     rdata_q <= status_word;
                        LP_REG_SEED_I_LO:  rdata_q <= seed_i_lo_q;
                        LP_REG_SEED_I_HI:  rdata_q <= seed_i_hi_q;
                        LP_REG_SEED_Q_LO:  rdata_q <= seed_q_lo_q;
                        LP_REG_SEED_Q_HI:  rdata_q <= seed_q_hi_q;
                        LP_REG_MU_Q16:     rdata_q <= mu_q16_q;
                        LP_REG_SIGMA_Q16:  rdata_q <= sigma_q16_q;
                        LP_REG_BEAT_COUNT: rdata_q <= beat_count_q;
                        LP_REG_SAT_COUNT:  rdata_q <= sat_count_q;
                        default:           rdata_q <= 32'd0;
                    endcase
                end else begin
                    rresp_q <= `AXI_RESP_SLVERR;
                    rdata_q <= 32'd0;
                end
            end
        end
    end

endmodule
