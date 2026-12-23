//==============================================================================
// rgmii_tx_monitor
//
// Captures every frame that leaves the RGMII TX pins.
//
// RGMII is DDR. The low nibble is on the bus while the clock is high and the high
// nibble while it is low, so the bus changes on both edges. There is no quiet edge
// to sample on, so the monitor samples 2 ns into each phase, the middle of a phase
// at 125 MHz. clk is rgmii_tx_clk, the clock the FPGA sends with its data, because the
// PHY samples the pins with that clock and a wrong forwarded clock must fail a bench.
//
// A frame, with preamble and SFD as the pins carry it, is pushed into frames when
// TX_CTL drops. The test pops and checks the frames, so this module only writes.
// Each frame counts the bytes whose TX_CTL was low in the falling phase (TX_ER).
// n_frames counts every frame seen.
//==============================================================================

`timescale 1ns/1ps

module rgmii_tx_monitor
  import ct_tb_pkg::*;
(
  input logic       clk,
  input logic [3:0] txd,
  input logic       tx_ctl
);

  egress_frame frames[$];     // captured frames, oldest first
  int          n_frames = 0;  // frames captured so far

  logic [3:0]  low_nibble;  // nibble sampled in the high phase
  logic        en;          // TX_CTL sampled in the high phase
  egress_frame cur;         // frame being captured, null between frames

  initial begin
    low_nibble = 4'h0;
    en         = 1'b0;
    cur        = null;
  end

  // High phase. Sample the low nibble and TX_CTL.
  always @(posedge clk) begin
    #2;
    low_nibble = txd;
    en         = tx_ctl;
  end

  // Low phase. Add the byte to the frame, or end the frame when TX_CTL has dropped.
  always @(negedge clk) begin
    #2;
    if (en) begin
      if (cur == null) begin
        cur = new();
      end
      cur.b.push_back({txd, low_nibble});
      if (!tx_ctl) begin
        cur.error_bytes++;
      end
    end else if (cur != null) begin
      cur.t_end = $realtime;
      frames.push_back(cur);
      n_frames++;
      cur = null;
    end
  end

endmodule
