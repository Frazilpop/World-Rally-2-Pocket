// SPDX-License-Identifier: GPL-3.0-or-later
// World Rally 2 (Pocket) — save states for the board.
//
// The board is saved at a clean point and loaded into a fresh run, and from
// the clock each lets go the two are the same.
//
// THE CLEAN POINT. Everything the game runs counts board time's ticks
// (wrally2_cpu_clk): the 68000's enables, the DS5002's clock, IRQ 6, the
// GAE1's samples. So the board stops whole when board time does
// (ss_freeze), and the video runs on beside it. A save parks the 68000 at
// its next instruction boundary and freezes on the first clock where it is
// parked with its bus idle, nothing holds board time (no sprite copy, the
// GAE1 idle) and board time's next enable is a phi2: the 68000's last enable
// is then a phi2 and its next a phi1. The DS5002 stops wherever it is: the
// whole chip is on a scan chain and goes back as it was. The raster is
// recorded. A save or a load lets go in the one clock where the raster is
// back at that position, a whole frame or more after the last word, so board
// time starts again at the very raster clock it stopped at.
//
// THE WINDOW. ss_addr is a word of the file (its byte offset / 2). ss_rd puts
// that word on ss_do within SS_CLOCKS clocks, ss_wr writes ss_di there; one at
// a time, SS_CLOCKS apart at the fastest. ss_save asks for a clean point;
// ss_status says 0 running, 1 busy, 2 ok (frozen, or a load restored and
// waiting to let go), 3 error. ss_go ends a save's read-out, or a load's
// writes. A load starts by itself: words 0 to 15 written while running are
// the header, and if words 0 to 11 match this board and its ROM the board
// stops at word 15 for the rest (ss_loading); if not, nothing is touched and
// ss_refused says so.
//
// THE FILE (byte offsets; memories in the 68000's byte order):
//   00000 header            00040 the board's words     00100 the 68000
//   00200 the DS5002's chain 00300 its internal RAM     00400 the vregs
//   08000 the DS5002's SRAM  10000 VRAM (the GAE1's registers at 12890)
//   20000 the sprite buffer  30000 work RAM             38000 shared RAM
//   40000 palette            42000 extra RAM
// Everything the 68000 can reach is read and written at its own address with
// ordinary bus cycles (ss_bus): no RAM array is touched for those.
//
// THE 68000 (fx68k with tools/patches/fx68k-state.patch) is put back as on
// the Genesis core this method comes from: held in extReset with its clock
// run alone a while, its registers through the register file's port, let
// out of reset with the reset vectors answered from the state (the saved
// SSP, and the PC less the prefetch's 2, less 6 in STOP's loop), parked at
// the reset's dispatch where the exception latches and SR are set, let go to
// the boundary and parked again, and there the SR, the latches, inl,
// intPend, prevNmi, Tpend, tState, eCntr and rVma loaded. IPL is held off
// (ss_noirq) until then.

`timescale 1ns/1ps
`default_nettype none

