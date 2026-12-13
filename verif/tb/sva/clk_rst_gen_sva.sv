//==============================================================================
// clk_rst_gen_sva  -  reset-ordering checks for clk_rst_gen (bound)
//
// The domain resets are asserted asynchronously, so these are immediate
// assertions on the reset edges rather than clocked properties.
//
//   a_phy_after_core  phy_rst_n only releases while core_rst_n is released
//   a_core_rel_sync   core_rst_n releases only on a core_clk rising edge
//   a_phy_rel_sync    phy_rst_n releases only on an rgmii_rx_clk rising edge
//
// "On a rising edge" means in the same simulation time step as the most
// recent posedge of that clock (the release is a nonblocking update of the
// output flop on that edge).
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] / [SVA-COVER] conventions.
//==============================================================================
module clk_rst_gen_sva (
  input logic core_clk,
  input logic rgmii_rx_clk,
  input logic core_rst_n,
  input logic phy_rst_n
);

  realtime t_core_edge = -1.0, t_rx_edge = -1.0;
  always @(posedge core_clk)     t_core_edge = $realtime;
  always @(posedge rgmii_rx_clk) t_rx_edge   = $realtime;

  int unsigned c_core_release = 0, c_phy_release = 0;

  always @(posedge core_rst_n) begin
    c_core_release++;
    a_core_rel_sync: assert ($realtime == t_core_edge)
      else $error("[SVA-FAIL] clk_rst_gen.a_core_rel_sync: core_rst_n released off a core_clk edge");
  end

  always @(posedge phy_rst_n) begin
    c_phy_release++;
    a_phy_rel_sync: assert ($realtime == t_rx_edge)
      else $error("[SVA-FAIL] clk_rst_gen.a_phy_rel_sync: phy_rst_n released off an rgmii_rx_clk edge");
    a_phy_after_core: assert (core_rst_n === 1'b1)
      else $error("[SVA-FAIL] clk_rst_gen.a_phy_after_core: phy_rst_n released while core_rst_n is low");
  end

  final begin
    $display("[SVA-COVER] %m c_core_release %0d", c_core_release);
    $display("[SVA-COVER] %m c_phy_release %0d", c_phy_release);
  end

endmodule

bind clk_rst_gen clk_rst_gen_sva u_sva (.*);
