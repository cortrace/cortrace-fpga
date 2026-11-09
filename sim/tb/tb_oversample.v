// tb_oversample
// =============
// trace_oversample against an EDGE-ALIGNED target: the four data lines change
// together with each TRACECLK edge (after a random 0..6 ns slew). The captured
// bytes must be the sent byte sequence (byte = {nibble after the falling edge,
// nibble after the rising edge}; the host's phase search picks the order).
//
// Cases:
//   1  disabled: no bytes, but the clock spacings are measured
//   2  clean captures at 6, 12 and 20 MHz with the sample point suited to each
//   3  duty cycle: the two spacings differ as the pulse widths do
//   4  ringing on the clock edges: runts rejected and counted, bytes exact
//   5  one-sample glitches on the data: wrong without `vote`, exact with it
//   6  a stopped clock: no phantom bytes, spacing saturates, capture resumes
//   7  enable toggled in the middle of a stream
//   8  status clear
//   9  the largest sample point (31) on a slow clock
//
// Run: iverilog -g2012 -o tb tb_oversample.v ../../rtl/trace_oversample.v ; vvp tb
`timescale 1ns/1ps
`default_nettype none
module tb_oversample;
    reg clk = 0;
    always #2.5 clk = ~clk;            // 200 MHz
    reg rst = 1;
    reg en = 0, vote = 0, clr = 0;
    reg [4:0] dly = 5'd4, blank = 5'd3;
    reg       trace_clk = 0;
    reg [3:0] trace_d = 4'd0;
    wire [7:0] cap_byte;
    wire       cap_valid;
    wire [7:0] per_rf, per_fr;
    wire [15:0] rejects, bytes_out;
    trace_oversample dut (
        .clk(clk), .rst(rst), .en(en), .vote(vote), .dly(dly), .blank(blank),
        .clr(clr), .clk_pin(trace_clk), .data_pin(trace_d),
        .cap_byte(cap_byte), .cap_valid(cap_valid),
        .per_rf(per_rf), .per_fr(per_fr), .rejects(rejects), .bytes_out(bytes_out)
    );
    // ---- scoreboard: expected byte i = {fall_i, rise_i} ----
    reg [3:0] sent_rise [0:4095];
    reg [3:0] sent_fall [0:4095];
    integer n_sent = 0, n_got = 0, n_bad = 0, n_first = -1;
    integer got_while_off = 0, pulses = 0;
    integer shown = 0;
    task session;       // let the last bytes of the previous run drain first
        begin
            #300;
            n_sent = 0; n_got = 0; n_bad = 0; n_first = -1; shown = 0;
        end
    endtask
    always @(posedge clk) if (cap_valid) begin
        pulses = pulses + 1;
        if (!en) got_while_off = got_while_off + 1;
        else if (n_first < 0) begin : find
            integer k;
            // the first byte may pair a stale nibble: align on the first sent bytes
            for (k = 0; k < 3 && n_first < 0; k = k + 1)
                if (cap_byte == {sent_fall[k], sent_rise[k]}) n_first = k;
            if (n_first >= 0) n_got = 1;
        end else if (n_first + n_got >= n_sent) begin
            // a byte after the last one sent (the run is over): nothing to compare
            n_got = n_got + 1;
        end else begin
            if (cap_byte != {sent_fall[n_first + n_got], sent_rise[n_first + n_got]}) begin
                n_bad = n_bad + 1;
                if (shown < 3) begin
                    shown = shown + 1;
                    $display("  bad byte %0d: got %h exp %h%h (t=%0t)", n_got, cap_byte,
                             sent_fall[n_first + n_got], sent_rise[n_first + n_got], $time);
                end
            end
            n_got = n_got + 1;
        end
    end
    // ---- the target ----
    integer seed = 7;
    // One half period: the clock goes to `level`, the data to `val` after a
    // 0..6 ns slew, for `dur` ns in total. With `ring` the clock has a 2 ns runt
    // 3..11 ns after the edge; with `glitch` the data has a 3 ns spike (shorter
    // than one 200 MHz sample) 8..29 ns after it.
    task half(input level, input [3:0] val, input real dur, input integer ring,
              input integer glitch);
        integer slew, rpos, gpos;
        begin
            slew = $urandom(seed) % 7;
            rpos = 3 + $urandom(seed) % 9;      // runt 3..11 ns after the edge
            gpos = 8 + $urandom(seed) % 22;     // data spike 8..29 ns after it
            trace_clk = level;
            fork
                begin #(slew) trace_d = val; end
                if (ring) begin #(rpos) trace_clk = ~level; #2 trace_clk = level; end
                if (glitch) begin #(gpos) trace_d = ~val; #3 trace_d = val; end
                #(dur);
            join
        end
    endtask
    // `count` bytes: rising half `hi` ns, falling half `lo` ns.
    task send(input integer count, input real hi, input real lo, input integer ring,
              input integer glitch);
        integer i;
        reg [3:0] r, f;
        begin
            for (i = 0; i < count; i = i + 1) begin
                r = $random(seed); f = $random(seed);
                sent_rise[n_sent] = r; sent_fall[n_sent] = f;
                half(1'b1, r, hi, ring, glitch);
                half(1'b0, f, lo, ring, glitch);
                n_sent = n_sent + 1;
            end
        end
    endtask
    integer fails = 0;
    task check(input cond, input [511:0] what);
        if (!cond) begin $display("FAIL: %0s", what); fails = fails + 1; end
    endtask
    task clear_status;
        begin clr = ~clr; #100; end
    endtask
    integer at_off;
    initial begin
        repeat (8) @(posedge clk); rst = 0;
        // ---- 1. disabled ----
        send(20, 41.66, 41.66, 0, 0);
        check(got_while_off == 0, "no output while disabled");
        check(per_rf >= 8 && per_rf <= 9 && per_fr >= 8 && per_fr <= 9,
              "spacings measured while disabled (12 MHz: 8..9 cycles)");
        // ---- 2. clean, three pin clocks ----
        en = 1; dly = 5'd10; blank = 5'd6; session;       // 6 MHz, half 83.3 ns
        #100 send(200, 83.33, 83.33, 0, 0);
        $display("6 MHz : got %0d bad %0d", n_got, n_bad);
        check(n_got > 180 && n_bad == 0, "6 MHz bytes exact");
        check(per_rf >= 16 && per_rf <= 17, "6 MHz spacing 16..17 cycles");
        dly = 5'd4; blank = 5'd3; session;                 // 12 MHz
        #100 send(300, 41.66, 41.66, 0, 0);
        $display("12 MHz: got %0d bad %0d", n_got, n_bad);
        check(n_got > 280 && n_bad == 0, "12 MHz bytes exact");
        dly = 5'd2; blank = 5'd2; session;                 // 20 MHz, half 25 ns
        #100 send(300, 25.0, 25.0, 0, 0);
        $display("20 MHz: got %0d bad %0d", n_got, n_bad);
        check(n_got > 280 && n_bad == 0, "20 MHz bytes exact");
        // ---- 3. duty cycle: 30 % high, 12 MHz ----
        dly = 5'd3; blank = 5'd2; session;
        clear_status;
        send(100, 25.0, 58.33, 0, 0);
        $display("duty  : rf %0d fr %0d (high 25 ns = 5, low 58 ns = 11.7)", per_rf, per_fr);
        check(per_rf >= 4 && per_rf <= 6, "high pulse measured");
        check(per_fr >= 11 && per_fr <= 13, "low pulse measured");
        check(n_bad == 0 && n_got > 90, "bytes exact with a 30 % duty");
        // ---- 4. ringing ----
        dly = 5'd4; blank = 5'd3; session; clear_status;
        send(300, 41.66, 41.66, 1, 0);
        $display("ring  : got %0d bad %0d rejects %0d", n_got, n_bad, rejects);
        check(n_bad == 0 && n_got > 280, "bytes exact with ringing");
        check(rejects > 0, "ringing edges counted");
        // ---- 5. data glitches ----
        vote = 0; session; clear_status;
        send(300, 41.66, 41.66, 0, 1);
        $display("glitch, no vote: bad %0d of %0d", n_bad, n_got);
        check(n_bad > 20, "single-sample glitches corrupt bytes without the vote");
        vote = 1; session;
        #100 send(300, 41.66, 41.66, 0, 1);
        $display("glitch, vote   : bad %0d of %0d", n_bad, n_got);
        check(n_bad == 0 && n_got > 280, "the vote removes single-sample glitches");
        vote = 0;
        // ---- 6. stopped clock ----
        session; clear_status;
        send(40, 41.66, 41.66, 0, 0);
        #100 pulses = 0;
        #3000;                                  // clock stays low
        check(pulses == 0, "no bytes while the clock is stopped");
        send(1, 41.66, 41.66, 0, 0);
        check(per_fr == 8'hFF, "spacing after a long stop saturates");
        send(39, 41.66, 41.66, 0, 0);
        check(n_got > 70 && n_bad == 0, "capture resumes after the stop");
        // ---- 7. enable toggled mid-stream ----
        session; clear_status;
        send(40, 41.66, 41.66, 0, 0);
        en = 0; got_while_off = 0;
        send(40, 41.66, 41.66, 0, 0);
        check(got_while_off == 0, "disabled again: no bytes");
        check(per_rf >= 8 && per_rf <= 9, "still measuring while disabled");
        en = 1; session;
        send(60, 41.66, 41.66, 0, 0);
        check(n_got > 50 && n_bad == 0, "enabled again: bytes exact");
        // ---- 8. clear ----
        clear_status;
        check(rejects == 0, "clear resets the reject count");
        check(per_rf == 0 && per_fr == 0, "clear resets the spacings");
        // ---- 9. largest sample point, slow clock (half 250 ns = 50 cycles) ----
        dly = 5'd31; blank = 5'd20; session;
        #100 send(40, 250.0, 250.0, 0, 0);
        $display("1.7 MHz, dly 31: got %0d bad %0d", n_got, n_bad);
        check(n_got > 30 && n_bad == 0, "sample point 31 works on a slow clock");
        if (fails == 0) $display("RESULT=ALL_PASS"); else $display("RESULT=FAIL (%0d)", fails);
        $finish;
    end
endmodule
`default_nettype wire
