//==============================================================================
// clk_rst_gen_sva
//
// Checks that clk_rst_gen releases its resets in order and on a clock edge.
// It is bound to every clk_rst_gen.
//
// The domain resets assert asynchronously, so the checks are immediate
// assertions on the reset edges, not clocked properties.
//   a_phy_after_core  phy_rst_n releases only while core_rst_n is released and core_ready is high.
//   a_core_rel_sync   core_rst_n releases only on a core_clk rising edge.
//   a_phy_rel_sync    phy_rst_n releases only on an rgmii_rx_clk rising edge.
//
// "On a rising edge" means in the same time step as the latest posedge of that
// clock, because the release is a non-blocking update of the output flop.
// See cdc_fifo_sva.sv for the [SVA-FAIL] and [SVA-COVER] conventions.
//==============================================================================

module clk_rst_gen_sva (
  input logic core_clk,
  input logic rgmii_rx_clk,
  input logic core_rst_n,
  input logic core_ready,
  input logic phy_rst_n
);

  realtime t_core_edge = -1.0;  // time of the last core_clk edge
  realtime t_rx_edge   = -1.0;  // time of the last rgmii_rx_clk edge

  always @(posedge core_clk) begin
    t_core_edge = $realtime;
  end

  always @(posedge rgmii_rx_clk) begin
    t_rx_edge = $realtime;
  end

  int unsigned c_core_release = 0;  // cover, core_rst_n releases
  int unsigned c_phy_release  = 0;  // cover, phy_rst_n releases

  always @(posedge core_rst_n) begin
    c_core_release++;
    a_core_rel_sync: assert ($realtime == t_core_edge)
      else $error("[SVA-FAIL] clk_rst_gen.a_core_rel_sync: core_rst_n released off a core_clk edge");
  end

  always @(posedge phy_rst_n) begin
    c_phy_release++;
    a_phy_rel_sync: assert ($realtime == t_rx_edge)
      else $error("[SVA-FAIL] clk_rst_gen.a_phy_rel_sync: phy_rst_n released off an rgmii_rx_clk edge");
    a_phy_after_core: assert (core_rst_n === 1'b1 && core_ready === 1'b1)
      else $error("[SVA-FAIL] clk_rst_gen.a_phy_after_core: phy_rst_n released before the core was up and ready");
  end

  final begin
    $display("[SVA-COVER] %m c_core_release %0d", c_core_release);
    $display("[SVA-COVER] %m c_phy_release %0d", c_phy_release);
  end

endmodule

bind clk_rst_gen clk_rst_gen_sva u_sva (.*);
