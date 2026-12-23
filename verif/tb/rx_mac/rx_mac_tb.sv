//==============================================================================
// tb_rx_mac_core
//
// Tests rx_mac_core, the RGMII receiver that streams the payload of each frame.
//
// The bench drives frames onto the RGMII pins and a recorder watches the AXI-Stream
// output. After each frame it compares the streamed bytes with the payload that was
// sent, and checks the tlast and tuser beats. Frames the MAC must drop are checked
// for no output at all.
//
// Tests
//   T1-T4    valid frame, corrupt FCS, extended preamble, two good frames in a row
//   T5-T6    RXER while RXDV is low is not an error, RXER on a payload or header byte
//   T7-T8    runt and non-IPv4 frames are dropped
//   T9-T10   two good frames at the minimum gap, reset in the middle of a frame
//   T11-T12  frames cut inside the strip window are dropped, the shortest frames (18 to 22 bytes)
//   T13-T15  RXER on a preamble byte or the SFD is ignored, RXER inside a dropped frame gives
//            no output, the error flag clears before the next good frame
//   T16-T17  EtherType with one byte wrong is dropped, preamble pattern with RXDV low is ignored
//   T18      a wrong SFD after a full preamble gives no frame, and the MAC recovers
//   T19-T20  a CRC register wrong in any one bit, or any one flipped data bit, ends the frame bad
//   T21      a reset at any point while the payload streams, then a good frame
//   T22      a reset released in the middle of a frame streams nothing of it
//
// Clock is the 125 MHz RGMII RX clock. The bench ends by itself after about 130 us, and a
// watchdog stops it at 2 ms.
// See setup/README.md, "Ethernet pin timing".
//==============================================================================

