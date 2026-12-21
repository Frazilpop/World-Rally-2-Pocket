`default_nettype none

module wrally2_main (
    input  wire        clk,
    input  wire        rst,
    input  wire        game_run,
    input  wire        vblank_irq,

    output wire [19:1] prog_addr,
    output wire        prog_cs,
    input  wire [15:0] prog_data,
    input  wire        prog_data_ok,

    input  wire [15:0] in0, in1, in2, in3,
    input  wire [7:0]  paddle0, paddle1,

    output wire        flip_screen,
    output wire [15:0] vmem_addr,
    output wire        vmem_uds, vmem_lds,
    output wire        vmem_we,
    output wire        vmem_cs_vram,
    output wire        vmem_cs_pal,
    output wire [15:0] vmem_wdata,
    input  wire [15:0] vmem_vram_rdata,
    input  wire [15:0] vmem_pal_rdata,

    output wire [15:0] vreg0, vreg1, vreg2,

    output wire        sndreg_cs,
    output wire        sndreg_we,
    input  wire [15:0] snd_rdata,

    output wire        cpu_tick,       // one 68000 clock of board time (wrally2_cpu_clk)
    input  wire        cpu_hold,       // board time stands still (the GAE1 computing a sample)
    input  wire        mcu_cen,
    output wire [11:0] cpu_owed,       // board time behind wall time, in ticks
    output wire        cpu_lost,       // a tick dropped with the credit full (wrally2_cpu_clk)

    // Work RAM (fe0000-fe7fff, SRAM words 0-3fff) and extra RAM (212000-
    // 213fff, words 4000-4fff) on the platform's SRAM: req held until a
    // one-clock ack, dout valid with it. Board time waits for it.
    output reg         sram_req,
    output reg         sram_we,
    output reg  [16:0] sram_addr,
    output reg  [15:0] sram_din,
    output reg  [1:0]  sram_be,
    input  wire        sram_ack,
    input  wire [15:0] sram_dout,

    input  wire [14:0] scr_dl_addr,
    input  wire [ 7:0] scr_dl_data,
    input  wire        scr_dl_we,

    // ---- save states (wrally2_state; SAVESTATES.md)
    // board time stopped; the 68000's enables alone; its reset; IPL held off
    input  wire        ss_freeze,
    input  wire        ss_run68,
    input  wire        ss_rst68,
    input  wire        ss_noirq,
    output wire        ph1_gap,
    input  wire        ss_stop,
    // the 68000's own (fx68k-state.patch)
    input  wire        ss_park68, ss_parkdisp68,
    output wire        fx_atstart, fx_atdisp, fx_busidle,
    output wire [9:0]  fx_uaddr,
    input  wire [4:0]  fx_rega,
    output wire [31:0] fx_regq,
    input  wire        fx_regwe,
    input  wire [31:0] fx_regd,
    output wire [31:0] fx_pc,
    output wire [15:0] fx_sr, fx_misc, fx_grpdisp, fx_clk,
    input  wire        fx_srwe, fx_miscwe, fx_grpwe, fx_clkwe,
    input  wire [15:0] fx_srd, fx_miscd, fx_grpd, fx_clkd,
    input  wire        ss_vec,
    input  wire [31:0] ss_vec_sp, ss_vec_pc,
    output wire        cpu_asn,        // the 68000's AS
    output wire        cpu_vec3,       // its address is word 3 (the reset PC's low word)
    output wire [2:0]  cpu_ipl_n,
    // the bus, as the 68000 drives it (word cycles, the 68000 parked or in reset)
    input  wire        ss_bus,
    input  wire        ss_as,
    input  wire [23:1] ss_a,
    input  wire [15:0] ss_d,
    input  wire        ss_rw,
    output wire [15:0] ss_q,
    output wire        ss_rdy,         // read data there, or the write done
    output wire        bus_idle,       // no SRAM request in hand
    // board words: aux_d written to the one whose *_we is high
    input  wire [15:0] aux_d,
    output wire [5:0]  acc_q,
    input  wire        acc_we, credit_we, ph0,
    output wire        irq_pend_q,
    input  wire        irq_pend_we,
    output wire [7:0]  mrom_q,
    input  wire        mrom_we,
    output wire [23:0] adc_q,          // {sh1, sh0, LS259}
    input  wire        adc_ls_we, adc_sh_we,
    // the DS5002: its chain, its internal RAM, its SRAM (port A, a byte)
    input  wire        ss_sh,
    input  wire        ss_si,
    output wire        ss_so,
    input  wire        ss_ir,
    input  wire [6:0]  ss_ir_a,
    input  wire        ss_ir_we,
    input  wire [7:0]  ss_ir_d,
    output wire [7:0]  ss_ir_q,
    output wire [7:0]  ir_q,
    input  wire        ss_iq_we,
    input  wire        ss_ds,
    input  wire [14:0] ss_ds_a,
    input  wire        ss_ds_we,
    input  wire [7:0]  ss_ds_d,
    output wire [7:0]  ss_ds_q,

    output wire [15:0] dbg_mcu_pcmax,
    output wire [15:0] dbg_mcu_fetch,
    output wire [15:0] dbg_mcuw,
    output wire [15:0] dbg_mcu_scrw,
    output wire [ 7:0] dbg_key
);

    wire [23:1] eab;
    wire        ASn, LDSn, UDSn, eRWn;
    wire [15:0] oEdb;
    reg  [15:0] iEdb;               // the bus's read data
    wire [15:0] cpu_iEdb;           // the 68000's
    wire        DTACKn;
    reg         VPAn;
    wire        FC0, FC1, FC2;
    reg         IPL_n;
    wire [2:0]  fc = {FC2, FC1, FC0};
    wire        cpu_cen, cpu_cenb, cpu_mid;

    // A load's restore clocks the 68000 alone (ss_run68), phi1 and phi2 in
    // turn under the freeze, with no tick, so nothing else moves. The
    // enables stop in the very clock it parks (at the reset's dispatch, or
    // at the boundary with its bus idle): one more, and a prefetch still in
    // flight at the dispatch leaves the sequencer waiting on a bus cycle that
    // has gone (Snow Board Championship's finding, with this engine).
    reg         solo_ph = 1'b0;
    wire        solo_stop = (ss_parkdisp68 & fx_atdisp & ~ss_vec) | (ss_park68 & fx_atstart & fx_busidle);
    wire        solo_go   = ss_run68 & ~solo_stop;
    always @(posedge clk) solo_ph <= !ss_run68 ? 1'b0 : solo_go ? ~solo_ph : solo_ph;

    fx68k u_cpu (
        .clk(clk), .HALTn(1'b1),
        .extReset(rst | ss_rst68), .pwrUp(rst),
        .enPhi1(cpu_cen | (solo_go & ~solo_ph)), .enPhi2(cpu_cenb | (solo_go & solo_ph)),
        .eRWn(eRWn), .ASn(ASn), .LDSn(LDSn), .UDSn(UDSn),
        .E(), .VMAn(), .FC0(FC0), .FC1(FC1), .FC2(FC2),
        .BGn(), .oRESETn(), .oHALTEDn(),
        .DTACKn(DTACKn), .VPAn(VPAn), .BERRn(1'b1),
        .BRn(1'b1), .BGACKn(1'b1),

        .IPL0n(1'b1), .IPL1n(IPL_n), .IPL2n(IPL_n),
        .iEdb(cpu_iEdb), .oEdb(oEdb), .eab(eab),
        .ssPark(ss_park68), .ssParkDisp(ss_parkdisp68),
        .ssAtStart(fx_atstart), .ssAtDisp(fx_atdisp), .ssBusIdle(fx_busidle),
        .ssUaddr(fx_uaddr),
        .ssRegA(fx_rega), .ssRegQ(fx_regq), .ssRegWe(fx_regwe), .ssRegD(fx_regd),
        .ssPc(fx_pc), .ssSr(fx_sr),
        .ssMisc(fx_misc), .ssGrpDisp(fx_grpdisp), .ssClk(fx_clk),
        .ssSrWe(fx_srwe), .ssSrD(fx_srd),
        .ssMiscWe(fx_miscwe), .ssMiscD(fx_miscd),
        .ssGrpWe(fx_grpwe), .ssGrpD(fx_grpd),
        .ssClkWe(fx_clkwe), .ssClkD(fx_clkd)
    );
    assign cpu_asn   = ASn;
    assign cpu_vec3  = eab == 23'd3;
    assign cpu_ipl_n = {IPL_n, IPL_n, 1'b1};

    // A load's restore answers the 68000's reset vectors from the state.
    wire [15:0] vec_word = (eab[2:1] == 2'd0) ? ss_vec_sp[31:16] : (eab[2:1] == 2'd1) ? ss_vec_sp[15:0]
                         : (eab[2:1] == 2'd2) ? ss_vec_pc[31:16] : ss_vec_pc[15:0];
    assign cpu_iEdb = (ss_vec && eab[23:3] == 21'd0) ? vec_word : iEdb;

    // The bus as the 68000 drives it, or as a save state does (word cycles,
    // with the 68000 parked, frozen or in reset). Everything that takes the
    // 68000's strobes, address or data takes these; a state's cycles are
    // supervisor data, never an interrupt acknowledge.
    wire [23:1] b_eab  = ss_bus ? ss_a   : eab;
    wire        b_ASn  = ss_bus ? ~ss_as : ASn;
    wire        b_UDSn = ss_bus ? ~ss_as : UDSn;
    wire        b_LDSn = ss_bus ? ~ss_as : LDSn;
    wire        b_eRWn = ss_bus ? ss_rw  : eRWn;
    wire [15:0] b_oEdb = ss_bus ? ss_d   : oEdb;
    wire [2:0]  b_fc   = ss_bus ? 3'd5   : fc;

    wire [23:0] addr  = {b_eab, 1'b0};
    wire        uds   = ~b_UDSn;
    wire        lds   = ~b_LDSn;
    wire        rw_rd = b_eRWn;

    wire cs_rom, cs_vram, cs_sound, cs_pal, cs_xram, cs_vregs, cs_in0, cs_in1, cs_in2, cs_in3,
         cs_latch, cs_wram, cs_shram;
    wrally2_addr_decode u_dec (
        .addr(addr), .as(~b_ASn),
        .cs_rom(cs_rom), .cs_vram(cs_vram), .cs_sound(cs_sound), .cs_pal(cs_pal), .cs_xram(cs_xram),
        .cs_vregs(cs_vregs), .cs_in0(cs_in0), .cs_in1(cs_in1), .cs_in2(cs_in2), .cs_in3(cs_in3),
        .cs_latch(cs_latch), .cs_wram(cs_wram), .cs_shram(cs_shram)
    );

    wire        latch_we = wr_ack & ~rw_rd & cs_latch & ~ss_bus;
    wire [2:0]  latch_sel = addr[5:3];
    wire        adc1_bit, adc2_bit;
    wrally2_adc u_adc (
        .clk(clk), .rst(rst),
        .latch_we(latch_we), .latch_sel(latch_sel), .latch_dat(b_oEdb[0]),
        .analog0(paddle0), .analog1(paddle1),
        .adc1_bit(adc1_bit), .adc2_bit(adc2_bit),
        .ss_q(adc_q), .ss_ls_we(adc_ls_we), .ss_sh_we(adc_sh_we), .ss_d(aux_d)
    );

    assign prog_addr = b_eab[19:1];
    assign prog_cs   = cs_rom & rw_rd;
    wire [15:0] rom_word = prog_data;

    wire bus_busy  = cs_rom & rw_rd & ~prog_data_ok;
    wire sram_wait;
    wire dtack_raw;
    wire rom_wait = bus_busy | (sram_wait & rw_rd);
    wrally2_cpu_clk u_clk (
        .rst(rst), .clk(clk), .run(game_run),
        .ASn(ASn), .rom_wait(rom_wait), .hold((sram_wait & ~rw_rd) | cpu_hold),
        .cpu_cen(cpu_cen), .cpu_cenb(cpu_cenb), .tick(cpu_tick), .mid(cpu_mid),
        .DTACKn(dtack_raw), .owed(cpu_owed), .lost(cpu_lost),
        .freeze(ss_freeze), .stop(ss_stop), .ph1_gap(ph1_gap),
        .acc_q(acc_q), .acc_we(acc_we), .credit_we(credit_we), .ss_d(aux_d[11:0]), .ph0(ph0)
    );
    assign ss_q     = iEdb;
    assign ss_rdy   = ~b_ASn & ~rom_wait & ~sram_wait;
    assign bus_idle = ~sram_req;

    assign DTACKn = (fc == 3'd7) ? 1'b1 : dtack_raw;

    reg [15:0] vregs[0:7];
`ifdef VERILATOR
    // the harness's scene mode: vreg sc_vsel = sc_vdata
    reg        sc_vwe   /*verilator public_flat_rw*/ = 1'b0;
    reg [2:0]  sc_vsel  /*verilator public_flat_rw*/ = 3'd0;
    reg [15:0] sc_vdata /*verilator public_flat_rw*/ = 16'd0;
