`timescale 1ps / 1ps

// tb_dcmac_fc: 802.3x flow control in dcmac_rx_path and dcmac_tx_path (NIC RM
// build 8), with the real XPM CDC / FIFO models.
//   RX: frames arrive at dclk with no backpressure while the aclk side stalls.
//       tx_pause_req[8] (XOFF) must rise only with the buffer at or above the
//       high mark, fall only at or below the low mark (or with PAUSE_CTRL[0]
//       off), hold every level for 16 dclk cycles at least, and be mirrored on
//       fc_status[32]. With XOFF off and the buffer full, whole frames are lost:
//       fc_status[31:0] and rx_drop_count[15:12] must count exactly them, and
//       every frame that does come out must be whole and in order.
//   TX: frames leave at dclk towards a DCMAC model with random tready while
//       rx_pause_req[8] toggles. With PAUSE_CTRL[1] set no frame may start at
//       the gate while the pause is up (frames already started finish), the
//       pause must hold TX for real (no beats leave once the in-flight frames
//       are out), tx_paused must show it, and every frame must arrive whole and
//       in order. With PAUSE_CTRL[1] clear the pause has no effect.
//       The DCMAC reports received pause for all six ports on one bus,
//       time-multiplexed: rx_pause_req is the state of port rx_pause_req_id in
//       that cycle (build 9 on hardware: sampled as port 0's state every cycle,
//       TX was held about a tenth of the XOFF time). The model cycles the id
//       0..5 with port 3 pausing on its own; only port 0's state may count.
module tb_dcmac_fc;
    logic dclk = 0, aclk = 0, dresetn = 0, aresetn = 0;
    always #1280 dclk = ~dclk;      // 390.625 MHz
    always #2000 aclk = ~aclk;      // 250 MHz

    integer errors = 0;
    task automatic check(input bit cond, input string what);
        if (!cond) begin errors++; if (errors < 30) $display("FAIL @%0t: %s", $time, what); end
    endtask

    // ================================================================ RX
    localparam integer AB = 5;      // filter: 32 beats of 128 B
    localparam integer HI = 16, LO = 8;
    logic [1023:0] rs_tdata;  logic [127:0] rs_tkeep;  logic rs_tlast = 0, rs_tvalid = 0;
    logic [1023:0] rm_tdata;  logic [127:0] rm_tkeep;  logic rm_tlast, rm_tvalid, rm_tready = 0;
    logic [15:0]   rx_drop_count;
    logic [31:0]   rx_fc_ctrl = 32'h0;
    logic [32:0]   rx_fc_status;
    logic [8:0]    tx_pause_req;

    dcmac_rx_path #(.FILTER_ADDR_BITS(AB)) rx (
        .dclk(dclk), .dresetn(dresetn),
        .s_axis_tdata(rs_tdata), .s_axis_tkeep(rs_tkeep), .s_axis_tlast(rs_tlast), .s_axis_tuser(1'b0),
        .s_axis_tvalid(rs_tvalid), .s_axis_tready(),
        .aclk(aclk), .aresetn(aresetn),
        .m_axis_tdata(rm_tdata), .m_axis_tkeep(rm_tkeep), .m_axis_tlast(rm_tlast), .m_axis_tvalid(rm_tvalid),
        .m_axis_tready(rm_tready),
        .rx_drop_count(rx_drop_count),
        .fc_ctrl(rx_fc_ctrl), .fc_status(rx_fc_status), .tx_pause_req(tx_pause_req)
    );

    // XOFF rules, checked every dclk cycle against the level the decision used
    logic        xoff_prev = 0;
    logic [AB:0] lvl_prev = 0;
    integer      since = 100, n_xoff_on = 0, n_xoff_off = 0;
    integer      lvl_max = 0;
    always @(posedge dclk) if (dresetn) begin
        if (rx.level_q > lvl_max) lvl_max = rx.level_q;
        if (tx_pause_req[8] != xoff_prev) begin
            if (n_xoff_on < 4) $display("XOFF -> %0d @%0t level %0d fc_d %08x", tx_pause_req[8], $time, lvl_prev, rx.fc_d);
            check(since >= 16, $sformatf("XOFF changed after %0d cycles", since));
            if (tx_pause_req[8]) begin
                n_xoff_on++;
                check(rx.fc_d[0] && lvl_prev >= HI, $sformatf("XOFF on at level %0d", lvl_prev));
            end else begin
                n_xoff_off++;
                check(!rx.fc_d[0] || lvl_prev <= LO, $sformatf("XOFF off at level %0d", lvl_prev));
            end
            since = 1;
        end else since++;
        check(tx_pause_req[7:0] == 0, "priority pause bits");
        xoff_prev <= tx_pause_req[8];
        lvl_prev <= rx.level_q;
    end

    // frames in: frame number in bytes 0..3 of every beat, NB beats each
    integer rx_sent = 0;
    task automatic rx_frame(input integer nb);
        for (int b = 0; b < nb; b++) begin
            @(posedge dclk);
            rs_tvalid <= 1; rs_tlast <= (b == nb - 1);
            rs_tdata <= {{(1024 - 64){1'b0}}, 32'(b), 32'(rx_sent)};
            rs_tkeep <= (b == nb - 1) ? 128'h0000_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF : '1;
        end
        @(posedge dclk); rs_tvalid <= 0; rs_tlast <= 0;
        rx_sent++;
    endtask

    // frames out: whole, in order (gaps = lost frames)
    integer rx_got = 0, rx_last = -1, rx_beat = 0;
    always @(posedge aclk) if (aresetn && rm_tvalid && rm_tready) begin
        if (rx_beat == 0) begin
            check(int'(rm_tdata[31:0]) > rx_last, $sformatf("RX frame %0d after %0d", rm_tdata[31:0], rx_last));
            rx_last = rm_tdata[31:0];
        end else begin
            check(rm_tdata[31:0] == 32'(rx_last), $sformatf("RX beat of frame %0d in frame %0d", rm_tdata[31:0], rx_last));
        end
        check(rm_tdata[63:32] == 32'(rx_beat), $sformatf("RX frame %0d beat %0d is %0d", rx_last, rx_beat, rm_tdata[63:32]));
        if (rm_tlast) begin rx_got++; rx_beat = 0; end else rx_beat++;
    end

    // ================================================================ TX
    logic [1023:0] ts_tdata;  logic [127:0] ts_tkeep;  logic ts_tlast = 0, ts_tvalid = 0, ts_tready;
    logic [511:0]  tm_tdata;  logic [63:0] tm_tkeep;  logic tm_tlast, tm_tvalid, tm_tready = 0;
    logic [8:0]    p0_req = 0, p3_req = 0;      // port 0 (ours) and port 3 pause state
    logic [2:0]    pause_id = 0;
    logic [8:0]    rx_pause_req;
    always @(posedge dclk) pause_id <= (pause_id == 3'd5) ? 3'd0 : pause_id + 3'd1;
    always @(posedge dclk) if ($urandom % 50 == 0) p3_req[8] <= ~p3_req[8];
    assign rx_pause_req = (pause_id == 3'd0) ? p0_req : (pause_id == 3'd3) ? p3_req : 9'd0;
    logic [31:0]   tx_fc_ctrl = 32'h2;
    logic          tx_paused;
    logic [8:0]    rx_pause_ack;
    logic [2:0]    rx_pause_ack_id;

    dcmac_tx_path tx (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_tdata(ts_tdata), .s_axis_tkeep(ts_tkeep), .s_axis_tlast(ts_tlast), .s_axis_tvalid(ts_tvalid),
        .s_axis_tready(ts_tready),
        .dclk(dclk), .dresetn(dresetn),
        .m_axis_tdata(tm_tdata), .m_axis_tkeep(tm_tkeep), .m_axis_tlast(tm_tlast), .m_axis_tvalid(tm_tvalid),
        .m_axis_tready(tm_tready),
        .rx_pause_req(rx_pause_req), .rx_pause_req_id(pause_id), .rx_pause_ack(rx_pause_ack),
        .rx_pause_ack_id(rx_pause_ack_id), .fc_ctrl(tx_fc_ctrl), .tx_paused(tx_paused)
    );

    always @(posedge dclk) tm_tready <= ($urandom % 5 != 0);

    // no frame may start at the gate while the pause is honoured
    integer gate_starts_paused = 0, paused_seen = 0;
    always @(posedge dclk) if (dresetn) begin
        if (tx.w_tvalid && tx.w_tready && !tx.in_frame && tx.pause_q) gate_starts_paused++;
        check(rx_pause_ack == rx_pause_req && rx_pause_ack_id == pause_id, "rx_pause_ack follows rx_pause_req");
    end
    // and none once port 0's pause has been up for a full id cycle (plus the gate's register)
    integer p0_up = 0, starts_late = 0;
    always @(posedge dclk) if (dresetn) begin
        p0_up <= p0_req[8] ? p0_up + 1 : 0;
        if (p0_req[8] && p0_up > 8 && tx_fc_ctrl[1] && tx.w_tvalid && tx.w_tready && !tx.in_frame) starts_late++;
    end
    always @(posedge aclk) if (tx_paused) paused_seen++;

    // TX frames: frame number and 512-bit half index in every half beat
    integer tx_sent = 0;
    task automatic tx_frame(input integer nb);     // nb 1024-bit beats
        for (int b = 0; b < nb; b++) begin
            ts_tvalid <= 1; ts_tlast <= (b == nb - 1);
            ts_tdata <= {{(512 - 64){1'b0}}, 32'(2 * b + 1), 32'(tx_sent),
                         {(512 - 64){1'b0}}, 32'(2 * b), 32'(tx_sent)};
            ts_tkeep <= '1;
            do @(posedge aclk); while (!ts_tready);
        end
        ts_tvalid <= 0; ts_tlast <= 0;
        tx_sent++;
    endtask

    logic hold_long = 0;    // the pause has been up long enough for the in-flight frames to be out
    integer tx_got = 0, tx_half = 0, tx_beats_while_paused = 0;
    always @(posedge dclk) if (dresetn && tm_tvalid && tm_tready) begin
        check(tm_tdata[31:0] == 32'(tx_got), $sformatf("TX frame %0d, expected %0d", tm_tdata[31:0], tx_got));
        check(tm_tdata[63:32] == 32'(tx_half), $sformatf("TX frame %0d half %0d is %0d", tx_got, tx_half, tm_tdata[63:32]));
        if (tm_tlast) begin tx_got++; tx_half = 0; end else tx_half++;
        if (hold_long) tx_beats_while_paused++;
    end

    // ================================================================ sequence
    initial begin
        rs_tdata = 0; rs_tkeep = 0; ts_tdata = 0; ts_tkeep = 0;
        repeat (20) @(posedge aclk);
        dresetn <= 1; aresetn <= 1;
        repeat (40) @(posedge aclk);

        // ---- RX 1: XOFF on, a stalled host: XOFF must come, nothing lost
        rx_fc_ctrl <= {6'd0, 10'(LO), 2'd0, 10'(HI), 4'b0001};
        repeat (10) @(posedge aclk);
        rm_tready <= 0;
        for (int i = 0; i < 15; i++) rx_frame(4);       // 60 beats: ~37 in the async FIFO and output stages, the rest in the filter
        repeat (60) @(posedge dclk);
        $display("RX 1: level max %0d, level now %0d, fc_d %08x, hold %0d, xoff %0d", lvl_max, rx.level_q, rx.fc_d, rx.hold, rx.xoff);
        check(tx_pause_req[8], "XOFF with the host stalled and the buffer at the high mark");
        repeat (10) @(posedge aclk);
        check(rx_fc_status[32], "fc_status[32] mirrors XOFF");
        rm_tready <= 1;                                   // the host drains: XOFF must go
        repeat (400) @(posedge dclk);
        check(!tx_pause_req[8], "XOFF off once drained");
        repeat (10) @(posedge aclk);
        check(!rx_fc_status[32], "fc_status[32] off");
        check(rx_got == rx_sent && rx_fc_status[31:0] == 0,
              $sformatf("RX 1: %0d of %0d frames out, %0d lost", rx_got, rx_sent, rx_fc_status[31:0]));

        // ---- RX 2: traffic with a host that keeps stalling: XOFF toggles, rules hold
        begin
            bit stop = 0;
            fork
                while (!stop) begin
                    rx_frame(1 + $urandom % 6);
                    repeat (4 + $urandom % 10) @(posedge dclk);   // on average below the drain rate
                end
                begin
                    repeat (60) begin
                        rm_tready <= 0; repeat (20 + $urandom % 60) @(posedge aclk);
                        rm_tready <= 1; repeat (10 + $urandom % 40) @(posedge aclk);
                    end
                    stop = 1;
                end
            join
        end
        rm_tready <= 1;
        repeat (500) @(posedge aclk);
        check(n_xoff_on > 3 && n_xoff_off == n_xoff_on, $sformatf("XOFF on %0d times, off %0d", n_xoff_on, n_xoff_off));

        // ---- RX 3: XOFF off, host stalled: whole frames lost and counted
        rx_fc_ctrl <= {6'd0, 10'(LO), 2'd0, 10'(HI), 4'b0000};
        repeat (10) @(posedge aclk);
        begin
            integer sent0, got0;
            sent0 = rx_sent; got0 = rx_got;
            rm_tready <= 0;
            for (int i = 0; i < 40; i++) rx_frame(3);
            check(!tx_pause_req[8], "no XOFF with PAUSE_CTRL[0] clear");
            repeat (20) @(posedge aclk);
            rm_tready <= 1;
            repeat (600) @(posedge aclk);
            check(rx_fc_status[31:0] == 32'(rx_sent - rx_got) && rx_sent - rx_got > 10,
                  $sformatf("RX 3: lost %0d, fc_status overflow %0d", rx_sent - rx_got, rx_fc_status[31:0]));
            check(rx_drop_count[15:12] == 4'(rx_sent - rx_got), $sformatf("rx_drop_count[15:12] %0d", rx_drop_count[15:12]));
            $display("RX: %0d frames in, %0d out, %0d lost with XOFF off; XOFF on/off %0d/%0d",
                     rx_sent, rx_got, rx_fc_status[31:0], n_xoff_on, n_xoff_off);
        end

        // ---- TX 1: honour on, pauses while frames flow
        fork
            for (int i = 0; i < 300; i++) tx_frame(1 + $urandom % 5);
            repeat (30) begin
                repeat (100 + $urandom % 300) @(posedge dclk);
                p0_req[8] <= 1;
                repeat (200) @(posedge dclk);           // in-flight frames (gate, skid) are out by now
                hold_long <= 1;
                repeat (100 + $urandom % 200) @(posedge dclk);
                hold_long <= 0; p0_req[8] <= 0;
            end
        join
        repeat (3000) @(posedge dclk);
        check(tx_got == tx_sent, $sformatf("TX: %0d of %0d frames out", tx_got, tx_sent));
        check(gate_starts_paused == 0, $sformatf("TX: %0d frames started at the gate while paused", gate_starts_paused));
        check(starts_late == 0, $sformatf("TX: %0d frames started with port 0 paused for 8+ cycles", starts_late));
        check(tx_beats_while_paused == 0, $sformatf("TX: %0d beats left during a long pause", tx_beats_while_paused));
        check(paused_seen > 0, "tx_paused seen");
        $display("TX: %0d frames, tx_paused for %0d aclk cycles", tx_got, paused_seen);

        // ---- TX 2: honour off, pause ignored
        tx_fc_ctrl <= 32'h0;
        repeat (10) @(posedge aclk);
        p0_req[8] <= 1;
        begin
            integer g0;
            g0 = tx_got;
            for (int i = 0; i < 50; i++) tx_frame(2);
            repeat (1000) @(posedge dclk);
            check(tx_got - g0 == 50, $sformatf("TX with honour off and pause up: %0d of 50 frames", tx_got - g0));
        end
        p0_req[8] <= 0;

        if (errors == 0) $display("PASS: tb_dcmac_fc");
        else             $display("FAIL: tb_dcmac_fc, %0d errors", errors);
        $finish;
    end
    initial begin #2000000000; $display("FAIL: tb_dcmac_fc timeout"); $finish; end
endmodule
