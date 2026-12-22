// SPDX-License-Identifier: GPL-3.0-or-later
// World Rally 2 (Pocket) — whole-board harness.
//
//   tb_wrally2 <set.rom> <frames> <outdir> [dump frames, comma list]
//       [--rom-lat N] [--trace file] [--trace-count N] [--trace-from F]
//       [--mcu-trace file]
//       [--mcu-sram] [--inputs plan.txt] [--dsw hex] [--wheel hex]
//       [--release N] [--gen-dir dir] [--ticks file] [--audio file]
//       [--scene dumpdir] [--wlog file]
//
// Hosts wrally2_board the way the Pocket shell does, with behavioural
// memories:
//
//   SDRAM   the .rom image; four independent line ports, fixed latency
//           (--rom-lat, 48 MHz clocks). Optimistic: no contention, no
//           refresh. It answers "does the board work", not "does it fit
//           the bandwidth". Built with SDR=real (sim/wrally2/build.sh),
//           the shell's own controller times the lines instead
//           (sim/wrally2/sdr_timing.sv: kaneko_sdram_x2, kaneko_sdram,
//           sdram_model, the read-back port asking once a frame) and
//           --rom-lat is ignored; the data still comes from the image.
//   SRAM    work + extra RAM, 128K words, timed as pocket_sram: the ack
//           five clocks after the request is seen, one dead clock after.
//
// The loader snoop is fed the ds5002 slot before reset is released, as the
// Pocket's loader passes it. The CPUs are then released --release clocks
// after the video's vblank (default 0): IRQ 6 is the board's own, counted
// in 68000 clocks from reset (IRQ_FIRST in sim/wrally2/build.sh), so this
// only places the picture against it.
//
// --trace writes the 68000's bus cycles in tools/mame_wrally2_bus_trace.lua's
// format, one line per cycle as it ends (IACK cycles left out, as MAME has
// none), with "# frame N" at each vblank IRQ. --mcu-trace (default: the
// trace's name + ".mcu") writes the DS5002FP's MOVX accesses to the shared
// RAM, "<n68k> <t13> <addr> <R|W> <data>", as the Lua script does; with
// --mcu-sram its own SRAM's too (addr + 0x10000). --trace-from F starts both
// at frame F's IRQ ("# frame F" first), as the Lua script's BUS_TRACE_FROM.
//
// Writes frame_NNNNN.ppm (384 x 240) for each requested frame and one line
// a frame to stats.csv: with the sprite engine's longest line in 48 MHz
// clocks, the lines it did not finish, the most cells on one line, the
// video line IRQ 6 fell on (240 = vblank's first) and the most board time
// owed in the frame (ticks; 4095 = the credit full, ticks dropped).
// --wlog writes every 68000 write to the VRAM, the palette and the vregs
// (200000-21800f) with the video line and pixel it landed on:
// "<frame> <line> <pixel> <addr> <data> <mask>".
// --scene draws a MAME dump (tools/mame_wrally2_dump.lua: vram.bin,
// vram_buffer.bin, palette.bin, vregs.bin) instead of running the game:
// board time paused from release, the dump written into the VRAM, the
// sprite buffer, the palette and the vregs, and `frames` counted in video
// frames; frame 3 on is the dump's picture, to set against its screen.png.
// --audio writes the GAE1's samples, 7812.5 a second, as raw signed 16-bit
// little-endian pairs (its first output, then its second).
//
// Save states, through the board's state window (rtl/top/wrally2_state.sv),
// on the Pocket's frame (PIX=jlrh: the let-go waits for the raster's clock
// of the freeze, which the MAME frame's divider never brings round):
//   --game N             the set's id, as core_top's (0 wrally2 .. 4 wrally2d)
//   --state-save F FILE  asks for a clean point at frame F, reads the state
//                        into FILE (FILE.tb gets the frame and the --crc
//                        picture it let go at)
//   --save-every N       (with --state-save) and again N frames after each
//                        let-go, each into FILE_<frame>.sta, the run going
//                        on to its frame count
//   --save-spread L      (with --state-save) each ask waits for a line of its
//                        frame, L further round each time (0 at the first),
//                        rather than coming with IRQ 6 every time
//   --state-load FILE    writes FILE into the board at frame --load-at (20)
//   --resave FILE        (with --state-load) reads the state back before the
//                        let-go
//   --after N            run N video frames after the let-go, writing
//                        after.txt: "k picture-CRC sound-hash" a frame, the
//                        sound hashed over every clock of both outputs
//   --crc                what tools/pocket/state_compare.py sets side by side,
//                        the pictures a state froze left out: pics.txt, a
//                        line a picture, "<n> <CRC> <sound hash over every
//                        clock>"; board.txt, a line an IRQ 6, "<frame>
//                        <samples> <their CRC> <68000 accesses> <their CRC>".
//                        A loaded run starts both again at its let-go,
//                        numbered on from the state's (FILE.tb)
//   --pocket             both through pocket/src/fpga/core/pocket_state.sv, the
//                        bridge's reads one word ahead with repeats, a pair
//                        every --pocket-period clocks of clk_74a (75, its
//                        fastest), a stall of 40,000 after each 4 KB with the
//                        last pair read again; --pocket-reset holds the
//                        Pocket's reset over a load's file until after it
// A loaded run takes the plan's inputs on from the saving run's frame at its
// let-go (frames count IRQ 6, which stands still under a freeze).

#include "Vwrally2_board.h"
#include "Vwrally2_board___024root.h"
#include "Vbridge.h"
#include "verilated.h"
#ifdef SDR_REAL
#include "Vsdr_timing.h"
#endif

#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <string>
#include <vector>
#include <set>
#include <sys/stat.h>
#include <unistd.h>

static const int NP = 4;
static const int SDR_AW = 25;
static const int VLINES = 264;       // wrally2_video_timing's VTOTAL


template <typename W>
static uint64_t getbits(const W& w, int lo, int n) {
    uint64_t v = 0;
    for (int i = 0; i < n; i++) {
        int b = lo + i;
        if ((w[b >> 5] >> (b & 31)) & 1) v |= 1ull << i;
    }
    return v;
}
template <typename W>
static void setbits(W& w, int lo, int n, uint64_t v) {
    for (int i = 0; i < n; i++) {
        int b = lo + i;
        if ((v >> i) & 1) w[b >> 5] |= (1u << (b & 31));
        else              w[b >> 5] &= ~(1u << (b & 31));
    }
}