`timescale 1ns / 1ps

module tb_rx_mac_core();
  import ct_tb_pkg::*;

  // Clock and reset
  logic       rgmii_rx_clk;
  logic       rgmii_rst_n;

  // RGMII pins driven by the bench
  logic [3:0] rgmii_rxd;
  logic       rgmii_rx_ctl;

  // AXI-Stream output of the DUT
  logic [7:0] m_axis_tdata;
  logic       m_axis_tvalid;
  logic       m_axis_tlast;
  logic       m_axis_tuser;

  // 125 MHz clock, toggles every 4 ns
  initial begin
    rgmii_rx_clk = 0;
    forever begin
      #4 rgmii_rx_clk = ~rgmii_rx_clk;
    end
  end

  // Device under test
  rx_mac_core dut (
    .rgmii_rx_clk_io (rgmii_rx_clk),  // only used by the IDDRs under SYNTHESIS
    .rgmii_rx_clk    (rgmii_rx_clk),
    .rgmii_rst_n     (rgmii_rst_n),
    .rgmii_rxd       (rgmii_rxd),
    .rgmii_rx_ctl    (rgmii_rx_ctl),
    .m_axis_tdata    (m_axis_tdata),
    .m_axis_tvalid   (m_axis_tvalid),
    .m_axis_tlast    (m_axis_tlast),
    .m_axis_tuser    (m_axis_tuser)
  );

  // Recorder of the streamed bytes. Checking the bytes catches an off-by-one in
  // stripping the header or the FCS, which a $display monitor would not.
  logic [7:0] rx_buf [0:255];  // bytes the DUT streamed up
  int         rx_idx;          // how many since arming

  // Recorder state. tuser only matters on the tlast beat, so it is counted on and off that beat.
  int         tlast_count;       // tlast beats seen
  int         tuser_last_count;  // tlast beats that carried tuser = 1 (bad frames)
  int         tuser_off_count;   // beats with tuser = 1 that were not the tlast beat
  int         tuser_first;       // tuser on the first tlast beat since arming
  int         cycle_count;       // clock cycles seen
  int         tlast_idx;         // rx_idx after the byte that carried tlast

  initial begin
    rx_idx           = 0;
    tlast_count      = 0;
    tuser_last_count = 0;
    tuser_off_count  = 0;
    tuser_first      = -1;
    cycle_count      = 0;
    tlast_idx        = -1;
  end

  // Zero the recorder at the start of a scenario
  task automatic arm_recorder();
    rx_idx           = 0;
    tlast_count      = 0;
    tuser_last_count = 0;
    tuser_off_count  = 0;
    tuser_first      = -1;
    tlast_idx        = -1;
  endtask

  // Samples the DUT output on the falling edge, when it has settled, since the rising edge
  // would race the flops that update it. The test process compares after each frame.
  always @(negedge rgmii_rx_clk) begin
    cycle_count++;
    if (m_axis_tuser && !(m_axis_tvalid && m_axis_tlast)) begin
      tuser_off_count++;
    end
    if (m_axis_tvalid) begin
      if (rx_idx < 256) begin
        rx_buf[rx_idx] = m_axis_tdata;
      end
      rx_idx++;
      if (m_axis_tlast) begin
        tlast_count++;
        tlast_idx = rx_idx;
        if (m_axis_tuser) begin
          tuser_last_count++;
        end
        if (tlast_count == 1) begin
          tuser_first = int'(m_axis_tuser);
        end
      end
    end
  end

  // Drives one byte over the RGMII DDR pins. Each nibble changes in the middle of its half
  // period, since a change on the edge would race the capture flops and misalign the nibbles.
  task automatic send_byte(input logic [7:0] data, input logic err = 0);
    // Low nibble, sampled by the DUT on the rising edge
    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rxd    = data[3:0];
    rgmii_rx_ctl = 1'b1;

    // High nibble, sampled on the falling edge
    @(posedge rgmii_rx_clk);
    #2;
    rgmii_rxd    = data[7:4];
    rgmii_rx_ctl = 1'b1 ^ err;  // RXER rides on the falling edge as RXDV ^ RXER
  endtask

  // Drives one byte time with explicit RXDV and RXER, with the pin timing of send_byte.
  // RXDV = 0 with RXER = 1 is carrier extension or false carrier, not a frame error.
  task automatic send_raw(input logic [7:0] data, input logic dv, input logic er);
    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rxd    = data[3:0];
    rgmii_rx_ctl = dv;
    @(posedge rgmii_rx_clk);
    #2;
    rgmii_rxd    = data[7:4];
    rgmii_rx_ctl = dv ^ er;
  endtask

  // Drives idle byte times with RXDV low, optionally with RXER and a data pattern
  task automatic send_idle(input int n, input logic er = 0, input logic [7:0] data = 8'h00);
    repeat (n) begin
      send_raw(data, 1'b0, er);
    end
  endtask

  // IEEE 802.3 CRC-32 over a byte array, returned as the FCS whose LSB goes out first.
  // The input is signed, so the mask to 8 bits keeps the XOR the same on every simulator.
  function automatic logic [31:0] calc_fcs(input byte data[]);
    logic [31:0] c;
    c = 32'hFFFFFFFF;
    for (int i = 0; i < data.size(); i++) begin
      c = c ^ {24'h0, (data[i] & 8'hFF)};
      for (int j = 0; j < 8; j++) begin
        if (c[0]) begin
          c = (c >> 1) ^ 32'hEDB88320;
        end else begin
          c = (c >> 1);
        end
      end
    end
    return ~c;
  endfunction

  // Drives one frame, the preamble, SFD, 14 byte header, payload and FCS, and no idle after it.
  // It leaves the recorder alone, so callers can chain frames with an exact gap.
  task automatic tx_frame(
    input byte         payload[],
    input logic [15:0] ethertype       = 16'h0800,  // header bytes 12 and 13
    input bit          corrupt_crc     = 0,         // invert the FCS
    input int          preamble_length = 7,         // 0x55 bytes before the SFD
    input int          rxer_byte       = -1,        // header or payload byte sent with RXER, -1 for none
    input int          trunc_bytes     = -1,        // header and payload bytes sent with no FCS, -1 for all
    input int          rxer_pre        = -1,        // preamble or SFD byte sent with RXER, -1 for none
    input logic [7:0]  sfd             = 8'hD5,     // the byte sent after the preamble
    input logic [31:0] fcs_flip        = '0,        // XORed onto the FCS
    input int          data_flip       = -1         // data bit flipped after the FCS, -1 for none
  );
    byte         frame_data[];
    int          frame_len;
    int          send_count;  // header and payload bytes actually sent
    logic [31:0] fcs;

    frame_len  = 14 + payload.size();
    frame_data = new[frame_len];

    // Dummy MAC header
    for (int i = 0; i < 6; i++) begin
      frame_data[i] = 8'hAA;  // destination MAC
    end
    for (int i = 6; i < 12; i++) begin
      frame_data[i] = 8'hBB;  // source MAC
    end
    frame_data[12] = ethertype[15:8];
    frame_data[13] = ethertype[7:0];

    // Payload
    for (int i = 0; i < payload.size(); i++) begin
      frame_data[14 + i] = payload[i];
    end

    // FCS over header and payload, inverted when an error is requested
    fcs = calc_fcs(frame_data);
    if (corrupt_crc) begin
      fcs = ~fcs;
    end
    fcs = fcs ^ fcs_flip;

    // Bit k is bit k%8 of byte k/8
    if (data_flip >= 0) begin
      frame_data[data_flip / 8] = frame_data[data_flip / 8] ^ byte'(8'h01 << (data_flip % 8));
    end

    send_count = (trunc_bytes >= 0 && trunc_bytes < frame_len) ? trunc_bytes : frame_len;

    // Preamble
    for (int i = 0; i < preamble_length; i++) begin
      send_byte(8'h55, (i == rxer_pre));
    end

    // Start frame delimiter
    send_byte(sfd, (rxer_pre == preamble_length));

    // Header and payload
    for (int i = 0; i < send_count; i++) begin
      send_byte(frame_data[i], (i == rxer_byte));
    end

    // FCS, LSB first, only when the frame is not cut
    if (send_count == frame_len) begin
      send_byte(fcs[7:0]);
      send_byte(fcs[15:8]);
      send_byte(fcs[23:16]);
      send_byte(fcs[31:24]);
    end
  endtask

  // The FCS change that leaves the CRC register wrong in one bit only. The register after the
  // four FCS bytes is 32 shifts of the register XOR the FCS, so this runs those shifts backwards.
  function automatic logic [31:0] fcs_flip_for(input int unsigned residue_bit);
    logic [31:0] c;
    logic        top;
    c = 32'd1 << residue_bit;
    for (int unsigned step = 0; step < 32; step++) begin
      top = c[31];
      c   = top ? (c ^ 32'hEDB88320) : c;
      c   = {c[30:0], top};
    end
    return c;
  endfunction

  // 32 forward shifts of the reflected CRC register, with no data
  function automatic logic [31:0] crc_shift32(input logic [31:0] value);
    logic [31:0] c;
    c = value;
    for (int unsigned step = 0; step < 32; step++) begin
      c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
    end
    return c;
  endfunction

  int frame_num = 0;  // frames sent through send_frame

  // Sends a frame, lets the pipeline drain, and checks what the DUT streamed
  task automatic send_frame(
    input byte         payload[],
    input bit          corrupt_crc     = 0,
    input int          preamble_length = 7,
    input logic [15:0] ethertype       = 16'h0800,
    input int          rxer_byte       = -1,
    input int          rxer_pre        = -1
  );
    int mismatches;  // streamed bytes that differ from the payload
    bit expect_err;  // the frame is bad, so tuser must be 1 on its tlast

    expect_err = corrupt_crc || (rxer_byte >= 0);  // RXER on a preamble or SFD byte is ignored

    frame_num++;
    arm_recorder();

    $display("\n[%0t ns] --- Starting Frame Transmission ---", $time);
    tx_frame(payload, ethertype, corrupt_crc, preamble_length, rxer_byte, -1, rxer_pre);

    // Back to idle, then let the DDR stage and the window flush
    send_idle(12);
    repeat (4) @(posedge rgmii_rx_clk);

    mismatches = 0;
    for (int i = 0; i < payload.size() && i < rx_idx; i++) begin
      if (rx_buf[i] !== payload[i]) begin
        mismatches++;
      end
    end

    check_int($sformatf("F%0d payload byte count", frame_num), rx_idx, payload.size());
    check_int($sformatf("F%0d payload contents", frame_num), mismatches, 0);
    check_int($sformatf("F%0d tlast asserted exactly once", frame_num), tlast_count, 1);
    check_int($sformatf("F%0d tlast on the last payload byte", frame_num), tlast_idx, payload.size());
    check_int($sformatf("F%0d tuser on tlast beat", frame_num), tuser_first, int'(expect_err));
    check_int($sformatf("F%0d tuser never off the tlast beat", frame_num), tuser_off_count, 0);
  endtask

  // Sends a frame that the DUT must swallow completely
  task automatic send_expect_nothing(
    input string       name,
    input byte         payload[],
    input logic [15:0] ethertype   = 16'h0800,
    input bit          corrupt_crc = 0,
    input int          trunc_bytes = -1,
    input int          rxer_byte   = -1,
    input logic [7:0]  sfd         = 8'hD5
  );
    arm_recorder();
    $display("\n[%0t ns] --- %s ---", $time, name);
    tx_frame(payload, ethertype, corrupt_crc, 7, rxer_byte, trunc_bytes, -1, sfd);
    send_idle(12);
    repeat (4) @(posedge rgmii_rx_clk);
    check_int({name, ": no tvalid"}, rx_idx, 0);
    check_int({name, ": no tlast"}, tlast_count, 0);
    check_int({name, ": no tuser"}, tuser_last_count + tuser_off_count, 0);
  endtask

  // Payloads of the tests
  byte payload_1[] = '{8'hDE, 8'hAD, 8'hBE, 8'hEF, 8'h11, 8'h22, 8'h33, 8'h44};
  byte payload_2[] = '{8'hC0, 8'hFF, 8'hEE, 8'h00, 8'hFF};
  byte payload_3[] = '{8'h01, 8'h02, 8'h03, 8'h04, 8'h05, 8'h06, 8'h07, 8'h08, 8'h09, 8'h0A};
  byte payload_big[];  // ARP or IPv6 sized, sent with a foreign EtherType

  int payload_mismatches;  // bytes that differ in a test that sends two frames

  initial begin
    payload_big = new[46];
    for (int i = 0; i < 46; i++) begin
      payload_big[i] = 8'(i * 7 + 3);
    end

    // Initial pin values
    rgmii_rst_n  = 0;
    rgmii_rxd    = 0;
    rgmii_rx_ctl = 0;

    // Hard reset
    repeat (5) @(posedge rgmii_rx_clk);
    rgmii_rst_n = 1;
    repeat (5) @(posedge rgmii_rx_clk);

    $display("=================================================");
    $display("Starting RX MAC Edge-Case Testbench");
    $display("=================================================");

    // T1. A standard valid frame
    $display("\n---> Test 1: Standard Valid Frame");
    send_frame(payload_1, 0, 7);

    // T2. A frame with a corrupt FCS ends with tuser = 1
    $display("\n---> Test 2: Frame with Corrupt FCS");
    send_frame(payload_2, 1, 7);

    // T3. An extended preamble, as some PHYs send
    $display("\n---> Test 3: Extended Preamble (12 bytes instead of 7)");
    send_frame(payload_3, 0, 12);

    // T4. Two good frames in a row
    $display("\n---> Test 4: Two good frames in a row");
    send_frame(payload_1, 0, 7);
    send_frame(payload_2, 0, 7);  // the payload of T2, now with a good FCS

    // T5. RXER while RXDV is low is not an error and gives no output
    $display("\n---> Test 5 (T-a): RXER during idle");
    arm_recorder();
    send_idle(6, 1, 8'h0F);  // carrier extension
    send_idle(3, 1, 8'h0E);  // false carrier
    send_idle(3, 1, 8'h00);
    send_idle(4);
    repeat (4) @(posedge rgmii_rx_clk);
    check_int("T-a idle RXER: no tuser", tuser_last_count + tuser_off_count, 0);
    check_int("T-a idle RXER: no tvalid", rx_idx, 0);
    check_int("T-a idle RXER: no tlast", tlast_count, 0);
    send_frame(payload_1, 0, 7);  // the MAC is still healthy

    // T6. RXER on one payload byte makes a good frame bad, and so does RXER in the header
    $display("\n---> Test 6 (T-b): RXER mid-payload");
    send_frame(payload_3, 0, 7, 16'h0800, 14 + 3);
    $display("\n---> Test 6b: RXER inside the L2 header");
    send_frame(payload_1, 0, 7, 16'h0800, 5);

    // T7. A runt frame is dropped, then the next good frame is received
    $display("\n---> Test 7 (T-c): Runt frame (10 header bytes)");
    send_expect_nothing("T-c runt(10)", payload_3, 16'h0800, 0, 10);
    send_expect_nothing("T-c runt(18)", payload_3, 16'h0800, 0, 18);  // ends while the window fills
    send_frame(payload_2, 0, 7);

    // T8. Non-IPv4 EtherTypes are dropped silently, even with a valid FCS
    $display("\n---> Test 8 (T-d): ARP / IPv6 frames dropped");
    send_expect_nothing("T-d ARP 0x0806", payload_big, 16'h0806);
    send_expect_nothing("T-d IPv6 0x86DD", payload_big, 16'h86DD);
    send_expect_nothing("T-d ARP bad FCS", payload_big, 16'h0806, 1);
    send_frame(payload_1, 0, 7);  // the FSM recovered

    // T9. Two good frames at the minimum gap, one recorder arming for both
    $display("\n---> Test 9 (T-e): Back-to-back frames, minimum gap");
    arm_recorder();
    tx_frame(payload_1);
    send_idle(12);
    tx_frame(payload_2);
    send_idle(12);
    repeat (4) @(posedge rgmii_rx_clk);
    payload_mismatches = 0;
    for (int i = 0; i < payload_1.size() && i < rx_idx; i++) begin
      if (rx_buf[i] !== payload_1[i]) begin
        payload_mismatches++;
      end
    end
    for (int i = 0; i < payload_2.size() && (payload_1.size() + i) < rx_idx; i++) begin
      if (rx_buf[payload_1.size() + i] !== payload_2[i]) begin
        payload_mismatches++;
      end
    end
    check_int("T-e total byte count", rx_idx, payload_1.size() + payload_2.size());
    check_int("T-e contents", payload_mismatches, 0);
    check_int("T-e one tlast per frame", tlast_count, 2);
    check_int("T-e no tuser", tuser_last_count + tuser_off_count, 0);

    // T10. Reset in the middle of a frame, then a good frame and a bad one
    $display("\n---> Test 10 (T-f): Reset mid-frame");
    arm_recorder();
    tx_frame(payload_3, 16'h0800, 0, 7, -1, 20);  // cut one cycle before the DUT starts streaming
    rgmii_rst_n  = 0;
    rgmii_rxd    = 0;
    rgmii_rx_ctl = 0;
    @(negedge rgmii_rx_clk);
    check_int("T-f tvalid low in reset", int'(m_axis_tvalid), 0);
    check_int("T-f tuser low in reset", int'(m_axis_tuser), 0);
    repeat (3) @(posedge rgmii_rx_clk);
    #2;
    rgmii_rst_n = 1;
    arm_recorder();
    repeat (4) @(posedge rgmii_rx_clk);
    check_int("T-f nothing streamed after reset", rx_idx, 0);
    check_int("T-f no tuser after reset", tuser_last_count + tuser_off_count, 0);
    send_frame(payload_2, 0, 7);
    send_frame(payload_3, 1, 7);  // the error path still works

    // T11. A frame cut inside the strip window, the 14 header bytes and the 5 window bytes,
    // is dropped silently. A cut after 14 bytes ends on the EtherType decision cycle.
    $display("\n---> Test 11 (T-h): Truncated inside the strip window");
    for (int n = 14; n <= 17; n++) begin
      send_expect_nothing($sformatf("T-h trunc(%0d)", n), payload_3, 16'h0800, 0, n);
    end

    // A foreign EtherType cut right after its decision is silent too
    send_expect_nothing("T-h ARP trunc(16)", payload_big, 16'h0806, 0, 16);
    send_frame(payload_1, 0, 7);

    // T12. The shortest frames. 18 valid bytes carry no payload and are dropped. 19 to 22
    // valid bytes carry 1 to 4 payload bytes, with tlast on the last and the right verdict.
    $display("\n---> Test 12 (T-i): 18..22-byte frames");
    begin
      byte none[];
      byte tiny[];
      none = new[0];
      send_expect_nothing("T-i 18-byte frame (no payload)", none);
      for (int n = 1; n <= 4; n++) begin
        tiny = new[n];
        for (int i = 0; i < n; i++) begin
          tiny[i] = 8'(8'hA0 + i);
        end
        send_frame(tiny, 0, 7);
        send_frame(tiny, 1, 7);  // same length, bad FCS
      end
    end

    // T13. RXER on a preamble byte or on the SFD is ignored. RXER counts from the first header byte.
    $display("\n---> Test 13 (T-j): RXER in preamble / SFD");
    send_frame(payload_1, 0, 7, 16'h0800, -1, 3);  // preamble byte 3
    send_frame(payload_2, 0, 7, 16'h0800, -1, 7);  // the SFD

    // T14. RXER inside a frame the EtherType filter drops gives no output at all
    $display("\n---> Test 14 (T-k): RXER in a dropped frame");
    send_expect_nothing("T-k ARP with RXER", payload_big, 16'h0806, 0, -1, 30);
    send_frame(payload_3, 0, 7);

    // T15. An RXER frame, then a good frame at the minimum gap. The sticky error flag must
    // clear between them, so only the first frame ends with tuser = 1.
    $display("\n---> Test 15 (T-l): RXER frame, then good frame at minimum gap");
    arm_recorder();
    tx_frame(payload_3, 16'h0800, 0, 7, 14 + 2);
    send_idle(12);
    tx_frame(payload_1);
    send_idle(12);
    repeat (4) @(posedge rgmii_rx_clk);
    check_int("T-l total byte count", rx_idx, payload_3.size() + payload_1.size());
    check_int("T-l one tlast per frame", tlast_count, 2);
    check_int("T-l exactly one bad tuser", tuser_last_count, 1);
    check_int("T-l bad tuser is on the first frame", tuser_first, 1);
    check_int("T-l tuser never off the tlast beat", tuser_off_count, 0);

    // T17. A preamble, SFD and frame body sent with RXDV low do not start a frame
    $display("\n---> Test 17 (T-n): Preamble pattern with RXDV low");
    arm_recorder();
    send_idle(7, 0, 8'h55);
    send_idle(1, 0, 8'hD5);
    for (int i = 0; i < payload_big.size(); i++) begin
      send_idle(1, 0, payload_big[i]);
    end
    send_idle(6);
    repeat (4) @(posedge rgmii_rx_clk);
    check_int("T-n no tvalid", rx_idx, 0);
    check_int("T-n no tlast", tlast_count, 0);
    check_int("T-n no tuser", tuser_last_count + tuser_off_count, 0);

    // RXDV low on the SFD inside a real preamble loses the frame, and the MAC recovers
    arm_recorder();
    for (int i = 0; i < 3; i++) begin
      send_byte(8'h55);
    end
    send_idle(1, 0, 8'hD5);
    send_idle(10);
    repeat (4) @(posedge rgmii_rx_clk);
    check_int("T-n SFD with RXDV low: no tvalid", rx_idx, 0);
    send_frame(payload_1, 0, 7);  // the MAC is still healthy

    // T16. An EtherType with only its high byte or only its low byte wrong is dropped
    $display("\n---> Test 16 (T-m): EtherType single-byte mismatches");
    send_expect_nothing("T-m EtherType 0x1800", payload_big, 16'h1800);
    send_expect_nothing("T-m EtherType 0x0801", payload_big, 16'h0801);
    send_frame(payload_2, 0, 7);

    // T18. A preamble followed by a wrong SFD gives no frame, and the MAC recovers
    $display("\n---> Test 18 (T-o): Wrong SFD after a full preamble");
    send_expect_nothing("T-o SFD 0xD4", payload_3, 16'h0800, 0, -1, -1, 8'hD4);  // one bit off
    send_expect_nothing("T-o SFD 0x5D", payload_3, 16'h0800, 0, -1, -1, 8'h5D);  // nibbles swapped
    send_frame(payload_1, 0, 7);

    // T19. The CRC register ends wrong in exactly one bit, for each of the 32 bits
    $display("\n---> Test 19 (T-p): CRC register wrong in one bit");
    begin
      int          wrong_inverse;
      int          not_bad;
      logic [31:0] flip;
      logic [31:0] shifted;

      wrong_inverse = 0;
      not_bad       = 0;
      for (int unsigned residue_bit = 0; residue_bit < 32; residue_bit++) begin
        flip    = fcs_flip_for(residue_bit);
        shifted = crc_shift32(flip);
        if (shifted !== (32'd1 << residue_bit)) begin
          wrong_inverse++;
        end

        arm_recorder();
        tx_frame(payload_1, .fcs_flip(flip));
        send_idle(12);
        repeat (4) @(posedge rgmii_rx_clk);
        if (!(tlast_count == 1 && tuser_first == 1)) begin
          not_bad++;
          $display("       residue bit %0d not reported bad", residue_bit);
        end
      end
      check_int("T-p FCS flips invert the CRC shift", wrong_inverse, 0);
      check_int("T-p every one-bit residue ends bad", not_bad, 0);
    end

    // T20. One data bit flips after the FCS is computed, as a noisy cable makes. The EtherType
    // bytes 12 and 13 are left out, since a flip there drops the frame.
    $display("\n---> Test 20 (T-q): one flipped data bit");
    begin
      int not_bad;
      not_bad = 0;
      for (int unsigned bit_idx = 0; bit_idx < 8 * (14 + 32'(payload_1.size())); bit_idx++) begin
        if (bit_idx / 8 != 12 && bit_idx / 8 != 13) begin
          arm_recorder();
          tx_frame(payload_1, .data_flip(int'(bit_idx)));
          send_idle(12);
          repeat (4) @(posedge rgmii_rx_clk);
          if (!(tlast_count == 1 && tuser_first == 1)) begin
            not_bad++;
            $display("       data bit %0d not reported bad", bit_idx);
          end
        end
      end
      check_int("T-q every flipped data bit ends bad", not_bad, 0);
    end

    // T21. A reset after each number of header and payload bytes, from the first streamed byte on
    $display("\n---> Test 21 (T-r): reset while the payload streams");
    begin
      int bad_cuts;
      int streaming_cuts;  // cuts where tvalid was high when the reset hit
      bit bad;

      bad_cuts       = 0;
      streaming_cuts = 0;
      for (int unsigned cut = 19; cut < 14 + 32'(payload_big.size()); cut++) begin
        bad = 1'b0;
        tx_frame(payload_big, .trunc_bytes(int'(cut)));
        if (m_axis_tvalid) begin
          streaming_cuts++;
        end
        rgmii_rst_n  = 0;
        rgmii_rxd    = 0;
        rgmii_rx_ctl = 0;
        @(negedge rgmii_rx_clk);
        if (m_axis_tvalid !== 1'b0 || m_axis_tlast !== 1'b0 || m_axis_tuser !== 1'b0) begin
          bad = 1'b1;
        end
        repeat (3) @(posedge rgmii_rx_clk);
        #2;
        rgmii_rst_n = 1;
        arm_recorder();
        repeat (4) @(posedge rgmii_rx_clk);
        if (rx_idx != 0 || tlast_count != 0) begin
          bad = 1'b1;
        end

        tx_frame(payload_2);
        send_idle(12);
        repeat (4) @(posedge rgmii_rx_clk);
        payload_mismatches = 0;
        for (int unsigned byte_idx = 0; byte_idx < 32'(payload_2.size()); byte_idx++) begin
          if (byte_idx < 32'(rx_idx) && rx_buf[byte_idx] !== payload_2[byte_idx]) begin
            payload_mismatches++;
          end
        end
        if (rx_idx != payload_2.size() || payload_mismatches != 0) begin
          bad = 1'b1;
        end
        if (tlast_count != 1 || tuser_first != 0 || tuser_off_count != 0) begin
          bad = 1'b1;
        end

        if (bad) begin
          bad_cuts++;
          $display("       bad after a reset at cut %0d", cut);
        end
      end
      check_int("T-r every reset leaves the MAC clean", bad_cuts, 0);
      check_min("T-r resets that hit a streaming frame", streaming_cuts, 30);
    end

    // T22. The reset is released while the frame is still arriving, as when the link returns
    // while the host sends
    $display("\n---> Test 22 (T-s): reset released in the middle of a frame");
    fork
      tx_frame(payload_big);
      begin
        repeat (20) @(posedge rgmii_rx_clk);
        #2;
        rgmii_rst_n = 0;
        repeat (6) @(posedge rgmii_rx_clk);
        #2;
        rgmii_rst_n = 1;
        arm_recorder();
      end
    join
    send_idle(12);
    repeat (4) @(posedge rgmii_rx_clk);
    check_int("T-s no tvalid after the release", rx_idx, 0);
    check_int("T-s no tlast after the release", tlast_count, 0);
    send_frame(payload_2, 0, 7);  // the MAC is still healthy

    $display("\n=================================================");
    $display("  tb_rx_mac_core : %0d checks, %0d failures", checks, errors);
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
    end else begin
      $display("  RESULT: %0d FAILURE(S)", errors);
    end
    $display("=================================================");
    $finish;
  end

  // Watchdog
  initial begin
    #2_000_000;
    $display("  [FAIL] watchdog timeout");
    $display("  tb_rx_mac_core : %0d checks, %0d failures", checks, errors + 1);
    $finish;
  end

endmodule
