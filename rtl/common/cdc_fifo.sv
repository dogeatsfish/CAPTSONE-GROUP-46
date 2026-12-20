//==============================================================================
// cdc_fifo
//
// Asynchronous FIFO with a write clock and a read clock that need not be related.
//
// Gray pointer design (Cummings, SNUG 2002). Reading is first word fall through. When
// rd_empty is low, rd_data shows the next word and rd_en moves to the one after.
// wr_almost_full shows fewer than ALMOST_FULL_THRESH free entries, and is off when that is 0.
//
// The logic relies on three rules.
//   A pointer has one extra top bit, which tells full (wrapped) from empty (same place).
//   A pointer crosses domains only in Gray code (one bit per step), so a sample is the old or
//   new value. A stale pointer looks fuller or emptier, never the reverse.
//   A flag is registered, because the pointer step depends on it and a combinational flag
//   would make a loop.
//
// Names. wbin and rbin are the binary pointers that address the memory. wgray and rgray
// cross through two flop stages (wq1_rgray, wq2_rgray, rq1_wgray, rq2_wgray). The timing
// constraints find these and mem by name, so they stay. Memory is LUTRAM (combinational read).
//
// Clock is wr_clk for the write side and rd_clk for the read side. After a write to an empty
// FIFO, rd_empty falls on the third rd_clk edge, or the fourth if the first stage misses the
// change. wr_full and rd_empty come out of reset as 0 and 1.
// See TODO.md, "250 MHz and leaner CDC FIFOs".
//==============================================================================

module cdc_fifo #(
  parameter int DATA_W             = 9,  // payload width
  parameter int ADDR_W             = 5,  // depth is 2**ADDR_W
  parameter int ALMOST_FULL_THRESH = 0   // free entries below this raise wr_almost_full
)(
  // Write side
  input  logic              wr_clk,
  input  logic              wr_rst_n,
  input  logic              wr_en,
  input  logic [DATA_W-1:0] wr_data,
  output logic              wr_full,
  output logic              wr_almost_full,

  // Read side
  input  logic              rd_clk,
  input  logic              rd_rst_n,
  input  logic              rd_en,
  output logic [DATA_W-1:0] rd_data,
  output logic              rd_empty
);

  localparam int DEPTH = 1 << ADDR_W;  // entries

  logic [DATA_W-1:0] mem [DEPTH];  // one write port on wr_clk, one combinational read port

  // Write pointer, in binary and in Gray code, and the values they load next
  logic [ADDR_W:0] wbin;
  logic [ADDR_W:0] wgray;
  logic [ADDR_W:0] wbin_d;
  logic [ADDR_W:0] wgray_d;

  // Read pointer, in binary and in Gray code, and the values they load next
  logic [ADDR_W:0] rbin;
  logic [ADDR_W:0] rgray;
  logic [ADDR_W:0] rbin_d;
  logic [ADDR_W:0] rgray_d;

  // Read pointer seen by the write side, two flops so a metastable sample settles
  logic [ADDR_W:0] wq1_rgray;  // first stage
  logic [ADDR_W:0] wq2_rgray;  // second stage

  // Write pointer seen by the read side, two flops so a metastable sample settles
  logic [ADDR_W:0] rq1_wgray;  // first stage
  logic [ADDR_W:0] rq2_wgray;  // second stage

  // Write side. The pointer steps on each accepted write.
  assign wbin_d  = wbin + {{ADDR_W{1'b0}}, (wr_en & ~wr_full)};
  assign wgray_d = (wbin_d >> 1) ^ wbin_d;  // binary to Gray

  always_ff @(posedge wr_clk or negedge wr_rst_n) begin
    if (!wr_rst_n) begin
      wbin  <= '0;
      wgray <= '0;
    end else begin
      wbin  <= wbin_d;
      wgray <= wgray_d;
    end
  end

  always_ff @(posedge wr_clk) begin
    if (wr_en && !wr_full) begin
      mem[wbin[ADDR_W-1:0]] <= wr_data;
    end
  end

  // Read pointer into the write side
  always_ff @(posedge wr_clk or negedge wr_rst_n) begin
    if (!wr_rst_n) begin
      wq1_rgray <= '0;
      wq2_rgray <= '0;
    end else begin
      wq1_rgray <= rgray;
      wq2_rgray <= wq1_rgray;
    end
  end

  // Full when the pointers match except the wrap bit. In Gray code the top two bits are inverted.
  logic wr_full_d;
  assign wr_full_d = (wgray_d == {~wq2_rgray[ADDR_W:ADDR_W-1], wq2_rgray[ADDR_W-2:0]});

  always_ff @(posedge wr_clk or negedge wr_rst_n) begin
    if (!wr_rst_n) begin
      wr_full <= 1'b0;
    end else begin
      wr_full <= wr_full_d;
    end
  end

  // Almost full. The read pointer, turned back to binary, is up to two cycles old, so the
  // used count is high and the flag rises early, which is safe.
  function automatic logic [ADDR_W:0] gray2bin(input logic [ADDR_W:0] g);
    logic [ADDR_W:0] b;
    b[ADDR_W] = g[ADDR_W];
    for (int bit_idx = ADDR_W - 1; bit_idx >= 0; bit_idx--) begin
      b[bit_idx] = b[bit_idx+1] ^ g[bit_idx];
    end
    return b;
  endfunction

  logic [ADDR_W:0] wr_occupancy;  // used entries, 0 to DEPTH, the subtraction wraps safely
  assign wr_occupancy = wbin - gray2bin(wq2_rgray);

  always_ff @(posedge wr_clk or negedge wr_rst_n) begin
    if (!wr_rst_n) begin
      wr_almost_full <= 1'b0;
    end else begin
      wr_almost_full <= (wr_occupancy > (ADDR_W+1)'(DEPTH - ALMOST_FULL_THRESH));
    end
  end

  // Read side. The pointer steps on each accepted read.
  assign rbin_d  = rbin + {{ADDR_W{1'b0}}, (rd_en & ~rd_empty)};
  assign rgray_d = (rbin_d >> 1) ^ rbin_d;  // binary to Gray

  always_ff @(posedge rd_clk or negedge rd_rst_n) begin
    if (!rd_rst_n) begin
      rbin  <= '0;
      rgray <= '0;
    end else begin
      rbin  <= rbin_d;
      rgray <= rgray_d;
    end
  end

  // Write pointer into the read side
  always_ff @(posedge rd_clk or negedge rd_rst_n) begin
    if (!rd_rst_n) begin
      rq1_wgray <= '0;
      rq2_wgray <= '0;
    end else begin
      rq1_wgray <= wgray;
      rq2_wgray <= rq1_wgray;
    end
  end

  // Empty when the read pointer has caught the write pointer.
  // Reset sets it so the reader never sees a word before the first write.
  logic rd_empty_d;
  assign rd_empty_d = (rgray_d == rq2_wgray);

  always_ff @(posedge rd_clk or negedge rd_rst_n) begin
    if (!rd_rst_n) begin
      rd_empty <= 1'b1;
    end else begin
      rd_empty <= rd_empty_d;
    end
  end

  // Outputs
  assign rd_data = mem[rbin[ADDR_W-1:0]];

endmodule