static std::string absolute(const char* p) {
    if (!p) return "";
    if (p[0] == '/') return p;
    char cwd[PATH_MAX];
    if (!getcwd(cwd, sizeof cwd)) return p;
    return std::string(cwd) + "/" + p;
}

int main(int argc, char** argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s set.rom frames outdir [dumps] [--rom-lat N] [--trace f] "
                        "[--trace-count N] [--mcu-trace f] [--mcu-sram] [--inputs plan] "
                        "[--dsw hex] [--wheel hex] [--release N] [--gen-dir d] [--wlog f]\n", argv[0]);
        return 2;
    }
    std::string rom_path = absolute(argv[1]);
    int frames = atoi(argv[2]);
    std::string outdir = absolute(argv[3]);
    std::set<int> dumps;
    int rom_lat = 10;
    std::string trace_path, mcu_path, ticks_path, inputs_path, audio_path, wlog_path, scene_dir, gen_dir = absolute("build/gen");
    long trace_count = 0;
    int trace_from = 0;
    bool mcu_sram = false;
    unsigned dsw = 0xddff, wheel = 0x8a;
    long long release = 0;
    int game = 2;
    int save_frame = -1, load_frame = 20, after_frames = 300, p_period = 75, save_every = 0;
    int save_spread = 0, save_k = 0;      // --save-spread, the asks made
    std::string save_path, load_path, resave_path;
    bool pocket = false, p_reset = false, crc_all = false;
    for (int i = 4; i < argc; i++) {
        if (!strcmp(argv[i], "--rom-lat") && i + 1 < argc)          rom_lat = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--trace") && i + 1 < argc)       trace_path = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--trace-count") && i + 1 < argc) trace_count = atol(argv[++i]);
        else if (!strcmp(argv[i], "--trace-from") && i + 1 < argc)  trace_from = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--mcu-trace") && i + 1 < argc)   mcu_path = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--ticks") && i + 1 < argc)       ticks_path = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--mcu-sram"))                    mcu_sram = true;
        else if (!strcmp(argv[i], "--inputs") && i + 1 < argc)      inputs_path = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--dsw") && i + 1 < argc)         dsw = strtoul(argv[++i], 0, 16);
        else if (!strcmp(argv[i], "--wheel") && i + 1 < argc)       wheel = strtoul(argv[++i], 0, 16);
        else if (!strcmp(argv[i], "--release") && i + 1 < argc)     release = atoll(argv[++i]);
        else if (!strcmp(argv[i], "--gen-dir") && i + 1 < argc)     gen_dir = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--audio") && i + 1 < argc)       audio_path = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--wlog") && i + 1 < argc)        wlog_path = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--scene") && i + 1 < argc)       scene_dir = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--game") && i + 1 < argc)        game = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--state-save") && i + 2 < argc) { save_frame = atoi(argv[++i]); save_path = absolute(argv[++i]); }
        else if (!strcmp(argv[i], "--state-load") && i + 1 < argc)  load_path = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--load-at") && i + 1 < argc)     load_frame = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--resave") && i + 1 < argc)      resave_path = absolute(argv[++i]);
        else if (!strcmp(argv[i], "--after") && i + 1 < argc)       after_frames = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--pocket"))                       pocket = true;
        else if (!strcmp(argv[i], "--crc"))                          crc_all = true;
        else if (!strcmp(argv[i], "--save-every") && i + 1 < argc)  save_every = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--save-spread") && i + 1 < argc) save_spread = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--pocket-reset"))                 p_reset = true;
        else if (!strcmp(argv[i], "--pocket-period") && i + 1 < argc) p_period = atoi(argv[++i]);
        else {
            std::string s = argv[i];
            size_t p = 0;
            while (p < s.size()) {
                size_t q = s.find(',', p);
                if (q == std::string::npos) q = s.size();
                if (q > p) dumps.insert(atoi(s.substr(p, q - p).c_str()));
                p = q + 1;
            }
        }
    }
    if (!trace_path.empty() && mcu_path.empty()) mcu_path = trace_path + ".mcu";
    mkdir(outdir.c_str(), 0755);

    // -------------------------------------------------------------- memories
    std::vector<uint8_t> rom;
    {
        FILE* f = fopen(rom_path.c_str(), "rb");
        if (!f) { perror(rom_path.c_str()); return 1; }
        fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
        rom.resize(n);
        if (fread(rom.data(), 1, n, f) != (size_t)n) { perror("read"); return 1; }
        fclose(f);
    }
    rom.resize(64u << 20, 0);
    auto rom_word = [&](uint32_t w) -> uint16_t {
        return (uint16_t)rom[2 * w] | ((uint16_t)rom[2 * w + 1] << 8);
    };

    // The GAE1's $readmemh("volume_table.mem") is relative: run from there.
    if (chdir(gen_dir.c_str()) != 0) { perror(gen_dir.c_str()); return 1; }

    Verilated::commandArgs(argc, argv);
    Vwrally2_board* t = new Vwrally2_board;
    auto& R = *t->rootp;

    t->rst = 1; t->rom_loaded = 0;
    t->p1 = 0; t->p2 = 0; t->coin = 0; t->start = 0; t->service = 0; t->test = 0;
    t->dsw = dsw; t->wheel1 = wheel; t->wheel2 = wheel;
    t->pause = 0;
    t->dl_wr = 0;
    t->ss_rst = 1; t->game = game;
    t->ss_save = 0; t->ss_go = 0; t->ss_rd = 0; t->ss_wr = 0; t->ss_addr = 0; t->ss_di = 0;

    Vbridge* br = nullptr;
    if (pocket) {
        br = new Vbridge;
        br->clk_74a = 0; br->clk = 0; br->bridge_endian_little = 0; br->reset_n = 1;
        br->bridge_rd = 0; br->bridge_wr = 0; br->savestate_start = 0; br->savestate_load = 0;
        br->rom_loaded = 0;
        br->eval();
    }

    uint64_t cyc = 0;
    // One 48 MHz clock (and the bridge's side of it, with the window between
    // them as each stood before this edge)
    auto tick = [&]() {
        if (br) {
            br->ss_status = t->ss_status; br->ss_loading = t->ss_loading;
            br->ss_refused = t->ss_refused; br->ss_do = t->ss_do; br->rom_loaded = !t->ss_rst;
            t->ss_save = br->ss_save; t->ss_go = br->ss_go; t->ss_addr = br->ss_addr;
            t->ss_rd = br->ss_rd; t->ss_wr = br->ss_wr; t->ss_di = br->ss_di;
            br->clk = 0; br->eval();
        }
        t->clk = 1; t->eval();
        if (br) { br->clk = 1; br->eval(); }
        t->clk = 0; t->eval();
        cyc++;
    };

    // ----------------------------------------------------------- ROM ports
    struct Port { int busy = 0; int cnt = 0; uint32_t addr = 0; };
    Port rp[NP];
    // The longest wait on each port, request to acknowledge, in 48 MHz
    // clocks (as the overlay's counters 1-3 count them), this frame
    int w_cnt[NP] = {0}, w_max[NP] = {0};
    auto count_waits = [&](uint32_t req, uint32_t ack) {
        for (int p = 0; p < NP; p++) {
            if ((req >> p) & 1) { w_cnt[p]++; if (w_cnt[p] > w_max[p]) w_max[p] = w_cnt[p]; }
            if ((ack >> p) & 1) w_cnt[p] = 0;
        }
    };
