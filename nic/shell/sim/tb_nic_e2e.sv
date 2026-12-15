// End-to-end test of the NIC RM datapath as built (RM 12): CPM model <->
// qdma_noc_bridge (static, DMA clock) <-> NoC model (noc_ch of tb_qdma_noc.sv)
// <-> nic_bd (qdma_noc_rm WIDE + nic_core, RM clock) with port 0 TX cabled to
// port 1 RX and port 1 TX to port 0 RX (FIFOs with stalls, as a DCMAC RX: no
// backpressure into the cable is modelled by large FIFOs).
// Traffic like an iperf3 run between two cards: TCP/IPv4 frames of 9014 B on
// four H2C qids of port 0 (TX_QBASE 240), back to back, and 66 B ACK frames on
// four H2C qids of port 1 (TX_QBASE 248); RSS over 4 C2H queues per port
// (RX_QID 240 / 248, RX_QCNT 4); MAX_LEN 9018; pause enabled as the driver
// sets it. CPM C2H and completion sides with random and long backpressure.
// Checks on the CPM side: every C2H packet (ctrl_len, beats, mty, data, zero
// padding, qid in the port's RSS set and as the reference hash gives it),
// completions (pkt id order, qid, length, port bit, checksum), the sticky
// framing flags of both bridge halves and nic_core's EVT and counters.
//   run_tb_nic_e2e.sh <work dir> [fast|stress|stall|mix ...] (mix: random sizes and flows)
`timescale 1ns / 1ps

module tb_nic_e2e;
    string mode;
    integer n_data, n_ack, p_c2h, p_cmpt, p_h2c, long_stall;
    reg dma_clk = 0, rm_clk = 0;
    always #1.282 dma_clk = ~dma_clk;          // 390 MHz
    always #2.0   rm_clk  = ~rm_clk;           // 250 MHz
    reg rstn_noc = 0, rstn_st = 0, rstn_rm = 0;

    // ---------------------------------------------------------------- CPM side
    reg  [511:0] cpm_h2c_tdata = 0; reg cpm_h2c_tvalid = 0, cpm_h2c_tlast = 0; wire cpm_h2c_tready;
    reg  [11:0]  cpm_h2c_qid = 0; reg [5:0] cpm_h2c_mty = 0;
    wire [511:0] cpm_c2h_tdata; wire [31:0] cpm_c2h_tcrc; wire cpm_c2h_ctrl_marker; wire [2:0] cpm_c2h_ctrl_port_id;
    wire [15:0]  cpm_c2h_ctrl_len; wire [11:0] cpm_c2h_ctrl_qid; wire cpm_c2h_ctrl_has_cmpt; wire [5:0] cpm_c2h_mty;
    wire         cpm_c2h_tvalid, cpm_c2h_tlast; wire [6:0] cpm_c2h_ecc;
    reg          cpm_c2h_tready = 0;
    wire [511:0] cpm_cmpt_data; wire [15:0] cpm_cmpt_dpar; wire cpm_cmpt_tvalid; reg cpm_cmpt_tready = 0;
    wire [1:0]   cpm_cmpt_size; wire [2:0] cpm_cmpt_col_idx, cpm_cmpt_err_idx; wire [12:0] cpm_cmpt_qid;
    wire [1:0]   cpm_cmpt_cmpt_type; wire [15:0] cpm_cmpt_wait_pld_pkt_id; wire [2:0] cpm_cmpt_port_id;
    wire         cpm_cmpt_marker, cpm_cmpt_user_trig, cpm_cmpt_no_wrb_marker;
    wire [3:0]   st_status;

    // NoC
    wire st_h2c0_v, st_h2c0_r, st_h2c0_l, st_h2c1_v, st_h2c1_r, st_h2c1_l, st_evt_v, st_evt_r, st_evt_l;
    wire [511:0] st_h2c0_d, st_h2c1_d; wire [255:0] st_evt_d;
    wire st_c2h0_v, st_c2h0_r, st_c2h0_l, st_c2h1_v, st_c2h1_r, st_c2h1_l, st_cmpt_v, st_cmpt_r, st_cmpt_l, st_cmd_v, st_cmd_r, st_cmd_l;
    wire [511:0] st_c2h0_d, st_c2h1_d, st_cmpt_d; wire [255:0] st_cmd_d;
    wire rm_h2c0_v, rm_h2c0_r, rm_h2c0_l, rm_h2c1_v, rm_h2c1_r, rm_h2c1_l, rm_evt_v, rm_evt_r, rm_evt_l;
    wire [511:0] rm_h2c0_d, rm_h2c1_d; wire [255:0] rm_evt_d;
    wire rm_c2h0_v, rm_c2h0_r, rm_c2h0_l, rm_c2h1_v, rm_c2h1_r, rm_c2h1_l, rm_cmpt_v, rm_cmpt_r, rm_cmpt_l, rm_cmd_v, rm_cmd_r, rm_cmd_l;
    wire [511:0] rm_c2h0_d, rm_c2h1_d, rm_cmpt_d; wire [255:0] rm_cmd_d;
    wire [63:0] k64 = {64{1'b1}}; wire [31:0] k32 = {32{1'b1}};

    qdma_noc_bridge #(.STAGES(2)) dut_st (
        .clk(dma_clk), .rstn(rstn_st),
        .cpm_h2c_tdata(cpm_h2c_tdata), .cpm_h2c_tcrc(32'd0), .cpm_h2c_tvalid(cpm_h2c_tvalid),
        .cpm_h2c_tlast(cpm_h2c_tlast), .cpm_h2c_tready(cpm_h2c_tready), .cpm_h2c_qid(cpm_h2c_qid),
        .cpm_h2c_port_id(3'd0), .cpm_h2c_err(1'b0), .cpm_h2c_mdata(32'd0),
        .cpm_h2c_mty(cpm_h2c_mty), .cpm_h2c_zero_byte(1'b0),
        .cpm_c2h_tdata(cpm_c2h_tdata), .cpm_c2h_tcrc(cpm_c2h_tcrc), .cpm_c2h_ctrl_marker(cpm_c2h_ctrl_marker),
        .cpm_c2h_ctrl_port_id(cpm_c2h_ctrl_port_id), .cpm_c2h_ctrl_len(cpm_c2h_ctrl_len),
        .cpm_c2h_ctrl_qid(cpm_c2h_ctrl_qid), .cpm_c2h_ctrl_has_cmpt(cpm_c2h_ctrl_has_cmpt),
        .cpm_c2h_mty(cpm_c2h_mty), .cpm_c2h_tvalid(cpm_c2h_tvalid), .cpm_c2h_tlast(cpm_c2h_tlast),
        .cpm_c2h_tready(cpm_c2h_tready), .cpm_c2h_ecc(cpm_c2h_ecc),
        .cpm_cmpt_data(cpm_cmpt_data), .cpm_cmpt_dpar(cpm_cmpt_dpar), .cpm_cmpt_tvalid(cpm_cmpt_tvalid),
        .cpm_cmpt_tready(cpm_cmpt_tready), .cpm_cmpt_size(cpm_cmpt_size),
        .cpm_cmpt_col_idx(cpm_cmpt_col_idx), .cpm_cmpt_err_idx(cpm_cmpt_err_idx), .cpm_cmpt_qid(cpm_cmpt_qid),
        .cpm_cmpt_cmpt_type(cpm_cmpt_cmpt_type), .cpm_cmpt_wait_pld_pkt_id(cpm_cmpt_wait_pld_pkt_id),
        .cpm_cmpt_port_id(cpm_cmpt_port_id), .cpm_cmpt_marker(cpm_cmpt_marker), .cpm_cmpt_user_trig(cpm_cmpt_user_trig),
        .cpm_cmpt_no_wrb_marker(cpm_cmpt_no_wrb_marker),
        .cpm_c2h_sts_valid(1'b0), .cpm_c2h_sts_drop(1'b0), .cpm_c2h_sts_qid(12'd0),
        .cpm_c2h_sts_last(1'b0), .cpm_c2h_sts_status_cmp(1'b0), .cpm_c2h_sts_error(1'b0),
        .cpm_irq_valid(), .cpm_irq_vec(), .cpm_irq_fnc(), .cpm_irq_ack(1'b0), .cpm_irq_fail(1'b0),
        .cpm_dsc_sts_valid(1'b0), .cpm_dsc_sts_rdy(), .cpm_dsc_sts_byp(1'b0),
        .cpm_dsc_sts_dir(1'b0), .cpm_dsc_sts_mm(1'b0), .cpm_dsc_sts_qid(12'd0),
        .cpm_dsc_sts_avl(16'd0), .cpm_dsc_sts_pidx(16'd0), .cpm_dsc_sts_port_id(3'd0),
        .cpm_dsc_sts_qinv(1'b0), .cpm_dsc_sts_irq_arm(1'b0), .cpm_dsc_sts_error(1'b0), .cpm_dsc_sts_qen(1'b0),
        .cpm_qsts_vld(1'b0), .cpm_qsts_rdy(), .cpm_qsts_op(8'd0),
        .cpm_qsts_data(64'd0), .cpm_qsts_port_id(3'd0), .cpm_qsts_qid(13'd0),
        .cpm_crdt_valid(), .cpm_crdt_rdy(1'b1), .cpm_crdt_dir(), .cpm_crdt_crdt(), .cpm_crdt_qid(), .cpm_crdt_fence(),
        .m_h2c0_tvalid(st_h2c0_v), .m_h2c0_tready(st_h2c0_r), .m_h2c0_tdata(st_h2c0_d), .m_h2c0_tkeep(), .m_h2c0_tlast(st_h2c0_l),
        .m_h2c1_tvalid(st_h2c1_v), .m_h2c1_tready(st_h2c1_r), .m_h2c1_tdata(st_h2c1_d), .m_h2c1_tkeep(), .m_h2c1_tlast(st_h2c1_l),
        .m_evt_tvalid(st_evt_v), .m_evt_tready(st_evt_r), .m_evt_tdata(st_evt_d), .m_evt_tkeep(), .m_evt_tlast(st_evt_l),
        .s_c2h0_tvalid(st_c2h0_v), .s_c2h0_tready(st_c2h0_r), .s_c2h0_tdata(st_c2h0_d), .s_c2h0_tkeep(k64), .s_c2h0_tlast(st_c2h0_l),
        .s_c2h1_tvalid(st_c2h1_v), .s_c2h1_tready(st_c2h1_r), .s_c2h1_tdata(st_c2h1_d), .s_c2h1_tkeep(k64), .s_c2h1_tlast(st_c2h1_l),
        .s_cmpt_tvalid(st_cmpt_v), .s_cmpt_tready(st_cmpt_r), .s_cmpt_tdata(st_cmpt_d), .s_cmpt_tkeep(k64), .s_cmpt_tlast(st_cmpt_l),
        .s_cmd_tvalid(st_cmd_v), .s_cmd_tready(st_cmd_r), .s_cmd_tdata(st_cmd_d), .s_cmd_tkeep(k32), .s_cmd_tlast(st_cmd_l),
        .status(st_status));

    noc_ch #(512) n_h2c0 (dma_clk, rstn_noc, st_h2c0_v, st_h2c0_r, st_h2c0_d, st_h2c0_l, rm_clk, rm_h2c0_v, rm_h2c0_r, rm_h2c0_d, rm_h2c0_l);
    noc_ch #(512) n_h2c1 (dma_clk, rstn_noc, st_h2c1_v, st_h2c1_r, st_h2c1_d, st_h2c1_l, rm_clk, rm_h2c1_v, rm_h2c1_r, rm_h2c1_d, rm_h2c1_l);
    noc_ch #(256) n_evt  (dma_clk, rstn_noc, st_evt_v,  st_evt_r,  st_evt_d,  st_evt_l,  rm_clk, rm_evt_v,  rm_evt_r,  rm_evt_d,  rm_evt_l);
    noc_ch #(512) n_c2h0 (rm_clk, rstn_noc, rm_c2h0_v, rm_c2h0_r, rm_c2h0_d, rm_c2h0_l, dma_clk, st_c2h0_v, st_c2h0_r, st_c2h0_d, st_c2h0_l);
    noc_ch #(512) n_c2h1 (rm_clk, rstn_noc, rm_c2h1_v, rm_c2h1_r, rm_c2h1_d, rm_c2h1_l, dma_clk, st_c2h1_v, st_c2h1_r, st_c2h1_d, st_c2h1_l);
    noc_ch #(512) n_cmpt (rm_clk, rstn_noc, rm_cmpt_v, rm_cmpt_r, rm_cmpt_d, rm_cmpt_l, dma_clk, st_cmpt_v, st_cmpt_r, st_cmpt_d, st_cmpt_l);
    noc_ch #(256) n_cmd  (rm_clk, rstn_noc, rm_cmd_v,  rm_cmd_r,  rm_cmd_d,  rm_cmd_l,  dma_clk, st_cmd_v,  st_cmd_r,  st_cmd_d,  st_cmd_l);

    // ---------------------------------------------------------------- RM (nic_bd as in the build)
    wire [1023:0] tx_tdata [2]; wire [127:0] tx_tkeep [2]; wire [1:0] tx_tlast, tx_tvalid; reg [1:0] tx_tready = 0;
    reg  [1023:0] rx_tdata [2]; reg  [127:0] rx_tkeep [2]; reg  [1:0] rx_tlast = 0, rx_tvalid = 0; wire [1:0] rx_tready;
    wire [15:0] phy0_ctrl, phy1_ctrl; wire [31:0] fc0_ctrl, fc1_ctrl;
    reg  [15:0] awaddr = 0, araddr = 0; reg awvalid = 0, wvalid = 0, arvalid = 0; reg [31:0] wdata = 0;
    wire awready, wready, bvalid, arready, rvalid; wire [1:0] bresp, rresp; wire [31:0] rdata;
    wire [511:0] rm_c2h0_kd, rm_c2h1_kd, rm_cmpt_kd;
    nic_bd #(.BUILD(12)) dut_rm (
        .clk(rm_clk),
        .s_h2c0_tvalid(rm_h2c0_v), .s_h2c0_tready(rm_h2c0_r), .s_h2c0_tdata(rm_h2c0_d), .s_h2c0_tkeep(k64), .s_h2c0_tlast(rm_h2c0_l),
        .s_h2c1_tvalid(rm_h2c1_v), .s_h2c1_tready(rm_h2c1_r), .s_h2c1_tdata(rm_h2c1_d), .s_h2c1_tkeep(k64), .s_h2c1_tlast(rm_h2c1_l),
        .s_evt_tvalid(rm_evt_v), .s_evt_tready(rm_evt_r), .s_evt_tdata(rm_evt_d), .s_evt_tkeep(k32), .s_evt_tlast(rm_evt_l),
        .m_c2h0_tvalid(rm_c2h0_v), .m_c2h0_tready(rm_c2h0_r), .m_c2h0_tdata(rm_c2h0_d), .m_c2h0_tkeep(), .m_c2h0_tlast(rm_c2h0_l),
        .m_c2h1_tvalid(rm_c2h1_v), .m_c2h1_tready(rm_c2h1_r), .m_c2h1_tdata(rm_c2h1_d), .m_c2h1_tkeep(), .m_c2h1_tlast(rm_c2h1_l),
        .m_cmpt_tvalid(rm_cmpt_v), .m_cmpt_tready(rm_cmpt_r), .m_cmpt_tdata(rm_cmpt_d), .m_cmpt_tkeep(), .m_cmpt_tlast(rm_cmpt_l),
        .m_cmd_tvalid(rm_cmd_v), .m_cmd_tready(rm_cmd_r), .m_cmd_tdata(rm_cmd_d), .m_cmd_tkeep(), .m_cmd_tlast(rm_cmd_l),
        .s_rx0_tvalid(rx_tvalid[0]), .s_rx0_tready(rx_tready[0]), .s_rx0_tdata(rx_tdata[0]), .s_rx0_tkeep(rx_tkeep[0]), .s_rx0_tlast(rx_tlast[0]),
        .m_tx0_tvalid(tx_tvalid[0]), .m_tx0_tready(tx_tready[0]), .m_tx0_tdata(tx_tdata[0]), .m_tx0_tkeep(tx_tkeep[0]), .m_tx0_tlast(tx_tlast[0]),
        .s_rx1_tvalid(rx_tvalid[1]), .s_rx1_tready(rx_tready[1]), .s_rx1_tdata(rx_tdata[1]), .s_rx1_tkeep(rx_tkeep[1]), .s_rx1_tlast(rx_tlast[1]),
        .m_tx1_tvalid(tx_tvalid[1]), .m_tx1_tready(tx_tready[1]), .m_tx1_tdata(tx_tdata[1]), .m_tx1_tkeep(tx_tkeep[1]), .m_tx1_tlast(tx_tlast[1]),
        .rx0_drop_count(16'd0), .phy0_ctrl(phy0_ctrl), .phy0_status(16'h0005), .fc0_ctrl(fc0_ctrl), .fc0_rx(33'd0), .fc0_txp(1'b0),
        .rx1_drop_count(16'd0), .phy1_ctrl(phy1_ctrl), .phy1_status(16'h0005), .fc1_ctrl(fc1_ctrl), .fc1_rx(33'd0), .fc1_txp(1'b0),
        .rstn(rstn_rm),
        .s_axil_awaddr(awaddr), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
        .s_axil_wdata(wdata), .s_axil_wstrb(4'hF), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
        .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(1'b1),
        .s_axil_araddr(araddr), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
        .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(1'b1));

    integer errors = 0;
    task automatic fail(input string s);
        errors++;
        if (errors <= 25) $display("[%0t] ERROR %s", $time, s);
    endtask

    // AXI-Lite (RM clock)
    task automatic lw(input [15:0] a, input [31:0] d);
        @(posedge rm_clk);
        awaddr <= a; wdata <= d; awvalid <= 1; wvalid <= 1;
        do @(posedge rm_clk); while (!(awready && wready));
        awvalid <= 0; wvalid <= 0;
        while (!bvalid) @(posedge rm_clk);
        @(posedge rm_clk);
    endtask
    task automatic lr(input [15:0] a, output [31:0] d);
        @(posedge rm_clk);
        araddr <= a; arvalid <= 1;
        do @(posedge rm_clk); while (!arready);
        arvalid <= 0;
        while (!rvalid) @(posedge rm_clk);
        d = rdata;
        @(posedge rm_clk);
    endtask
    task automatic lr64(input [15:0] a, output [63:0] d);
        logic [31:0] lo, hi;
        lr(a, lo); lr(a + 4, hi); d = {hi, lo};
    endtask

    // ---------------------------------------------------------------- cables (DCMAC model)
    typedef struct packed { logic last; logic [127:0] keep; logic [1023:0] data; } beat_t;
    beat_t cab [2][$];
    integer p_cab = 10;
    for (genvar p = 0; p < 2; p++) begin : g_cab
        always @(posedge rm_clk) begin
            tx_tready[p] <= (cab[p].size() < 512) && (($urandom % 100) >= p_cab);
            if (tx_tvalid[p] && tx_tready[p]) cab[p].push_back('{tx_tlast[p], tx_tkeep[p], tx_tdata[p]});
        end
        always @(posedge rm_clk) begin
            if (!rstn_rm) rx_tvalid[1-p] <= 0;
            else begin
                if (rx_tvalid[1-p] && rx_tready[1-p]) rx_tvalid[1-p] <= 0;
                if ((!rx_tvalid[1-p] || rx_tready[1-p]) && cab[p].size() > 0 && (($urandom % 100) >= p_cab)) begin
                    beat_t b;
                    b = cab[p].pop_front();
                    for (int i = 0; i < 128; i++) if (!b.keep[i]) b.data[8*i +: 8] = 8'hA5 ^ 8'(i);
                    rx_tdata[1-p] <= b.data; rx_tkeep[1-p] <= b.keep; rx_tlast[1-p] <= b.last;
                    rx_tvalid[1-p] <= 1;
                end
            end
        end
    end

    // ---------------------------------------------------------------- frames, reference models
    typedef byte unsigned frame_t[];
    localparam logic [47:0] MAC0 = 48'h02_0A_35_00_00_00, MAC1 = 48'h02_0A_35_00_00_01;
    localparam int RXQ [2] = '{240, 248};
    localparam logic [319:0] KEY =
        320'h6d5a56da255b0ec24167253d43a38fb0d0ca2bcbae7b30b477cb2da38030f20c6a42b73bbeac01fa;
    function automatic logic [31:0] ref_tz(input byte unsigned b[], input int n);
        logic [319:0] k; logic [31:0] r;
        k = KEY; r = '0;
        for (int i = 0; i < n; i++)
            for (int j = 7; j >= 0; j--) begin
                if (b[i][j]) r ^= k[319:288];
                k = k << 1;
            end
        return r;
    endfunction
    function automatic logic [15:0] ref_csum(input byte unsigned f[]);
        logic [31:0] acc;
        acc = 0;
        for (int i = 14; i < f.size(); i += 2) acc += {16'd0, f[i], (i + 1 < f.size()) ? f[i + 1] : 8'h00};
        while (acc >> 16) acc = (acc & 32'hFFFF) + (acc >> 16);
        return acc[15:0];
    endfunction
    // TCP/IPv4, no options, DF: RSS 4-tuple; flow = (sport, dport)
    function automatic frame_t mktcp(input int len, input logic [47:0] dst, input logic [47:0] src, input int flow);
        frame_t f;
        f = new[len];
        for (int i = 0; i < len; i++) f[i] = $urandom;
        for (int i = 0; i < 6; i++) begin f[i] = dst[47 - 8*i -: 8]; f[6 + i] = src[47 - 8*i -: 8]; end
        f[12] = 8'h08; f[13] = 8'h00; f[14] = 8'h45; f[20] = 8'h40; f[21] = 8'h00; f[23] = 8'd6;
        f[26] = 192; f[27] = 0; f[28] = 2; f[29] = (dst == MAC1) ? 1 : 2;
        f[30] = 192; f[31] = 0; f[32] = 2; f[33] = (dst == MAC1) ? 2 : 1;
        f[34] = 8'(16'(40000 + flow) >> 8); f[35] = 8'(40000 + flow); f[36] = 8'h14; f[37] = 8'h51;   // 5201
        return f;
    endfunction
    typedef struct { frame_t f; int qid; logic [15:0] csum; int id; } exp_t;
    exp_t exp_q [2][$];                        // per RX port, in order
    int n_sent [2], n_got [2], per_q [256];
    function automatic int exp_qid(input int p, input frame_t f);
        byte unsigned t[];
        t = new[12];
        for (int i = 0; i < 12; i++) t[i] = f[26 + i];
        return RXQ[p] | (ref_tz(t, 12) & 3);
    endfunction

    // ---------------------------------------------------------------- CPM H2C source (512-bit)
    // qid / mty as the CPM gives them: qid on every beat, mty on the last.
    semaphore h2c_lock = new(1);
    task automatic h2c_send(input frame_t f, input int qid, input bit gaps);
        int n, nb;
        n = f.size(); nb = (n + 63) / 64;
        h2c_lock.get();
        for (int b = 0; b < nb; b++) begin
            logic [511:0] d;
            for (int i = 0; i < 64; i++) d[8*i +: 8] = (64*b + i < n) ? f[64*b + i] : 8'($urandom);
            if (gaps) while (($urandom % 100) < p_h2c) @(posedge dma_clk);
            cpm_h2c_tvalid <= 1; cpm_h2c_tdata <= d; cpm_h2c_tlast <= (b == nb - 1);
            cpm_h2c_qid <= 12'(qid); cpm_h2c_mty <= (b == nb - 1) ? 6'((64 - n % 64) % 64) : 6'd0;
            @(posedge dma_clk); while (!cpm_h2c_tready) @(posedge dma_clk);
            if (gaps) cpm_h2c_tvalid <= 0;
        end
        cpm_h2c_tvalid <= 0;
        h2c_lock.put();
    endtask
    int next_id = 0;
    // a frame from port tp's TX (qid in its TX range) to the other port's RX
    task automatic send(input int tp, input int len, input int flow, input bit gaps);
        frame_t f;
        exp_t e;
        f = mktcp(len, tp ? MAC0 : MAC1, tp ? MAC1 : MAC0, flow);
        e.f = f; e.qid = exp_qid(1 - tp, f); e.csum = ref_csum(f); e.id = next_id++;
        exp_q[1 - tp].push_back(e);
        n_sent[1 - tp]++;
        h2c_send(f, RXQ[tp] + (flow % 4), gaps);
    endtask

    // ---------------------------------------------------------------- CPM C2H sink (512-bit)
    reg [15:0] c_len; reg [11:0] c_qid; integer c_beat = 0;
    byte unsigned c_got [$];
    typedef struct { int qid; int len; int flen; logic [15:0] csum; int port; } done_t;
    done_t done_q [$];                         // C2H packets in order, for the completions
    integer n_c2h = 0, cnt_cmpt = 0;
    integer stall_left = 0;
    always @(posedge dma_clk) begin
        if (rstn_st && cpm_c2h_tvalid && cpm_c2h_tready) begin
            if (c_beat == 0) begin
                c_len = cpm_c2h_ctrl_len; c_qid = cpm_c2h_ctrl_qid; c_got.delete();
                if (!cpm_c2h_ctrl_has_cmpt) fail("c2h has_cmpt 0");
            end else if (cpm_c2h_ctrl_len != c_len || cpm_c2h_ctrl_qid != c_qid)
                fail($sformatf("c2h ctrl changed in a packet: len %0d->%0d qid %0d->%0d", c_len, cpm_c2h_ctrl_len, c_qid, cpm_c2h_ctrl_qid));
            if (!cpm_c2h_tlast && cpm_c2h_mty != 0) fail($sformatf("c2h mty %0d on a beat before the last", cpm_c2h_mty));
            for (int i = 0; i < 64; i++) c_got.push_back(cpm_c2h_tdata[8*i +: 8]);
            c_beat++;
            if (cpm_c2h_tlast) begin
                int p, nb;
                exp_t e;
                nb = (c_len + 63) / 64;
                if (c_beat != nb) fail($sformatf("c2h qid %0d ctrl_len %0d: %0d beats, want %0d", c_qid, c_len, c_beat, nb));
                if (cpm_c2h_mty != 6'((64 - c_len % 64) % 64)) fail($sformatf("c2h last mty %0d for len %0d", cpm_c2h_mty, c_len));
                p = (c_qid >= RXQ[1] && c_qid < RXQ[1] + 4) ? 1 : (c_qid >= RXQ[0] && c_qid < RXQ[0] + 4) ? 0 : -1;
                if (p < 0) fail($sformatf("c2h qid %0d in no port's RSS set", c_qid));
                else if (exp_q[p].size() == 0) fail($sformatf("c2h packet on port %0d with none expected (qid %0d len %0d)", p, c_qid, c_len));
                else begin
                    int nh, want;
                    e = exp_q[p].pop_front();
                    n_got[p]++; per_q[c_qid & 255]++;
                    nh = (e.f.size() + 63) / 64;
                    want = (nh % 2 == 0) ? 64 * (nh + 1) : 64 * nh;     // qdma_noc_rm pads to an even beat count
                    if (c_qid != e.qid) fail($sformatf("frame %0d (port %0d len %0d): qid %0d want %0d", e.id, p, e.f.size(), c_qid, e.qid));
                    if (c_len != want) fail($sformatf("frame %0d (port %0d len %0d): ctrl_len %0d want %0d", e.id, p, e.f.size(), c_len, want));
                    for (int i = 0; i < c_got.size(); i++) begin
                        byte unsigned w;
                        w = (i < e.f.size()) ? e.f[i] : 8'h00;
                        if (i < c_len && c_got[i] != w) begin
                            fail($sformatf("frame %0d (port %0d len %0d qid %0d): byte %0d is %02x want %02x",
                                           e.id, p, e.f.size(), c_qid, i, c_got[i], w));
                            break;
                        end
                    end
                    done_q.push_back('{c_qid, c_len, e.f.size(), e.csum, p});
                end
                n_c2h++;
                c_beat = 0;
            end
        end
        // backpressure: random, and now and then a long stall
        if (stall_left > 0) begin stall_left--; cpm_c2h_tready <= 0; end
        else if (long_stall > 0 && ($urandom % long_stall) == 0) begin stall_left = 100 + $urandom % 900; cpm_c2h_tready <= 0; end
        else cpm_c2h_tready <= (($urandom % 100) >= p_c2h);
    end
    // ---------------------------------------------------------------- CPM completion sink
    typedef struct { int qid; int len; logic [15:0] csum; int port; } cm_t;
    cm_t pend_q [$];
    reg [15:0] next_pkt = 1;
    always @(posedge dma_clk) begin
        if (rstn_st && cpm_cmpt_tvalid && cpm_cmpt_tready) begin
            cnt_cmpt++;
            if (cpm_cmpt_wait_pld_pkt_id != next_pkt) fail($sformatf("cmpt pkt id %0d want %0d", cpm_cmpt_wait_pld_pkt_id, next_pkt));
            next_pkt++;
            pend_q.push_back('{cpm_cmpt_qid, cpm_cmpt_data[19:4], cpm_cmpt_data[47:32], cpm_cmpt_data[21]});
        end
        cpm_cmpt_tready <= (($urandom % 100) >= p_cmpt);
    end
    always @(negedge dma_clk) while (pend_q.size() && done_q.size()) begin
        cm_t c; done_t d; int wl;
        c = pend_q.pop_front(); d = done_q.pop_front();
        wl = ((d.flen + 63) / 64 % 64 == 0) ? d.len : d.flen;    // padded length when N % 64 == 0
        if (c.qid != d.qid) fail($sformatf("cmpt qid %0d want %0d", c.qid, d.qid));
        if (c.len != wl) fail($sformatf("cmpt len %0d want %0d (frame %0d, ctrl_len %0d)", c.len, wl, d.flen, d.len));
        if (c.csum != d.csum) fail($sformatf("cmpt csum %04x want %04x (len %0d)", c.csum, d.csum, d.flen));
        if (c.port != d.port) fail($sformatf("cmpt port %0d want %0d", c.port, d.port));
    end

    // ---------------------------------------------------------------- the test
    logic [31:0] v; logic [63:0] v64;
    integer t;
    longint t0, t1;
    initial begin
        if (!$value$plusargs("MODE=%s", mode)) mode = "stress";
        case (mode)
            "fast":  begin n_data = 400; n_ack = 400; p_c2h = 0;  p_cmpt = 0;  p_h2c = 0;  long_stall = 0;    p_cab = 0;  end
            "mix":   begin n_data = 1200; n_ack = 800; p_c2h = 20; p_cmpt = 25; p_h2c = 5; long_stall = 5000; p_cab = 5; end
            "stall": begin n_data = 400; n_ack = 400; p_c2h = 30; p_cmpt = 30; p_h2c = 10; long_stall = 3000; p_cab = 10; end
            default: begin n_data = 400; n_ack = 400; p_c2h = 15; p_cmpt = 20; p_h2c = 0;  long_stall = 0;    p_cab = 5;  end
        endcase
        repeat (20) @(posedge dma_clk);
        rstn_noc = 1; rstn_st = 1; rstn_rm = 1;
        repeat (50) @(posedge rm_clk);
        lr(16'h004, v); if (v != 32'h0001_0006) fail($sformatf("VERSION %08x", v));
        // as the driver opens the ports (slash_nic.c): queues, MAX_LEN, pause
        lw(16'h028, 9018);
        lw(16'h104, RXQ[0]); lw(16'h124, 4); lw(16'h108, RXQ[0]); lw(16'h10C, 4);
        lw(16'h204, RXQ[1]); lw(16'h224, 4); lw(16'h208, RXQ[1]); lw(16'h20C, 4);
        lw(16'h128, (64 << 16) | (128 << 4) | 3); lw(16'h228, (64 << 16) | (128 << 4) | 3);
        lw(16'h100, 3); lw(16'h200, 3);
        t0 = $time;
        fork
            // port 0 sends data (8 flows over 4 qids), port 1 ACKs, both on the one CPM H2C stream
            for (int k = 0; k < n_data; k++) begin
                int len;
                if (mode == "mix") len = ($urandom % 3 == 0) ? 9014 : 60 + $urandom % 8959;
                else len = (k % 13 == 7) ? 60 + $urandom % 8955 : 9014;
                send(0, len, (mode == "mix") ? $urandom % 4096 : k % 8, p_h2c != 0);
            end
            for (int k = 0; k < n_ack; k++) begin
                repeat ($urandom % 400) @(posedge dma_clk);
                send(1, (mode == "mix") ? 60 + $urandom % 8959 : (k % 5 == 4) ? 60 + $urandom % 200 : 66,
                     (mode == "mix") ? $urandom % 4096 : k % 8, p_h2c != 0);
            end
        join
        t = 0;
        while ((exp_q[0].size() || exp_q[1].size() || pend_q.size() || done_q.size() || cnt_cmpt != n_c2h) && t < 400000) begin
            @(posedge dma_clk); t++;
        end
        t1 = $time;
        repeat (200) @(posedge dma_clk);
        if (exp_q[0].size() || exp_q[1].size())
            fail($sformatf("%0d / %0d frames never reached the host (port 0 / 1)", exp_q[0].size(), exp_q[1].size()));
        if (cnt_cmpt != n_c2h) fail($sformatf("completions %0d, C2H packets %0d", cnt_cmpt, n_c2h));
        if (st_status != 0) fail($sformatf("static status %b (c2h framing)", st_status));
        lr(16'h060, v); if (v != 0) fail($sformatf("nic_core EVT %0x", v));
        lr64(16'h198, v64); if (v64 != 0) fail($sformatf("port 0 RX_MALFORMED %0d", v64));
        lr64(16'h298, v64); if (v64 != 0) fail($sformatf("port 1 RX_MALFORMED %0d", v64));
        lr64(16'h170, v64); if (v64 != 0) fail($sformatf("port 0 RX_TOOLONG %0d", v64));
        lr64(16'h270, v64); if (v64 != 0) fail($sformatf("port 1 RX_TOOLONG %0d", v64));
        lr64(16'h030, v64); if (v64 != 0) fail($sformatf("H2C_NOPORT %0d", v64));
        lr64(16'h038, v64); if (v64 != 0) fail($sformatf("H2C_ZERO %0d", v64));
        lr64(16'h068, v64); $display("C2H_STALL %0d", v64);
        lr(16'h230, v); $display("port 1 RXQ_PEAK %0d (64 B)", v);
        $display("per queue: 240..243 %0d %0d %0d %0d, 248..251 %0d %0d %0d %0d",
                 per_q[240], per_q[241], per_q[242], per_q[243], per_q[248], per_q[249], per_q[250], per_q[251]);
        $display("%s: sent %0d / %0d, got %0d / %0d, c2h %0d, cmpt %0d, %0.1f us",
                 mode, n_sent[0], n_sent[1], n_got[0], n_got[1], n_c2h, cnt_cmpt, real'(t1 - t0) / 1000.0);
        if (errors == 0) $display("PASS (%s)", mode);
        else             $display("FAIL (%s): %0d errors", mode, errors);
        $finish;
    end
    initial begin
        #40000000;
        $display("FAIL (%s): timeout; got %0d / %0d of %0d / %0d, c2h %0d, cmpt %0d, errors %0d",
                 mode, n_got[0], n_got[1], n_sent[0], n_sent[1], n_c2h, cnt_cmpt, errors);
        $finish;
    end
endmodule
