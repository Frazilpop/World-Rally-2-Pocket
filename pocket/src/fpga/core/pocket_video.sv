// SPDX-License-Identifier: GPL-3.0-or-later
// World Rally 2 for Analogue Pocket — board video (48 MHz + ce_pix) to the
// APF video bus (8 MHz pixel clock)
//
// TWO PROBLEMS, KEPT APART
//
// 1. Getting each pixel from the 48 MHz domain into the 8 MHz one exactly
//    once.
//
//    Both clocks come from one PLL and one VCO (864 MHz, /18 and /108), so an
//    8 MHz rising edge always coincides with a 48 MHz rising edge. That makes
//    this a SYNCHRONOUS crossing, timed by the fitter like any other path —
//    there is no synchroniser here and none is wanted.
//
//    What the PLL cannot promise is WHICH of the six 48 MHz edges in a pixel
//    the 8 MHz edge lands on: ce_pix is the board's own divide-by-six, and
//    its counter starts wherever reset leaves it. So the pixel is captured
//    into `hold` on ce_pix and held for all six cycles, and the 8 MHz edge
//    samples `hold` wherever it falls. Both run at exactly one event per 125
//    ns, so every pixel is sampled once — never dropped, never doubled —
//    whatever the phase. The phase only moves the latency, by up to one pixel.
//    The one alignment that needs thought, an 8 MHz edge on the same edge that
//    reloads `hold`, sees the OLD pixel, deterministically, because that is
//    an ordinary hold-time check the fitter closes. core_constraints.sdc says
//    why the path is timed rather than cut.
//
// 2. Meeting the APF's rules for the bus (Analogue: Bus Communication, VIDEO).
//
//      - VS is a single-cycle pulse once per frame, HS a single-cycle pulse
//        once per line: the board's levels are turned into rising-edge pulses.
//      - "HS may not be immediately sent until 3 cycles after VS": the board
//        raises vsync at the start of a line (hcnt 0) and hsync in horizontal
//        blanking, hundreds of pixels apart, so this never binds on today's
//        timing; it is enforced anyway, by holding an HS back until the third
//        cycle after VS, because the timing is per board and may move.
//        (World Rally 2: vsync from line 250, hsync at pixels 408-455.)
//      - DE high for the whole active line and RGB zero whenever DE is low.
//      - One clear cycle between HS and DE either way: the board's hsync sits
//        24 pixels into a 128-pixel blanking window, so this holds by construction and
//        is not re-checked here.
//
// 3. Underscan, for CRTs (Core Settings, `underscan`). Through the Analogue
//    DAC the Pocket builds the CRT's raster itself and fills it with the
//    frame DE carries, so a 384 x 240 frame reaches every edge of the tube,
//    and a television's overscan hides what the game draws a few dots from
//    the frame's edges. (Re-timing a line, its pixel clock and its syncs
//    changes nothing on the tube, Dec 2026.)
//
//    What the Pocket does with a larger frame was found on a CRT (14-15 Dec
//    2026) by trying a dozen sizes: up to 240 lines it takes the frame line
//    for line and doesn't shrink it, so extra width only runs further into
//    the overscan; past 240 lines it scales the frame down to fit, by steps
//    rather than by 240 / H: 241, 242 and 243 lines all come out the same,
//    the picture pinned to the top with a little black left, right and
//    below, and 252 and 256 lines shrink it further, more black than the
//    overscan takes. So the one useful border is the Pocket's smallest step,
//    and the frame that asks for it is the smallest past 240 lines:
//
//      off   384 x 240, as the board draws it                  scaler slot 0
//      on    386 x 241: 1 black dot each side, 1 line at the top          1
//
//    video.json gives both slots 4:3. The dot each side keeps the picture in
//    the middle of the frame; the line goes at the top, where the Pocket's
//    shrink leaves none.
//
//    The board's frame is 264 lines with the picture on the first 240 and
//    vsync on 250-257: the top border is the frame's last line, 263.
//    Horizontally the picture is dots 0-383 of a 512-dot line: the border is
//    dots 384 and 511. HS stays the board's, at 408-455, 23 dots after the
//    right border and 55 before the left one, so it is clear of DE either
//    way and the line's timing is the same with the border on or off. Dots
//    and lines are counted from the picture's own first dot (hblank falling)
//    and first line (vblank falling), so the module needs nothing of the
//    board's counters. The setting is taken as vsync rises, where the
//    Pocket's frame starts (the top border line comes after it), so a frame
//    never changes size part way.
//
//    The slot goes to the Pocket on the first blanking cycle after DE falls
//    (APF's "set scaler slot" word: slot in bits 15:13, function 0 in 2:0),
//    on every line; with underscan off that word is zero, as the bus was
//    before.
//
// 4. A ruler for measuring a set's overscan (`ruler`, on with the diagnostic
//    overlay). Stripes 40 dots deep run in from each edge of the frame the
//    Pocket gets, border included: across picture lines 96-143 at the left
//    and right, down picture dots 256-303 at the top and bottom (clear of
//    the overlay's flags and counters). Counted from the frame's edge, each
//    8 dots is one colour – red, green, blue, white, yellow – in stripes of
//    two, coloured then black. Whatever a photo of the tube shows of it says
//    how many dots and lines the set hides at that edge, to two.

