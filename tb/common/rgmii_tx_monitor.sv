//==============================================================================
// rgmii_tx_monitor  -  captures every frame leaving the RGMII TX pins
//
// RGMII is DDR: the low nibble is on the bus while the clock is high, the high
// nibble while it is low, and the bus changes on both edges. There is no quiet
// edge to sample on, so this samples 2 ns into each phase (mid-phase at
// 125 MHz). `clk` is the clock the DUT's TX path runs on (rgmii_rx_clk in the
// system benches).
//
// Each frame (preamble and SFD included, as the pins carry it) is pushed into
// `frames` when TX_CTL drops. The test process pops and checks them, so this
// module only ever writes. `n_frames` counts every frame seen.
//==============================================================================

`timescale 1ns/1ps

module rgmii_tx_monitor
  import ct_tb_pkg::*;
(
  input logic       clk,
  input logic [3:0] txd,
  input logic       tx_ctl
);

  egress_frame frames[$];
  int          n_frames = 0;

  logic [3:0]  lo;
  logic        en;
  egress_frame cur;

  initial begin
    lo  = 4'h0;
    en  = 1'b0;
    cur = null;
  end

  always @(posedge clk) begin
    #2;                                 // mid high phase -> low nibble
    lo = txd;
    en = tx_ctl;
  end

  always @(negedge clk) begin
    #2;                                 // mid low phase -> high nibble
    if (en) begin
      if (cur == null) cur = new();
      cur.b.push_back({txd, lo});
    end else if (cur != null) begin
      cur.t_end = $realtime;
      frames.push_back(cur);
      n_frames++;
      cur = null;
    end
  end

endmodule
