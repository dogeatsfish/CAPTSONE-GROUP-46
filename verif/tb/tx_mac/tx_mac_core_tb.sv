//==============================================================================
// tx_mac_core_tb
//
// Tests tx_mac_core, which turns an AXI-Stream payload into an Ethernet frame on RGMII.
//
// The bench captures the GMII byte stream inside the DUT and takes the frame apart.
// It also rebuilds the bytes from the RGMII DDR pins and compares them with the GMII ones.
// The frame is preamble (7 x 0x55), SFD (0xD5), destination, source, ethertype, payload,
// zero padding and FCS, followed by the inter-frame gap.
//
// Tests
//   T1  a long frame (the TX generator's size) has the right preamble, header, payload and length
//   T2  the FCS matches a recomputed CRC, and body plus FCS gives the 802.3 residue
//   T3  a short frame is zero padded to the minimum length and the FCS covers the pad
//   T4  the inter-frame gap is at least 12 byte times
//   T5  tx_er stays low, since the payload never runs dry
//   T6  the RGMII DDR pins carry both frames, the last one byte for byte as on GMII with no
//       error on TX_CTL
//   T7  a payload that runs dry mid-frame sends zero bytes with tx_er, the frame stays whole,
//       and TX_CTL shows the error on those bytes
//
// The forwarded clock is also checked to run while the MAC is idle.
//
// Clock is the 125 MHz GMII clock. The bench sends three frames and runs about 3 us.
//==============================================================================