`default_nettype none

module pocket_video (
    input  wire        clk,            // 48 MHz core clock
    input  wire        ce_pix,
    input  wire        hs, vs, hblank, vblank,
    input  wire [7:0]  r, g, b,
    input  wire        underscan,      // a one-dot, one-line black frame round the picture (clk)
    input  wire        ruler,          // edge stripes for measuring overscan (clk)

    input  wire        clk_vid,        // 8 MHz, same PLL as clk
    output reg  [23:0] video_rgb,
    output reg         video_de,
    output reg         video_hs,
    output reg         video_vs,
    output wire        video_skip
);

    // ------------------------------------------------------------ 48 MHz
    // The board's frame (wrally2_video_timing): dots a line and of the
    // picture, lines a frame and of the picture.
    localparam [9:0] HTOT = 10'd512;
    localparam [8:0] HPIC = 9'd384, VTOT = 9'd264, VPIC = 9'd240;

    // hx: this dot's place in the line, 0 = the picture's first dot.
    // vy: this line's place in the frame, 0 = the picture's first line.
    reg [8:0]  hx = 9'd0, vy = 9'd0;     // vy runs 0-263, the board's frame
    reg        hb_d = 1'b1, vb_d = 1'b1, vs_d = 1'b0;
    reg        on = 1'b0;                // underscan, for this frame

    // the border: dots each side, lines top, lines bottom
    localparam [8:0] BX = 9'd1, BT = 9'd1, BB = 9'd0;
    localparam [8:0] R_END = HPIC + BX;    // right border 384 to R_END-1
    localparam [8:0] L_BEG = 9'(HTOT - {1'b0, BX}); // left border L_BEG to 511
    localparam [8:0] B_END = VPIC + BB;    // bottom border 240 to B_END-1
    localparam [8:0] T_BEG = VTOT - BT;    // top border T_BEG to 263
    localparam [8:0] V_LST = VTOT - 9'd1;  // the frame's last line
    localparam [8:0] W_LST = HPIC - 9'd1;  // the picture's last dot
    localparam [8:0] H_LST = VPIC - 9'd1;  // ... and last line

    wire       line0 = hb_d & ~hblank;             // picture's first dot
    wire [8:0] hx_n  = line0 ? 9'd0 : hx + 9'd1;
    wire       frm0  = line0 & ~vblank & vb_d;     // ... of the first line
    wire [8:0] vy_n  = frm0 ? 9'd0 : line0 ? vy + 9'd1 : vy;
    wire       on_n  = (vs & ~vs_d) ? underscan : on;

    wire       pic   = ~(hblank | vblank);
    // the left border leads the next line's picture, so it belongs to that
    // line
    wire       b_h   = (hx_n < R_END) || (hx_n >= L_BEG);
    wire [8:0] vl    = (hx_n < L_BEG) ? vy_n : (vy_n == V_LST) ? 9'd0 : vy_n + 9'd1;
    wire       b_v   = (vl < B_END) || (vl >= T_BEG);
    wire       b_de  = b_h & b_v;

    // the ruler: this dot's place in the frame the Pocket gets (fx, fy), its
    // distance from the nearer edge each way, and the colour for that
    wire       de_n  = on_n ? b_de : pic;
    wire [8:0] fx    = !on_n ? hx_n : (hx_n >= L_BEG) ? hx_n - L_BEG : hx_n + BX;
    wire [8:0] fy    = !on_n ? vy_n : (vl >= T_BEG) ? vl - T_BEG : vl + BT;
    wire [8:0] fw1   = on_n ? W_LST + BX + BX : W_LST;   // last dot, last line
    wire [8:0] fh1   = on_n ? H_LST + BT + BB : H_LST;
    wire [8:0] dx    = (fx < fw1 - fx) ? fx : fw1 - fx;
    wire [8:0] dy    = (fy < fh1 - fy) ? fy : fh1 - fy;
    wire [8:0] py    = on_n ? vl : vy_n;               // the picture's line
    wire       r_lr  = (py >= 9'd96)  && (py < 9'd144) && (dx < 9'd40);
    wire       r_tb  = (hx_n >= 9'd256) && (hx_n < 9'd304) && (dy < 9'd40);
    // rd: under 40 where the ruler shows; its 8s pick the colour, its 2s
    // the black half of each stripe pair
    /* verilator lint_off UNUSEDSIGNAL */
    wire [8:0] rd    = r_lr ? dx : dy;
    /* verilator lint_on UNUSEDSIGNAL */
    wire [2:0] r_8   = rd[5:3];
    wire       r_gap = rd[1];
    reg  [23:0] r_rgb;
    always @* begin
        case (r_8)
        3'd0:    r_rgb = 24'hFF0000;
        3'd1:    r_rgb = 24'h00FF00;
        3'd2:    r_rgb = 24'h0000FF;
        3'd3:    r_rgb = 24'hFFFFFF;
        default: r_rgb = 24'hFFFF00;
        endcase
        if (r_gap) r_rgb = 24'h000000;
    end
    wire       r_on  = ruler & de_n & (r_lr | r_tb);

    reg [23:0] hold_rgb;
    reg        hold_de, hold_hs, hold_vs;
    reg        hold_slot = 1'b0;

    always @(posedge clk) if (ce_pix) begin
        hb_d <= hblank;
        vb_d <= vblank;
        vs_d <= vs;
        hx   <= hx_n;
        vy   <= vy_n;
        on   <= on_n;

        hold_rgb  <= r_on ? r_rgb : pic ? {r, g, b} : 24'h000000;
        hold_de   <= de_n;
        hold_hs   <= hs;
        hold_vs   <= vs;
        hold_slot <= on_n;
    end

    // ------------------------------------------------------------- 8 MHz
    reg [23:0] s_rgb;
    reg        s_slot;
    reg        s_de, s_hs, s_vs;
    reg        s_hs_d, s_vs_d;
    reg [1:0]  since_vs;               // saturates at 3
    reg        hs_pend;

    always @(posedge clk_vid) begin
        s_rgb  <= hold_rgb;
        s_slot <= hold_slot;
        s_de   <= hold_de;
        s_hs   <= hold_hs;
        s_vs   <= hold_vs;
        s_hs_d <= s_hs;
        s_vs_d <= s_vs;

        video_vs <= s_vs & ~s_vs_d;
        if (s_vs & ~s_vs_d) since_vs <= 2'd0;
        else if (since_vs != 2'd3) since_vs <= since_vs + 2'd1;

        // An HS that would land inside the three cycles after VS waits for
        // the third. `since_vs` is the count as of the previous cycle, so
        // `since_vs >= 2` here means this HS goes out three cycles after the
        // VS pulse.
        video_hs <= 1'b0;
        if ((s_hs & ~s_hs_d) || hs_pend) begin
            if (since_vs >= 2'd2 && !(s_vs & ~s_vs_d)) begin
                video_hs <= 1'b1;
                hs_pend  <= 1'b0;
            end else begin
                hs_pend  <= 1'b1;
            end
        end

        video_de  <= s_de;
        video_rgb <= s_de     ? s_rgb                         :
                     video_de ? {8'd0, 2'd0, s_slot, 13'd0}   :   // DE has just fallen
                                24'h000000;
    end

    assign video_skip = 1'b0;

    initial begin
        since_vs = 2'd3;
        hs_pend  = 1'b0;
    end

endmodule

`default_nettype wire
