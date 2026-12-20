//==============================================================================
// timestamp_counter
//
// Free-running counter that is the one time base for latency measurement.
//
// The design has one instance, at the top level. The parser stamps each book
// update with it, and the TX generator subtracts that stamp on egress to get the
// latency. A second counter would have no common time origin, so the difference
// would mean nothing.
//
// The logic relies on one rule.
//   The subtraction is plain unsigned, so one wrap between stamp and read still
//   gives the right delta. Only a latency longer than the whole range aliases.
//
// The counter adds 1 every clock cycle and wraps silently. At the default WIDTH
// and 225 MHz the range is about 291 us, and latency is budgeted far below that.
// The sticky wrapped flag sets at the first wrap, one range after reset, and does
// not depend on latency.
//
// Clock is clk, reset is asynchronous. timestamp_now is a register output.
// See TODO.md, "Latency trailer is ignored".
//==============================================================================

module timestamp_counter #(
  parameter int WIDTH = 16
)(
  input  logic             clk,
  input  logic             rst_n,

  output logic [WIDTH-1:0] timestamp_now,  // counts up every cycle
  output logic             wrapped         // sticky, set at the first wrap
);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      timestamp_now <= '0;
      wrapped       <= 1'b0;
    end else begin
      timestamp_now <= timestamp_now + 1'b1;

      // A wrap is the all-ones to zero step
      if (&timestamp_now) begin
        wrapped <= 1'b1;
      end
    end
  end

endmodule