`endif
    assign vreg0 = vregs[2]; assign vreg1 = vregs[3]; assign vreg2 = vregs[4];

    assign flip_screen = 1'b0;

    assign vmem_addr    = addr[15:0];
    assign vmem_uds     = uds;
    assign vmem_lds     = lds;
    assign vmem_cs_vram = cs_vram;
    assign vmem_cs_pal  = cs_pal;
    assign vmem_we      = wr_ack & ~rw_rd & (cs_vram | cs_pal);
    assign vmem_wdata   = b_oEdb;

    assign sndreg_cs    = cs_sound;
    assign sndreg_we    = wr_ack & ~rw_rd & cs_sound;

    always @(*) begin
        iEdb = 16'hFFFF;
        case (1'b1)
            cs_rom:   iEdb = rom_word;
            cs_vram:  iEdb = vmem_vram_rdata;
            cs_pal:   iEdb = vmem_pal_rdata;
            cs_xram:  iEdb = sram_q;

            cs_vregs: iEdb = vregs[addr[3:1]];
            cs_in0:   iEdb = {in0[15:7], adc1_bit, in0[5:0]};
            cs_in1:   iEdb = in1;
            cs_in2:   iEdb = {in2[15:7], adc2_bit, in2[5:0]};
            cs_in3:   iEdb = in3;
            cs_wram:  iEdb = sram_q;
            cs_shram: iEdb = shram_q;
            cs_sound: iEdb = snd_rdata;
            default:  iEdb = 16'hFFFF;
        endcase
    end

    reg  asn_d;
    wire wr_ack     = (~b_ASn) & (~asn_d);
    assign irq_pend_q = irq_pending;

    reg irq_pending;
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            asn_d       <= 1'b1;
            VPAn        <= 1'b1;
            irq_pending <= 1'b0;
            IPL_n       <= 1'b1;
        end else begin
            asn_d <= b_ASn;

            if (vblank_irq) irq_pending <= 1'b1;
            // IPL moves with phi2's clock or after it, never between phi1 and
            // phi2: where it lands against the phases decides which instruction
            // takes the IRQ, and a hold of board time (a ROM miss, the SRAM,
            // the sprite copy, the GAE1) can come between them
            if (!cpu_mid) IPL_n <= ~irq_pending | ss_noirq;
`ifdef VERILATOR
            if (sc_vwe) vregs[sc_vsel] <= sc_vdata;
