// trace_capture_a7
// =================
// Source-synchronous DDR capture front-end for the Cortex-M parallel TRACE
// port on Artix-7 (Xilinx 7-series).
//
// Replaces ECP5's IDDRX1F used in orbtrace's `glue.py` with the equivalent
// 7-series primitive:  IBUF -> IDDR (DDR_CLK_EDGE=SAME_EDGE_PIPELINED).
//
// IDELAY on the data lanes, tunable at run time. The STM32 TPIU drives the
// parallel port CENTRE-ALIGNED (data is stable around the TRACECLK edge), but
// the TRACECLK reaches the IDDR C pins ~3.3 ns after the pin (IBUF + BUFIO) while
// the data only sees the IBUF (~1.3 ns), so the IDDR samples the data ~2 ns
// late. With IBUF->IDDR direct that was fine up to ~56 MHz pin clock and
// failed from 75 MHz: Vivado reports it as a ~-1.2 ns hold violation on the
// four data inputs. Each lane therefore goes through an IDELAYE2 (VAR_LOAD,
// 78 ps per tap at the 200 MHz reference); the tap is a CSR (see
// trace_ddr_stream_top) and comes up at IDLY_INIT.
// Measured on the H743 rig (4-bit port, 5 s captures decoded with cortrace):
// 56 MHz is clean on every tap, 75 MHz is clean for taps 12..30, 83 MHz for
// 12..22; 90 MHz and above has no fully clean tap (see AGENT.md).
// (An earlier, different front end saw a fixed tap=24 make 112 MHz worse; that
// is consistent with the narrow eye at 112 MHz, it is not a general rule.)
//
// MMCM mode (CLK_BUF = "MMCM"). Edge-aligned targets (i.MX RT1176: the data
// changes 1.5..3 ns after each TRACECLK edge) need the sampling point moved by
// about a quarter of the clock period, far more than the 2.4 ns of IDELAY at
// the pin clocks above ~40 MHz. In this mode TRACECLK feeds an MMCM whose
// output (same frequency) clocks the IDDRs and the fabric, and mmcm_phase_ctl
// shifts that output in 1/56 VCO-period steps at run time (CSR in the top
// level). The VCO must stay inside 600..1200 MHz, so the pin clock has to be
// in [600, 1200] / MMCM_MULT MHz (14 -> 42.9..85.7 MHz). The MMCM output is only
// valid while it is locked; STA cannot judge the sampling in this mode (the
// phase is moved at run time), so the build disables the input timing check.
//
// Output stream is the same {trace_a, trace_b} pair (rising-edge nibble and
// falling-edge nibble) that traceIF.v already consumes, plus the packed
// {trace_b,trace_a} raw byte per TRACECLK period exported through a gray-code
// async FIFO to the ref_200m domain.
//
// Inputs (board side):
//   trace_clk_p      : TRACECLK from target (must land on a CC pin in xdc)
//   trace_data_p[3:0]: TRACED0..3 from target
//   ref_200m         : capture-domain read clock for the CDC FIFO (>=TRACECLK)
//   rst              : asynchronous reset (active high)
//   test_src_en      : 1 => push a framed xorshift32 PRBS through the SAME CDC
//                      FIFO instead of the IDDR sample (link stress/BER test)
//
// Outputs:
//   trace_clk        : recovered trace clock (BUFG/BUFR'd) — feeds traceIF
//   trace_a[3:0]     : rising-edge sample of TRACED
//   trace_b[3:0]     : falling-edge sample of TRACED
//   cap_byte/cap_valid: raw byte per TRACECLK period in the ref_200m domain

