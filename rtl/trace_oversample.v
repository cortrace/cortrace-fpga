// trace_oversample
// =================
// Trace-port capture by oversampling, for targets whose data changes WITH the
// TRACECLK edge (edge-aligned, e.g. the S32K358's slow pads) instead of between
// the edges. The IDDR front end of trace_capture_a7 samples on the TRACECLK
// edge, which for such a target is exactly where the data moves; no common
// IDELAY tap can fix that when the pin clock is low (half a period is tens of
// ns, an IDELAY has 2.4 ns).
//
// Here every pin is sampled by the 200 MHz reference clock and the nibble is
// taken a programmable number of cycles AFTER each TRACECLK edge, where the
// data has settled:
//
//   TRACECLK ______|^^^^^^^^^^^^|____________|^^^^^^^^^^^^|____
//   TRACED   ====X===========X============X===========X=====    (changes with the edge)
//                ^ edge      ^ sample point = edge + `dly` cycles
//
// Both edges carry a nibble (DDR). A byte is {nibble after the falling edge,
// nibble after the rising edge} -- the same {trace_b, trace_a} pair the IDDR
// path delivers, so the host's phase search (parity/order) works unchanged.
//
// Noise handling: 2-FF synchronisers on all five pins; edges that come within
// `blank` cycles of an accepted edge are ignored (ringing on a slow edge) and
// counted; with `vote` the nibble is the bitwise majority of three consecutive
// samples.
//
// Usable up to a pin clock of about 200 MHz / (2 * (dly + 2)): the sample point
// must lie before the next edge. At 12 MHz the half period is 8.3 cycles.
//
// Status for the host: the spacing of the last rising->falling and
// falling->rising edge pair in clk cycles (their sum is the TRACECLK period, so
// the pin clock and its duty cycle can be read), and the count of rejected
// edges.
`default_nettype none
module trace_oversample (
    input  wire        clk,         // 200 MHz reference
    input  wire        rst,
    input  wire        en,          // quasi-static
    input  wire        vote,        // quasi-static: majority of 3 samples
    input  wire [4:0]  dly,         // sample point, cycles after the edge (0..31)
    input  wire [4:0]  blank,       // dead time after an accepted edge, cycles
    input  wire        clr,         // toggles: clear the status
    input  wire        clk_pin,     // TRACECLK after the IBUF
    input  wire [3:0]  data_pin,    // TRACED after IBUF/IDELAY
    output reg  [7:0]  cap_byte,
    output reg         cap_valid,
    output reg  [7:0]  per_rf,      // rising -> falling spacing, cycles (sat. 255)
    output reg  [7:0]  per_fr,      // falling -> rising spacing
    output reg  [15:0] rejects,     // edges ignored by the dead time (sat.)
    output reg  [15:0] bytes_out    // bytes produced (wraps)
);
    // ---- synchronisers ----
    (* ASYNC_REG = "TRUE" *) reg [1:0] c_s = 2'b00;
    (* ASYNC_REG = "TRUE" *) reg [3:0] d_s0 = 4'd0;
    (* ASYNC_REG = "TRUE" *) reg [3:0] d_s1 = 4'd0;
    reg        c_q  = 1'b0;          // clock, one cycle later (edge detect)
    reg [3:0]  d_q1 = 4'd0, d_q2 = 4'd0;
    always @(posedge clk) begin
        c_s  <= {c_s[0], clk_pin};
        d_s0 <= data_pin;
        d_s1 <= d_s0;
        c_q  <= c_s[1];
        d_q1 <= d_s1;
        d_q2 <= d_q1;
    end
    // d_s1 and c_s[1] have the same latency, so d_s1 is the data seen with the
    // clock level c_s[1].
    wire edge_raw = (c_s[1] != c_q);
    wire rise_raw = c_s[1] & ~c_q;
    // ---- dead time and accepted edges ----
    reg [4:0]  dead = 5'd0;
    reg        acc = 1'b0, acc_rise = 1'b0;
    (* ASYNC_REG = "TRUE" *) reg clr_s0 = 1'b0, clr_s1 = 1'b0;
    reg        clr_q = 1'b0;
    reg [7:0]  since = 8'd0;
    always @(posedge clk) begin
        acc <= 1'b0;
        clr_s0 <= clr;
        clr_s1 <= clr_s0;
        clr_q <= clr_s1;
        if (dead != 5'd0) dead <= dead - 5'd1;
        if (since != 8'hFF) since <= since + 8'd1;
        if (clr_q != clr_s1) begin
            rejects <= 16'd0; per_rf <= 8'd0; per_fr <= 8'd0;
        end
        if (edge_raw) begin
            if (dead == 5'd0 || !en) begin
                acc      <= en;
                acc_rise <= rise_raw;
                dead     <= blank;
                since    <= 8'd1;
                // spacing to the previous accepted edge
                if (rise_raw) per_fr <= since; else per_rf <= since;
            end else if (rejects != 16'hFFFF) begin
                rejects <= rejects + 16'd1;
            end
        end
        if (rst) begin
            dead <= 5'd0; acc <= 1'b0; since <= 8'd0;
            rejects <= 16'd0; per_rf <= 8'd0; per_fr <= 8'd0;
        end
    end
    // ---- delay the accepted edge to the sample point ----
    reg [31:0] edge_sh = 32'd0;      // bit k: an edge was accepted k+1 cycles ago
    reg [31:0] rise_sh = 32'd0;
    always @(posedge clk) begin
        edge_sh <= {edge_sh[30:0], acc};
        rise_sh <= {rise_sh[30:0], acc_rise};
    end
    // The edge is seen in c_s[1] at cycle T0, registered as `acc` in T0+1 and in
    // edge_sh[0] in T0+2; edge_sh[dly] is set in T0+2+dly, where nib (d_q1) is
    // the data of cycle T0+1+dly. Clock and data have the same synchroniser
    // latency, so the nibble is taken dly+1 cycles after the edge on the pin
    // (plus the synchroniser delay common to both).
    wire sample_now = en & edge_sh[dly];
    wire sample_rise = rise_sh[dly];
    wire [3:0] maj = (d_q1 & d_q2) | (d_q1 & d_s1) | (d_q2 & d_s1);
    wire [3:0] nib = vote ? maj : d_q1;
    reg [3:0] nib_r = 4'd0;
    always @(posedge clk) begin
        cap_valid <= 1'b0;
        if (sample_now) begin
            if (sample_rise) begin
                nib_r <= nib;
            end else begin
                cap_byte  <= {nib, nib_r};
                cap_valid <= 1'b1;
                bytes_out <= bytes_out + 16'd1;
            end
        end
        if (rst) begin cap_valid <= 1'b0; bytes_out <= 16'd0; nib_r <= 4'd0; end
    end
    initial begin
        cap_byte = 8'd0; cap_valid = 1'b0; per_rf = 8'd0; per_fr = 8'd0;
        rejects = 16'd0; bytes_out = 16'd0;
    end
endmodule
`default_nettype wire