module wrally2_state #(
    parameter [15:0] CORE_VER_HI = 16'h0101,   // 1.1.0
    parameter [15:0] CORE_VER_LO = 16'h0000
)(
    input  wire        clk,
    input  wire        rst,             // power-up's, and until the ROM is in
    input  wire        board_rst,       // the board's own reset (a wake's file can come under it)
    input  wire [2:0]  game,

    // ---- the window
    input  wire        ss_save,
    input  wire        ss_go,
    output wire [1:0]  ss_status,
    output wire        ss_loading,      // a load: the header matched, until it lets go
    output reg         ss_refused,      // the last header didn't match
    input  wire [17:0] ss_addr,
    input  wire        ss_rd,
    output reg  [15:0] ss_do,
    input  wire        ss_wr,
    input  wire [15:0] ss_di,

    // ---- the ROM image, as it loads (for the header's sum)
    input  wire        dl_wr,
    input  wire [15:0] dl_data,

    // ---- the raster (wall time)
    input  wire [8:0]  vpos,
    input  wire [9:0]  hpos,
    input  wire [15:0] pix,              // the pixel divider's accumulator
    input  wire        frame_edge,

    // ---- board time and what holds it
    output reg         ss_freeze,
    output reg         ss_run68,         // the 68000's enables alone
    output reg         ss_ph0,           // board time's phase to phi1
    output reg         ss_noirq,         // IPL held off (a load's restore)
    output reg         ss_cinval,        // (let-go) the 68000's and the GAE1's ROM lines emptied
    input  wire        ph1_gap,          // no enable landing, a phi1 due
    output wire        ss_stop,          // (a save) this clock's phi1 held back: the freeze
    input  wire        cpu_hold,         // the sprite copy, the GAE1, the DS5002's owed clocks
    input  wire        rom_idle,         // the 68000's ROM port asks nothing

    // ---- the 68000
    output reg         ss_park68,
    output reg         ss_parkdisp68,
    output reg         ss_rst68,
    input  wire        fx_atstart,
    input  wire        fx_atdisp,
    input  wire        fx_busidle,
    input  wire [9:0]  fx_uaddr,
    input  wire [31:0] fx_regq,
    input  wire [31:0] fx_pc,
    input  wire [15:0] fx_sr,
    input  wire [15:0] fx_misc,
    input  wire [15:0] fx_grpdisp,
    input  wire [15:0] fx_clk,
    output wire [4:0]  fx_rega,
    output wire        fx_regwe,
    output wire [31:0] fx_regd,
    output reg         fx_srwe, fx_miscwe, fx_grpwe, fx_clkwe,
    output reg  [15:0] fx_srd, fx_miscd, fx_grpd, fx_clkd,
    output reg         ss_vec,
    output reg  [31:0] ss_vec_sp,
    output reg  [31:0] ss_vec_pc,
    input  wire        cpu_asn,
    input  wire        cpu_vec3,
    input  wire [2:0]  cpu_ipl_n,
    input  wire        bus_idle,         // no SRAM request in hand

    // ---- the bus, as the 68000 drives it (word cycles)
    output wire        ss_bus,
    output reg         ss_as,
    output reg  [23:1] ss_a,
    output reg  [15:0] ss_d,
    output reg         ss_rw,
    input  wire [15:0] bus_q,
    input  wire        bus_rdy,

    // ---- the DS5002: its chain (this module -> jt8051 -> this module),
    // its internal RAM, its SRAM, a byte at a time
    output wire        ss_sh,
    output wire        ss_si,
    input  wire        mcu_so,
    output wire        ss_ir,
    output wire [6:0]  ss_ir_a,
    output wire        ss_ir_we,
    output wire [7:0]  ss_byte_d,
    input  wire [7:0]  ss_ir_q,
    output wire        ss_ds,
    output wire [14:0] ss_ds_a,
    output wire        ss_ds_we,
    input  wire [7:0]  ss_ds_q,

    // ---- the sprite buffer
    output wire [14:0] ss_sb_a,
    output wire        ss_sb_we,
    output wire [15:0] ss_sb_d,
    input  wire [15:0] ss_sb_q,

    // ---- the board's words at 0x46-0x71 (aux 3-24), read and written by the top
    input  wire [399:0] aux_q,           // word i at [i*16 +: 16]; 0-2 are this module's
    output wire        aux_we,
    output wire [4:0]  aux_i,
    output wire [15:0] aux_d
);

    localparam int SS_CLOCKS = 20;
    localparam [17:0] LAST   = 18'h21FFF;         // the file's last word
    localparam [31:0] SS_START_PC = 32'd2;
    localparam [31:0] SS_STOP_PC  = 32'd6;
    localparam  [9:0] SS_STOP_UA  = 10'h3A2;
    localparam  [8:0] CHAIN_BITS  = 9'd359;       // 22 x 16 + 7

    // ================================================================ the ROM's sum
    /* verilator lint_off PROCASSINIT */
    logic [31:0] rom_words = '0, rom_sum = '0;     // from power-up: the ROM loads once
    logic [31:0] frames = '0;
    /* verilator lint_on PROCASSINIT */
    always_ff @(posedge clk) begin
        if (dl_wr) begin
            rom_words <= rom_words + 32'd1;
            rom_sum   <= {rom_sum[30:0], rom_sum[31]} + {16'd0, dl_data};
        end
        if (frame_edge) frames <= frames + 32'd1;
    end

    // ================================================================ regions
    typedef enum logic [3:0] {
        E_RUN, E_SEEK, E_FROZEN, E_UNSCAN, E_WAIT,
        E_LSTOP, E_LOADING, E_R0, E_R1, E_R2, E_R3, E_R4
    } est_t;
    est_t st;

    logic        rd_busy, wr_busy;
    logic [4:0]  e_cnt;
    logic [17:0] e_a;
    logic [15:0] e_wd;

    wire [17:0] ea = e_a;
    wire in_hdr   = ea < 18'h20;
    wire in_aux   = ea >= 18'h20    && ea < 18'h39;
    wire in_68k   = ea >= 18'h80    && ea < 18'hC0;
    wire in_chain = ea >= 18'h100   && ea < 18'h117;
    wire in_iram  = ea >= 18'h180   && ea < 18'h1C0;
    wire in_vregs = ea >= 18'h202   && ea < 18'h205;
    wire in_ds    = ea >= 18'h4000  && ea < 18'h8000;
    wire in_vram  = ea >= 18'h8000  && ea < 18'h10000;
    wire in_sbuf  = ea >= 18'h10000 && ea < 18'h18000;
    wire in_wram  = ea >= 18'h18000 && ea < 18'h1C000;
    wire in_shram = ea >= 18'h1C000 && ea < 18'h20000;
    wire in_pal   = ea >= 18'h20000 && ea < 18'h21000;
    wire in_xram  = ea >= 18'h21000 && ea <= LAST;
    wire last_chain = ea == 18'h116;
    wire [17:0] o_aux = ea - 18'h20, o_68k = ea - 18'h80;

    // The 68000 address of a word reached through the bus
    logic        e_bus;
    logic [23:1] e_bus_a;
    always_comb begin
        e_bus = 1'b1;
        e_bus_a = '0;
        if (in_vregs)      e_bus_a = 23'h10C000 | 23'(ea[2:0]);                    // 218000
        else if (in_vram)  e_bus_a = 23'h100000 | 23'(ea[14:0]);                   // 200000
        else if (in_wram)  e_bus_a = 23'h7F0000 | 23'(ea[13:0]);                   // FE0000
        else if (in_shram) e_bus_a = 23'h7F4000 | 23'(ea[13:0]);                   // FE8000
        else if (in_pal)   e_bus_a = 23'h108000 | 23'(ea[11:0]);                   // 210000
        else if (in_xram)  e_bus_a = 23'h109000 | 23'(ea[11:0]);                   // 212000
        else e_bus = 1'b0;
    end

    // ================================================================ bus cycles
    typedef enum logic [2:0] { B_IDLE, B_ADDR, B_AS, B_HOLD, B_END } bst_t;
    bst_t        b_st;
    logic [1:0]  b_cnt;
    logic [15:0] b_q;
    assign ss_bus = (b_st != B_IDLE);
    always_ff @(posedge clk) begin
        if (rst) begin
            b_st <= B_IDLE; ss_as <= 1'b0;
        end else case (b_st)
            B_IDLE: ;
            B_ADDR: begin ss_as <= 1'b1; b_st <= B_AS; end
            B_AS:   if (bus_rdy) begin b_cnt <= 2'd0; b_st <= B_HOLD; end
            B_HOLD: begin
                b_cnt <= b_cnt + 2'd1;
                if (b_cnt == 2'd1) begin b_q <= bus_q; ss_as <= 1'b0; b_st <= B_END; end
            end
            B_END:  b_st <= B_IDLE;
            default: b_st <= B_IDLE;
        endcase
        if ((rd_busy | wr_busy) && e_cnt == 5'd0 && e_bus && b_st == B_IDLE) begin
            ss_a  <= e_bus_a;
            ss_rw <= rd_busy;
            ss_d  <= e_wd;
            b_st  <= B_ADDR;
        end
    end

    // ================================================================ the chain
    logic [8:0]  ch_pos;          // bits moved, mod 359
    logic        ch_done;         // (a load) its last word written
    logic [15:0] rd_sh;
    wire un_chain = st == E_UNSCAN && ch_pos != 9'd0;
    wire ch_move  = (rd_busy | wr_busy) && in_chain && e_cnt >= 5'd1 && e_cnt <= (last_chain ? 5'd7 : 5'd16);
    assign ss_sh = ch_move || un_chain;
    assign ss_si = (wr_busy && in_chain) ? e_wd[4'(5'd16 - e_cnt)] : mcu_so;

    // ================================================================ bytes, the sprite buffer, the 68000's port
    // A word of the DS5002's RAMs is two bytes: the even one at e_cnt 0-2
    // (read at 2), the odd at 3-5 (read at 5); a write at 0 and 3.
    wire        e_odd  = e_cnt >= 5'd3;
    wire        b_we   = wr_busy && (e_cnt == 5'd0 || e_cnt == 5'd3);
    assign ss_byte_d = e_odd ? e_wd[7:0] : e_wd[15:8];
    assign ss_ir    = (rd_busy | wr_busy) && in_iram;
    assign ss_ir_a  = {ea[5:0], e_odd};
    assign ss_ir_we = ss_ir && b_we;
    assign ss_ds    = (rd_busy | wr_busy) && in_ds;
    assign ss_ds_a  = {ea[13:0], e_odd};
    assign ss_ds_we = ss_ds && b_we;
    logic [7:0] byte_hi;

    assign ss_sb_a  = ea[14:0];
    assign ss_sb_we = wr_busy && in_sbuf && e_cnt == 5'd0;
    assign ss_sb_d  = e_wd;

    logic [15:0] st_reghi;
    assign fx_rega  = o_68k[5:1];
    assign fx_regd  = {st_reghi, e_wd};
    assign fx_regwe = wr_busy && in_68k && e_cnt == 5'd0 && o_68k < 18'h22 && o_68k[0];

    assign aux_we = wr_busy && in_aux && e_cnt == 5'd0 && o_aux >= 18'd3;
    assign aux_i  = o_aux[4:0];
    assign aux_d  = e_wd;

    // ================================================================ staging
    logic [8:0]  sv_v;            // the raster at the freeze
    logic [9:0]  sv_h;
    logic [15:0] sv_p;
    logic        sv_stop;         // the 68000 was in STOP's loop
    logic [31:0] st_pc;
    logic [15:0] st_sr, st_misc, st_grpd, st_clk;

    // ================================================================ the header
    logic [15:0] hdr_word;
    always_comb
        case (ea[4:0])
            5'd0:  hdr_word = 16'h5752;                 // "WR2S"
            5'd1:  hdr_word = 16'h3253;
            5'd2:  hdr_word = 16'h0001;                 // the format's version
            5'd3:  hdr_word = {13'd0, game};
            5'd4:  hdr_word = 16'h0004;                 // its size, 0x44000
            5'd5:  hdr_word = 16'h4000;
            5'd6:  hdr_word = rom_words[31:16];
            5'd7:  hdr_word = rom_words[15:0];
            5'd8:  hdr_word = rom_sum[31:16];
            5'd9:  hdr_word = rom_sum[15:0];
            5'd12: hdr_word = CORE_VER_HI;              // the core's version: not checked
            5'd13: hdr_word = CORE_VER_LO;
            5'd14: hdr_word = frames[31:16];            // video frames since power-on: not checked
            5'd15: hdr_word = frames[15:0];
            default: hdr_word = 16'h0000;
        endcase
    wire [15:0] ld_exp = hdr_word;
    logic       ld_bad;

    // ================================================================ the conditions
    wire ok68 = ss_park68 & fx_atstart & fx_busidle & cpu_asn & bus_idle & rom_idle;
    // A save's point: the 68000 at an instruction's start, not parked, its
    // bus idle, no enable landing and a phi1 due, board time not held. That
    // phi1 is held back (ss_stop) and the freeze taken in the same clock; it
    // parks only under the freeze. Parked while board time ran, it would turn
    // each enable into a wait state whose tick IRQ 6, the DS5002 and the
    // GAE1 still counted, its E clock and IPL samples moving too: wrally2b's
    // saving run took IRQ 6 ten clocks early in its program from a save at
    // 760 on.
    wire pt68 = fx_atstart & fx_busidle & cpu_asn & bus_idle & rom_idle & ph1_gap & ~cpu_hold;
    wire stopirq = fx_uaddr == SS_STOP_UA &&
                   (fx_misc[1] || (~cpu_ipl_n == 3'd7) || ((~cpu_ipl_n) > fx_sr[10:8]));

    logic        err;
    logic [6:0]  tries;
    logic [7:0]  cnt;
    logic        retry, loaded, vec3_seen;
    logic [1:0]  frame_seen;      // frame edges since the last word (two: a whole frame)
    logic [19:0] wait_t;

    assign ss_stop = st == E_SEEK && pt68 && !stopirq;
    assign ss_status = err ? 2'd3 : st == E_RUN ? 2'd0 :
                       ((st == E_FROZEN && cnt > 8'd6) || st == E_WAIT) ? 2'd2 : 2'd1;
    assign ss_loading = loaded || (st >= E_LSTOP);

    // ================================================================ the engine
    always_ff @(posedge clk) begin
        // pulses
        fx_srwe <= 1'b0; fx_miscwe <= 1'b0; fx_grpwe <= 1'b0; fx_clkwe <= 1'b0;
        ss_cinval <= 1'b0; ss_ph0 <= 1'b0;

        // ---- a word at a time
        if (ss_rd && (st == E_FROZEN && cnt > 8'd6)) begin
            rd_busy <= 1'b1; e_a <= ss_addr; e_cnt <= '0;
            if (ss_addr >= 18'h100 && ss_addr < 18'h117 && 9'({ss_addr[4:0], 4'd0}) != ch_pos) err <= 1'b1;
            if (rd_busy || wr_busy) err <= 1'b1;
        end else if (ss_wr && ((st == E_RUN && ss_addr < 18'd16) || st == E_LSTOP || st == E_LOADING)) begin
            wr_busy <= 1'b1; e_a <= ss_addr; e_wd <= ss_di; e_cnt <= '0;
            if (ss_addr >= 18'h100 && ss_addr < 18'h117 && 9'({ss_addr[4:0], 4'd0}) != ch_pos) err <= 1'b1;
            // nothing but staging may come before the board is ready for it
            if (st == E_LSTOP && ss_addr >= 18'h100) err <= 1'b1;
            if (rd_busy || wr_busy) err <= 1'b1;
        end else if (rd_busy | wr_busy) begin
            e_cnt <= e_cnt + 5'd1;
            if (e_cnt == 5'(SS_CLOCKS - 2)) begin
                rd_busy <= 1'b0; wr_busy <= 1'b0;
                if (b_st != B_IDLE) err <= 1'b1;      // a bus word too slow
            end
        end

        if (ss_sh) ch_pos <= (ch_pos == CHAIN_BITS - 9'd1) ? 9'd0 : ch_pos + 9'd1;
        if (rd_busy && ch_move) rd_sh <= {rd_sh[14:0], mcu_so};
        if (rd_busy && e_cnt == 5'd2) byte_hi <= in_iram ? ss_ir_q : ss_ds_q;

        // ---- what a read gives
        if (rd_busy && e_cnt == 5'(SS_CLOCKS - 3)) begin
            ss_do <= 16'h0000;
            if (in_hdr) ss_do <= hdr_word;
            if (in_aux) case (o_aux[4:0])
                5'd0:    ss_do <= {7'd0, sv_v};
                5'd1:    ss_do <= {6'd0, sv_h};
                5'd2:    ss_do <= sv_p;
                default: ss_do <= aux_q[o_aux[4:0]*16 +: 16];
            endcase
            if (in_68k) begin
                if (o_68k < 18'h22) ss_do <= o_68k[0] ? fx_regq[15:0] : fx_regq[31:16];
                else case (o_68k[5:0])
                    6'h22: ss_do <= fx_pc[31:16];
                    6'h23: ss_do <= fx_pc[15:0];
                    6'h24: ss_do <= fx_sr;
                    6'h25: ss_do <= fx_misc;
                    6'h26: ss_do <= fx_grpdisp;
                    6'h27: ss_do <= fx_clk;
                    6'h28: ss_do <= {15'd0, sv_stop};
                    6'h29: ss_do <= {6'd0, fx_uaddr};      // (to read, not loaded)
                    default: ;
                endcase
            end
            if (e_bus)    ss_do <= b_q;
            if (in_chain) ss_do <= last_chain ? {rd_sh[6:0], 9'd0} : rd_sh;
            if (in_iram)  ss_do <= {byte_hi, ss_ir_q};
            if (in_ds)    ss_do <= {byte_hi, ss_ds_q};
            if (in_sbuf)  ss_do <= ss_sb_q;
        end

        // ---- what a write does
        if (wr_busy && e_cnt == 5'd0) begin
            if (in_hdr && st == E_RUN) begin
                if (ea == 18'd0) begin ld_bad <= (e_wd != ld_exp); ss_refused <= 1'b0; err <= 1'b0; end
                else if (ea < 18'd12) begin if (e_wd != ld_exp) ld_bad <= 1'b1; end
                else if (ea == 18'd15) begin
                    if (!ld_bad) begin
                        // the header fits: board time stops for the state, and
                        // the 68000 goes into its reset
                        ss_freeze <= 1'b1; ss_rst68 <= 1'b1; ss_noirq <= 1'b1;
                        ss_park68 <= 1'b0; ss_parkdisp68 <= 1'b0; loaded <= 1'b0; ch_done <= 1'b0;
                        cnt <= '0; st <= E_LSTOP;
                    end else ss_refused <= 1'b1;
                end
            end
            if (in_aux) case (o_aux[4:0])
                5'd0: sv_v <= e_wd[8:0];
                5'd1: sv_h <= e_wd[9:0];
                5'd2: sv_p <= e_wd;
                default: ;
            endcase
            if (in_68k) begin
                if (o_68k < 18'h22 && !o_68k[0]) st_reghi <= e_wd;
                if (o_68k == 18'h21) ss_vec_sp <= {st_reghi, e_wd};
                case (o_68k[5:0])
                    6'h22: st_pc[31:16] <= e_wd;
                    6'h23: st_pc[15:0]  <= e_wd;
                    6'h24: st_sr   <= e_wd;
                    6'h25: st_misc <= e_wd;
                    6'h26: st_grpd <= e_wd;
                    6'h27: st_clk  <= e_wd;
                    6'h28: sv_stop <= e_wd[0];
                    default: ;
                endcase
            end
            if (in_chain && last_chain) ch_done <= 1'b1;
        end

        // ---- the 68000's reset vectors: done when the read of word 3 ends
        if (ss_vec && !cpu_asn && cpu_vec3) vec3_seen <= 1'b1;
        if (ss_vec && vec3_seen && cpu_asn) begin ss_vec <= 1'b0; vec3_seen <= 1'b0; end

        // ---- where it is
        case (st)
        E_RUN:
            if (ss_save) begin
                err <= 1'b0; tries <= '0; loaded <= 1'b0; retry <= 1'b0;
                st <= E_SEEK;
            end

        E_SEEK: begin
            // (in STOP with an interrupt waiting a load would take it going
            // round STOP's loop: such a point is passed over)
            if (frame_edge) begin
                tries <= tries + 7'd1;
                if (tries == 7'd119) begin err <= 1'b1; st <= E_RUN; end
            end
            if (ss_stop) begin
                ss_freeze <= 1'b1; ss_park68 <= 1'b1;
                sv_v <= vpos; sv_h <= hpos; sv_p <= pix;
                sv_stop <= fx_uaddr == SS_STOP_UA;
                ch_pos <= '0; cnt <= '0; st <= E_FROZEN;
            end
        end

        E_FROZEN: begin
            if (cnt != 8'hff) cnt <= cnt + 8'd1;
            if (ss_go && !rd_busy && cnt > 8'd6) begin cnt <= '0; st <= E_UNSCAN; end
        end

        E_UNSCAN:
            if (!un_chain) begin
                frame_seen <= 2'd0; st <= E_WAIT;
            end

        E_WAIT:
            if (ss_save) begin
                // a save before a load has let go: the state as it was written
                ch_pos <= '0; cnt <= 8'd3; st <= E_FROZEN;
            end else begin
                if (frame_edge && frame_seen != 2'd2) frame_seen <= frame_seen + 2'd1;
                if (frame_seen == 2'd2 && vpos == sv_v && hpos == sv_h && pix == sv_p) begin
                    // let go, all in one clock
                    ss_freeze <= 1'b0; ss_park68 <= 1'b0; ss_cinval <= 1'b1;
                    loaded <= 1'b0; st <= E_RUN;
                end
            end

        // ---------------------------------------------------------- a load
        E_LSTOP: begin
            // once the board's reset is off: the 68000's clock run in its
            // reset a while before its registers are written (fx68k clears
            // its bus cycle's latches only on its enables, and the nanocode
            // latched for the microword the reset cut short writes a
            // register on the first T3)
            if (board_rst) cnt <= '0;
            else cnt <= cnt + 8'd1;
            if (cnt == 8'd2)   ss_run68 <= 1'b1;
            if (cnt == 8'd58)  ss_run68 <= 1'b0;
            if (cnt == 8'd130) begin ch_pos <= '0; st <= E_LOADING; end
        end

        E_LOADING:
            if (ss_go && !wr_busy) begin
                if (ch_pos != 9'd0 || !ch_done) err <= 1'b1;   // the chain not all written
                cnt <= '0; st <= E_R0;
            end

        E_R0: begin
            cnt <= cnt + 8'd1;
            if (cnt == 8'd0) ss_run68 <= 1'b1;
            if (cnt == 8'd4) begin
                // out of its reset, alone, to the dispatch the state was saved after
                ss_rst68 <= 1'b0; ss_parkdisp68 <= 1'b1; ss_vec <= 1'b1; vec3_seen <= 1'b0;
                ss_vec_pc <= st_pc - (sv_stop ? SS_STOP_PC : SS_START_PC);
                wait_t <= '0; st <= E_R1;
            end
        end

        E_R1: begin
            wait_t <= wait_t + 20'd1;
            if (fx_atdisp && !ss_vec) begin ss_run68 <= 1'b0; cnt <= '0; st <= E_R2; end
            else if (&wait_t) begin err <= 1'b1; cnt <= '0; st <= E_R4; end
        end

        E_R2: begin
            // the decision its dispatch takes, and the SR
            cnt <= cnt + 8'd1;
            if (cnt == 8'd3) begin fx_grpwe <= 1'b1; fx_grpd <= st_grpd; fx_srwe <= 1'b1; fx_srd <= st_sr; end
            if (cnt == 8'd5) begin
                ss_parkdisp68 <= 1'b0; ss_park68 <= 1'b1; ss_run68 <= 1'b1; retry <= 1'b0;
                wait_t <= '0; st <= E_R3;
            end
        end

        E_R3: begin
            wait_t <= wait_t + 20'd1;
            // (in STOP, round its loop until the PC is the saved one)
            if (retry) begin
                if (!fx_atstart) begin retry <= 1'b0; ss_park68 <= 1'b1; end
            end else if (fx_atstart && fx_busidle && cpu_asn && ss_park68) begin
                if (fx_pc == st_pc) begin ss_run68 <= 1'b0; cnt <= '0; st <= E_R4; end
                else begin retry <= 1'b1; ss_park68 <= 1'b0; end
            end
            if (&wait_t) begin err <= 1'b1; cnt <= '0; st <= E_R4; end
        end

        E_R4: begin
            // parked at its boundary: what it holds there; board time's
            // phase back to phi1 next, IPL let through
            cnt <= cnt + 8'd1;
            if (cnt == 8'd3) begin
                fx_srwe <= 1'b1;   fx_srd <= st_sr;
                fx_miscwe <= 1'b1; fx_miscd <= st_misc;
                fx_grpwe <= 1'b1;  fx_grpd <= {5'd0, st_misc[15:5]};
                fx_clkwe <= 1'b1;  fx_clkd <= st_clk;
                ss_ph0 <= 1'b1;
            end
            if (cnt == 8'd5) begin ss_noirq <= 1'b0; loaded <= 1'b1; frame_seen <= 2'd0; st <= E_WAIT; end
        end

        default: st <= E_RUN;
        endcase

        if (rst) begin
            st <= E_RUN; err <= 1'b0; ld_bad <= 1'b1; ss_refused <= 1'b0;
            rd_busy <= 1'b0; wr_busy <= 1'b0;
            ss_freeze <= 1'b0; ss_noirq <= 1'b0;
            ss_park68 <= 1'b0; ss_parkdisp68 <= 1'b0; ss_rst68 <= 1'b0; ss_run68 <= 1'b0;
            ss_vec <= 1'b0; vec3_seen <= 1'b0; loaded <= 1'b0; retry <= 1'b0;
            ch_pos <= '0; ch_done <= 1'b0;
        end
    end

endmodule

`default_nettype wire