`default_nettype none

module trace_capture_a7 #(
    // Clock buffering for TRACECLK:
    //   "BUFG"     : global clock buffer (OOC-friendly, larger insertion delay).
    //   "BUFR_IO"  : BUFIO drives the IDDR bit-clock + BUFR drives the fabric
    //                clock. Region-local, tighter source-sync window between
    //                TRACECLK and the IDDR C pins — the shipped choice.
    //   "MMCM"     : TRACECLK -> MMCM (fine phase shift at run time) -> BUFG.
    //   "DUAL"     : both, selected at run time by `sel_mmcm`: a glitch-free
    //                BUFGMUX_CTRL picks between TRACECLK itself (through a global
    //                buffer, so with a larger insertion delay than BUFIO: the
    //                IDELAY tap has to make up for it) and the MMCM output.
    parameter CLK_BUF = "BUFG",
    // MMCM mode only: VCO multiplier (D = 1; the output divider equals it, so
    // the output has the TRACECLK frequency), TRACECLK period for the MMCM and
    // the static phase of the output in degrees (the run-time shift adds to it).
    parameter integer MMCM_MULT      = 14,
    parameter real    MMCM_CLKIN_NS  = 16.0,
    parameter real    MMCM_PHASE_DEG = 0.0,
    // Power-on IDELAY tap of every data lane (0..31, 78 ps each). 16 sits in
    // the clean range from 56 to 83 MHz and is the best single value at 90 MHz.
    parameter [4:0] IDLY_INIT = 5'd16
) (
    input  wire        rst,
    input  wire        ref_200m,

    // Trace pins from target
    input  wire        trace_clk_p,
    input  wire [3:0]  trace_data_p,

    // Link stress test: when 1, the byte pushed into the trace_clk->ref_200m
    // CDC FIFO is a trace_clk-domain framed xorshift32 PRBS instead of the IDDR
    // sample {iddr_b,iddr_a}. Exercises the SAME CDC FIFO + downstream DDR/UDP
    // path with a violently-changing, host-reproducible pattern so a byte
    // drop/dup shows up as a PRBS break. Synced to trace_clk inside (g_iddr).
    input  wire        test_src_en,
    // IDELAY tap per data lane, lane k in [5k+4:5k]. Quasi-static, any clock
    // domain: it is re-synchronised into ref_200m here.
    input  wire [19:0] idly_tap,

    // MMCM mode: fine phase target in VCO/56 steps (signed, any clock domain,
    // quasi-static), relock request (toggle), and status in the ref_200m domain.
    // Unused in the other modes (inputs may be left open, outputs read 0).
    input  wire        sel_mmcm,      // DUAL: 0 = TRACECLK direct, 1 = MMCM clock
    input  wire signed [9:0] phase_tgt,
    input  wire        relock_tog,
    // Oversampling capture (trace_oversample), for edge-aligned targets. All
    // quasi-static, any clock domain; with os_en = 1 the cap_* outputs come from
    // it instead of the IDDR path.
    input  wire        os_en,
    input  wire        os_vote,
    input  wire [4:0]  os_dly,
    input  wire [4:0]  os_blank,
    input  wire        os_clr,       // toggles: clear the oversampler's status
    output wire [7:0]  os_per_rf,    // status, ref_200m domain
    output wire [7:0]  os_per_fr,
    output wire [15:0] os_rejects,
    output wire [15:0] os_bytes,
    output wire        mm_locked,
    output wire signed [9:0] mm_phase,
    output wire        mm_busy,
    output wire [7:0]  mm_lock_lost,
    output wire        mm_ps_timeout,

    // Captured outputs to traceIF
    output wire        trace_clk,
    output wire [3:0]  trace_a,      // rising-edge sample
    output wire [3:0]  trace_b,      // falling-edge sample

    // Raw byte capture in the ref_200m domain (one byte per TRACECLK period,
    // {falling nibble, rising nibble}) crossed atomically via the gray-code
    // async FIFO. cap_valid pulses when cap_byte is freshly popped.
    output wire [7:0]  cap_byte,
    output wire        cap_valid
);

    // ------------------------------------------------------------------
    // Clock path: TRACECLK -> IBUF -> { BUFG | BUFIO+BUFR }.
    //   trace_clk_io  : the clock that drives the IDDR C pins (sampling)
    //   trace_clk     : the fabric-side clock (traceIF runs on this)
    // For BUFG both are the same net; for BUFR_IO the IDDR uses the BUFIO
    // output while the fabric uses the (divide-by-1) BUFR output.
    // ------------------------------------------------------------------
    wire trace_clk_ibuf;
    wire [7:0] cap_byte_i;
    wire       cap_valid_i;
    wire trace_clk_io;     // -> IDDR C
    IBUF u_ibuf_clk (.I(trace_clk_p), .O(trace_clk_ibuf));

    generate
        if (CLK_BUF == "BUFR_IO") begin : g_bufr
            BUFIO u_bufio_clk (.I(trace_clk_ibuf), .O(trace_clk_io));
            BUFR #(.BUFR_DIVIDE("BYPASS")) u_bufr_clk (
                .I(trace_clk_ibuf), .O(trace_clk), .CE(1'b1), .CLR(1'b0)
            );
            assign mm_locked = 1'b0;  assign mm_phase = 10'sd0;
            assign mm_busy = 1'b0;    assign mm_lock_lost = 8'd0;
            assign mm_ps_timeout = 1'b0;
        end else if (CLK_BUF == "MMCM") begin : g_mmcm
            wire clkfb, clkout0, locked_raw, psdone, mmcm_rst, psen, psincdec;
            MMCME2_ADV #(
                .BANDWIDTH           ("OPTIMIZED"),
                .COMPENSATION        ("INTERNAL"),
                .CLKIN1_PERIOD       (MMCM_CLKIN_NS),
                .DIVCLK_DIVIDE       (1),
                .CLKFBOUT_MULT_F     (MMCM_MULT * 1.0),
                .CLKOUT0_DIVIDE_F    (MMCM_MULT * 1.0),
                .CLKOUT0_PHASE       (MMCM_PHASE_DEG),
                .CLKOUT0_USE_FINE_PS ("TRUE"),
                .STARTUP_WAIT        ("FALSE")
            ) u_mmcm (
                .CLKIN1   (trace_clk_ibuf), .CLKIN2 (1'b0), .CLKINSEL (1'b1),
                .CLKFBIN  (clkfb),          .CLKFBOUT (clkfb),
                .CLKOUT0  (clkout0),
                .PSCLK    (ref_200m), .PSEN (psen), .PSINCDEC (psincdec),
                .PSDONE   (psdone),
                .LOCKED   (locked_raw), .RST (mmcm_rst), .PWRDWN (1'b0),
                .DADDR    (7'd0), .DCLK (1'b0), .DEN (1'b0), .DI (16'd0),
                .DWE      (1'b0)
            );
            BUFG u_bufg_mm (.I(clkout0), .O(trace_clk));
            assign trace_clk_io = trace_clk;
            mmcm_phase_ctl u_ps (
                .clk        (ref_200m),
                .rst        (rst),
                .phase_tgt  (phase_tgt),
                .relock_tog (relock_tog),
                .mmcm_locked(locked_raw),
                .psdone     (psdone),
                .mmcm_rst   (mmcm_rst),
                .psen       (psen),
                .psincdec   (psincdec),
                .locked_o   (mm_locked),
                .cur        (mm_phase),
                .busy       (mm_busy),
                .lock_lost_cnt(mm_lock_lost),
                .ps_timeout (mm_ps_timeout)
            );
        end else if (CLK_BUF == "DUAL") begin : g_dual
            wire clkfb, clkout0, locked_raw, psdone, mmcm_rst, psen, psincdec;
            MMCME2_ADV #(
                .BANDWIDTH           ("OPTIMIZED"),
                .COMPENSATION        ("INTERNAL"),
                .CLKIN1_PERIOD       (MMCM_CLKIN_NS),
                .DIVCLK_DIVIDE       (1),
                .CLKFBOUT_MULT_F     (MMCM_MULT * 1.0),
                .CLKOUT0_DIVIDE_F    (MMCM_MULT * 1.0),
                .CLKOUT0_PHASE       (MMCM_PHASE_DEG),
                .CLKOUT0_USE_FINE_PS ("TRUE"),
                .STARTUP_WAIT        ("FALSE")
            ) u_mmcm (
                .CLKIN1   (trace_clk_ibuf), .CLKIN2 (1'b0), .CLKINSEL (1'b1),
                .CLKFBIN  (clkfb),          .CLKFBOUT (clkfb),
                .CLKOUT0  (clkout0),
                .PSCLK    (ref_200m), .PSEN (psen), .PSINCDEC (psincdec),
                .PSDONE   (psdone),
                .LOCKED   (locked_raw), .RST (mmcm_rst), .PWRDWN (1'b0),
                .DADDR    (7'd0), .DCLK (1'b0), .DEN (1'b0), .DI (16'd0),
                .DWE      (1'b0)
            );
            // I0 = TRACECLK direct, I1 = MMCM output; S is a quasi-static CSR bit.
            BUFGMUX_CTRL u_clkmux (
                .I0 (trace_clk_ibuf), .I1 (clkout0), .S (sel_mmcm), .O (trace_clk)
            );
            assign trace_clk_io = trace_clk;
            mmcm_phase_ctl u_ps (
                .clk        (ref_200m),
                .rst        (rst),
                .phase_tgt  (phase_tgt),
                .relock_tog (relock_tog),
                .mmcm_locked(locked_raw),
                .psdone     (psdone),
                .mmcm_rst   (mmcm_rst),
                .psen       (psen),
                .psincdec   (psincdec),
                .locked_o   (mm_locked),
                .cur        (mm_phase),
                .busy       (mm_busy),
                .lock_lost_cnt(mm_lock_lost),
                .ps_timeout (mm_ps_timeout)
            );
        end else begin : g_bufg
            BUFG u_bufg_clk (.I(trace_clk_ibuf), .O(trace_clk));
            assign trace_clk_io = trace_clk;
            assign mm_locked = 1'b0;  assign mm_phase = 10'sd0;
            assign mm_busy = 1'b0;    assign mm_lock_lost = 8'd0;
            assign mm_ps_timeout = 1'b0;
        end
    endgenerate

    // ------------------------------------------------------------------
    // Per-lane input path: IBUF -> IDELAYE2 -> IDDR. The delay moves the
    // data eye onto the late IDDR clock (see the header). The IDELAYCTRL needs
    // a reset after ref_200m is stable; rst (clk200 domain, released after the
    // sys MMCM locks) does that.
    // ------------------------------------------------------------------
    wire [3:0] data_ibuf;
    wire [3:0] data_dly;
    wire idly_rdy;
    reg  idly_rdy_s = 1'b0;
    (* IODELAY_GROUP = "trace_idly" *)
    IDELAYCTRL u_idlyctrl (.RDY(idly_rdy), .REFCLK(ref_200m), .RST(rst));
    always @(posedge ref_200m) idly_rdy_s <= idly_rdy;
    genvar i;
    generate
        for (i = 0; i < 4; i = i + 1) begin : g_lane
            // tap CSR -> ref_200m: a new value is loaded once it has been the
            // same for two cycles (the tap is a 5-bit bus, not a single bit).
            // A VAR_LOAD IDELAYE2 does NOT come up at IDELAY_VALUE (measured:
            // the power-on 75 MHz capture was as bad as tap 0 until a tap was
            // written), so while the IDELAYCTRL is not ready tap_cur is parked
            // on a value that differs from the CSR, which forces one load of
            // the CSR value as soon as it is ready.
            reg [4:0] tap_s1 = IDLY_INIT, tap_s2 = IDLY_INIT, tap_s3 = IDLY_INIT;
            reg [4:0] tap_cur = ~IDLY_INIT;
            reg       tap_ld = 1'b0;
            always @(posedge ref_200m) begin
                tap_s1 <= idly_tap[5*i +: 5];
                tap_s2 <= tap_s1;
                tap_s3 <= tap_s2;
                tap_ld <= 1'b0;
                if (!idly_rdy_s) begin
                    tap_cur <= ~tap_s3;
                end else if (tap_s2 == tap_s3 && tap_s3 != tap_cur) begin
                    tap_cur <= tap_s3;
                    tap_ld  <= 1'b1;
                end
            end
            IBUF u_ibuf (.I(trace_data_p[i]), .O(data_ibuf[i]));
            (* IODELAY_GROUP = "trace_idly" *)
            IDELAYE2 #(
                .IDELAY_TYPE          ("VAR_LOAD"),
                .DELAY_SRC            ("IDATAIN"),
                .IDELAY_VALUE         (IDLY_INIT),
                .HIGH_PERFORMANCE_MODE("TRUE"),
                .SIGNAL_PATTERN       ("DATA"),
                .REFCLK_FREQUENCY     (200.0),
                .CINVCTRL_SEL         ("FALSE"),
                .PIPE_SEL             ("FALSE")
            ) u_idly (
                .C           (ref_200m),
                .REGRST      (1'b0),
                .LD          (tap_ld),
                .CE          (1'b0),
                .INC         (1'b0),
                .CINVCTRL    (1'b0),
                .CNTVALUEIN  (tap_cur),
                .IDATAIN     (data_ibuf[i]),
                .DATAIN      (1'b0),
                .LDPIPEEN    (1'b0),
                .DATAOUT     (data_dly[i]),
                .CNTVALUEOUT ()
            );
        end
    endgenerate

    // ------------------------------------------------------------------
    // IDDR: DDR input register sampled on the TRACECLK edges (Q1 rising, Q2
    // falling). One byte per TRACECLK period crosses to ref_200m through a
    // gray-code async FIFO (atomic, gap-tolerant).
    // ------------------------------------------------------------------
    generate begin : g_iddr
        wire [3:0] iddr_a, iddr_b;
        genvar j;
        for (j = 0; j < 4; j = j + 1) begin : g_iddr_lane
            IDDR #(
                .DDR_CLK_EDGE ("SAME_EDGE_PIPELINED"),
                .INIT_Q1      (1'b0),
                .INIT_Q2      (1'b0),
                .SRTYPE       ("ASYNC")
            ) u_iddr (
                .Q1 (iddr_a[j]),  // rising-edge sample
                .Q2 (iddr_b[j]),  // falling-edge sample
                .C  (trace_clk_io), // BUFIO (BUFR_IO) or BUFG net
                .CE (1'b1),
                .D  (data_dly[j]),
                .R  (rst),
                .S  (1'b0)
            );
        end
        assign trace_a = iddr_a;
        assign trace_b = iddr_b;

        // ---- gap-tolerant raw-byte export for CAP_RAW ----
        // The byte crosses trace_clk -> ref_200m through a PROPER async FIFO
        // (gray-code pointers) so the transfer is ATOMIC: the reader only ever
        // sees a fully-written entry, never a torn one. Gap tolerance: the
        // WRITE port is clocked by trace_clk, so a stopped TRACECLK simply
        // stops pushing (no garbage). Depth 32 is ample: read rate (ref_200m)
        // >= write rate (TRACECLK), so it never backs up in steady state.

        // Sync the (slow, level) test-enable into trace_clk.
        reg test_en_s0 = 1'b0, test_en_tclk = 1'b0;
        always @(posedge trace_clk) begin
            test_en_s0   <= test_src_en;
            test_en_tclk <= test_en_s0;
        end

        // FRAMED xorshift32 PRBS. A free-running PRBS is unlockable once the
        // link drops a byte (a dropped byte skips a state, desyncing forever),
        // so we FRAME it: every 8192-byte block starts with an 8-byte fixed
        // marker and RESEEDS the PRBS to 0x1. The host locks on the marker,
        // then knows the exact byte sequence; marker-to-marker spacing measures
        // dropped bytes directly (8192 = no loss).
        //   block[0..7]    = marker A5 5A C3 3C F0 0F 99 66  (prbs held at seed)
        //   block[8..8191] = xorshift32 low-byte stream from seed 0x1
        localparam [12:0] BLK_LEN = 13'd8192;
        reg  [12:0] blkpos = 13'd0;
        reg  [31:0] prbs   = 32'h1;
        wire [31:0] prbs_x1  = prbs    ^ (prbs    << 13);
        wire [31:0] prbs_x2  = prbs_x1 ^ (prbs_x1 >> 17);
        wire [31:0] prbs_nxt = prbs_x2 ^ (prbs_x2 << 5);

        reg [7:0] marker;
        always @(*) case (blkpos[2:0])
            3'd0: marker = 8'hA5;  3'd1: marker = 8'h5A;
            3'd2: marker = 8'hC3;  3'd3: marker = 8'h3C;
            3'd4: marker = 8'hF0;  3'd5: marker = 8'h0F;
            3'd6: marker = 8'h99;  default: marker = 8'h66;
        endcase
        wire        in_marker = (blkpos < 13'd8);
        wire [7:0]  test_byte = in_marker ? marker : prbs[7:0];

        always @(posedge trace_clk) begin
            if (test_en_tclk) begin
                blkpos <= (blkpos == BLK_LEN - 1) ? 13'd0 : (blkpos + 13'd1);
                prbs   <= (blkpos < 13'd8) ? 32'h1 : prbs_nxt;
            end else begin
                blkpos <= 13'd0;
                prbs   <= 32'h1;
            end
        end

        reg [7:0] tclk_byte = 8'b0;
        reg       tclk_push = 1'b0;
        always @(posedge trace_clk) begin
            tclk_byte <= test_en_tclk ? test_byte : {iddr_b, iddr_a};
            tclk_push <= 1'b1;               // push one byte per TRACECLK period
        end

        wire        fifo_s_ready;
        wire [7:0]  fifo_m_data;
        wire        fifo_m_valid;
        wire        fifo_m_ready = fifo_m_valid;

        axis_async_fifo #(
            .DEPTH(32), .DATA_WIDTH(8),
            .KEEP_ENABLE(0), .LAST_ENABLE(0), .USER_ENABLE(0), .FRAME_FIFO(0)
        ) u_cdc_fifo (
            .s_clk(trace_clk), .s_rst(rst),
            .s_axis_tdata(tclk_byte), .s_axis_tkeep(1'b0),
            .s_axis_tvalid(tclk_push), .s_axis_tready(fifo_s_ready),
            .s_axis_tlast(1'b0), .s_axis_tid(8'h0), .s_axis_tdest(8'h0),
            .s_axis_tuser(1'b0),
            .m_clk(ref_200m), .m_rst(rst),
            .m_axis_tdata(fifo_m_data), .m_axis_tkeep(),
            .m_axis_tvalid(fifo_m_valid), .m_axis_tready(fifo_m_ready),
            .m_axis_tlast(), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
            .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
            .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(),
            .s_status_bad_frame(), .s_status_good_frame(),
            .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
            .m_status_bad_frame(), .m_status_good_frame()
        );
        assign cap_valid_i = fifo_m_valid & fifo_m_ready;
        assign cap_byte_i  = fifo_m_data;
    end
    endgenerate
    // ------------------------------------------------------------------
    // Oversampling path: the pins sampled by ref_200m, a nibble taken a set time
    // after each TRACECLK edge. Its settings are quasi-static; two flops bring
    // them into ref_200m.
    // ------------------------------------------------------------------
    (* ASYNC_REG = "TRUE" *) reg os_en_s0 = 1'b0, os_en_s1 = 1'b0;
    (* ASYNC_REG = "TRUE" *) reg os_vote_s0 = 1'b0, os_vote_s1 = 1'b0;
    (* ASYNC_REG = "TRUE" *) reg [4:0] os_dly_s0 = 5'd0, os_dly_s1 = 5'd0;
    (* ASYNC_REG = "TRUE" *) reg [4:0] os_blk_s0 = 5'd0, os_blk_s1 = 5'd0;
    always @(posedge ref_200m) begin
        os_en_s0   <= os_en;     os_en_s1   <= os_en_s0;
        os_vote_s0 <= os_vote;   os_vote_s1 <= os_vote_s0;
        os_dly_s0  <= os_dly;    os_dly_s1  <= os_dly_s0;
        os_blk_s0  <= os_blank;  os_blk_s1  <= os_blk_s0;
    end
    wire [7:0] os_byte;
    wire       os_valid;
    trace_oversample u_os (
        .clk       (ref_200m),
        .rst       (rst),
        .en        (os_en_s1),
        .vote      (os_vote_s1),
        .dly       (os_dly_s1),
        .blank     (os_blk_s1),
        .clr       (os_clr),
        .clk_pin   (trace_clk_ibuf),
        .data_pin  (data_dly),
        .cap_byte  (os_byte),
        .cap_valid (os_valid),
        .per_rf    (os_per_rf),
        .per_fr    (os_per_fr),
        .rejects   (os_rejects),
        .bytes_out (os_bytes)
    );
    assign cap_byte  = os_en_s1 ? os_byte  : cap_byte_i;
    assign cap_valid = os_en_s1 ? os_valid : cap_valid_i;

endmodule

`default_nettype wire