#ifdef SDR_REAL
    Vsdr_timing* sd = new Vsdr_timing;
    sd->rst_n = 0; sd->s_req = 0;
    for (int i = 0; i < 8; i++) { sd->clk_fast = 1; sd->eval(); sd->clk_fast = 0; sd->eval(); }
    sd->rst_n = 1;
    bool rb_want = false;           // the read-back port's once-a-frame request
    auto serve_rom = [&]() {
        uint32_t req = t->rom_req;
        uint32_t sreq = req | (rb_want ? 1u << NP : 0);
        sd->s_req = sreq;
        for (int p = 0; p < NP; p++)
            setbits(sd->s_addr, p * SDR_AW, SDR_AW, getbits(t->rom_addr, p * SDR_AW, SDR_AW));
        setbits(sd->s_addr, NP * SDR_AW, SDR_AW, 0);
        uint32_t ack = 0;
        for (int k = 0; k < 2; k++) {
            sd->clk_fast = 1; sd->eval();
            sd->clk_fast = 0; sd->eval();
            ack |= sd->s_ack;
        }
        if ((ack >> NP) & 1) rb_want = false;
        ack &= (1u << NP) - 1;
        for (int p = 0; p < NP; p++) if ((ack >> p) & 1) {
            uint32_t w = (uint32_t)getbits(t->rom_addr, p * SDR_AW, SDR_AW) & ~3u;
            for (int k = 0; k < 4; k++)
                setbits(t->rom_dout, p * 64 + k * 16, 16, rom_word(w + k));
        }
        count_waits(req, ack);
        t->rom_ack = ack;
    };
#else
    auto serve_rom = [&]() {
        uint32_t req = t->rom_req;
        uint32_t ack = 0;
        for (int p = 0; p < NP; p++) {
            Port& P = rp[p];
            if (!P.busy && ((req >> p) & 1)) {
                P.busy = 1; P.cnt = rom_lat;
                P.addr = (uint32_t)getbits(t->rom_addr, p * SDR_AW, SDR_AW);
            }
            if (P.busy && --P.cnt <= 0) {
                ack |= 1u << p;
                uint32_t w = P.addr & ~3u;
                for (int k = 0; k < 4; k++)
                    setbits(t->rom_dout, p * 64 + k * 16, 16, rom_word(w + k));
                P.busy = 0;
            }
        }
        count_waits(req, ack);
        t->rom_ack = ack;
    };
