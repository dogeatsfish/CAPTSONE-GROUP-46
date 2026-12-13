//==============================================================================
// axis_cdc_fifo
//
// AXI-Stream wrapper around cdc_fifo that moves a stream between two clocks.
//
// One module serves both crossings, each with its own clocks and parameters. The
// RX FIFO goes from the 125 MHz RGMII clock to the 225 MHz core clock. The TX FIFO
// goes the other way. tlast is stored with tdata so packet framing survives.
//
// The RX MAC cannot be held back, so on the RX side s_axis_tready must never go
// low. There the read clock is faster than the write clock, so the depth only has
// to absorb start-up skew.
//
// Clock is s_axis_aclk for the write (slave) side, s_axis_almost_full included,
// and m_axis_aclk for the read (master) side. Latency is that of cdc_fifo.
// See TODO.md, "250 MHz and leaner CDC FIFOs".
//==============================================================================

module axis_cdc_fifo #(
  parameter int DATA_W             = 8,  // tdata width
  parameter int ADDR_W             = 5,  // depth is 2**ADDR_W entries
  parameter int ALMOST_FULL_THRESH = 0   // free beats below this raise s_axis_almost_full
)(
  // Write side (slave)
  input  logic              s_axis_aclk,
  input  logic              s_axis_aresetn,
  input  logic [DATA_W-1:0] s_axis_tdata,
  input  logic              s_axis_tvalid,
  input  logic              s_axis_tlast,
  output logic              s_axis_tready,
  output logic              s_axis_almost_full,  // free beats below the threshold, never high if 0

  // Read side (master)
  input  logic              m_axis_aclk,
  input  logic              m_axis_aresetn,
  output logic [DATA_W-1:0] m_axis_tdata,
  output logic              m_axis_tvalid,
  output logic              m_axis_tlast,
  input  logic              m_axis_tready
);

  logic            full;
  logic            empty;
  logic [DATA_W:0] wr_word;  // tlast and tdata
  logic [DATA_W:0] rd_word;  // tlast and tdata

  assign wr_word       = {s_axis_tlast, s_axis_tdata};
  assign s_axis_tready = ~full;
  assign m_axis_tvalid = ~empty;

  assign {m_axis_tlast, m_axis_tdata} = rd_word;

  cdc_fifo #(
    .DATA_W             (DATA_W + 1),  // one more bit carries tlast
    .ADDR_W             (ADDR_W),
    .ALMOST_FULL_THRESH (ALMOST_FULL_THRESH)
  ) u_fifo (
    .wr_clk         (s_axis_aclk),
    .wr_rst_n       (s_axis_aresetn),
    .wr_en          (s_axis_tvalid & ~full),
    .wr_data        (wr_word),
    .wr_full        (full),
    .wr_almost_full (s_axis_almost_full),

    .rd_clk         (m_axis_aclk),
    .rd_rst_n       (m_axis_aresetn),
    .rd_en          (m_axis_tready & ~empty),
    .rd_data        (rd_word),
    .rd_empty       (empty)
  );

endmodule
