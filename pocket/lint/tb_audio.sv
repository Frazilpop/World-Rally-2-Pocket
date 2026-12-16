// SPDX-License-Identifier: GPL-3.0-or-later
// pocket_audio against board time as the board keeps it: 13/48 of the 48 MHz
// clock on average, held 10,000 clocks after every frame start (the sprite
// copy) and caught up at 24 MHz, a sample every 1,664 ticks. Two copies:
// the default level (3/8) and unity (1/1, the module as 1.0.0 had it).
// Every sample read out must be the next one written, scaled exactly
// (din x 3 >>> 3; unity: din), with the samples running over the whole
// 16-bit range and both rails; the FIFO must never overflow, and run dry
// only while paused. Then a pause: board time stops for 50 ms, the FIFO
// must empty and prime again, and every sample after it still be in order.
`timescale 1ns/1ps
module tb_audio;
  reg clk = 0; always #10.4166 clk = ~clk;   // 48 MHz
  reg rst = 1, sample = 0, paused = 0;
  reg signed [15:0] din = 0;
  wire signed [15:0] dout, dout1;
  wire under, over, under1, over1;
  pocket_audio dut (.clk, .rst, .sample, .din, .paused, .dout, .under, .over);
  pocket_audio #(.GAIN_MUL(1), .GAIN_SHIFT(0)) dut1 (.clk, .rst, .sample, .din, .paused,
                                                    .dout(dout1), .under(under1), .over(over1));

  // the samples: both rails and zero first, then a stride through all 65,536
  function automatic logic signed [15:0] gen(int k);
    case (k)
      0: gen = 16'sh7fff; 1: gen = 16'sh8000; 2: gen = 16'sd0; 3: gen = -16'sd1;
      4: gen = 16'sd1;    5: gen = 16'sh7ffe; 6: gen = 16'sh8001;
      default: gen = 16'(k * 40503);
    endcase
  endfunction

  int acc = 0, credit = 0, hold = 0, nin = 0, nout = 0, nout1 = 0, bad = 0, bad1 = 0;
  int nunder = 0, nover = 0, nunder_run = 0, maxabs = 0;
  longint c = 0, ticks = 0;
  bit stop = 0;
  reg [4:0] rp_q = 0, rp1_q = 0;
  int signed v, want;

  always @(posedge clk) begin
    c <= c + 1;
    sample <= 0;
    if (!rst && !stop) begin
      if (c % 811008 == 0) hold = 10000;
      acc = acc + 13; if (acc >= 48) begin acc = acc - 48; credit = credit + 1; end
      if (paused) credit = 0;                        // board time stopped
      if (hold > 0) hold = hold - 1;
      else if (credit > 0 && (c % 2 == 0)) begin     // up to 24 MHz
        credit = credit - 1; ticks = ticks + 1;
        if (ticks % 1664 == 0) begin sample <= 1; din <= gen(nin); nin = nin + 1; end
      end
    end
    if ((under || under1) && !stop) nunder_run++;
    if (paused && dut.priming && dut1.priming) nunder = 1;   // emptied, waiting to prime
    if (over || over1) nover++;
  end

  // a read moves rp on and loads dout on the same edge, so both are seen
  // together at the next one
  always @(posedge clk) begin
    rp_q <= dut.rp; rp1_q <= dut1.rp;
    if (rp_q != dut.rp) begin
      v = int'(gen(nout)); want = (v * 3) >>> 3;
      if (int'(dout) != want) begin
        if (bad < 5) $display("level: sample %0d in %0d out %0d want %0d", nout, v, dout, want);
        bad++;
      end
      if ((dout < 0 ? -int'(dout) : int'(dout)) > maxabs) maxabs = (dout < 0 ? -int'(dout) : int'(dout));
      nout++;
    end
    if (rp1_q != dut1.rp) begin
      if (dout1 != gen(nout1)) begin
        if (bad1 < 5) $display("unity: sample %0d in %0d out %0d", nout1, gen(nout1), dout1);
        bad1++;
      end
      nout1++;
    end
  end

  initial begin
    #1000 rst = 0;
    repeat (84) #100000000;         // 8.4 s: 65,600 samples, past one whole stride
    paused = 1; #50000000; paused = 0;
    #200000000;
    stop = 1; #2000000;
    $display("in %0d out %0d / %0d, level errors %0d, unity errors %0d, largest out %0d",
             nin, nout, nout1, bad, bad1, maxabs);
    $display("overflows %0d, dry while running %0d, emptied under the pause %0d",
             nover, nunder_run, nunder);
    if (bad == 0 && bad1 == 0 && nover == 0 && nunder_run == 0 && nunder == 1 && nout >= 65536
        && nout1 == nout && maxabs == 12288)
      $display("PASS");
    else
      $display("FAIL");
    $finish;
  end
endmodule