`timescale 1ns/1ps

module tx_mac_core_tb;

  import ct_tb_pkg::*;

  // These mirror the DUT parameter defaults
  localparam logic [47:0] DST_MAC   = 48'h8C_51_09_20_8A_75;
  localparam logic [47:0] SRC_MAC   = 48'h00_0A_35_01_02_03;
  localparam logic [15:0] ETHERTYPE = 16'h0800;

  localparam int PRE_LEN   = 8;   // preamble and SFD
  localparam int L2_LEN    = 14;  // destination, source and ethertype
  localparam int MIN_FRAME = 60;  // shortest frame body, without the FCS
  localparam int FCS_LEN   = 4;
  localparam int IFG_LEN   = 12;  // byte times

  // Clock, reset and DUT
  logic gmii_tx_clk;
  logic rst_n;

  initial gmii_tx_clk = 1'b0;
  always #4 gmii_tx_clk = ~gmii_tx_clk;  // 125 MHz

  logic [7:0] s_axis_tdata;
  logic       s_axis_tvalid;
  logic       s_axis_tlast;
  logic       s_axis_tready;
  logic       rgmii_txc;
  logic [3:0] rgmii_txd;
  logic       rgmii_tx_ctl;

  tx_mac_core dut (
    .gmii_tx_clk   (gmii_tx_clk),
    .rst_n         (rst_n),
    .s_axis_tdata  (s_axis_tdata),
    .s_axis_tvalid (s_axis_tvalid),
    .s_axis_tlast  (s_axis_tlast),
    .s_axis_tready (s_axis_tready),
    .rgmii_txc     (rgmii_txc),
    .rgmii_txd     (rgmii_txd),
    .rgmii_tx_ctl  (rgmii_tx_ctl)
  );

  // The MAC ends at RGMII, so the frame is taken apart from the GMII stage inside the DUT
  wire [7:0] gmii_txd   = dut.gmii_txd;
  wire       gmii_tx_en = dut.gmii_tx_en;
  wire       gmii_tx_er = dut.gmii_tx_er;

  // CRC-32 reference, written again here and not shared with the DUT
  function automatic logic [31:0] crc32_byte(input logic [31:0] crc_in,
                                             input logic [7:0]  data);
    logic [31:0] c;
    c = crc_in ^ {24'h0, data};
    for (int i = 0; i < 8; i++) begin
      c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
    end
    return c;
  endfunction

  // GMII capture. Records each frame and the idle gap before it.
  logic [7:0] frame_buf [0:511];  // bytes of the latest frame
  int         frame_byte_count;   // bytes captured so far
  int         frame_len;          // length of the last complete frame
  int         frames_done;
  int         gap_count;          // idle cycles since the last frame
  int         last_gap;           // idle cycles before the latest frame
  logic       in_frame;
  logic       er_seen;            // tx_er was high during a frame
  logic       er_buf [0:511];     // tx_er of each byte of the latest frame

  always @(posedge gmii_tx_clk) begin
    if (!rst_n) begin
      frame_byte_count = 0;
      in_frame         = 1'b0;
      frames_done      = 0;
      gap_count        = 0;
      last_gap         = 0;
      frame_len        = 0;
      er_seen          = 1'b0;
    end else if (gmii_tx_en) begin
      if (!in_frame) begin
        frame_byte_count = 0;
        in_frame         = 1'b1;
        last_gap         = gap_count;
        gap_count        = 0;
      end
      frame_buf[frame_byte_count] = gmii_txd;
      er_buf[frame_byte_count]    = gmii_tx_er;
      frame_byte_count            = frame_byte_count + 1;
      if (gmii_tx_er) begin
        er_seen = 1'b1;
      end
    end else begin
      if (in_frame) begin
        in_frame    = 1'b0;
        frame_len   = frame_byte_count;
        frames_done = frames_done + 1;
      end
      gap_count = gap_count + 1;
    end
  end

  // Rising edges of the forwarded clock
  int txc_edges = 0;

  always @(posedge rgmii_txc) begin
    txc_edges++;
  end

  // RGMII DDR capture. Rebuilds each byte from the pins like the PHY, on the clock the MAC sends.
  // The period is 8 ns, so +1 ns falls in the high phase and +5 ns in the low one.
  logic [7:0] ddr_frame_buf [0:511];  // bytes of the latest DDR frame
  logic       ddr_error_buf [0:511];  // TX_ER of each byte of the latest DDR frame
  int         ddr_byte_count;
  int         ddr_frame_len;
  int         ddr_frames_done;
  logic       ddr_in_frame;

  always @(posedge rgmii_txc) begin
    logic [3:0] low_nibble, high_nibble;
    logic       ctl_rise, ctl_fall, ddr_en;
    logic [7:0] ddr_byte;

    // High phase, the low nibble and TX_EN
    #1;
    low_nibble = rgmii_txd;
    ctl_rise   = rgmii_tx_ctl;

    // Low phase, the high nibble and TX_EN ^ TX_ER
    #4;
    high_nibble = rgmii_txd;
    ctl_fall    = rgmii_tx_ctl;

    ddr_byte = {high_nibble, low_nibble};
    ddr_en   = ctl_rise;

    if (!rst_n) begin
      ddr_byte_count  = 0;
      ddr_in_frame    = 1'b0;
      ddr_frames_done = 0;
      ddr_frame_len   = 0;
    end else if (ddr_en) begin
      if (!ddr_in_frame) begin
        ddr_byte_count = 0;
        ddr_in_frame   = 1'b1;
      end
      ddr_frame_buf[ddr_byte_count] = ddr_byte;
      ddr_error_buf[ddr_byte_count] = ctl_rise && !ctl_fall;
      ddr_byte_count                = ddr_byte_count + 1;
    end else if (ddr_in_frame) begin
      ddr_in_frame    = 1'b0;
      ddr_frame_len   = ddr_byte_count;
      ddr_frames_done = ddr_frames_done + 1;
    end
  end

  // Payload driver. Holds tvalid and moves to the next byte when the DUT accepts one.
  logic [7:0] payload [0:255];

  task automatic send_payload(input int n);
    int i;
    i = 0;
    @(negedge gmii_tx_clk);
    while (i < n) begin
      s_axis_tdata  = payload[i];
      s_axis_tlast  = (i == n - 1);
      s_axis_tvalid = 1'b1;
      @(posedge gmii_tx_clk);
      if (s_axis_tready) begin
        i++;
      end
      @(negedge gmii_tx_clk);
    end
    s_axis_tvalid = 1'b0;
    s_axis_tlast  = 1'b0;
  endtask

  // Like send_payload, but tvalid drops for gap cycles before byte at (a mid-frame underrun)
  task automatic send_payload_gap(input int n, input int at, input int gap);
    int i;
    bit paused;
    i      = 0;
    paused = 1'b0;
    @(negedge gmii_tx_clk);
    while (i < n) begin
      if (i == at && !paused) begin
        paused        = 1'b1;
        s_axis_tvalid = 1'b0;
        s_axis_tlast  = 1'b0;
        repeat (gap) @(negedge gmii_tx_clk);
      end
      s_axis_tdata  = payload[i];
      s_axis_tlast  = (i == n - 1);
      s_axis_tvalid = 1'b1;
      @(posedge gmii_tx_clk);
      if (s_axis_tready) begin
        i++;
      end
      @(negedge gmii_tx_clk);
    end
    s_axis_tvalid = 1'b0;
    s_axis_tlast  = 1'b0;
  endtask

  // Frame check used by T1/T2 and T3/T4. Takes the captured frame apart field by field.
  task automatic verify_frame(input string label, input int payload_len);
    int          body_len, exp_len, bad;
    logic [31:0] crc, residue, fcs;

    body_len = (L2_LEN + payload_len < MIN_FRAME) ? MIN_FRAME : (L2_LEN + payload_len);
    exp_len  = PRE_LEN + body_len + FCS_LEN;

    check_int({label, " frame length"}, frame_len, exp_len);

    // Preamble and SFD
    bad = 0;
    for (int i = 0; i < 7; i++) begin
      if (frame_buf[i] !== 8'h55) begin
        bad++;
      end
    end
    check_int({label, " 7x preamble 0x55"}, bad, 0);
    check_int({label, " SFD 0xD5"}, int'(frame_buf[7]), 32'hD5);

    // Layer 2 header
    bad = 0;
    for (int i = 0; i < 6; i++) begin
      if (frame_buf[PRE_LEN + i] !== DST_MAC[47 - 8*i -: 8]) begin
        bad++;
      end
    end
    check_int({label, " dst MAC"}, bad, 0);

    bad = 0;
    for (int i = 0; i < 6; i++) begin
      if (frame_buf[PRE_LEN + 6 + i] !== SRC_MAC[47 - 8*i -: 8]) begin
        bad++;
      end
    end
    check_int({label, " src MAC"}, bad, 0);

    check_int({label, " ethertype hi"}, int'(frame_buf[PRE_LEN + 12]), int'(ETHERTYPE[15:8]));
    check_int({label, " ethertype lo"}, int'(frame_buf[PRE_LEN + 13]), int'(ETHERTYPE[7:0]));

    // Payload passes through unchanged
    bad = 0;
    for (int i = 0; i < payload_len; i++) begin
      if (frame_buf[PRE_LEN + L2_LEN + i] !== payload[i]) begin
        bad++;
      end
    end
    check_int({label, " payload passthrough"}, bad, 0);

    // Zero padding, only when the frame is shorter than the minimum
    if (L2_LEN + payload_len < MIN_FRAME) begin
      bad = 0;
      for (int i = L2_LEN + payload_len; i < MIN_FRAME; i++) begin
        if (frame_buf[PRE_LEN + i] !== 8'h00) begin
          bad++;
        end
      end
      check_int({label, " zero padding"}, bad, 0);
      check_int({label, " padded to 60 B body"}, body_len, MIN_FRAME);
    end

    // FCS recomputed over the body and compared byte by byte
    crc = 32'hFFFF_FFFF;
    for (int i = 0; i < body_len; i++) begin
      crc = crc32_byte(crc, frame_buf[PRE_LEN + i]);
    end
    fcs = ~crc;

    check_int({label, " FCS byte0"}, int'(frame_buf[PRE_LEN + body_len + 0]), int'(fcs[7:0]));
    check_int({label, " FCS byte1"}, int'(frame_buf[PRE_LEN + body_len + 1]), int'(fcs[15:8]));
    check_int({label, " FCS byte2"}, int'(frame_buf[PRE_LEN + body_len + 2]), int'(fcs[23:16]));
    check_int({label, " FCS byte3"}, int'(frame_buf[PRE_LEN + body_len + 3]), int'(fcs[31:24]));

    // Receiver check. A CRC over the body and the sent FCS must give the 802.3 residue.
    // It does not reuse the FCS byte order assumed above.
    residue = 32'hFFFF_FFFF;
    for (int i = 0; i < body_len + FCS_LEN; i++) begin
      residue = crc32_byte(residue, frame_buf[PRE_LEN + i]);
    end
    check_hex({label, " CRC residue (802.3)"}, 64'(residue), 64'hDEBB20E3);
  endtask

  // Test sequence
  initial begin
    s_axis_tdata  = '0;
    s_axis_tvalid = 1'b0;
    s_axis_tlast  = 1'b0;
    for (int i = 0; i < 256; i++) begin
      payload[i] = 8'(i * 3 + 1);  // spans all 8 bits, never 0 below 85
    end

    rst_n = 1'b0;
    repeat (8) @(posedge gmii_tx_clk);
    @(negedge gmii_tx_clk);
    rst_n = 1'b1;
    repeat (4) @(posedge gmii_tx_clk);

    check_int("idle: tx_en low", int'(gmii_tx_en), 0);

    // The PHY takes its transmit clock from the pin, so it runs while the MAC is idle too
    begin
      int edges_before;
      @(negedge gmii_tx_clk);
      edges_before = txc_edges;
      repeat (20) @(negedge gmii_tx_clk);
      check_int("idle: rgmii_txc rises once per clock", txc_edges - edges_before, 20);
    end

    // T1/T2. A 77 byte payload, the TX generator's size, is framed with no pad and a correct FCS
    $display("\n[T1/T2] 77-byte payload: framing, passthrough, FCS");
    send_payload(77);
    wait (frames_done == 1);
    repeat (20) @(posedge gmii_tx_clk);
    verify_frame("T1", 77);
    check_int("T1 no padding needed", frame_len, PRE_LEN + L2_LEN + 77 + FCS_LEN);

    // T3/T4. A 10 byte payload gives a 24 byte body, so it is padded up to 60 bytes
    $display("\n[T3/T4] 10-byte payload: minimum-frame zero padding");
    send_payload(10);
    wait (frames_done == 2);
    repeat (20) @(posedge gmii_tx_clk);
    verify_frame("T3", 10);
    check_int("T3 wire frame is 64 B", frame_len, PRE_LEN + MIN_FRAME + FCS_LEN);

    // T4. The gap between frame 1 and frame 2 is at least 12 byte times
    check_int("T4 inter-frame gap >= 12", (last_gap >= IFG_LEN) ? 1 : 0, 1);
    $display("       (observed gap = %0d byte times)", last_gap);

    // T5. tx_er stays low, since the payload never runs dry
    check_int("T5 tx_er never asserted", int'(er_seen), 0);

    // T6. The RGMII DDR pins carry both frames, and the last one matches GMII byte for byte
    $display("\n[T6] RGMII DDR output reassembles to the same frame");
    check_int("T6 DDR frame count", ddr_frames_done, 2);
    check_int("T6 DDR frame length matches GMII", ddr_frame_len, frame_len);
    begin
      int bad;
      bad = 0;
      for (int i = 0; i < frame_len; i++) begin
        if (ddr_frame_buf[i] !== frame_buf[i]) begin
          bad++;
        end
      end
      check_int("T6 DDR bytes match GMII bytes", bad, 0);
    end
    begin
      int errored;
      errored = 0;
      for (int unsigned byte_idx = 0; byte_idx < 32'(ddr_frame_len); byte_idx++) begin
        if (ddr_error_buf[byte_idx]) begin
          errored++;
        end
      end
      check_int("T6 TX_CTL shows no error on any byte", errored, 0);
    end

    // T7. The payload stops for 3 cycles after byte 20. Each missing byte goes out as 0x00 with
    // tx_er, the CRC covers those zeros, and the frame is as long as the data plus the gap.
    $display("\n[T7] 60-byte payload with a 3 cycle underrun after byte 20");
    send_payload_gap(60, 20, 3);
    wait (frames_done == 3);
    repeat (20) @(posedge gmii_tx_clk);

    begin
      int er_bytes;
      int er_in_gap;
      er_bytes  = 0;
      er_in_gap = 0;
      for (int i = 0; i < frame_len; i++) begin
        if (er_buf[i]) begin
          er_bytes++;
          if (i >= PRE_LEN + L2_LEN + 20 && i < PRE_LEN + L2_LEN + 23) begin
            er_in_gap++;
          end
        end
      end
      check_int("T7 tx_er on exactly 3 bytes", er_bytes, 3);
      check_int("T7 tx_er on the 3 gap bytes", er_in_gap, 3);
    end

    // The same 3 bytes carry the error at the pins
    begin
      int errored;
      int errored_in_gap;
      errored        = 0;
      errored_in_gap = 0;
      for (int unsigned byte_idx = 0; byte_idx < 32'(ddr_frame_len); byte_idx++) begin
        if (ddr_error_buf[byte_idx]) begin
          errored++;
          if (byte_idx >= PRE_LEN + L2_LEN + 20 && byte_idx < PRE_LEN + L2_LEN + 23) begin
            errored_in_gap++;
          end
        end
      end
      check_int("T7 TX_CTL error on exactly 3 bytes", errored, 3);
      check_int("T7 TX_CTL error on the 3 gap bytes", errored_in_gap, 3);
    end

    // The data after the gap moved up by 3, and the gap bytes are zero
    for (int i = 59; i >= 20; i--) begin
      payload[i+3] = payload[i];
    end
    for (int i = 20; i < 23; i++) begin
      payload[i] = 8'h00;
    end
    verify_frame("T7", 63);

    // T4b. Two frames with the second already waiting. The gap is the least the DUT leaves.
    $display("\n[T4b] Back-to-back frames: minimum inter-frame gap");
    send_payload(60);
    send_payload(60);
    wait (frames_done == 5);
    repeat (20) @(posedge gmii_tx_clk);
    check_int("T4b minimum inter-frame gap is 12 byte times", last_gap, IFG_LEN);

    // T8. A reset in the middle of a frame stops it at once, and the next frame is clean again
    $display("\n[T8] Reset asserted mid-frame, then a normal frame");
    s_axis_tdata  = 8'h55;
    s_axis_tlast  = 1'b0;
    s_axis_tvalid = 1'b1;
    wait (frame_byte_count > 30);
    @(negedge gmii_tx_clk);
    rst_n = 1'b0;
    #1;
    check_int("T8 tx_en low as soon as reset asserts", int'(gmii_tx_en), 0);
    check_int("T8 tx_er low as soon as reset asserts", int'(gmii_tx_er), 0);
    s_axis_tvalid = 1'b0;
    repeat (4) @(posedge gmii_tx_clk);
    @(negedge gmii_tx_clk);
    rst_n = 1'b1;
    repeat (4) @(posedge gmii_tx_clk);
    check_int("T8 idle after reset", int'(gmii_tx_en), 0);
    for (int i = 0; i < 256; i++) begin
      payload[i] = 8'(i * 3 + 1);
    end
    send_payload(60);
    wait (frames_done == 1);
    repeat (20) @(posedge gmii_tx_clk);
    verify_frame("T8", 60);

    // Summary

    $display("\n==================================================");
    $display("  tx_mac_core_tb : %0d checks, %0d failures", checks, errors);
    $display("==================================================");
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
      $finish;
    end else begin
      $display("  RESULT: TESTBENCH FAILED");
      $fatal(1, "%0d check(s) failed", errors);
    end
  end

  // Watchdog
  initial begin
    #500000;
    $display("  [FAIL] watchdog timeout");
    $fatal(1, "watchdog timeout");
  end

endmodule
