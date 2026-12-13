`timescale 1ns / 1ps

module tb_rx_mac_core();

    // =========================================================================
    // System Signals
    // =========================================================================
    logic       rgmii_rx_clk;
    logic       rgmii_rst_n;
    logic [3:0] rgmii_rxd;
    logic       rgmii_rx_ctl;

    logic [7:0] m_axis_tdata;
    logic       m_axis_tvalid;
    logic       m_axis_tlast;
    logic       m_axis_tuser;

    // =========================================================================
    // Clock Generation (125 MHz)
    // =========================================================================
    initial begin
        rgmii_rx_clk = 0;
        // 125 MHz clock has an 8 ns period (toggles every 4 ns)
        forever #4 rgmii_rx_clk = ~rgmii_rx_clk; 
    end

    // =========================================================================
    // Device Under Test (DUT)
    // =========================================================================
    rx_mac_core dut (
        .rgmii_rx_clk_io (rgmii_rx_clk),   // only used by the IDDRs under SYNTHESIS
        .rgmii_rx_clk (rgmii_rx_clk),
        .rgmii_rst_n  (rgmii_rst_n),
        .rgmii_rxd    (rgmii_rxd),
        .rgmii_rx_ctl (rgmii_rx_ctl),
        .m_axis_tdata (m_axis_tdata),
        .m_axis_tvalid(m_axis_tvalid),
        .m_axis_tlast (m_axis_tlast),
        .m_axis_tuser (m_axis_tuser)
    );

    // =========================================================================
    // Scoreboard
    // =========================================================================
    int unsigned checks = 0;
    int unsigned errors = 0;

    task automatic check_int(input string name, input int got, input int exp);
        checks++;
        if (got !== exp) begin
            errors++;
            $display("  [FAIL] %-44s got %0d, expected %0d", name, got, exp);
        end else begin
            $display("  [ ok ] %-44s %0d", name, got);
        end
    endtask

    // =========================================================================
    // AXI4-Stream Payload Monitor
    //
    // Checks the streamed bytes against what was sent instead of just printing
    // them: the RX MAC has to strip the preamble, the 14-byte L2 header AND the
    // trailing 4-byte FCS, and an off-by-one in the sliding window would be
    // invisible to a $display-only monitor.
    // =========================================================================
    logic [7:0] rx_buf [0:255];   // bytes the DUT streamed up
    int         rx_idx;           // how many, for the current frame

    // Counters, not single-bit flags. m_axis_tuser is only meaningful on the
    // tlast beat, so it is recorded per beat and compared after the frame.
    //   tuser_last_n  tlast beats that carried tuser = 1 (bad frames)
    //   tuser_off_n   beats with tuser = 1 that were NOT the tlast beat
    //   tuser_first   tuser on the first tlast beat since arming
    int         rx_tlast_n;
    int         tuser_last_n;
    int         tuser_off_n;
    int         tuser_first;

    int         cyc;
    int         tlast_idx;        // rx_idx after the byte that carried tlast

    initial begin
        rx_idx          = 0;
        rx_tlast_n      = 0;
        tuser_last_n    = 0;
        tuser_off_n     = 0;
        tuser_first     = -1;
        cyc             = 0;
        tlast_idx       = -1;
    end

    // Zero the recorder at the start of a scenario.
    task automatic arm_recorder();
        rx_idx          = 0;
        rx_tlast_n      = 0;
        tuser_last_n    = 0;
        tuser_off_n     = 0;
        tuser_first     = -1;
        tlast_idx       = -1;
    endtask

    // PURE RECORDER. A clocked `always` block that only ever WRITES scoreboard
    // state and never reads anything the test process owns: record here,
    // compare in send_frame.
    //
    // Sampling is on the NEGEDGE, mid-cycle. m_axis_tvalid / tlast / tdata are
    // combinational off flopped state, and rx_error is a flop; reading any of
    // them exactly ON the rising edge races the edge that updates them. Half a
    // cycle later everything is settled, with no #delay and so no timescale
    // dependence.
    always @(negedge rgmii_rx_clk) begin
        cyc++;
        if (m_axis_tuser && !(m_axis_tvalid && m_axis_tlast)) tuser_off_n++;
        if (m_axis_tvalid) begin
            if (rx_idx < 256) rx_buf[rx_idx] = m_axis_tdata;
            rx_idx++;
            if (m_axis_tlast) begin
                rx_tlast_n++;
                tlast_idx = rx_idx;
                if (m_axis_tuser) tuser_last_n++;
                if (rx_tlast_n == 1) tuser_first = int'(m_axis_tuser);
            end
        end
    end

    // =========================================================================
    // RGMII Driver Tasks
    // =========================================================================
    
    // Drive a single byte over the RGMII DDR interface.
    //
    // Each nibble is placed in the MIDDLE of its half period with a blocking
    // assignment. Driving ON the clock edge races the DUT's capture flops:
    // whether they see the old or the new value depends on event ordering, and
    // if it goes the wrong way the nibbles land half a byte out of phase and
    // every frame decodes to garbage.
    task automatic send_byte(input logic [7:0] data, input logic err = 0);
        // Lower nibble, sampled by the DUT on the rising edge
        @(negedge rgmii_rx_clk);
        #2;
        rgmii_rxd    = data[3:0];
        rgmii_rx_ctl = 1'b1;

        // Upper nibble, sampled on the falling edge
        @(posedge rgmii_rx_clk);
        #2;
        rgmii_rxd    = data[7:4];
        rgmii_rx_ctl = 1'b1 ^ err; // XOR with RX_ER
    endtask

    // Drive one byte time with explicit RXDV and RXER (same pin timing as
    // send_byte). RGMII carries RXDV on the rising edge and RXDV ^ RXER on the
    // falling edge, so RXDV=0 with RXER=1 puts a 1 on the falling-edge rx_ctl:
    // that is carrier extension / false carrier, which is NOT a frame error.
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

    // n idle byte times (RXDV=0), optionally with RXER=1 and a data pattern.
    task automatic send_idle(input int n, input logic er = 0, input logic [7:0] data = 8'h00);
        repeat (n) send_raw(data, 1'b0, er);
    endtask

    // IEEE 802.3 CRC-32 (right-shifting) over a byte array, returned as the FCS
    // value whose LSB is transmitted first.
    //
    // The input is `byte`, which is SIGNED. XORing it straight into a 32-bit
    // accumulator leaves the width extension of any byte >= 0x80 (every MAC
    // address byte here, and half of payload_1) dependent on how the simulator
    // resolves mixed-signedness operands. Mask to 8 bits explicitly so the value
    // is unambiguous everywhere.
    function automatic logic [31:0] calc_fcs(input byte data[]);
        logic [31:0] c;
        c = 32'hFFFFFFFF;
        for (int i = 0; i < data.size(); i++) begin
            c = c ^ {24'h0, (data[i] & 8'hFF)};
            for (int j = 0; j < 8; j++) begin
                if (c[0]) c = (c >> 1) ^ 32'hEDB88320;
                else      c = (c >> 1);
            end
        end
        return ~c;
    endfunction

    // Drive one frame on the wire: preamble, SFD, 14-byte header, payload, FCS.
    // Does NOT drive any idle afterwards and does NOT touch the recorder, so
    // callers can chain frames with an exact inter-frame gap.
    //
    //   ethertype     header bytes 12/13
    //   corrupt_crc   invert the FCS
    //   rxer_byte     index into header+payload of a byte to send with RXER=1
    //                 (-1 = none)
    //   trunc_bytes   send only this many header/payload bytes and no FCS
    //                 (-1 = whole frame); used for runts and aborted frames
    //   rxer_pre      index into preamble+SFD of a byte to send with RXER=1
    //                 (-1 = none; preamble_length = the SFD)
    task automatic tx_frame(
        input byte          payload[],
        input logic [15:0]  ethertype       = 16'h0800,
        input bit           corrupt_crc     = 0,
        input int           preamble_length = 7,
        input int           rxer_byte       = -1,
        input int           trunc_bytes     = -1,
        input int           rxer_pre        = -1
    );
        byte frame_data[];
        int frame_len;
        int n_send;
        logic [31:0] crc_val;

        // 14-byte Ethernet Header + Payload
        frame_len = 14 + payload.size();
        frame_data = new[frame_len];

        // Populate Dummy MAC Header
        for(int i = 0; i < 6; i++)  frame_data[i] = 8'hAA; // Dest MAC
        for(int i = 6; i < 12; i++) frame_data[i] = 8'hBB; // Src MAC
        frame_data[12] = ethertype[15:8]; // EtherType (0x0800 = IPv4)
        frame_data[13] = ethertype[7:0];

        // Populate Payload
        for(int i = 0; i < payload.size(); i++) begin
            frame_data[14 + i] = payload[i];
        end

        // Standard FCS over header + payload, inverted if an error is requested
        crc_val = calc_fcs(frame_data);
        if (corrupt_crc) crc_val = ~crc_val;

        n_send = (trunc_bytes >= 0 && trunc_bytes < frame_len) ? trunc_bytes : frame_len;

        // 1. Preamble (Variable length)
        for(int i = 0; i < preamble_length; i++) send_byte(8'h55, (i == rxer_pre));

        // 2. Start Frame Delimiter (SFD)
        send_byte(8'hD5, (rxer_pre == preamble_length));

        // 3. Header + Payload
        for(int i = 0; i < n_send; i++) send_byte(frame_data[i], (i == rxer_byte));

        // 4. Frame Check Sequence (4 Bytes, LSB transmitted first)
        if (n_send == frame_len) begin
            send_byte(crc_val[7:0]);
            send_byte(crc_val[15:8]);
            send_byte(crc_val[23:16]);
            send_byte(crc_val[31:24]);
        end
    endtask

    // Send a frame, let the pipeline drain, and check what the DUT streamed.
    int frame_num = 0;

    task automatic send_frame(
        input byte          payload[],
        input bit           corrupt_crc     = 0,
        input int           preamble_length = 7,
        input logic [15:0]  ethertype       = 16'h0800,
        input int           rxer_byte       = -1,
        input int           rxer_pre        = -1
    );
        int mismatches;
        bit expect_err;

        // RXER only counts once the frame is past the SFD (rx_mac_core
        // in_frame); RXER on a preamble or SFD byte is ignored.
        expect_err = corrupt_crc || (rxer_byte >= 0);

        // Arm the recorder. The DUT must hand up exactly this payload, with the
        // L2 header and the FCS already stripped.
        frame_num++;
        arm_recorder();

        $display("\n[%0t ns] --- Starting Frame Transmission ---", $time);
        tx_frame(payload, ethertype, corrupt_crc, preamble_length, rxer_byte, -1, rxer_pre);

        // End of packet (return to idle), then let the DDR pipeline and the
        // sliding window flush.
        send_idle(12);
        repeat(4) @(posedge rgmii_rx_clk);

        mismatches = 0;
        for (int i = 0; i < payload.size() && i < rx_idx; i++)
            if (rx_buf[i] !== payload[i]) mismatches++;

        check_int($sformatf("F%0d payload byte count", frame_num),
                  rx_idx, payload.size());
        check_int($sformatf("F%0d payload contents", frame_num),
                  mismatches, 0);
        check_int($sformatf("F%0d tlast asserted exactly once", frame_num),
                  rx_tlast_n, 1);
        check_int($sformatf("F%0d tlast on the last payload byte", frame_num),
                  tlast_idx, payload.size());
        // tuser is 1 on the tlast beat of a bad frame, 0 for a good one, and
        // never 1 on any other beat.
        check_int($sformatf("F%0d tuser on tlast beat", frame_num),
                  tuser_first, int'(expect_err));
        check_int($sformatf("F%0d tuser never off the tlast beat", frame_num),
                  tuser_off_n, 0);
    endtask

    // Send a frame that the DUT must swallow completely.
    task automatic send_expect_nothing(
        input string        name,
        input byte          payload[],
        input logic [15:0]  ethertype   = 16'h0800,
        input bit           corrupt_crc = 0,
        input int           trunc_bytes = -1,
        input int           rxer_byte   = -1
    );
        arm_recorder();
        $display("\n[%0t ns] --- %s ---", $time, name);
        tx_frame(payload, ethertype, corrupt_crc, 7, rxer_byte, trunc_bytes);
        send_idle(12);
        repeat(4) @(posedge rgmii_rx_clk);
        check_int({name, ": no tvalid"},   rx_idx,     0);
        check_int({name, ": no tlast"},    rx_tlast_n, 0);
        check_int({name, ": no tuser"},    tuser_last_n + tuser_off_n, 0);
    endtask

    // =========================================================================
    // Test Sequence Orchestrator
    // =========================================================================
    byte payload_1[] = '{8'hDE, 8'hAD, 8'hBE, 8'hEF, 8'h11, 8'h22, 8'h33, 8'h44};
    byte payload_2[] = '{8'hC0, 8'hFF, 8'hEE, 8'h00, 8'hFF};
    byte payload_3[] = '{8'h01, 8'h02, 8'h03, 8'h04, 8'h05, 8'h06, 8'h07, 8'h08, 8'h09, 8'h0A};
    // Non-IPv4 payload (ARP / IPv6 sized), used with a foreign EtherType.
    byte payload_big[];

    int exp_mismatch;

    initial begin
        payload_big = new[46];
        for (int i = 0; i < 46; i++) payload_big[i] = 8'(i * 7 + 3);

        // Initialize lines
        rgmii_rst_n  = 0;
        rgmii_rxd    = 0;
        rgmii_rx_ctl = 0;

        // Apply Hard Reset
        repeat(5) @(posedge rgmii_rx_clk);
        rgmii_rst_n = 1;
        repeat(5) @(posedge rgmii_rx_clk);

        $display("=================================================");
        $display("Starting RX MAC Edge-Case Testbench");
        $display("=================================================");

        // Edge Case 1: Standard Frame (T-g: good frame, rx_error never fires)
        $display("\n---> Test 1: Standard Valid Frame");
        send_frame(payload_1, 0, 7);

        // Edge Case 2: Bad CRC Evaluation (Gate Trigger) (T-g: exactly one pulse)
        $display("\n---> Test 2: Frame with Corrupt FCS");
        send_frame(payload_2, 1, 7);

        // Edge Case 3: Preamble Extension (Common with physical PHYs)
        $display("\n---> Test 3: Extended Preamble (12 bytes instead of 7)");
        send_frame(payload_3, 0, 12);

        // Edge Case 4: Back-to-Back Burst (Minimum Inter-Frame Gap)
        $display("\n---> Test 4: Back-to-Back Line Rate Burst");
        send_frame(payload_1, 0, 7);
        send_frame(payload_2, 0, 7); // Sending payload 2 with GOOD CRC this time

        // T-a: RXER with RXDV=0 (carrier extension / false carrier) is not an
        // error and must not produce any output.
        $display("\n---> Test 5 (T-a): RXER during idle");
        arm_recorder();
        send_idle(6, 1, 8'h0F);   // carrier extension
        send_idle(3, 1, 8'h0E);   // false carrier
        send_idle(3, 1, 8'h00);
        send_idle(4);
        repeat(4) @(posedge rgmii_rx_clk);
        check_int("T-a idle RXER: no tuser", tuser_last_n + tuser_off_n, 0);
        check_int("T-a idle RXER: no tvalid",   rx_idx,     0);
        check_int("T-a idle RXER: no tlast",    rx_tlast_n, 0);
        send_frame(payload_1, 0, 7);   // MAC still healthy afterwards

        // T-b: RXER on one byte mid-payload of an otherwise good frame.
        $display("\n---> Test 6 (T-b): RXER mid-payload");
        send_frame(payload_3, 0, 7, 16'h0800, 14 + 3);
        // RXER inside the L2 header is also a frame error.
        $display("\n---> Test 6b: RXER inside the L2 header");
        send_frame(payload_1, 0, 7, 16'h0800, 5);

        // T-c: runt. Preamble + SFD + only 10 header bytes, then idle.
        $display("\n---> Test 7 (T-c): Runt frame (10 header bytes)");
        send_expect_nothing("T-c runt(10)", payload_3, 16'h0800, 0, 10);
        // Frame that ends while the window is still filling (18 bytes).
        send_expect_nothing("T-c runt(18)", payload_3, 16'h0800, 0, 18);
        send_frame(payload_2, 0, 7);   // next good frame is received correctly

        // T-d: non-IPv4 EtherTypes are dropped silently, even with a valid FCS.
        $display("\n---> Test 8 (T-d): ARP / IPv6 frames dropped");
        send_expect_nothing("T-d ARP 0x0806",  payload_big, 16'h0806);
        send_expect_nothing("T-d IPv6 0x86DD", payload_big, 16'h86DD);
        send_expect_nothing("T-d ARP bad FCS", payload_big, 16'h0806, 1);
        send_frame(payload_1, 0, 7);   // FSM recovered

        // T-e: two good frames separated by the minimum gap: 12 idle byte
        // times, then 7x 0x55 + 0xD5. Recorder is armed once for both.
        $display("\n---> Test 9 (T-e): Back-to-back frames, minimum gap");
        arm_recorder();
        tx_frame(payload_1);
        send_idle(12);
        tx_frame(payload_2);
        send_idle(12);
        repeat(4) @(posedge rgmii_rx_clk);
        exp_mismatch = 0;
        for (int i = 0; i < payload_1.size() && i < rx_idx; i++)
            if (rx_buf[i] !== payload_1[i]) exp_mismatch++;
        for (int i = 0; i < payload_2.size() && (payload_1.size() + i) < rx_idx; i++)
            if (rx_buf[payload_1.size() + i] !== payload_2[i]) exp_mismatch++;
        check_int("T-e total byte count", rx_idx, payload_1.size() + payload_2.size());
        check_int("T-e contents",         exp_mismatch, 0);
        check_int("T-e one tlast per frame", rx_tlast_n, 2);
        check_int("T-e no tuser",         tuser_last_n + tuser_off_n, 0);

        // T-f: reset in the middle of a frame, then a good frame.
        $display("\n---> Test 10 (T-f): Reset mid-frame");
        arm_recorder();
        tx_frame(payload_3, 16'h0800, 0, 7, -1, 20);   // DUT is streaming
        rgmii_rst_n  = 0;
        rgmii_rxd    = 0;
        rgmii_rx_ctl = 0;
        @(negedge rgmii_rx_clk);
        check_int("T-f tvalid low in reset",   m_axis_tvalid, 0);
        check_int("T-f tuser low in reset",    m_axis_tuser,  0);
        repeat(3) @(posedge rgmii_rx_clk);
        #2;
        rgmii_rst_n = 1;
        arm_recorder();
        repeat(4) @(posedge rgmii_rx_clk);
        check_int("T-f nothing streamed after reset", rx_idx,     0);
        check_int("T-f no tuser after reset",         tuser_last_n + tuser_off_n, 0);
        send_frame(payload_2, 0, 7);
        send_frame(payload_3, 1, 7);   // and the error path still works

        // T-h: frames that end inside the 19-byte strip window (14 header bytes
        // plus the 5-byte sliding window). Truncated after 14..17 header/
        // payload bytes, no FCS: discarded silently, including on the cycle the
        // EtherType decision is taken (hdr_cnt 14).
        $display("\n---> Test 11 (T-h): Truncated inside the strip window");
        for (int n = 14; n <= 17; n++)
            send_expect_nothing($sformatf("T-h trunc(%0d)", n), payload_3, 16'h0800, 0, n);
        // A foreign EtherType that ends right after its decision is also silent.
        send_expect_nothing("T-h ARP trunc(16)", payload_big, 16'h0806, 0, 16);
        send_frame(payload_1, 0, 7);

        // T-i: shortest frames. 14 header + 4 FCS = 18 valid bytes carries no
        // payload and is dropped; 19..22 valid bytes carry 1..4 payload bytes,
        // which must stream with tlast on the last one and a correct CRC verdict.
        $display("\n---> Test 12 (T-i): 18..22-byte frames");
        begin
            byte none[];
            byte tiny[];
            none = new[0];
            send_expect_nothing("T-i 18-byte frame (no payload)", none);
            for (int n = 1; n <= 4; n++) begin
                tiny = new[n];
                for (int i = 0; i < n; i++) tiny[i] = 8'(8'hA0 + i);
                send_frame(tiny, 0, 7);
                send_frame(tiny, 1, 7);      // same length, bad FCS
            end
        end

        // T-j: RXER on a preamble byte or on the SFD is ignored: the error flag
        // only counts from the first header byte (rx_mac_core in_frame).
        $display("\n---> Test 13 (T-j): RXER in preamble / SFD");
        send_frame(payload_1, 0, 7, 16'h0800, -1, 3);   // preamble byte 3
        send_frame(payload_2, 0, 7, 16'h0800, -1, 7);   // SFD

        // T-k: RXER inside a frame the EtherType filter drops: nothing at all.
        $display("\n---> Test 14 (T-k): RXER in a dropped frame");
        send_expect_nothing("T-k ARP with RXER", payload_big, 16'h0806, 0, -1, 30);
        send_frame(payload_3, 0, 7);

        // T-l: an RXER frame then a good frame at the minimum gap. The sticky
        // RXER flag must clear between them, so only the first frame errors.
        $display("\n---> Test 15 (T-l): RXER frame, then good frame at minimum gap");
        arm_recorder();
        tx_frame(payload_3, 16'h0800, 0, 7, 14 + 2);
        send_idle(12);
        tx_frame(payload_1);
        send_idle(12);
        repeat(4) @(posedge rgmii_rx_clk);
        check_int("T-l total byte count", rx_idx, payload_3.size() + payload_1.size());
        check_int("T-l one tlast per frame", rx_tlast_n, 2);
        check_int("T-l exactly one bad tuser", tuser_last_n, 1);
        check_int("T-l bad tuser is on the first frame", tuser_first, 1);
        check_int("T-l tuser never off the tlast beat", tuser_off_n, 0);

        // T-n: preamble and SFD bytes on the data pins with RXDV low do not
        // start a frame. The frame body that
        // follows, also with RXDV low, must produce nothing.
        $display("\n---> Test 17 (T-n): Preamble pattern with RXDV low");
        arm_recorder();
        send_idle(7, 0, 8'h55);
        send_idle(1, 0, 8'hD5);
        for (int i = 0; i < payload_big.size(); i++) send_idle(1, 0, payload_big[i]);
        send_idle(6);
        repeat(4) @(posedge rgmii_rx_clk);
        check_int("T-n no tvalid",  rx_idx,     0);
        check_int("T-n no tlast",   rx_tlast_n, 0);
        check_int("T-n no tuser",   tuser_last_n + tuser_off_n, 0);
        // Preamble with RXDV low in the middle of a real preamble: the frame
        // is lost (no SFD seen with RXDV high) and the MAC recovers.
        arm_recorder();
        for (int i = 0; i < 3; i++) send_byte(8'h55);
        send_idle(1, 0, 8'hD5);
        send_idle(10);
        repeat(4) @(posedge rgmii_rx_clk);
        check_int("T-n SFD with RXDV low: no tvalid", rx_idx, 0);
        send_frame(payload_1, 0, 7);   // MAC still healthy afterwards

        // T-m: EtherType compared on both bytes. High byte wrong (0x1800) and
        // low byte wrong (0x0801) are both dropped.
        $display("\n---> Test 16 (T-m): EtherType single-byte mismatches");
        send_expect_nothing("T-m EtherType 0x1800", payload_big, 16'h1800);
        send_expect_nothing("T-m EtherType 0x0801", payload_big, 16'h0801);
        send_frame(payload_2, 0, 7);

        $display("\n=================================================");
        $display("  tb_rx_mac_core : %0d checks, %0d failures", checks, errors);
        if (errors == 0) $display("  RESULT: ALL TESTS PASSED");
        else             $display("  RESULT: %0d FAILURE(S)", errors);
        $display("=================================================");
        $finish;
    end

endmodule