#endif

    // ----------------------------------------------------------- SRAM
    std::vector<uint16_t> sram(1u << 17, 0);
    int sram_cnt = 0, sram_dead = 0;
    auto serve_sram = [&]() {
        t->sram_ack = 0;
        if (sram_dead) { sram_dead--; return; }
        if (!sram_cnt && t->sram_req) sram_cnt = 5;
        if (sram_cnt && --sram_cnt == 0) {
            uint32_t a = t->sram_addr & 0x1ffff;
            if (t->sram_we) {
                uint16_t m = (t->sram_be & 2 ? 0xff00 : 0) | (t->sram_be & 1 ? 0x00ff : 0);
                sram[a] = (sram[a] & ~m) | (t->sram_din & m);
            }
            t->sram_dout = sram[a];
            t->sram_ack = 1;
            sram_dead = 1;
        }
    };

    // Power-on: a few clocks of reset, then the ds5002 slot through the snoop
    // (every other clock, as the board asks), video running throughout.
    for (int i = 0; i < 16; i++) tick();
    t->rst = 0;
    for (uint32_t w = 0x80000; w < 0x84000; w++) {
        t->dl_wr = 1; t->dl_addr = w; t->dl_data = rom_word(w);
        tick();
        t->dl_wr = 0;
        tick();
    }
    // Release the CPUs `release` clocks after a vblank IRQ.
    {
        bool seen = false;
        uint64_t at = 0;
        while (!seen) { tick(); if (R.wrally2_board__DOT__dbg_vbirq) { seen = true; at = cyc; } }
        while (cyc < at + (uint64_t)release) tick();
    }
    const bool scene = !scene_dir.empty();
    if (scene) t->pause = 1;
    t->rom_loaded = 1;
    t->ss_rst = 0;
    if (scene) {
        auto load = [&](const char* name, int sel, int words) {
            std::vector<uint8_t> d(words * 2, 0);
            FILE* f = fopen((scene_dir + "/" + name).c_str(), "rb");
            if (!f) { perror(name); exit(1); }
            size_t n = fread(d.data(), 1, d.size(), f);
            fclose(f);
            for (int w = 0; w < (int)(n / 2); w++) {
                uint16_t v = d[2 * w] | (d[2 * w + 1] << 8);
                if (sel < 3) {
                    R.wrally2_board__DOT__u_vmem__DOT__sc_we = 1;
                    R.wrally2_board__DOT__u_vmem__DOT__sc_sel = sel;
                    R.wrally2_board__DOT__u_vmem__DOT__sc_addr = w;
                    R.wrally2_board__DOT__u_vmem__DOT__sc_data = v;
                } else {
                    R.wrally2_board__DOT__u_main__DOT__sc_vwe = 1;
                    R.wrally2_board__DOT__u_main__DOT__sc_vsel = 2 + w;
                    R.wrally2_board__DOT__u_main__DOT__sc_vdata = v;
                }
                tick();
            }
            R.wrally2_board__DOT__u_vmem__DOT__sc_we = 0;
            R.wrally2_board__DOT__u_main__DOT__sc_vwe = 0;
        };
        load("vram.bin", 0, 0x8000);
        load("vram_buffer.bin", 1, 0x8000);
        load("palette.bin", 2, 0x1000);
        load("vregs.bin", 3, 3);
        R.wrally2_board__DOT__sc_vfollow = 1;   // the sprite engine's copy of them too
        tick();
        R.wrally2_board__DOT__sc_vfollow = 0;
        fprintf(stderr, "scene %s loaded\n", scene_dir.c_str());
    }
    const uint64_t cyc0 = cyc;
    fprintf(stderr, "CPUs released at clock %llu\n", (unsigned long long)cyc0);

    // ------------------------------------------------------------ inputs
    // One line a frame, "<frame> coin=1 start=1 b1=1 right=0 ...", applied at
    // the start of the numbered frame (counting vblank IRQs from release).
    struct Step { int frame; std::string name; int val; };
    std::vector<Step> plan;
    size_t plan_i = 0;
    if (!inputs_path.empty()) {
        FILE* f = fopen(inputs_path.c_str(), "r");
        if (!f) { perror(inputs_path.c_str()); return 1; }
        char line[512];
        while (fgets(line, sizeof line, f)) {
            char* save = nullptr;
            char* tok = strtok_r(line, " \t\r\n", &save);
            if (!tok || tok[0] == '#') continue;
            int fr = atoi(tok);
            while ((tok = strtok_r(nullptr, " \t\r\n", &save))) {
                char* eq = strchr(tok, '=');
                if (!eq) continue;
                *eq = 0;
                plan.push_back({fr, tok, atoi(eq + 1)});
            }
        }
        fclose(f);
        fprintf(stderr, "inputs: %zu steps from %s\n", plan.size(), inputs_path.c_str());
    }
    uint8_t p1v = 0;
    int plan_offset = 0;          // (a loaded run) the saving run's frame less this one's
    auto apply_inputs = [&](int fr) {
        fr += plan_offset;
        while (plan_i < plan.size() && plan[plan_i].frame <= fr) {
            const Step& st = plan[plan_i++];
            int bit = -1;
            // p1 = {b2, b1, up, down, left, right}
            if      (st.name == "right") bit = 0;
            else if (st.name == "left")  bit = 1;
            else if (st.name == "down")  bit = 2;
            else if (st.name == "up")    bit = 3;
            else if (st.name == "b1")    bit = 4;
            else if (st.name == "b2")    bit = 5;
            else if (st.name == "coin")  { t->coin  = st.val ? 1 : 0; continue; }
            else if (st.name == "start") { t->start = st.val ? 1 : 0; continue; }
            else if (st.name == "pause") { t->pause = st.val ? 1 : 0; continue; }
            if (bit >= 0) {
                if (st.val) p1v |= (1u << bit); else p1v &= ~(1u << bit);
                t->p1 = p1v;
            }
        }
    };
    apply_inputs(0);

    // ------------------------------------------------------------ traces
    FILE* trace = trace_path.empty() ? nullptr : fopen(trace_path.c_str(), "w");
    FILE* mtrace = (trace && mcu_path != "none") ? fopen(mcu_path.c_str(), "w") : nullptr;
    long traced = 0, mtraced = 0;
    bool tracing = trace_from <= 0;
    // --ticks: the 68000 clock (board time since release) at the end of each
    // traced access, one line each, and "# irq <clock>" at each IRQ 6
    FILE* ticks = ticks_path.empty() ? nullptr : fopen(ticks_path.c_str(), "w");
    uint64_t bclk = 0;
    // the 68000: the bus cycle's last clock before AS rises
    bool as_prev = false;
    uint32_t c_addr = 0, c_data = 0, c_mask = 0; bool c_rd = false;
    // the DS5002: an access is a run of clocks with the same address and
    // direction; reads keep the byte the core latched last
    bool x_prev = false; uint32_t x_addr = 0; bool x_wr = false; uint32_t x_data = 0;
    uint64_t x_start = 0; long x_n68 = 0;
    auto mcu_flush = [&]() {
        if (!mtrace || !tracing) return;
        bool shared = x_addr & 0x8000;
        if (!shared && !mcu_sram) return;
        uint32_t a = shared ? x_addr : (x_addr + 0x10000);
        uint64_t t13 = x_start;     // board time: 68000 clocks since release, MAME's 13 MHz
        fprintf(mtrace, "%ld %llu %05x %c %02x\n", x_n68, (unsigned long long)t13, a,
                x_wr ? 'W' : 'R', x_data & 0xff);
        mtraced++;
    };

    // ------------------------------------------------------------- video
    std::vector<uint8_t> img(384 * 240 * 3, 0);
    int x = 0, y = 0, frame = 0;
    int prev_hb = 1, prev_vb = 1;
    FILE* stats = fopen((outdir + "/stats.csv").c_str(), "w");
    fprintf(stats, "frame,cycles,bus_cycles,mcu_accesses,spr_max_clocks,spr_cut_lines,spr_max_cells,irq_line,owed_max,"
                   "tm_ovr,lost,wait0,wait1,wait2,wait3\n");
    int tm_ovr = 0, tm_ovr_all = 0, wait_all[NP] = {0};
    long lost = 0, lost_all = 0;
    int owed_max = 0;
    int spr_max = 0, spr_cut = 0, spr_cells = 0, spr_max_all = 0, spr_cut_all = 0, spr_cells_all = 0;
    FILE* audio = audio_path.empty() ? nullptr : fopen(audio_path.c_str(), "wb");
    FILE* wlog = wlog_path.empty() ? nullptr : fopen(wlog_path.c_str(), "w");
    long audio_n = 0;
    uint64_t bus_cycles = 0, bus_cycles_f = 0;
    long mcu_f = 0;
    bool irq_prev = false;

    // ------------------------------------------------------- save states
    const int NW = 0x22000;       // the file, in words
    std::vector<uint16_t> sbuf(NW, 0);
    enum { W_IDLE, W_ASK, W_ASKWAIT, W_READ, W_GO, W_GOWAIT, W_WRITE, W_LGO, W_LWAIT, W_DONE } wst = W_IDLE;
    int wk = 0, wc = 0;
    bool reading_resave = false;
    if (!load_path.empty()) {
        FILE* f = fopen(load_path.c_str(), "rb");
        if (!f) { perror(load_path.c_str()); return 1; }
        std::vector<uint8_t> b(NW * 2, 0);
        size_t n = fread(b.data(), 1, b.size(), f);
        fclose(f);
        if (n != b.size()) fprintf(stderr, "state: %s is %zu bytes, not %d\n", load_path.c_str(), n, NW * 2);
        for (int k = 0; k < NW; k++) sbuf[k] = (uint16_t)(b[2 * k] << 8 | b[2 * k + 1]);
    }
    int lg_saved = -1, lg_pic = 0; // the saving run's frame and --crc picture at its let-go
    if (!load_path.empty()) {
        FILE* f = fopen((load_path + ".tb").c_str(), "r");
        if (f) { if (fscanf(f, "%d %d", &lg_saved, &lg_pic) != 2) lg_saved = -1; fclose(f); }
    }
    auto crc_add = [](uint32_t c, const uint8_t* p, size_t n) {
        c = ~c;
        for (size_t i = 0; i < n; i++) {
            c ^= p[i];
            for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xEDB88320u & (0u - (c & 1)));
        }
        return ~c;
    };
    FILE* after = nullptr;
    int after_k = 0;
    bool finished = false;
    uint64_t snd_hash = 0, snd_hash_all = 0;
    // --crc: pictures a freeze touched are left out, a run of them counted as
    // the one picture the board ran through
    int pic_n = 0;
    bool pic_touched = false, pic_group = false;
    uint32_t smp_crc = 0, bus_crc = 0;
    long smp_n = 0, bus_n = 0;
    FILE *fpics = nullptr, *fboard = nullptr;
    auto crc_open = [&]() {
        if (!crc_all) return;
        if (fpics) fclose(fpics);
        if (fboard) fclose(fboard);
        fpics = fopen((outdir + "/pics.txt").c_str(), "w");
        fboard = fopen((outdir + "/board.txt").c_str(), "w");
        snd_hash_all = 0; smp_crc = bus_crc = 0; smp_n = bus_n = 0;
    };
    crc_open();
    std::string save_base = save_path;
    if (save_every && !save_path.empty()) {
        char n[32]; snprintf(n, sizeof n, "_%05d.sta", save_frame);
        save_path = save_base + n;
    }
    int st_vframes = -1;          // video frames since a save was asked or a load began
    unsigned frz_mcu_pc = 0;
    int ask_frame = 0, ask_line = 0;
    unsigned long long ask_cyc = 0, frz_cyc = 0;
    auto write_state = [&](const std::string& path) {
        FILE* f = fopen(path.c_str(), "wb");
        if (!f) { perror(path.c_str()); exit(1); }
        for (int k = 0; k < NW; k++) { uint8_t b2[2] = { (uint8_t)(sbuf[k] >> 8), (uint8_t)sbuf[k] }; fwrite(b2, 1, 2, f); }
        fclose(f);
        unsigned pc = (unsigned)sbuf[0xA2] << 16 | sbuf[0xA3];
        int act = __builtin_popcount(sbuf[0x30] & 0x7f);
        fprintf(stderr, "state: %s: froze in video frame %u, line %u, dot %u, PC %06x%s, DS5002 at %04x, "
                        "GAE1 channels playing %d, asked in %d at line %d, at %d %llu clocks on\n",
                path.c_str(), (unsigned)sbuf[0x0f] | (unsigned)sbuf[0x0e] << 16, sbuf[0x20], sbuf[0x21], pc,
                sbuf[0xA8] ? " (STOP)" : "", frz_mcu_pc, act,
                ask_frame, ask_line, frame, frz_cyc - ask_cyc);
    };
    auto let_go = [&]() {
        if (!save_every) {
            std::string ap = outdir + "/after.txt";
            after = fopen(ap.c_str(), "w");
            after_k = 0; snd_hash = 0;
        }
        fprintf(stderr, "state: let go at frame %d, clock %llu, line %d, dot %d\n", frame, (unsigned long long)cyc,
                (int)R.wrally2_board__DOT__u_video__DOT__u_timing__DOT__vcnt,
                (int)R.wrally2_board__DOT__u_video__DOT__u_timing__DOT__hcnt);
        if (!save_path.empty() && load_path.empty()) {
            FILE* f = fopen((save_path + ".tb").c_str(), "w");
            fprintf(f, "%d %d\n", frame, pic_n);
            fclose(f);
        }
        if (!load_path.empty() && lg_saved >= 0) {
            // the inputs as the saving run had them at its let-go
            plan_offset = lg_saved - frame;
            plan_i = 0; p1v = 0; t->p1 = 0; t->coin = 0; t->start = 0; t->pause = 0;
            apply_inputs(frame);
        }
        if (!load_path.empty()) {
            crc_open();
            pic_n = lg_pic; pic_group = true; pic_touched = true;
        }
        wst = W_DONE;
        if (save_every && load_path.empty()) {
            save_frame = frame + save_every;
            char n[32]; snprintf(n, sizeof n, "_%05d.sta", save_frame);
            save_path = save_base + n;
            wst = W_IDLE; st_vframes = -1;
        }
    };

    // ---- --pocket: the bridge's side, on clk_74a
    enum { P_IDLE, P_ACK, P_POLL, P_DELAY, P_READ, P_STALL, P_WRITE, P_LRESET, P_LACK, P_LPOLL, P_WAITGO, P_DONE } ps = P_IDLE;
    const long FILE_BYTES = NW * 2, P_CHUNK = 4096, P_STALL_CLKS = 40000;
    long pa = 0, pt = 0, pchunk_end = 0;
    bool pfirst = true, p_resave = false, p_reset_n = true, p_letgo_seen = false;
    double pphase = 0;
    std::vector<uint8_t> pfile;
    auto p_clock = [&]() {
        br->bridge_rd = 0; br->bridge_wr = 0;
        switch (ps) {
        case P_IDLE:
            if (!save_path.empty() && load_path.empty() && frame >= save_frame) {
                br->savestate_start = 1; ps = P_ACK; p_resave = false;
                fprintf(stderr, "state: Savestate Start at frame %d\n", frame);
            } else if (!load_path.empty() && frame >= load_frame) {
                pa = 0; pt = 0; pchunk_end = P_CHUNK;
                if (p_reset) { p_reset_n = false; br->reset_n = 0; }
                ps = P_WRITE;
            }
            break;
        case P_ACK:
            if (br->savestate_start_ack) { br->savestate_start = 0; ps = P_POLL; }
            break;
        case P_POLL:
            if (br->savestate_start_err) { fprintf(stderr, "state: Savestate Start answered an error\n"); exit(1); }
            if (br->savestate_start_ok) {
                frz_mcu_pc = R.wrally2_board__DOT__dbg_x_pc;
                pfile.assign(FILE_BYTES, 0); pa = 0; pt = 0; pfirst = true; pchunk_end = P_CHUNK;
                ps = P_DELAY;
            }
            break;
        case P_DELAY:
            if (++pt == 20000) { pt = 0; ps = P_READ; }
            break;
        case P_READ:
            // a pair: its address, the bus's value a few clocks on (what the
            // read before fetched), then this read's strobe
            if (pt == 0) br->bridge_addr = 0x40000000 + pa;
            if (pt == 4 && !pfirst) {
                uint32_t d = br->bridge_rd_data; long o = pa - 4;
                pfile[o] = d >> 24; pfile[o + 1] = d >> 16; pfile[o + 2] = d >> 8; pfile[o + 3] = d;
            }
            if (pt == 5) br->bridge_rd = 1;
            if (++pt == p_period) {
                pt = 0; pfirst = false;
                if (pa >= FILE_BYTES) {
                    for (int k = 0; k < NW; k++) sbuf[k] = (uint16_t)(pfile[2 * k] << 8 | pfile[2 * k + 1]);
                    write_state(p_resave ? resave_path : save_path);
                    ps = P_WAITGO;
                }
                else if (pa == pchunk_end) { ps = P_STALL; pt = 0; }
                else pa += 4;
            }
            break;
        case P_STALL:
            // a chunk gone to the card: the next starts with the pair just read, again
            if (++pt >= P_STALL_CLKS) { pt = 0; pfirst = true; pchunk_end += P_CHUNK; ps = P_READ; }
            break;
        case P_WRITE:
            if (pt == 0) {
                br->bridge_addr = 0x40000000 + pa;
                br->bridge_wr_data = (uint32_t)(sbuf[pa / 2] << 16 | sbuf[pa / 2 + 1]);
            }
            if (pt == 5) br->bridge_wr = 1;
            if (++pt == p_period) {
                pt = 0; pa += 4;
                if (pa == FILE_BYTES) { ps = p_reset ? P_LRESET : P_LACK; br->savestate_load = p_reset ? 0 : 1; }
                else if (pa == pchunk_end) { pchunk_end += P_CHUNK; pt = -P_STALL_CLKS; }
            }
            break;
        case P_LRESET:
            // the Pocket's reset let go before Savestate Load
            if (++pt == 2000) { p_reset_n = true; br->reset_n = 1; }
            if (pt == 4000) { pt = 0; br->savestate_load = 1; ps = P_LACK; }
            break;
        case P_LACK:
            if (br->savestate_load_ack) { br->savestate_load = 0; ps = P_LPOLL; }
            break;
        case P_LPOLL:
            if (br->savestate_load_err) {
                fprintf(stderr, "state: Savestate Load answered an error; the game goes on\n");
                frames = frame + after_frames; ps = P_DONE;
            }
            else if (br->savestate_load_ok) {
                if (!resave_path.empty()) { br->savestate_start = 1; ps = P_ACK; p_resave = true; }
                else ps = P_WAITGO;
            }
            break;
        default: break;
        }
        br->clk_74a = 1; br->eval();
        br->clk_74a = 0; br->eval();
    };

    auto fold_sprites = [&]() {
        if (spr_max > spr_max_all) spr_max_all = spr_max;
        if (spr_cells > spr_cells_all) spr_cells_all = spr_cells;
        spr_cut_all += spr_cut;
        spr_max = spr_cut = spr_cells = 0;
    };
    if ((!load_path.empty() || !save_path.empty()) && !save_every) frames = 1 << 30;   // until --after's frames
    while (frame < frames && !finished) {
        if (br) {
            for (pphase += 74.25 / 48.0; pphase >= 1; pphase -= 1) p_clock();
            // the board's reset as core_top makes it
            if (p_reset) t->rst = !p_reset_n && !br->hold_reset;
            if (ps == P_WAITGO && t->ss_status == 0 && !p_letgo_seen) { p_letgo_seen = true; let_go(); ps = P_DONE; }
        }
        // ---- the state window, a clock at a time
        if (!br) { t->ss_save = 0; t->ss_go = 0; t->ss_rd = 0; t->ss_wr = 0; }
        if (!br) switch (wst) {
        case W_IDLE:
            if (!save_path.empty() && frame >= save_frame &&
                (!save_spread || (int)R.wrally2_board__DOT__u_video__DOT__u_timing__DOT__vcnt ==
                                 save_k * save_spread % VLINES)) { wst = W_ASK; reading_resave = false; }
            else if (!load_path.empty() && frame >= load_frame) { wst = W_WRITE; wk = 0; wc = 0; }
            break;
        case W_ASK:
            t->ss_save = 1; wc = 0; wst = W_ASKWAIT;
            ask_frame = frame; ask_line = (int)R.wrally2_board__DOT__u_video__DOT__u_timing__DOT__vcnt;
            ask_cyc = cyc; save_k++;
            break;
        case W_ASKWAIT:
            if (++wc < 12) break;
            if (t->ss_status == 3) { fprintf(stderr, "state: the save found no point (error)\n"); return 1; }
            if (t->ss_status == 2) { frz_mcu_pc = R.wrally2_board__DOT__dbg_x_pc; frz_cyc = cyc; wst = W_READ; wk = 0; wc = 0; }
            break;
        case W_READ:
            if (wc == 0) {
                if (wk > 0) sbuf[wk - 1] = t->ss_do;
                if (wk == NW) {
                    write_state(reading_resave ? resave_path : save_path);
                    if (t->ss_status == 3) { fprintf(stderr, "state: error while reading\n"); return 1; }
                    wst = W_GO; break;
                }
                t->ss_addr = wk; t->ss_rd = 1;
            }
            if (++wc == 20) { wc = 0; wk++; }
            break;
        case W_GO:
            t->ss_go = 1; wc = 0; wst = W_GOWAIT; break;
        case W_GOWAIT:
            if (++wc < 4) break;
            if (t->ss_status == 3) { fprintf(stderr, "state: error at the let-go\n"); return 1; }
            if (t->ss_status == 0) let_go();
            break;
        case W_WRITE:
            if (wc == 0) {
                if (wk == 20 && !t->ss_loading) {
                    fprintf(stderr, "state: %s refused%s; the game goes on\n", load_path.c_str(), t->ss_refused ? " (header)" : "");
                    frames = frame + after_frames;   // (IRQ frames: --crc to compare)
                    wst = W_DONE; break;
                }
                if (wk == NW) { wst = W_LGO; wc = 0; break; }
                t->ss_addr = wk; t->ss_di = sbuf[wk]; t->ss_wr = 1;
            }
            if (++wc == 20) { wc = 0; wk++; }
            break;
        case W_LGO:
            if (++wc < 20) break;
            t->ss_go = 1; wc = 0; wst = W_LWAIT; break;
        case W_LWAIT:
            if (++wc < 4) break;
            if (t->ss_status == 3) { fprintf(stderr, "state: the load failed (error)\n"); return 1; }
            if (!resave_path.empty() && t->ss_status == 2) { reading_resave = true; wst = W_ASK; break; }
            if (t->ss_status == 0) let_go();
            break;
        default: break;
        }

        serve_rom();
        serve_sram();
        tick();
        if (after) snd_hash = (snd_hash ^ ((uint64_t)(uint16_t)t->snd_l << 16 | (uint16_t)t->snd_r
                                          | (uint64_t)t->snd_sample << 32)) * 0x100000001b3ull;
        if (fpics) snd_hash_all = (snd_hash_all ^ ((uint64_t)(uint16_t)t->snd_l << 16 | (uint16_t)t->snd_r
                                                  | (uint64_t)t->snd_sample << 32)) * 0x100000001b3ull;
        if (R.wrally2_board__DOT__u_video__DOT__u_spr_l__DOT__m_done) {
            int c = R.wrally2_board__DOT__u_video__DOT__u_spr_l__DOT__m_last;
            int n = R.wrally2_board__DOT__u_video__DOT__u_spr_l__DOT__m_ncell;
            if (c == 0xffff) spr_cut++; else if (c > spr_max) spr_max = c;
            if (n > spr_cells) spr_cells = n;
        }
        if (fboard && t->snd_sample) {
            uint8_t b4[4] = { (uint8_t)(t->snd_l >> 8), (uint8_t)t->snd_l, (uint8_t)(t->snd_r >> 8), (uint8_t)t->snd_r };
            smp_crc = crc_add(smp_crc, b4, 4); smp_n++;
        }
        pic_touched |= t->ss_frozen;
        if (audio && t->snd_sample) {
            int16_t pair[2] = { (int16_t)t->snd_l, (int16_t)t->snd_r };
            fwrite(pair, 2, 2, audio);
            audio_n++;
        }
        bclk += R.wrally2_board__DOT__dbg_cen;
        if ((int)t->diag_owed > owed_max) owed_max = t->diag_owed;
        tm_ovr += t->diag_tm_ovr;
        lost += R.wrally2_board__DOT__dbg_lost;
        if (ticks && R.wrally2_board__DOT__dbg_irq) fprintf(ticks, "# irq %llu\n", (unsigned long long)bclk);

        // ---- 68000 bus monitor
        {
            bool as = R.wrally2_board__DOT__dbg_as;
            if (as) {
                c_addr = (uint32_t)R.wrally2_board__DOT__dbg_eab << 1;
                c_rd   = R.wrally2_board__DOT__dbg_rw;
                uint32_t ds = R.wrally2_board__DOT__dbg_ds;
                c_mask = (ds == 3) ? 0xffff : (ds == 2) ? 0xff00 : (ds == 1) ? 0x00ff : 0;
                c_data = c_rd ? R.wrally2_board__DOT__dbg_din : R.wrally2_board__DOT__dbg_dout;
            }
            if (!as && as_prev) {
                bus_cycles++;
                if (fboard && c_mask) {
                    uint8_t b8[8] = { (uint8_t)(c_addr >> 16), (uint8_t)(c_addr >> 8), (uint8_t)c_addr,
                                      (uint8_t)(c_rd ? 'R' : 'W'), (uint8_t)((c_data & c_mask) >> 8),
                                      (uint8_t)(c_data & c_mask), (uint8_t)(c_mask >> 8), (uint8_t)c_mask };
                    bus_crc = crc_add(bus_crc, b8, 8); bus_n++;
                }
                if (wlog && !c_rd && c_mask && c_addr >= 0x200000 && c_addr < 0x218010)
                    fprintf(wlog, "%d %d %d %06x %04x %04x\n", frame,
                            (int)R.wrally2_board__DOT__u_video__DOT__u_timing__DOT__vcnt,
                            (int)R.wrally2_board__DOT__u_video__DOT__u_timing__DOT__hcnt,
                            c_addr, c_data & c_mask, c_mask);
                if (trace && tracing && c_mask) {
                    fprintf(trace, "%06x %c %04x %04x\n", c_addr, c_rd ? 'R' : 'W', c_data & c_mask, c_mask);
                    traced++;
                    if (ticks) fprintf(ticks, "%llu\n", (unsigned long long)bclk);
                    if (trace_count > 0 && traced >= trace_count) {
                        fclose(trace); trace = nullptr;
                        if (mtrace) { fclose(mtrace); mtrace = nullptr; }
                    }
                }
            }
            as_prev = as;
        }
        // ---- DS5002 MOVX monitor
        {
            bool acc = R.wrally2_board__DOT__dbg_x_rd || R.wrally2_board__DOT__dbg_x_wr;
            uint32_t a = R.wrally2_board__DOT__dbg_x_addr;
            bool wr = R.wrally2_board__DOT__dbg_x_wr;
            if (x_prev && (!acc || a != x_addr || wr != x_wr)) mcu_flush();
            if (acc && (!x_prev || a != x_addr || wr != x_wr)) {
                x_addr = a; x_wr = wr; x_start = bclk; x_n68 = traced;
            }
            if (acc) x_data = wr ? R.wrally2_board__DOT__dbg_x_dout : R.wrally2_board__DOT__dbg_x_din;
            x_prev = acc;
        }

        // ---- frames: MAME marks its frame at the vblank IRQ
        {
            bool irq = R.wrally2_board__DOT__dbg_irq;
            if (irq && !irq_prev) {
                if (frame + 1 >= trace_from) tracing = true;
                if (trace && tracing) fprintf(trace, "# frame %d\n", frame + 1);
                fprintf(stats, "%d,%llu,%llu,%ld,%d,%d,%d,%d,%d,%d,%ld,%d,%d,%d,%d\n", frame, (unsigned long long)(cyc - cyc0),
                        (unsigned long long)(bus_cycles - bus_cycles_f), mtraced - mcu_f,
                        spr_max, spr_cut, spr_cells,
                        (int)R.wrally2_board__DOT__u_video__DOT__u_timing__DOT__vcnt, owed_max,
                        tm_ovr, lost, w_max[0], w_max[1], w_max[2], w_max[3]);
                owed_max = 0;
                tm_ovr_all += tm_ovr; tm_ovr = 0; lost_all += lost; lost = 0;
                for (int p = 0; p < NP; p++) { if (w_max[p] > wait_all[p]) wait_all[p] = w_max[p]; w_max[p] = 0; }
                fold_sprites();
                bus_cycles_f = bus_cycles; mcu_f = mtraced;
                if (fboard) {
                    fprintf(fboard, "%d %ld %08x %ld %08x\n", frame + plan_offset, smp_n, smp_crc, bus_n, bus_crc);
                    fflush(fboard);
                    smp_crc = bus_crc = 0; smp_n = bus_n = 0;
                }
                fflush(stats);
                if (frame % 10 == 0)
                    fprintf(stderr, "frame %d of %d  (%ld accesses traced)\n", frame, frames, traced);
                frame++;
                apply_inputs(frame);
            }
            irq_prev = irq;
        }

        // ---- video capture
        if (t->ce_pix) {
            int hb = t->hblank, vb = t->vblank;
            if (!hb && !vb) {
                if (x < 384 && y < 240) {
                    uint8_t* px = &img[(y * 384 + x) * 3];
                    px[0] = t->r;
                    px[1] = t->g;
                    px[2] = t->b;
                }
                x++;
            }
            if (hb && !prev_hb && !vb) { y++; x = 0; }
            if (vb && !prev_vb) {
#ifdef SDR_REAL
                rb_want = true;
#endif
                if (st_vframes < 0 && (wst != W_IDLE || ps != P_IDLE)) st_vframes = 0;
                if (st_vframes >= 0 && !after && frames == (1 << 30) && ++st_vframes > 400) {
                    fprintf(stderr, "state: no let-go 400 frames after it began (status %d)\n", (int)t->ss_status);
                    return 1;
                }
                if (fpics) {
                    if (pic_touched) { if (!pic_group) { pic_n++; pic_group = true; } }
                    else {
                        fprintf(fpics, "%d %08x %016llx\n", pic_n++, crc_add(0, img.data(), img.size()),
                                (unsigned long long)snd_hash_all);
                        fflush(fpics); pic_group = false;
                    }
                    snd_hash_all = 0; pic_touched = false;
                }
                if (after) {
                    fprintf(after, "%d %08x %016llx\n", after_k++, crc_add(0, img.data(), img.size()),
                            (unsigned long long)snd_hash);
                    snd_hash = 0;
                    fflush(after);
                    if (after_k >= after_frames) finished = true;
                }
                if (dumps.count(frame)) {
                    char fn[1024];
                    snprintf(fn, sizeof fn, "%s/frame_%05d.ppm", outdir.c_str(), frame);
                    FILE* f = fopen(fn, "wb");
                    fprintf(f, "P6\n384 240\n255\n");
                    fwrite(img.data(), 1, img.size(), f);
                    fclose(f);
                }
                if (scene) { if (frame >= 2) fold_sprites(); else spr_max = spr_cut = spr_cells = 0; frame++; }
                y = 0; x = 0;
            }
            prev_hb = hb; prev_vb = vb;
        }
    }

    if (after) fclose(after);
    if (fpics) fclose(fpics);
    if (fboard) fclose(fboard);
    if (trace) fclose(trace);
    if (mtrace) fclose(mtrace);
    if (ticks) fclose(ticks);
    if (audio) fclose(audio);
    if (wlog) fclose(wlog);
    fclose(stats);
    fprintf(stderr, "sprites: longest line %d clocks, %d lines cut, most cells on a line %d\n",
            spr_max_all, spr_cut_all, spr_cells_all);
    fprintf(stderr, "tilemap lines overrun %d, board ticks lost %ld, longest waits (clocks) "
                    "program %d tilemap %d sprites %d sound %d\n",
            tm_ovr_all, lost_all, wait_all[0], wait_all[1], wait_all[2], wait_all[3]);
#ifdef SDR_REAL
    fprintf(stderr, "SDRAM protocol violations: %u\n", sd->violations);
#endif
    if (audio) fprintf(stderr, "audio: %ld samples\n", audio_n);
    fprintf(stderr, "%d frames, %ld 68000 accesses and %ld DS5002 accesses traced, %llu clocks\n",
            frames, traced, mtraced, (unsigned long long)(cyc - cyc0));
    t->final();
    delete t;
    return 0;
}
