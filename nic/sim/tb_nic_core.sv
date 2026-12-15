`timescale 1ns / 1ps

// tb_nic_core: nic_core with the two ports joined by a cable model (port 0 TX
// -> port 1 RX, port 1 TX -> port 0 RX, random stalls), a QDMA-side H2C driver,
// a C2H / completion checker with random backpressure, and AXI-Lite setup.
// Checks: data and length of every frame that should reach the host, the C2H
// queue per port, completion entries (length, port, mcast, packet id order,
// checksum, RSS hash and type), the MAC filter, broadcast, too-long frames,
// frames shorter than 64 B, H2C with an unknown qid, hairpin with MAC swap,
// quiet ports after reset (PCTRL 0), RSS queue spreading (RX_QCNT), jumbo
// frames, the counters, and the flow-control registers and counters
// (PAUSE_CTRL, RX_OVF, XOFF_CYC, PAUSED_CYC, RXQ_PEAK, C2H / completion stalls). The RSS hash and the checksum are checked against
// independent reference models (bit-serial Toeplitz, byte-wise sum).
module tb_nic_core;
    logic clk = 0, rstn = 0;
    always #2 clk = ~clk;

    // ------------------------------------------------------------ DUT
    logic [1023:0] h2c_tdata; logic h2c_thi = 0, h2c_tvalid = 0, h2c_tready, h2c_tlast;
    logic [11:0]  h2c_qid;    logic h2c_err = 0;   logic [5:0] h2c_mty;  logic h2c_zero_byte = 0;
    logic [1023:0] c2h_tdata; logic c2h_thi, c2h_tvalid, c2h_tready, c2h_tlast;
    logic [15:0]  c2h_ctrl_len; logic [11:0] c2h_ctrl_qid; logic c2h_ctrl_has_cmpt;
    logic [511:0] cmpt_data;  logic cmpt_tvalid, cmpt_tready;  logic [1:0] cmpt_size;
    logic [12:0]  cmpt_qid;   logic [15:0] cmpt_wait_pld_pkt_id;
    logic         c2h_sts_valid = 0, c2h_sts_drop = 0, c2h_sts_error = 0;  logic [11:0] c2h_sts_qid = 0;

    logic [1023:0] rx_tdata [2], tx_tdata [2];
    logic [127:0]  rx_tkeep [2], tx_tkeep [2];
    logic [1:0]    rx_tlast, rx_tvalid, rx_tready, tx_tlast, tx_tvalid, tx_tready;
    logic [15:0]   phy0_ctrl, phy1_ctrl;
    logic [31:0]   fc0_ctrl, fc1_ctrl;
    logic          fc0_xoff = 0, fc1_xoff = 0, fc0_txp = 0, fc1_txp = 0;

    logic [15:0] awaddr = 0, araddr = 0;
    logic awvalid = 0, wvalid = 0, bready = 1, arvalid = 0, rready = 1;
    logic [31:0] wdata = 0;
    logic awready, wready, bvalid, arready, rvalid;
    logic [1:0] bresp, rresp;
    logic [31:0] rdata;

    nic_core #(.BUILD(3), .RXQ_BEATS(128)) dut (     // 16 KiB per port, as before 0x00010006
        .clk(clk), .rstn(rstn),
        .h2c_tdata(h2c_tdata), .h2c_thi(h2c_thi), .h2c_tvalid(h2c_tvalid), .h2c_tready(h2c_tready), .h2c_tlast(h2c_tlast),
        .h2c_qid(h2c_qid), .h2c_err(h2c_err), .h2c_mty(h2c_mty), .h2c_zero_byte(h2c_zero_byte),
        .c2h_tdata(c2h_tdata), .c2h_thi(c2h_thi), .c2h_tvalid(c2h_tvalid), .c2h_tready(c2h_tready), .c2h_tlast(c2h_tlast),
        .c2h_ctrl_len(c2h_ctrl_len), .c2h_ctrl_qid(c2h_ctrl_qid), .c2h_ctrl_has_cmpt(c2h_ctrl_has_cmpt),
        .cmpt_data(cmpt_data), .cmpt_tvalid(cmpt_tvalid), .cmpt_tready(cmpt_tready), .cmpt_size(cmpt_size),
        .cmpt_qid(cmpt_qid), .cmpt_wait_pld_pkt_id(cmpt_wait_pld_pkt_id),
        .c2h_sts_valid(c2h_sts_valid), .c2h_sts_drop(c2h_sts_drop), .c2h_sts_error(c2h_sts_error),
        .c2h_sts_qid(c2h_sts_qid), .evt_overflow(1'b0), .noc_status(1'b0),
        .rx0_tdata(rx_tdata[0]), .rx0_tkeep(rx_tkeep[0]), .rx0_tlast(rx_tlast[0]), .rx0_tvalid(rx_tvalid[0]),
        .rx0_tready(rx_tready[0]),
        .tx0_tdata(tx_tdata[0]), .tx0_tkeep(tx_tkeep[0]), .tx0_tlast(tx_tlast[0]), .tx0_tvalid(tx_tvalid[0]),
        .tx0_tready(tx_tready[0]), .rx0_drop_count(16'h0012), .phy0_ctrl(phy0_ctrl), .phy0_status(16'h00AF),
        .fc0_ctrl(fc0_ctrl), .fc0_rx({fc0_xoff, 32'h0001_2345}), .fc0_txp(fc0_txp),
        .rx1_tdata(rx_tdata[1]), .rx1_tkeep(rx_tkeep[1]), .rx1_tlast(rx_tlast[1]), .rx1_tvalid(rx_tvalid[1]),
        .rx1_tready(rx_tready[1]),
        .tx1_tdata(tx_tdata[1]), .tx1_tkeep(tx_tkeep[1]), .tx1_tlast(tx_tlast[1]), .tx1_tvalid(tx_tvalid[1]),
        .tx1_tready(tx_tready[1]), .rx1_drop_count(16'h0034), .phy1_ctrl(phy1_ctrl), .phy1_status(16'h00BF),
        .fc1_ctrl(fc1_ctrl), .fc1_rx({fc1_xoff, 32'hFEDC_BA98}), .fc1_txp(fc1_txp),
        .s_axil_awaddr(awaddr), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
        .s_axil_wdata(wdata), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
        .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
        .s_axil_araddr(araddr), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
        .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready)
    );

    integer errors = 0;
    task automatic check(input bit cond, input string what);
        if (!cond) begin errors++; if (errors < 30) $display("FAIL @%0t: %s", $time, what); end
    endtask

    // ------------------------------------------------------------ AXI-Lite
    task automatic lw(input [15:0] a, input [31:0] d);
        @(posedge clk);
        awaddr <= a; wdata <= d; awvalid <= 1; wvalid <= 1;
        do @(posedge clk); while (!(awready && wready));
        awvalid <= 0; wvalid <= 0;
        while (!bvalid) @(posedge clk);
        @(posedge clk);
    endtask
    task automatic lr(input [15:0] a, output [31:0] d);
        @(posedge clk);
        araddr <= a; arvalid <= 1;
        do @(posedge clk); while (!arready);
        arvalid <= 0;
        while (!rvalid) @(posedge clk);
        d = rdata;
        @(posedge clk);
    endtask
    task automatic lr64(input [15:0] a, output [63:0] d);
        logic [31:0] lo, hi;
        lr(a, lo); lr(a + 4, hi); d = {hi, lo};
    endtask

    // ------------------------------------------------------------ cable model: tx[p] -> rx[1-p]
    // a small FIFO per direction with random stalls on both sides
    typedef struct packed { logic last; logic [127:0] keep; logic [1023:0] data; } beat_t;
    beat_t cab [2][$];
    for (genvar p = 0; p < 2; p++) begin : g_cab
        always @(posedge clk) begin
            tx_tready[p] <= (cab[p].size() < 8) && ($urandom % 4 != 0);
            if (tx_tvalid[p] && tx_tready[p]) cab[p].push_back('{tx_tlast[p], tx_tkeep[p], tx_tdata[p]});
        end
        // rx side of the other port
        always @(posedge clk) begin
            if (!rstn) rx_tvalid[1-p] <= 0;
            else begin
                if (rx_tvalid[1-p] && rx_tready[1-p]) rx_tvalid[1-p] <= 0;
                if ((!rx_tvalid[1-p] || rx_tready[1-p]) && cab[p].size() > 0 && ($urandom % 5 != 0)) begin
                    beat_t b;
                    b = cab[p].pop_front();
                    // the DCMAC leaves stale bytes outside tkeep (e.g. the stripped FCS)
                    for (int i = 0; i < 128; i++) if (!b.keep[i]) b.data[8*i +: 8] = 8'hA5 ^ 8'(i);
                    rx_tdata[1-p] <= b.data; rx_tkeep[1-p] <= b.keep; rx_tlast[1-p] <= b.last;
                    rx_tvalid[1-p] <= 1;
                end
            end
        end
    end

    // ------------------------------------------------------------ frames and scoreboard
    typedef byte unsigned frame_t[];
    frame_t exp_q [2][$];                   // expected C2H frames per port
    typedef struct { int mcast; int qid; int htype; logic [31:0] hash; logic [15:0] csum; } info_t;
    info_t exp_info [2][$];
    int rxq_base [2] = '{0, 1};               // the bench's copy of RX_QID / RX_QCNT
    int rxq_cnt  [2] = '{1, 1};
    function automatic int port_of(input int qid);
        if ((qid & ~(rxq_cnt[1] - 1)) == rxq_base[1]) return 1;
        if ((qid & ~(rxq_cnt[0] - 1)) == rxq_base[0]) return 0;
        return -1;
    endfunction

    // reference models
    localparam logic [319:0] KEY =
        320'h6d5a56da255b0ec24167253d43a38fb0d0ca2bcbae7b30b477cb2da38030f20c6a42b73bbeac01fa;
    function automatic logic [31:0] ref_tz(input byte unsigned b[], input int n);
        logic [319:0] k;
        logic [31:0] r;
        k = KEY; r = '0;
        for (int i = 0; i < n; i++)
            for (int j = 7; j >= 0; j--) begin
                if (b[i][j]) r ^= k[319:288];
                k = k << 1;
            end
        return r;
    endfunction
    function automatic byte unsigned fb(input byte unsigned f[], input int i);
        return (i < f.size()) ? f[i] : 8'h00;
    endfunction
    function automatic logic [15:0] ref_csum(input byte unsigned f[]);
        logic [31:0] acc;
        logic [7:0]  hi, lo;
        acc = 0;
        for (int i = 14; i < f.size(); i += 2) begin
            hi = fb(f, i); lo = fb(f, i + 1);
            acc += {16'd0, hi, lo};
        end
        while (acc >> 16) acc = (acc & 32'hFFFF) + (acc >> 16);
        return acc[15:0];
    endfunction
    // hash type and hash of a frame (the RM looks at the first 64 bytes only)
    task automatic ref_rss(input byte unsigned f[], output int ht, output logic [31:0] h);
        byte unsigned t[];
        int off, n, l4;
        logic [15:0] et;
        et = {fb(f, 12), fb(f, 13)};
        ht = 0; h = 0;
        if (et == 16'h0800 && fb(f, 14) >> 4 == 4) begin
            l4 = (fb(f, 14) & 8'hF) == 5 && !(fb(f, 20) & 8'h20) && {fb(f, 20) & 8'h1F, fb(f, 21)} == 0 &&
                 (fb(f, 23) == 6 || fb(f, 23) == 17);
            off = 26; n = l4 ? 12 : 8;
        end else if (et == 16'h86DD && fb(f, 14) >> 4 == 6) begin
            l4 = fb(f, 20) == 6 || fb(f, 20) == 17;
            off = 22; n = l4 ? 36 : 32;
        end else return;
        t = new[n];
        for (int i = 0; i < n; i++) t[i] = fb(f, off + i);
        ht = l4 ? 2 : 1;
        h = ref_tz(t, n);
    endtask
    // a frame the host should get on port p
    task automatic expect_frame(input int p, input frame_t f, input int mcast);
        info_t x;
        ref_rss(f, x.htype, x.hash);
        x.mcast = mcast;
        x.qid = rxq_base[p] | ((x.htype != 0) ? (x.hash & (rxq_cnt[p] - 1)) : 0);
        x.csum = ref_csum(f);
        exp_q[p].push_back(f); exp_info[p].push_back(x);
    endtask

    function automatic frame_t mkframe(input int len, input logic [47:0] dst, input logic [47:0] src);
        frame_t f;
        f = new[len];
        for (int i = 0; i < len; i++) f[i] = $urandom;
        for (int i = 0; i < 6; i++) begin f[i] = dst[47 - 8*i -: 8]; f[6 + i] = src[47 - 8*i -: 8]; end
        if (len >= 14) begin f[12] = 8'h88; f[13] = 8'hB5; end
        return f;
    endfunction

    // H2C driver: one packet on qid, as qdma_noc_rm WIDE gives it: 1024-bit
    // beats of two 64 B halves, thi = the high half has data; qid and mty
    // (empty bytes of the last half) valid on the tlast beat only (junk before).
    // Bytes past the frame are junk here (nic_core must not send them).
    task automatic h2c_send(input frame_t f, input [11:0] qid);
        int n, halves, beats;
        n = f.size();
        halves = (n + 63) / 64;
        beats = (halves + 1) / 2;
        for (int b = 0; b < beats; b++) begin
            logic [1023:0] d;
            for (int i = 0; i < 128; i++) d[8*i +: 8] = (128*b + i < n) ? f[128*b + i] : 8'($urandom);
            @(posedge clk);
            while ($urandom % 6 == 0) @(posedge clk);
            h2c_tdata <= d; h2c_tlast <= (b == beats - 1);
            h2c_thi <= (2*b + 1 < halves);
            h2c_qid <= (b == beats - 1) ? qid : 12'($urandom);
            h2c_mty <= (b == beats - 1) ? 6'((64 - n % 64) % 64) : 6'($urandom);
            h2c_tvalid <= 1;
            do @(posedge clk); while (!h2c_tready);
            h2c_tvalid <= 0;
        end
    endtask

    localparam logic [47:0] MAC0 = 48'h02_0A_35_00_00_00, MAC1 = 48'h02_0A_35_00_00_01;
    localparam logic [47:0] BCAST = 48'hFF_FF_FF_FF_FF_FF, OTHER = 48'h02_11_22_33_44_55;

    // C2H checker
    always @(posedge clk) c2h_tready <= ($urandom % 4 != 0);
    always @(posedge clk) cmpt_tready <= ($urandom % 3 != 0);
    byte unsigned got [$];
    logic [15:0] cur_len; logic [11:0] cur_qid; logic in_pkt = 0;
    typedef struct { int qid; int len; int mcast; } hdr_t;
    hdr_t c2h_hdrs [$];
    int true_len_q [$], cmpt_len_q [$];      // frame lengths in C2H order; completion lengths
    info_t exp_ck_q [$], cmpt_ck_q [$];       // expected / completed checksum, hash, mcast in C2H order
    integer c2h_frames = 0, cmpt_frames = 0;
    logic [15:0] next_pkt_id = 1;
    always @(posedge clk) if (rstn && c2h_tvalid && c2h_tready) begin
        if (!in_pkt) begin
            cur_len = c2h_ctrl_len; cur_qid = c2h_ctrl_qid; got.delete();
            check(c2h_ctrl_has_cmpt, "has_cmpt");
        end else begin
            check(c2h_ctrl_len == cur_len && c2h_ctrl_qid == cur_qid, "ctrl_len/qid held through the packet");
        end
        // 1024-bit beats: the high half only with thi, which only a last beat may clear
        check(c2h_thi || c2h_tlast, "c2h thi 0 on a beat before the last");
        for (int i = 0; i < 64; i++) got.push_back(c2h_tdata[8*i +: 8]);
        if (c2h_thi) for (int i = 64; i < 128; i++) got.push_back(c2h_tdata[8*i +: 8]);
        in_pkt = !c2h_tlast;
        if (c2h_tlast) begin
            int q;
            q = port_of(cur_qid);
            check(q == 0 || q == 1, $sformatf("C2H qid %0d belongs to no port", cur_qid));
            if (q < 0) q = 0;
            check(got.size() == 64 * ((cur_len + 63) / 64), $sformatf("beats for len %0d: %0d bytes", cur_len, got.size()));
            if (exp_q[q].size() == 0) begin
                check(0, $sformatf("unexpected C2H frame on qid %0d len %0d", q, cur_len));
            end else begin
                frame_t e;
                info_t x;
                e = exp_q[q].pop_front();
                x = exp_info[q].pop_front();
                check(cur_qid == x.qid, $sformatf("port %0d len %0d: C2H qid %0d want %0d (hash type %0d hash %08x)",
                                                  q, e.size(), cur_qid, x.qid, x.htype, x.hash));
                // ctrl_len: the frame padded to whole beats (mty 0 on every beat)
                check(cur_len == 64 * ((e.size() + 63) / 64),
                      $sformatf("qid %0d: ctrl_len %0d want %0d (frame %0d padded)", q, cur_len,
                                64 * ((e.size() + 63) / 64), e.size()));
                for (int i = 0; i < e.size() && i < got.size(); i++)
                    if (got[i] != e[i]) begin
                        check(0, $sformatf("qid %0d len %0d: byte %0d is %02x want %02x", q, e.size(), i, got[i], e[i]));
                        break;
                    end
                for (int i = e.size(); i < got.size(); i++)
                    if (got[i] != 0) begin
                        check(0, $sformatf("qid %0d len %0d: padding byte %0d is %02x", q, e.size(), i, got[i]));
                        break;
                    end
                c2h_hdrs.push_back('{q, e.size(), x.mcast});
                true_len_q.push_back(e.size());
                exp_ck_q.push_back(x);
            end
            c2h_frames++;
        end
    end
    always @(posedge clk) if (rstn && cmpt_tvalid && cmpt_tready) begin
        hdr_t h;
        cmpt_frames++;
        check(cmpt_size == 2'd1, "cmpt_size");
        check(cmpt_wait_pld_pkt_id == next_pkt_id, $sformatf("pkt id %0d want %0d", cmpt_wait_pld_pkt_id, next_pkt_id));
        next_pkt_id++;
        check(cmpt_data[3] && cmpt_data[20] && cmpt_data[2:0] == 0, "cmpt fixed bits");
        if (c2h_hdrs.size() == 0) begin
            // the completion is queued at the first C2H beat, it may come before the last beat
        end
    end
    // completion length = the frame's exact length (the C2H packet is padded)
    always @(negedge clk) while (true_len_q.size() && cmpt_len_q.size()) begin
        int t, c;
        t = true_len_q.pop_front(); c = cmpt_len_q.pop_front();
        if ((t + 63) / 64 % 64 == 0) t = 64 * ((t + 63) / 64 + 1);   // padded (see above)
        check(c == t, $sformatf("cmpt len %0d want frame length %0d", c, t));
    end
    integer n_hashed = 0;
    always @(negedge clk) while (exp_ck_q.size() && cmpt_ck_q.size()) begin
        info_t e, c;
        e = exp_ck_q.pop_front(); c = cmpt_ck_q.pop_front();
        check(c.csum == e.csum, $sformatf("cmpt csum %04x want %04x", c.csum, e.csum));
        check(c.htype == e.htype && c.hash == e.hash,
              $sformatf("cmpt hash type %0d hash %08x want %0d %08x", c.htype, c.hash, e.htype, e.hash));
        check(c.mcast == e.mcast, $sformatf("cmpt mcast %0d want %0d", c.mcast, e.mcast));
        if (e.htype != 0) n_hashed++;
    end
    // completion contents against C2H order: compare by the order of first beats
    hdr_t sop_q [$];
    logic in_pkt2 = 0;
    always @(posedge clk) if (rstn && c2h_tvalid && c2h_tready) begin
        if (!in_pkt2) sop_q.push_back('{c2h_ctrl_qid, c2h_ctrl_len, 0});
        in_pkt2 = !c2h_tlast;
    end
    always @(posedge clk) if (rstn && cmpt_tvalid && cmpt_tready) begin
        if (sop_q.size() == 0) check(0, "completion without a C2H packet");
        else begin
            hdr_t h;
            h = sop_q.pop_front();
            check(cmpt_qid == h.qid, $sformatf("cmpt qid %0d want %0d", cmpt_qid, h.qid));
            // ctrl_len a multiple of 4 KiB: qdma_noc_rm's zero beat adds a buffer,
            // and the completion gives the padded length
            if (h.len % 4096 == 0)
                check(cmpt_data[19:4] == h.len + 64, $sformatf("cmpt len %0d vs ctrl_len %0d (padded)", cmpt_data[19:4], h.len));
            else
                check(64 * ((cmpt_data[19:4] + 63) / 64) == h.len,
                      $sformatf("cmpt len %0d vs ctrl_len %0d", cmpt_data[19:4], h.len));
            cmpt_len_q.push_back(cmpt_data[19:4]);
            check(cmpt_data[21] == (port_of(h.qid) == 1), $sformatf("cmpt port bit %0d for qid %0d", cmpt_data[21], h.qid));
            check(cmpt_data[25] == 1'b1 && cmpt_data[31:26] == 0 && cmpt_data[63:48] == 0 && cmpt_data[127:96] == 0,
                  "cmpt checksum-valid bit and zero fields");
            cmpt_ck_q.push_back('{cmpt_data[22], cmpt_qid, cmpt_data[24:23], cmpt_data[95:64], cmpt_data[47:32]});
        end
    end

    // ------------------------------------------------------------ the test
    integer sent_ok [2];
    task automatic wait_drain(input int cycles);
        repeat (cycles) @(posedge clk);
    endtask

    logic [31:0] v;
    logic [63:0] v64;
    initial begin
        h2c_tlast = 0; h2c_qid = 0; h2c_mty = 0; h2c_tdata = 0;
        rx_tvalid = 0;
        repeat (10) @(posedge clk);
        rstn <= 1;
        repeat (5) @(posedge clk);

        lr(16'h000, v); check(v == 32'h4E49_4331, "ID");
        lr(16'h00C, v); check(v == 3, "BUILD");
        lr(16'h114, v); check(v == 32'h0000_020A, "port 0 MAC_HI reset");
        lr(16'h210, v); check(v == 32'h3500_0001, "port 1 MAC_LO reset");
        lr(16'h11C, v); check(v == 16'h00AF, "PHY_STATUS 0");
        lr(16'h220, v); check(v == 16'h0034, "RX_DROPS 1");
        lw(16'h118, 32'h0000_0102); lr(16'h118, v); check(v == 32'h102 && phy0_ctrl == 16'h102, "PHY_CTRL 0");
        lw(16'h118, 0);
        lr(16'h004, v); check(v == 32'h0001_0006, $sformatf("VERSION %08x", v));
        lr(16'h064, v); check(v == 32'hF, $sformatf("FEATURES %08x", v));
        // flow control registers
        lr(16'h128, v); check(v == 32'h0040_0800 && fc0_ctrl == v, $sformatf("port 0 PAUSE_CTRL reset %08x", v));
        lr(16'h228, v); check(v == 32'h0040_0800 && fc1_ctrl == v, $sformatf("port 1 PAUSE_CTRL reset %08x", v));
        lw(16'h228, 32'hFFFF_FFFF); lr(16'h228, v);
        check(v == 32'h03FF_3FF3 && fc1_ctrl == v, $sformatf("port 1 PAUSE_CTRL mask %08x", v));
        lw(16'h228, 32'h0040_0800);
        lr(16'h12C, v); check(v == 32'h0001_2345, $sformatf("port 0 RX_OVF %08x", v));
        lr(16'h22C, v); check(v == 32'hFEDC_BA98, $sformatf("port 1 RX_OVF %08x", v));
        lr(16'h224, v); check(v == 1, $sformatf("port 1 RX_QCNT reset %0d", v));

        // 0. after reset both ports are quiet (PCTRL 0): an H2C frame to port 0 is
        //    dropped (TX_DROP), a frame arriving at port 1 is filtered, nothing reaches C2H
        lr(16'h100, v); check(v == 0, $sformatf("port 0 PCTRL reset %0x", v));
        lr(16'h200, v); check(v == 0, $sformatf("port 1 PCTRL reset %0x", v));
        begin
            frame_t f;
            beat_t b;
            f = mkframe(100, MAC1, MAC0); h2c_send(f, 0);
            f = mkframe(90, MAC1, MAC0);
            b = '0; for (int i = 0; i < 90; i++) b.data[8*i +: 8] = f[i];
            b.keep = {38'd0, {90{1'b1}}}; b.last = 1; cab[0].push_back(b);
        end
        wait_drain(500);
        check(c2h_frames == 0, "no C2H frame while the ports are quiet");
        lw(16'h100, 32'h3); lw(16'h200, 32'h3);

        // 1. port 0 -> cable -> port 1 -> C2H qid 1, and the other way, interleaved
        for (int k = 0; k < 120; k++) begin
            int p, len;
            frame_t f;
            p = $urandom % 2;
            case ($urandom % 6)
                0: len = 42;  1: len = 60;  2: len = 64 + $urandom % 3;
                3: len = 1 + $urandom % 1500 + 60;  4: len = 4096;  default: len = 60 + $urandom % 4037;
            endcase
            f = mkframe(len, p ? MAC0 : MAC1, p ? MAC1 : MAC0);
            expect_frame(1 - p, f, 0);
            h2c_send(f, 12'(p));
        end
        wait_drain(20000);
        check(exp_q[0].size() == 0 && exp_q[1].size() == 0,
              $sformatf("all frames reached the host (%0d, %0d left)", exp_q[0].size(), exp_q[1].size()));

        // 1b. the netdev's queues: TX_QBASE 248 / 249 (the qid only on the tlast beat)
        lw(16'h108, 248); lw(16'h208, 249);
        for (int k = 0; k < 60; k++) begin
            int p, len;
            frame_t f;
            p = $urandom % 2;
            case ($urandom % 4)
                0: len = 60;  1: len = 98;  2: len = 4096;  default: len = 60 + $urandom % 4037;
            endcase
            f = mkframe(len, p ? MAC0 : MAC1, p ? MAC1 : MAC0);
            expect_frame(1 - p, f, 0);
            h2c_send(f, 12'(248 + p));
        end
        wait_drain(10000);
        check(exp_q[0].size() == 0 && exp_q[1].size() == 0,
              $sformatf("qid 248/249 frames reached the host (%0d, %0d left)", exp_q[0].size(), exp_q[1].size()));
        lw(16'h108, 0); lw(16'h208, 1);

        // 2. filter: unknown unicast dropped, broadcast passes (mcast bit), too long dropped,
        //    an H2C packet on an unknown qid is dropped
        begin
            frame_t f;
            f = mkframe(100, OTHER, MAC0); h2c_send(f, 0);                       // filtered at port 1
            f = mkframe(200, BCAST, MAC0); expect_frame(1, f, 1); h2c_send(f, 0);
            f = mkframe(4097, MAC1, MAC0); h2c_send(f, 0);                       // too long at port 1
            f = mkframe(11000, MAC1, MAC0); h2c_send(f, 0);                      // past 160 beats: dropped as an H2C error
            f = mkframe(9000, MAC1, MAC0); h2c_send(f, 0);                       // too long at port 1 (MAX_LEN 4096)
            f = mkframe(300, MAC1, MAC0); h2c_send(f, 12'd7);                    // no port
            f = mkframe(64, MAC1, MAC0); expect_frame(1, f, 0); h2c_send(f, 0);
        end
        wait_drain(5000);
        check(exp_q[1].size() == 0, "broadcast and the frame after the drops arrived");

        // 3. promiscuous port 1: the unknown unicast passes
        lw(16'h200, 32'h7);
        begin
            frame_t f;
            f = mkframe(77, OTHER, MAC0); expect_frame(1, f, 0); h2c_send(f, 0);
        end
        wait_drain(2000);
        check(exp_q[1].size() == 0, "promiscuous");
        lw(16'h200, 32'h3);

        // 4. hairpin with MAC swap on port 1: H2C on port 0 -> port 1 turns it around ->
        //    port 0 RX (dst after the swap = the original src = MAC0) -> C2H qid 0
        lw(16'h200, 32'h1B);                  // rx_en tx_en hairpin swap
        for (int k = 0; k < 20; k++) begin
            frame_t f, e;
            int len;
            len = 60 + $urandom % 2000;
            f = mkframe(len, OTHER, MAC0);    // dst need not match: hairpin comes before the filter
            e = new[len](f);
            for (int i = 0; i < 6; i++) begin e[i] = f[6 + i]; e[6 + i] = f[i]; end
            expect_frame(0, e, 0);
            h2c_send(f, 0);
        end
        wait_drain(10000);
        check(exp_q[0].size() == 0, $sformatf("hairpin frames back on qid 0 (%0d left)", exp_q[0].size()));
        lw(16'h200, 32'h3);

        // 5. tx_en 0 on port 0: H2C to it is dropped and counted
        lw(16'h100, 32'h1);
        begin frame_t f; f = mkframe(100, MAC1, MAC0); h2c_send(f, 0); end
        wait_drain(500);
        lw(16'h100, 32'h3);

        // 6. C2H status drop counted per port
        @(posedge clk); c2h_sts_valid <= 1; c2h_sts_drop <= 1; c2h_sts_qid <= 1;
        @(posedge clk); c2h_sts_valid <= 0; c2h_sts_drop <= 0;
        repeat (3) @(posedge clk);

        // 7. malformed frames straight onto port 1's RX (as from the MAC, past the
        //    cable model): an empty last beat, an empty beat in the middle, a
        //    10-byte frame, a frame split over two half-filled 1024-bit beats
        //    (the DCMAC's converter fills every beat but the last; since
        //    0x00010006 such a frame is malformed). All four dropped and counted;
        //    the frame after them passes.
        begin
            frame_t f;
            beat_t b;
            // a: 200 B (128 + 72) then an empty tlast beat
            f = mkframe(200, MAC1, MAC0);
            b = '0; for (int i = 0; i < 128; i++) b.data[8*i +: 8] = f[i]; b.keep = '1; cab[0].push_back(b);
            b = '0; for (int i = 0; i < 72; i++) b.data[8*i +: 8] = f[128 + i];
            b.keep = {56'd0, {72{1'b1}}}; cab[0].push_back(b);
            b = '0; b.last = 1; cab[0].push_back(b);
            // b: 10 bytes
            f = mkframe(10, MAC1, MAC0);
            b = '0; for (int i = 0; i < 10; i++) b.data[8*i +: 8] = f[i]; b.keep = {118'd0, {10{1'b1}}}; b.last = 1;
            cab[0].push_back(b);
            // c: 128 B, an empty beat, 50 B
            f = mkframe(178, MAC1, MAC0);
            b = '0; for (int i = 0; i < 128; i++) b.data[8*i +: 8] = f[i]; b.keep = '1; cab[0].push_back(b);
            b = '0; cab[0].push_back(b);
            b = '0; for (int i = 0; i < 50; i++) b.data[8*i +: 8] = f[128 + i];
            b.keep = {78'd0, {50{1'b1}}}; b.last = 1; cab[0].push_back(b);
            // d: 128 B as 64 + 64 in two 1024-bit beats: malformed
            f = mkframe(128, MAC1, MAC0);
            b = '0; for (int i = 0; i < 64; i++) b.data[8*i +: 8] = f[i]; b.keep = {64'd0, {64{1'b1}}}; cab[0].push_back(b);
            b = '0; for (int i = 0; i < 64; i++) b.data[8*i +: 8] = f[64 + i]; b.keep = {64'd0, {64{1'b1}}}; b.last = 1;
            cab[0].push_back(b);
            // e: an ordinary frame after them
            f = mkframe(1500, MAC1, MAC0); expect_frame(1, f, 0);
            for (int k = 0; k < 12; k++) begin
                b = '0;
                for (int i = 0; i < 128; i++) if (128*k + i < 1500) begin b.data[8*i +: 8] = f[128*k + i]; b.keep[i] = 1; end
                b.last = (k == 11);
                cab[0].push_back(b);
            end
        end
        wait_drain(3000);
        check(exp_q[1].size() == 0, $sformatf("frames after the malformed ones arrived (%0d left)", exp_q[1].size()));

        // 8. jumbo: MAX_LEN 9018, frames up to 9018 B both ways (several C2H buffers on the host)
        lw(16'h028, 9018);
        for (int k = 0; k < 12; k++) begin
            int p, len;
            frame_t f;
            p = k % 2;
            case (k % 4) 0: len = 9018; 1: len = 9000; 2: len = 8193; default: len = 4097 + $urandom % 4900; endcase
            f = mkframe(len, p ? MAC0 : MAC1, p ? MAC1 : MAC0);
            expect_frame(1 - p, f, 0);
            h2c_send(f, 12'(p));
        end
        wait_drain(20000);
        check(exp_q[0].size() == 0 && exp_q[1].size() == 0,
              $sformatf("jumbo frames reached the host (%0d, %0d left)", exp_q[0].size(), exp_q[1].size()));
        lw(16'h028, 4096);

        // 9. RSS: port 0 on queues 16..17 (RX_QCNT 2), port 1 on 8..11 (RX_QCNT 4); IPv4 / IPv6
        //    TCP, UDP, fragments, options, extension headers, ARP, a bad IP version; random
        //    addresses and ports; the hash and queue against the reference model
        lw(16'h104, 16); lw(16'h124, 2); lw(16'h204, 8); lw(16'h224, 4);
        rxq_base = '{16, 8}; rxq_cnt = '{2, 4};
        lr(16'h224, v); check(v == 4, $sformatf("port 1 RX_QCNT %0d", v));
        begin
            int per_q [32];
            foreach (per_q[i]) per_q[i] = 0;
            for (int k = 0; k < 400; k++) begin
                int p, len, kind, ht;
                logic [31:0] h;
                frame_t f;
                p = $urandom % 2;
                kind = $urandom % 10;
                len = (k % 7 == 0) ? 60 + $urandom % 4 : 60 + $urandom % 1500;
                f = mkframe(len, p ? MAC0 : MAC1, p ? MAC1 : MAC0);
                case (kind)
                    0, 1, 2, 3, 4: begin                          // IPv4: TCP, UDP, fragment, options, other proto
                        f[12] = 8'h08; f[13] = 8'h00;
                        f[14] = (kind == 3) ? 8'h46 : 8'h45;
                        f[20] = (kind == 2) ? (($urandom % 2) ? 8'h20 : 8'h40) : 8'h40;
                        f[21] = (kind == 2 && f[20] == 8'h40) ? 8'h10 : 8'h00;
                        f[23] = (kind == 1) ? 8'd17 : (kind == 4) ? 8'd1 : 8'd6;
                    end
                    5, 6, 7: begin                                // IPv6: TCP, UDP, hop-by-hop
                        f[12] = 8'h86; f[13] = 8'hDD;
                        f[14] = 8'h60 | (f[14] & 8'h0F);
                        f[20] = (kind == 5) ? 8'd6 : (kind == 6) ? 8'd17 : 8'd0;
                    end
                    8: begin f[12] = 8'h08; f[13] = 8'h06; end    // ARP
                    default: begin f[12] = 8'h08; f[13] = 8'h00; f[14] = 8'h65; end  // not version 4
                endcase
                ref_rss(f, ht, h);
                per_q[(rxq_base[1-p] | ((ht != 0) ? (h & (rxq_cnt[1-p] - 1)) : 0)) & 31]++;
                expect_frame(1 - p, f, 0);
                h2c_send(f, 12'(p));
            end
            wait_drain(30000);
            check(exp_q[0].size() == 0 && exp_q[1].size() == 0,
                  $sformatf("RSS frames reached the host (%0d, %0d left)", exp_q[0].size(), exp_q[1].size()));
            $display("RSS frames per queue: q16 %0d q17 %0d, q8 %0d q9 %0d q10 %0d q11 %0d",
                     per_q[16], per_q[17], per_q[8], per_q[9], per_q[10], per_q[11]);
            check(per_q[17] > 10 && per_q[9] > 10 && per_q[10] > 10 && per_q[11] > 10, "RSS uses every queue");
        end
        // C2H status drops are counted for the port's whole queue range
        begin
            int qs [3] = '{10, 17, 12};
            for (int i = 0; i < 3; i++) begin
                @(posedge clk); c2h_sts_valid <= 1; c2h_sts_drop <= 1; c2h_sts_qid <= 12'(qs[i]);
                @(posedge clk); c2h_sts_valid <= 0; c2h_sts_drop <= 0;
            end
            repeat (3) @(posedge clk);
        end
        lw(16'h104, 0); lw(16'h124, 1); lw(16'h204, 1); lw(16'h224, 1);
        rxq_base = '{0, 1}; rxq_cnt = '{1, 1};

        // the reference model against Microsoft's RSS verification vector
        begin
            byte unsigned t[];
            t = new[12]('{66, 9, 149, 187, 161, 142, 100, 80, 8'h0a, 8'hea, 8'h06, 8'he6});
            check(ref_tz(t, 12) == 32'h51ccc178, $sformatf("reference Toeplitz 4-tuple %08x", ref_tz(t, 12)));
            check(ref_tz(t, 8) == 32'h323e8fc2, $sformatf("reference Toeplitz addresses %08x", ref_tz(t, 8)));
        end

        // counters
        lr64(16'h038, v64); check(v64 == 1, $sformatf("H2C_ZERO %0d (the 11000 B packet)", v64));
        lr64(16'h298, v64); check(v64 == 4, $sformatf("port 1 RX_MALFORMED %0d", v64));
        lr64(16'h198, v64); check(v64 == 0, $sformatf("port 0 RX_MALFORMED %0d", v64));
        lr64(16'h030, v64); check(v64 == 1, $sformatf("H2C_NOPORT %0d", v64));
        lr64(16'h268, v64); check(v64 == 2, $sformatf("port 1 RX_FILTERED %0d (quiet port, unknown MAC)", v64));
        lr64(16'h270, v64); check(v64 == 2, $sformatf("port 1 RX_TOOLONG %0d (the 4097 B and 9000 B frames)", v64));
        lr64(16'h278, v64); check(v64 == 20, $sformatf("port 1 HAIRPIN %0d", v64));
        lr64(16'h188, v64); check(v64 == 2, $sformatf("port 0 TX_DROP %0d (quiet port, tx_en 0)", v64));
        lr64(16'h290, v64); check(v64 == 2, $sformatf("port 1 C2H_DROP %0d (qid 1, qid 10)", v64));
        lr64(16'h190, v64); check(v64 == 1, $sformatf("port 0 C2H_DROP %0d (qid 17)", v64));
        lr64(16'h058, v64); check(v64 == c2h_frames, $sformatf("CMPT_SENT %0d, C2H frames %0d", v64, c2h_frames));
        // flow control and stall counters
        @(posedge clk); fc0_xoff <= 1; repeat (100) @(posedge clk); fc0_xoff <= 0;
        @(posedge clk); fc1_txp <= 1;  repeat (50) @(posedge clk);  fc1_txp <= 0;
        lr64(16'h1A0, v64); check(v64 == 100, $sformatf("port 0 XOFF_CYC %0d", v64));
        lr64(16'h2A0, v64); check(v64 == 0, $sformatf("port 1 XOFF_CYC %0d", v64));
        lr64(16'h2A8, v64); check(v64 == 50, $sformatf("port 1 PAUSED_CYC %0d", v64));
        lr64(16'h1A8, v64); check(v64 == 0, $sformatf("port 0 PAUSED_CYC %0d", v64));
        lr64(16'h068, v64); check(v64 > 0, $sformatf("C2H_STALL %0d (random C2H backpressure)", v64));
        $display("C2H_STALL %0d", v64);
        lr64(16'h070, v64); check(v64 > 0, $sformatf("CMPT_STALL %0d (random completion backpressure)", v64));
        $display("CMPT_STALL %0d", v64);
        lr64(16'h078, v64); $display("CMPT_WAIT %0d", v64);
        lr(16'h130, v); check(v <= 256, $sformatf("port 0 RXQ_PEAK %0d", v));
        $display("RXQ_PEAK port 0: %0d beats", v);
        lr(16'h230, v); check(v > 0 && v <= 256, $sformatf("port 1 RXQ_PEAK %0d", v));
        $display("RXQ_PEAK port 1: %0d beats", v);
        begin
            logic [63:0] tx0, rx1, tx1, rx0;
            lr64(16'h140, tx0); lr64(16'h250, rx1); lr64(16'h240, tx1); lr64(16'h150, rx0);
            check(tx0 + 6 == rx1 && tx1 == rx0, $sformatf("frames tx0 %0d rx1 %0d tx1 %0d rx0 %0d", tx0, rx1, tx1, rx0));
        end
        check(cmpt_frames == c2h_frames, $sformatf("completions %0d, C2H frames %0d", cmpt_frames, c2h_frames));
        lw(16'h020, 1);
        lr64(16'h140, v64); check(v64 == 0, "clear");
        lr64(16'h1A0, v64); check(v64 == 0, "clear XOFF_CYC");
        lr64(16'h068, v64); check(v64 < 64, $sformatf("clear C2H_STALL %0d", v64));
        lr(16'h230, v); check(v == 0, $sformatf("clear RXQ_PEAK %0d", v));

        check(n_hashed > 100, $sformatf("completions with a hash checked: %0d", n_hashed));
        $display("C2H frames %0d, completions %0d, %0d with a hash", c2h_frames, cmpt_frames, n_hashed);
        if (errors == 0) $display("PASS: tb_nic_core");
        else             $display("FAIL: tb_nic_core, %0d errors", errors);
        $finish;
    end
    initial begin #20000000; $display("FAIL: tb_nic_core timeout"); $finish; end
endmodule
