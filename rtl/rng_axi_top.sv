// ============================================================================
// rng_axi_top.sv — AXI4-Lite + AXI4-Stream Multi-Distribution Hardware PRNG
// ============================================================================
// Top-level SoC IP integrating:
//   - AMBA AXI4-Lite Slave (s_axil_*): 32-bit CSRs with independent AW/W
//     capture, byte-lane WSTRB masking, registered READY signals, strict B/R
//     backpressure stability, and SLVERR on unaligned / out-of-range access.
//   - AMBA AXI4-Stream Master (m_axis_*): 32-bit streaming sample output with
//     programmable TLAST framing, TUSER distribution tagging, TKEEP=4'hF, and
//     strict TVALID/TDATA/TLAST/TUSER stability under arbitrary TREADY stalls.
//   - Maximal-length 64-bit Rule 90/150 LHCA PRNG core (period 2^64 - 1) with
//     leapfrog stepping, zero-lockup protection, and ARX output whitening.
//   - Unified 8-distribution engine: Uniform, Gaussian (AWGN), Exponential,
//     Bernoulli, Binomial, Poisson, Geometric, and Laplace.
// ============================================================================
`timescale 1ns/1ps
`include "rng_defs.svh"

module rng_axi_top #(
    parameter int          ADDR_W       = 8,
    parameter logic [63:0] CA_RULE_MASK = `CA64_MASK_BALANCED,
    parameter logic [63:0] DEFAULT_SEED = `CA64_DEFAULT_SEED,
    parameter int          LEAP_STEPS   = 4
) (
    input  logic              aclk,
    input  logic              aresetn,

    // AMBA AXI4-Lite Slave Interface (Control / Status / Direct Readback)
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

    // AMBA AXI4-Stream Master Interface (High-Throughput Random Sample Stream)
    output logic [31:0]       m_axis_tdata,
    output logic [3:0]        m_axis_tkeep,
    output logic              m_axis_tvalid,
    input  logic              m_axis_tready,
    output logic              m_axis_tlast,
    output logic [3:0]        m_axis_tuser
);
    // ------------------------------------------------------------------------
    // Control & Configuration Registers
    // ------------------------------------------------------------------------
    logic        ctrl_enable_q      = 1'b0;
    logic        ctrl_whiten_q      = 1'b1;
    logic        ctrl_stream_en_q   = 1'b1;
    logic        ctrl_range_en_q    = 1'b0;
    logic        ctrl_frame_en_q    = 1'b0;
    logic        ctrl_single_step_q = 1'b0;
    logic        ctrl_warmup_en_q   = 1'b1;
    logic        rst_released_q     = 1'b0;

    logic [3:0]  dist_mode_q        = `DIST_UNIFORM;
    logic [31:0] seed_lo_q          = DEFAULT_SEED[31:0];
    logic [31:0] seed_hi_q          = DEFAULT_SEED[63:32];
    logic [31:0] param_a_q          = 32'd0;
    logic [31:0] param_b_q          = 32'h0001_0000;
    logic [31:0] frame_len_q        = 32'd256;
    logic [31:0] sample_count_q     = 32'd0;

    logic        reseed_pulse_q     = 1'b0;
    logic        soft_rst_pulse_q   = 1'b0;

    // ------------------------------------------------------------------------
    // Core PRNG (Maximal-Length 64-bit Rule 90/150 Cellular Automaton)
    // ------------------------------------------------------------------------
    logic [63:0] ca_state;
    logic [31:0] ca_rand32;
    logic        ca_sign_unused;
    logic        ca_zero_clamped;
    logic        ca_ready;
    logic        ca_step_en;
    logic        ca_nonzero;

    assign ca_nonzero = (ca_state != 64'd0);

    rng_ca90_150 #(
        .WIDTH         (64),
        .RULE_MASK     (CA_RULE_MASK),
        .DEFAULT_SEED  (DEFAULT_SEED),
        .LEAP_STEPS    (LEAP_STEPS),
        .WARMUP_CYCLES (18)
    ) u_ca_core (
        .clk               (aclk),
        .rst_n             (aresetn),
        .step_en           (ca_step_en),
        .seed_load         (reseed_pulse_q),
        .seed_in           ({seed_hi_q, seed_lo_q}),
        .whiten_en         (ctrl_whiten_q),
        .single_step_mode  (ctrl_single_step_q),
        .warmup_en         (ctrl_warmup_en_q),
        .ready_out         (ca_ready),
        .state_out         (ca_state),
        .rand32_out        (ca_rand32),
        .sign_bit_out      (ca_sign_unused),
        .zero_seed_clamped (ca_zero_clamped)
    );

    // ------------------------------------------------------------------------
    // Unified 14-Distribution Engine
    // ------------------------------------------------------------------------
    logic        eng_valid;
    logic        eng_ready;
    logic [31:0] eng_data;
    logic [3:0]  eng_mode;
    logic        eng_busy;

    rng_dist_engine u_dist_engine (
        .clk        (aclk),
        .rst_n      (aresetn),
        .enable     (ctrl_enable_q && ca_ready),
        .flush      (soft_rst_pulse_q),
        .dist_mode  (dist_mode_q),
        .range_en   (ctrl_range_en_q),
        .param_a    (param_a_q),
        .param_b    (param_b_q),
        .ca_rand32  (ca_rand32),
        .ca_step_en (ca_step_en),
        .out_valid  (eng_valid),
        .out_ready  (eng_ready),
        .out_data   (eng_data),
        .out_mode   (eng_mode),
        .busy       (eng_busy)
    );

    // ------------------------------------------------------------------------
    // AXI4-Stream Master Registered Output Slice & Frame Counter
    // ------------------------------------------------------------------------
    logic        axis_valid_q = 1'b0;
    logic [31:0] axis_data_q  = 32'd0;
    logic        axis_last_q  = 1'b0;
    logic [3:0]  axis_user_q  = `DIST_UNIFORM;
    logic [31:0] frame_cnt_q  = 32'd0;
    logic        axil_sample_pop;

    logic [31:0] frame_len_eff;
    assign frame_len_eff = (frame_len_q == 32'd0) ? 32'd1 : frame_len_q;

    logic axis_can_load;
    assign axis_can_load = !axis_valid_q || m_axis_tready;

    // Engine consumer is AXI-Stream when STREAM_EN=1, or AXI4-Lite read pop when STREAM_EN=0
    assign eng_ready = ctrl_stream_en_q ? axis_can_load : axil_sample_pop;

    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            axis_valid_q   <= 1'b0;
            axis_data_q    <= 32'd0;
            axis_last_q    <= 1'b0;
            axis_user_q    <= `DIST_UNIFORM;
            frame_cnt_q    <= 32'd0;
            sample_count_q <= 32'd0;
        end else begin
            // AXI-Stream slice: unconditionally holds valid beat while !m_axis_tready
            if (ctrl_stream_en_q && eng_valid && axis_can_load) begin
                axis_valid_q <= 1'b1;
                axis_data_q  <= eng_data;
                axis_user_q  <= eng_mode;
                if (ctrl_frame_en_q && (frame_cnt_q + 32'd1 >= frame_len_eff)) begin
                    axis_last_q <= 1'b1;
                    frame_cnt_q <= 32'd0;
                end else begin
                    axis_last_q <= 1'b0;
                    if (ctrl_frame_en_q) begin
                        frame_cnt_q <= frame_cnt_q + 32'd1;
                    end else begin
                        frame_cnt_q <= 32'd0;
                    end
                end
            end else if (axis_valid_q && m_axis_tready) begin
                axis_valid_q <= 1'b0;
            end

            // Soft reset clears counters without violating active AXI-Stream hold
            if (soft_rst_pulse_q) begin
                frame_cnt_q    <= 32'd0;
                sample_count_q <= 32'd0;
            end else if (eng_valid && eng_ready) begin
                sample_count_q <= sample_count_q + 32'd1;
            end
        end
    end

    assign m_axis_tvalid = axis_valid_q;
    assign m_axis_tdata  = axis_data_q;
    assign m_axis_tkeep  = 4'hF;
    assign m_axis_tlast  = axis_last_q;
    assign m_axis_tuser  = axis_user_q;

    // ------------------------------------------------------------------------
    // AMBA AXI4-Lite Slave (Independent AW/W Capture + Registered READY)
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

    // Pure flip-flop-driven READY signals: zero combinational path from async aresetn!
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

    localparam logic [ADDR_W-1:0] LP_REG_CTRL         = `REG_CTRL;
    localparam logic [ADDR_W-1:0] LP_REG_STATUS       = `REG_STATUS;
    localparam logic [ADDR_W-1:0] LP_REG_DIST_MODE    = `REG_DIST_MODE;
    localparam logic [ADDR_W-1:0] LP_REG_SEED_LO      = `REG_SEED_LO;
    localparam logic [ADDR_W-1:0] LP_REG_SEED_HI      = `REG_SEED_HI;
    localparam logic [ADDR_W-1:0] LP_REG_PARAM_A      = `REG_PARAM_A;
    localparam logic [ADDR_W-1:0] LP_REG_PARAM_B      = `REG_PARAM_B;
    localparam logic [ADDR_W-1:0] LP_REG_FRAME_LEN    = `REG_FRAME_LEN;
    localparam logic [ADDR_W-1:0] LP_REG_SAMPLE_DATA  = `REG_SAMPLE_DATA;
    localparam logic [ADDR_W-1:0] LP_REG_RAW_CA_LO    = `REG_RAW_CA_LO;
    localparam logic [ADDR_W-1:0] LP_REG_RAW_CA_HI    = `REG_RAW_CA_HI;
    localparam logic [ADDR_W-1:0] LP_REG_SAMPLE_COUNT = `REG_SAMPLE_COUNT;

    function automatic logic is_valid_reg_addr(input logic [ADDR_W-1:0] addr);
        is_valid_reg_addr = (addr[1:0] == 2'b00) && (addr <= LP_REG_SAMPLE_COUNT);
    endfunction

    // Combinational next write execution (fires when both AW and W are present)
    logic              aw_fire;
    logic              w_fire;
    logic              ar_fire;
    logic              wr_commit;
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

    // Pop sample on direct AXI4-Lite read of REG_SAMPLE_DATA when STREAM_EN == 0
    assign axil_sample_pop = ar_fire && !ctrl_stream_en_q &&
                             (s_axil_araddr == LP_REG_SAMPLE_DATA) && eng_valid;

    logic [31:0] ctrl_word;
    logic [31:0] status_word;
    logic [31:0] ctrl_merged;

    assign ctrl_word = {
        23'd0,
        ctrl_warmup_en_q,
        ctrl_single_step_q,
        ctrl_frame_en_q,
        ctrl_range_en_q,
        1'b0,
        1'b0,
        ctrl_stream_en_q,
        ctrl_whiten_q,
        ctrl_enable_q
    };

    assign status_word = {
        `RNG_IP_VERSION,
        7'd0,
        !ca_ready,
        eng_mode,
        ca_nonzero,
        ca_zero_clamped,
        eng_busy,
        eng_valid
    };

    assign ctrl_merged = apply_wstrb(ctrl_word, wr_data, wr_strb);

    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            rst_released_q     <= 1'b0;
            aw_held_q          <= 1'b0;
            aw_addr_q          <= {ADDR_W{1'b0}};
            w_held_q           <= 1'b0;
            w_data_q           <= 32'd0;
            w_strb_q           <= 4'd0;
            bvalid_q           <= 1'b0;
            bresp_q            <= `AXI_RESP_OKAY;
            rvalid_q           <= 1'b0;
            rdata_q            <= 32'd0;
            rresp_q            <= `AXI_RESP_OKAY;

            ctrl_enable_q      <= 1'b0;
            ctrl_whiten_q      <= 1'b1;
            ctrl_stream_en_q   <= 1'b1;
            ctrl_range_en_q    <= 1'b0;
            ctrl_frame_en_q    <= 1'b0;
            ctrl_single_step_q <= 1'b0;
            ctrl_warmup_en_q   <= 1'b1;

            dist_mode_q        <= `DIST_UNIFORM;
            seed_lo_q          <= DEFAULT_SEED[31:0];
            seed_hi_q          <= DEFAULT_SEED[63:32];
            param_a_q          <= 32'd0;
            param_b_q          <= 32'h0001_0000; // Default sigma/b = 1.0 (Q16.16)
            frame_len_q        <= 32'd256;

            reseed_pulse_q     <= 1'b0;
            soft_rst_pulse_q   <= 1'b0;
        end else begin
            rst_released_q   <= 1'b1;
            // Single-cycle W1P command pulses auto-clear
            reseed_pulse_q   <= 1'b0;
            soft_rst_pulse_q <= 1'b0;

            // Write response channel retirement
            if (bvalid_q && s_axil_bready) begin
                bvalid_q <= 1'b0;
            end

            // Write address/data decoupled capture & commit
            if (wr_commit) begin
                aw_held_q <= 1'b0;
                w_held_q  <= 1'b0;
                bvalid_q  <= 1'b1;
                if (is_valid_reg_addr(wr_addr)) begin
                    bresp_q <= `AXI_RESP_OKAY;
                    case (wr_addr)
                        LP_REG_CTRL: begin
                            ctrl_enable_q      <= ctrl_merged[0];
                            ctrl_whiten_q      <= ctrl_merged[1];
                            ctrl_stream_en_q   <= ctrl_merged[2];
                            reseed_pulse_q     <= wr_strb[0] && wr_data[3];
                            soft_rst_pulse_q   <= wr_strb[0] && wr_data[4];
                            ctrl_range_en_q    <= ctrl_merged[5];
                            ctrl_frame_en_q    <= ctrl_merged[6];
                            ctrl_single_step_q <= ctrl_merged[7];
                            ctrl_warmup_en_q   <= ctrl_merged[8];
                        end
                        LP_REG_DIST_MODE: begin
                            if (wr_strb[0]) begin
                                dist_mode_q <= wr_data[3:0];
                            end
                        end
                        LP_REG_SEED_LO: begin
                            seed_lo_q <= apply_wstrb(seed_lo_q, wr_data, wr_strb);
                        end
                        LP_REG_SEED_HI: begin
                            seed_hi_q <= apply_wstrb(seed_hi_q, wr_data, wr_strb);
                        end
                        LP_REG_PARAM_A: begin
                            param_a_q <= apply_wstrb(param_a_q, wr_data, wr_strb);
                        end
                        LP_REG_PARAM_B: begin
                            param_b_q <= apply_wstrb(param_b_q, wr_data, wr_strb);
                        end
                        LP_REG_FRAME_LEN: begin
                            frame_len_q <= apply_wstrb(frame_len_q, wr_data, wr_strb);
                        end
                        default: begin
                            // Read-only registers (STATUS, SAMPLE_DATA, RAW_CA_*, SAMPLE_COUNT): ignore writes, OKAY
                        end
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

            // Read channel retirement & capture
            if (rvalid_q && s_axil_rready) begin
                rvalid_q <= 1'b0;
            end
            if (ar_fire) begin
                rvalid_q <= 1'b1;
                if (is_valid_reg_addr(s_axil_araddr)) begin
                    rresp_q <= `AXI_RESP_OKAY;
                    case (s_axil_araddr)
                        LP_REG_CTRL:         rdata_q <= ctrl_word;
                        LP_REG_STATUS:       rdata_q <= status_word;
                        LP_REG_DIST_MODE:    rdata_q <= {28'd0, dist_mode_q};
                        LP_REG_SEED_LO:      rdata_q <= seed_lo_q;
                        LP_REG_SEED_HI:      rdata_q <= seed_hi_q;
                        LP_REG_PARAM_A:      rdata_q <= param_a_q;
                        LP_REG_PARAM_B:      rdata_q <= param_b_q;
                        LP_REG_FRAME_LEN:    rdata_q <= frame_len_q;
                        LP_REG_SAMPLE_DATA:  rdata_q <= eng_data;
                        LP_REG_RAW_CA_LO:    rdata_q <= ca_state[31:0];
                        LP_REG_RAW_CA_HI:    rdata_q <= ca_state[63:32];
                        LP_REG_SAMPLE_COUNT: rdata_q <= sample_count_q;
                        default:             rdata_q <= 32'd0;
                    endcase
                end else begin
                    rresp_q <= `AXI_RESP_SLVERR;
                    rdata_q <= 32'd0;
                end
            end
        end
    end

endmodule
