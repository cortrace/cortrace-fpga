// tb_capture_mux
// ==============
// trace_capture_a7 with both capture paths: the IDDR/IDELAY path and the
// oversampling path, switched at run time by os_en. The target is edge-aligned
// at 12 MHz.
//   * os_en = 0: the IDDR path delivers a byte per TRACECLK period (content not
//     checked: edge-aligned data is what it cannot sample reliably)
//   * os_en = 1: the oversampled bytes are exact, also with the PRBS test source
//     of the IDDR path switched on (the mux ignores it)
//   * os_en is toggled four times: never an X on cap_byte / cap_valid, the
//     oversampled bytes are exact after every switch
//
// Run: iverilog -g2012 tb_capture_mux.v ../../rtl/trace_capture_a7.v \
//        ../../rtl/trace_oversample.v xil_stubs.v \
//        ../../rtl/external/verilog-ethernet/lib/axis/rtl/axis_async_fifo.v
`timescale 1ns/1ps
`default_nettype none
module tb_capture_mux;
    reg ref_200m = 0;
    always #2.5 ref_200m = ~ref_200m;
    reg trace_clk = 0;
    reg [3:0] tdata = 4'd0;
    reg os_en = 0, os_vote = 0, test_src = 0, os_clr = 0;
    wire [7:0] cap_byte, os_rf, os_fr;
    wire       cap_valid;
    wire [15:0] os_rej, os_bytes;
    wire        clk_o;
    wire [3:0]  ta, tb;
    trace_capture_a7 #(.CLK_BUF("BUFR_IO")) dut (
        .rst(1'b0), .ref_200m(ref_200m),
        .trace_clk_p(trace_clk), .trace_data_p(tdata),
        .test_src_en(test_src), .idly_tap({4{5'd16}}),
        .sel_mmcm(1'b0), .phase_tgt(10'sd0), .relock_tog(1'b0),
        .os_en(os_en), .os_vote(os_vote), .os_dly(5'd4), .os_blank(5'd3), .os_clr(os_clr),
        .os_per_rf(os_rf), .os_per_fr(os_fr), .os_rejects(os_rej), .os_bytes(os_bytes),
        .mm_locked(), .mm_phase(), .mm_busy(), .mm_lock_lost(), .mm_ps_timeout(),
        .trace_clk(clk_o), .trace_a(ta), .trace_b(tb),
        .cap_byte(cap_byte), .cap_valid(cap_valid)
    );
    // ---- target: 12 MHz, data moves 0..6 ns after each edge ----
    reg [3:0] sent_rise [0:2047];
    reg [3:0] sent_fall [0:2047];
    integer n_sent = 0, n_got = 0, n_bad = 0, n_first = -1, pulses = 0, xs = 0;
    integer seed = 3;
    task half(input level, input [3:0] val);
        integer slew;
        begin
            slew = $urandom(seed) % 7;
            trace_clk = level;
            #(slew) tdata = val;
            #(41.66 - slew);
        end
    endtask
    task send(input integer count);
        integer i;
        reg [3:0] r, f;
        begin
            for (i = 0; i < count; i = i + 1) begin
                r = $random(seed); f = $random(seed);
                sent_rise[n_sent] = r; sent_fall[n_sent] = f;
                half(1'b1, r); half(1'b0, f);
                n_sent = n_sent + 1;
            end
        end
    endtask
    task session;
        begin #400 n_sent = 0; n_got = 0; n_bad = 0; n_first = -1; pulses = 0; end
    endtask
    always @(posedge ref_200m) begin
        if ($time > 2000 && (cap_valid === 1'bx || (cap_valid && ^cap_byte === 1'bx))) xs = xs + 1;
        if (cap_valid) begin
            pulses = pulses + 1;
            if (os_en) begin
                if (n_first < 0) begin : find
                    integer k;
                    for (k = 0; k < 3 && n_first < 0; k = k + 1)
                        if (cap_byte == {sent_fall[k], sent_rise[k]}) n_first = k;
                    if (n_first >= 0) n_got = 1;
                end else if (n_first + n_got < n_sent) begin
                    if (cap_byte != {sent_fall[n_first + n_got], sent_rise[n_first + n_got]})
                        n_bad = n_bad + 1;
                    n_got = n_got + 1;
                end
            end
        end
    end
    integer fails = 0;
    task check(input cond, input [511:0] what);
        if (!cond) begin $display("FAIL: %0s", what); fails = fails + 1; end
    endtask
    integer round;
    initial begin
        #2000;
        // IDDR path
        session; send(100);
        $display("IDDR   : %0d byte pulses for 100 TRACECLK periods", pulses);
        check(pulses >= 95 && pulses <= 105, "IDDR path: one byte per TRACECLK period");
        check(os_bytes == 0, "the oversampler produced nothing while off");
        // oversampling path, with the IDDR path's PRBS source also on
        for (round = 0; round < 4; round = round + 1) begin
            os_en = 1; test_src = (round % 2); session; send(100);
            $display("OS %0d  : got %0d bad %0d (test_src %0d)", round, n_got, n_bad, test_src);
            check(n_got > 90 && n_bad == 0, "oversampled bytes exact after switching on");
            os_en = 0; test_src = 0; session; send(60);
            check(pulses >= 55 && pulses <= 65, "IDDR path delivers again after switching off");
        end
        check(os_bytes != 0, "the oversampler's byte counter ran");
        check(os_rf >= 8 && os_rf <= 9, "spacing readout");
        check(xs == 0, "no X on cap_valid, none on cap_byte when valid");
        if (fails == 0) $display("RESULT=ALL_PASS"); else $display("RESULT=FAIL (%0d)", fails);
        $finish;
    end
endmodule
`default_nettype wire