`endif

            if (~b_ASn) VPAn <= (b_fc == 3'd7) ? 1'b0 : 1'b1;
            else        VPAn <= 1'b1;

            if (wr_ack) begin
                if (b_fc == 3'd7) begin
                    irq_pending <= 1'b0;
                end else if (~rw_rd) begin
                    if (cs_vregs) begin
                        if (uds) vregs[addr[3:1]][15:8] <= b_oEdb[15:8];
                        if (lds) vregs[addr[3:1]][7:0]  <= b_oEdb[7:0];
                    end

                end
            end
            if (irq_pend_we) irq_pending <= aux_d[0];
        end
    end

    // One request a bus cycle, once its data strobes are out (a write's come
    // a phase after AS); `sram_done` until they fall, so a read-modify-write
    // cycle makes two. The CPU is not clocked meanwhile, as for a ROM miss;
    // a read's DTACK waits for the data, a write's does not.
    wire        cs_sram   = cs_wram | cs_xram;
    wire        sram_need = cs_sram & ~b_ASn & (uds | lds);
    reg         sram_done;
    reg  [15:0] sram_q;
    assign      sram_wait = sram_need & ~sram_done;
    always @(posedge clk) begin
        if (rst) begin
            sram_req <= 1'b0; sram_done <= 1'b0;
        end else begin
            if (b_ASn || !(uds || lds)) sram_done <= 1'b0;
            if (!sram_req && sram_wait) begin
                sram_req  <= 1'b1;
                sram_we   <= ~rw_rd;
                sram_addr <= cs_wram ? {3'b000, addr[14:1]} : {5'b00100, addr[12:1]};
                sram_din  <= b_oEdb;
                sram_be   <= {uds, lds};
            end
            if (sram_req && sram_ack) begin
                sram_req  <= 1'b0;
                sram_done <= 1'b1;
                sram_q    <= sram_dout;
            end
        end
    end

    wire        mcu_xrd, mcu_xwr, mcu_xwr_core; wire [15:0] mcu_xaddr; wire [7:0] mcu_xdout; wire [7:0] mcu_xdin;
    wire [15:0] mcu_rom_addr; wire mcu_rom_en;
    wire [7:0]  mcurom_q;
    wrally2_mcu u_mcu (
        .clk(clk), .rst(rst), .cen(mcu_cen),
        .rom_addr(mcu_rom_addr), .rom_en(mcu_rom_en), .rom_byte(mcurom_q),
        .xdata_rd(mcu_xrd), .xdata_wr(mcu_xwr_core), .xdata_addr(mcu_xaddr),
        .xdata_dout(mcu_xdout), .xdata_din(mcu_xdin),
        .ss_sh(ss_sh), .ss_si(ss_si), .ss_so(ss_so),
        .ss_ir(ss_ir), .ss_ir_a(ss_ir_a), .ss_ir_we(ss_ir_we), .ss_ir_d(ss_ir_d), .ss_ir_q(ss_ir_q),
        .ir_q(ir_q), .ss_iq_we(ss_iq_we)
    );
    // Frozen, the DS5002's MOVX strobes stand as they are (a write in hand
    // repeats, idempotent) or move with its chain: they write nothing then.
    assign      mcu_xwr = mcu_xwr_core & ~ss_freeze;

    wire        mcu_sh    = mcu_xaddr[15];
    wire [13:0] mcu_shidx = mcu_xaddr[14:1];
    wire        mcu_scr   = ~mcu_xaddr[15];

    wire [13:0] shidx = addr[14:1];
    wire        sw_hi = wr_ack & ~rw_rd & cs_shram & uds;
    wire        sw_lo = wr_ack & ~rw_rd & cs_shram & lds;
    wire [7:0]  b_hi  = b_oEdb[15:8], b_lo = b_oEdb[7:0];
    wire        mcu_sh_wr_hi = mcu_xwr & mcu_sh & ~mcu_xaddr[0];
    wire        mcu_sh_wr_lo = mcu_xwr & mcu_sh &  mcu_xaddr[0];
    wire [7:0]  shram_hi_q, shram_lo_q;
    wire [7:0]  shram_mcu_hi_q, shram_mcu_lo_q;
    wire [15:0] shram_q = {shram_hi_q, shram_lo_q};
    jtframe_dual_ram #(.AW(14),.DW(8)) u_shram_hi (
        .clk0(clk), .data0(b_hi),       .addr0(shidx),     .we0(sw_hi),        .q0(shram_hi_q),
        .clk1(clk), .data1(mcu_xdout),  .addr1(mcu_shidx), .we1(mcu_sh_wr_hi), .q1(shram_mcu_hi_q)
    );
    jtframe_dual_ram #(.AW(14),.DW(8)) u_shram_lo (
        .clk0(clk), .data0(b_lo),       .addr0(shidx),     .we0(sw_lo),        .q0(shram_lo_q),
        .clk1(clk), .data1(mcu_xdout),  .addr1(mcu_shidx), .we1(mcu_sh_wr_lo), .q1(shram_mcu_lo_q)
    );

    // The DS5002FP's 32 KB SRAM: its program and, the same bytes, MOVX data
    // 0000-7fff, as on the board (jlrh kept two copies). Port A the MOVX
    // side, and the loader's while both CPUs are in reset; port B the
    // program fetch (jt8051 reads it on cen only).
    (* ramstyle = "no_rw_check" *) reg [7:0] dsram [0:32767];
    // A save state's byte goes in the same way (ss_ds), the DS5002 frozen.
    wire [14:0] dsa_addr = scr_dl_we ? scr_dl_addr : ss_ds ? ss_ds_a : mcu_xaddr[14:0];
    wire        dsa_we   = scr_dl_we | (ss_ds ? ss_ds_we : mcu_xwr & mcu_scr);
    wire [7:0]  dsa_d    = scr_dl_we ? scr_dl_data : ss_ds ? ss_ds_d : mcu_xdout;
    reg  [7:0]  scratch_q;
    always @(posedge clk) begin
        if (dsa_we) dsram[dsa_addr] <= dsa_d;
        scratch_q <= dsram[dsa_addr];
    end
    assign ss_ds_q = scratch_q;
    // The program byte, read on cen only: a board word of the state. The
    // state's byte stands beside the RAM's own output register, not in it,
    // or Quartus copies the RAM.
    reg  [7:0]  rom_ram_q, rom_ss_q;
    reg         rom_ss = 1'b0;
    always @(posedge clk) if (mcu_rom_en) rom_ram_q <= dsram[mcu_rom_addr[14:0]];
    always @(posedge clk)
        if (mcu_rom_en)   rom_ss <= 1'b0;
        else if (mrom_we) begin rom_ss <= 1'b1; rom_ss_q <= aux_d[15:8]; end
    assign mcurom_q = rom_ss ? rom_ss_q : rom_ram_q;
    assign mrom_q = mcurom_q;
    wire [14:0] mcurom_addr = mcu_rom_addr[14:0];

    assign mcu_xdin = mcu_scr ? scratch_q :
                      (mcu_xaddr[0] ? shram_mcu_lo_q : shram_mcu_hi_q);

`ifdef ALI_XTRACE

    integer xr_lo=0, xr_hi=0, xw_lo=0, xw_hi=0, xsmp=0;
    reg xrd_d=0, xwr_d=0;
    always @(posedge clk) begin
        xrd_d <= mcu_xrd; xwr_d <= mcu_xwr;
        if (mcu_xrd & ~xrd_d) begin
            if (mcu_xaddr[15]) xr_hi<=xr_hi+1; else xr_lo<=xr_lo+1;
            if (~mcu_xaddr[15] && xsmp<32) begin
                xsmp<=xsmp+1;
                $display("XTR rd lo [%04x] -> %02x", mcu_xaddr, mcu_xdin);
            end
        end
        if (mcu_xwr & ~xwr_d) begin
            if (mcu_xaddr[15]) xw_hi<=xw_hi+1; else xw_lo<=xw_lo+1;
        end
    end

    reg [23:0] xtc=0;
    always @(posedge clk) begin
        xtc<=xtc+1;
        if (xtc==24'hFFFFFF) $display("XTR HIST  rd lo(0-7fff)=%0d hi(8000-ffff)=%0d  wr lo=%0d hi=%0d", xr_lo, xr_hi, xw_lo, xw_hi);
    end
`endif

    localparam [15:0] T_SAT16 = 16'hFFFF;
    localparam [ 7:0] T_SAT8  = 8'hFF;
    reg [14:0] tl_mcu_prev   = 15'd0;
    reg [14:0] tl_mcu_pcmax  = 15'd0;
    reg [15:0] tl_mcu_fetch  = 16'd0;
    reg [15:0] tl_mcuw       = 16'd0;
    reg [15:0] tl_mcu_scrw   = 16'd0;
    reg [ 7:0] tl_key        = 8'd0;
    reg        tl_mcuw_prev  = 1'b0;
    reg        tl_scrw_prev  = 1'b0;
    reg        tl_key_prev   = 1'b0;
    wire       tl_mcuw_lvl   = mcu_xwr & mcu_sh;
    wire       tl_scrw_lvl   = mcu_xwr & mcu_scr;
    wire       tl_key_lvl    = sw_hi | sw_lo;

    always @(posedge clk) begin
        if (rst) begin
            tl_mcu_prev<=15'd0; tl_mcu_pcmax<=15'd0; tl_mcu_fetch<=16'd0;
            tl_mcuw<=16'd0; tl_mcu_scrw<=16'd0; tl_key<=8'd0;
            tl_mcuw_prev<=1'b0; tl_scrw_prev<=1'b0; tl_key_prev<=1'b0;
        end else begin
            tl_mcu_prev <= mcurom_addr;
            if (mcurom_addr != tl_mcu_prev && tl_mcu_fetch != T_SAT16) tl_mcu_fetch <= tl_mcu_fetch + 1'b1;
            if (mcurom_addr > tl_mcu_pcmax) tl_mcu_pcmax <= mcurom_addr;
            tl_mcuw_prev <= tl_mcuw_lvl;
            if (tl_mcuw_lvl & ~tl_mcuw_prev & (tl_mcuw != T_SAT16)) tl_mcuw <= tl_mcuw + 1'b1;
            tl_scrw_prev <= tl_scrw_lvl;
            if (tl_scrw_lvl & ~tl_scrw_prev & (tl_mcu_scrw != T_SAT16)) tl_mcu_scrw <= tl_mcu_scrw + 1'b1;
            tl_key_prev <= tl_key_lvl;
            if (tl_key_lvl & ~tl_key_prev & (shidx==14'h3e02) & (tl_key != T_SAT8)) tl_key <= tl_key + 1'b1;
        end
    end
    assign dbg_mcu_pcmax = {1'b0, tl_mcu_pcmax};
    assign dbg_mcu_fetch = tl_mcu_fetch;
    assign dbg_mcuw      = tl_mcuw;
    assign dbg_mcu_scrw  = tl_mcu_scrw;
    assign dbg_key       = tl_key;

`ifdef SIMULATION

    reg [31:0] dc=0; integer n_iack=0, n_vbl=0; reg asn_dd=1;
    always @(posedge clk) begin
        dc <= dc + 1; asn_dd <= ASn;
        if (vblank_irq) n_vbl <= n_vbl + 1;
        if ((~ASn) & asn_dd & (fc==3'd7)) n_iack <= n_iack + 1;
        if (dc[20:0]==0) $display("MAINDBG vbl=%0d iack=%0d pc=%h dataacc=%h IPLn=%b vreg=%h,%h,%h",
                                  n_vbl, n_iack, {prog_addr,1'b0}, addr, IPL_n, vregs[2], vregs[3], vregs[4]);
    end
`endif
endmodule

`default_nettype wire
