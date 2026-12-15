// Independent resets of the two halves of the QDMA-over-NoC path:
//   qdma_noc_bridge (static, DMA clock) <-> NoC model <-> qdma_noc_rm (RM clock).
// On the card the static half is reset with the CPM (warm reboot) and the RM
// half with an RM reload; the NoC keeps running. Each phase sends h2c and c2h
// packets with an odd total of NoC beats per direction, waits until the path
// is idle, then resets one half (RM only, static only, both). Every packet of
// every phase is checked: data, length, tlast, qid, and the sticky framing
// flags of both halves stay 0. With the cross-packet port counter of builds
// before 2026-12 (both directions, any c2h packet length) this fails after the
// first single-sided reset; since then h2c starts every packet on port 0 and
// qdma_noc_rm pads c2h packets to an even number of NoC beats.
//   run_tb_qdma_noc_reset.sh <work dir>
`timescale 1ns / 1ps

module tb_qdma_noc_reset;
    reg dma_clk = 0, rm_clk = 0;
    always #1.282 dma_clk = ~dma_clk;          // 390 MHz
    always #1.667 rm_clk  = ~rm_clk;           // 300 MHz
    reg rstn_noc = 0, rstn_st = 0, rstn_rm = 0;

    // CPM side
    reg  [511:0] cpm_h2c_tdata = 0; reg cpm_h2c_tvalid = 0, cpm_h2c_tlast = 0; wire cpm_h2c_tready;
    reg  [11:0]  cpm_h2c_qid = 0;
    wire [511:0] cpm_c2h_tdata; wire [31:0] cpm_c2h_tcrc; wire cpm_c2h_ctrl_marker; wire [2:0] cpm_c2h_ctrl_port_id;
    wire [15:0]  cpm_c2h_ctrl_len; wire [11:0] cpm_c2h_ctrl_qid; wire cpm_c2h_ctrl_has_cmpt; wire [5:0] cpm_c2h_mty;
    wire         cpm_c2h_tvalid, cpm_c2h_tlast; wire [6:0] cpm_c2h_ecc;
    reg          cpm_c2h_tready = 1;
    wire [511:0] cpm_cmpt_data; wire [15:0] cpm_cmpt_dpar; wire cpm_cmpt_tvalid;
    wire [1:0]   cpm_cmpt_size; wire [2:0] cpm_cmpt_col_idx, cpm_cmpt_err_idx; wire [12:0] cpm_cmpt_qid;
    wire [1:0]   cpm_cmpt_cmpt_type; wire [15:0] cpm_cmpt_wait_pld_pkt_id; wire [2:0] cpm_cmpt_port_id;
    wire         cpm_cmpt_marker, cpm_cmpt_user_trig, cpm_cmpt_no_wrb_marker;
    wire         cpm_irq_valid; wire [10:0] cpm_irq_vec; wire [12:0] cpm_irq_fnc;
    wire         cpm_dsc_sts_rdy, cpm_qsts_rdy;
    wire         cpm_crdt_valid, cpm_crdt_dir, cpm_crdt_fence; wire [15:0] cpm_crdt_crdt; wire [11:0] cpm_crdt_qid;
    wire [3:0]   st_status;
    // user side
    wire [511:0] u_h2c_tdata; wire u_h2c_tvalid, u_h2c_tlast; wire [11:0] u_h2c_qid;
    reg  [511:0] u_c2h_tdata = 0; reg u_c2h_tvalid = 0, u_c2h_tlast = 0; wire u_c2h_tready;
    reg  [15:0]  u_c2h_ctrl_len = 0; reg [11:0] u_c2h_ctrl_qid = 0;
    wire [0:0]   rm_status;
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
        .cpm_h2c_mty(6'd0), .cpm_h2c_zero_byte(1'b0),
        .cpm_c2h_tdata(cpm_c2h_tdata), .cpm_c2h_tcrc(cpm_c2h_tcrc), .cpm_c2h_ctrl_marker(cpm_c2h_ctrl_marker),
        .cpm_c2h_ctrl_port_id(cpm_c2h_ctrl_port_id), .cpm_c2h_ctrl_len(cpm_c2h_ctrl_len),
        .cpm_c2h_ctrl_qid(cpm_c2h_ctrl_qid), .cpm_c2h_ctrl_has_cmpt(cpm_c2h_ctrl_has_cmpt),
        .cpm_c2h_mty(cpm_c2h_mty), .cpm_c2h_tvalid(cpm_c2h_tvalid), .cpm_c2h_tlast(cpm_c2h_tlast),
        .cpm_c2h_tready(cpm_c2h_tready), .cpm_c2h_ecc(cpm_c2h_ecc),
        .cpm_cmpt_data(cpm_cmpt_data), .cpm_cmpt_dpar(cpm_cmpt_dpar), .cpm_cmpt_tvalid(cpm_cmpt_tvalid),
        .cpm_cmpt_tready(1'b1), .cpm_cmpt_size(cpm_cmpt_size), .cpm_cmpt_col_idx(cpm_cmpt_col_idx),
        .cpm_cmpt_err_idx(cpm_cmpt_err_idx), .cpm_cmpt_qid(cpm_cmpt_qid), .cpm_cmpt_cmpt_type(cpm_cmpt_cmpt_type),
        .cpm_cmpt_wait_pld_pkt_id(cpm_cmpt_wait_pld_pkt_id), .cpm_cmpt_port_id(cpm_cmpt_port_id),
        .cpm_cmpt_marker(cpm_cmpt_marker), .cpm_cmpt_user_trig(cpm_cmpt_user_trig),
        .cpm_cmpt_no_wrb_marker(cpm_cmpt_no_wrb_marker),
        .cpm_c2h_sts_valid(1'b0), .cpm_c2h_sts_drop(1'b0), .cpm_c2h_sts_qid(12'd0),
        .cpm_c2h_sts_last(1'b0), .cpm_c2h_sts_status_cmp(1'b0), .cpm_c2h_sts_error(1'b0),
        .cpm_irq_valid(cpm_irq_valid), .cpm_irq_vec(cpm_irq_vec), .cpm_irq_fnc(cpm_irq_fnc),
        .cpm_irq_ack(1'b0), .cpm_irq_fail(1'b0),
        .cpm_dsc_sts_valid(1'b0), .cpm_dsc_sts_rdy(cpm_dsc_sts_rdy), .cpm_dsc_sts_byp(1'b0),
        .cpm_dsc_sts_dir(1'b0), .cpm_dsc_sts_mm(1'b0), .cpm_dsc_sts_qid(12'd0),
        .cpm_dsc_sts_avl(16'd0), .cpm_dsc_sts_pidx(16'd0), .cpm_dsc_sts_port_id(3'd0),
        .cpm_dsc_sts_qinv(1'b0), .cpm_dsc_sts_irq_arm(1'b0), .cpm_dsc_sts_error(1'b0), .cpm_dsc_sts_qen(1'b0),
        .cpm_qsts_vld(1'b0), .cpm_qsts_rdy(cpm_qsts_rdy), .cpm_qsts_op(8'd0),
        .cpm_qsts_data(64'd0), .cpm_qsts_port_id(3'd0), .cpm_qsts_qid(13'd0),
        .cpm_crdt_valid(cpm_crdt_valid), .cpm_crdt_rdy(1'b1), .cpm_crdt_dir(cpm_crdt_dir),
        .cpm_crdt_crdt(cpm_crdt_crdt), .cpm_crdt_qid(cpm_crdt_qid), .cpm_crdt_fence(cpm_crdt_fence),
        .m_h2c0_tvalid(st_h2c0_v), .m_h2c0_tready(st_h2c0_r), .m_h2c0_tdata(st_h2c0_d), .m_h2c0_tkeep(), .m_h2c0_tlast(st_h2c0_l),
        .m_h2c1_tvalid(st_h2c1_v), .m_h2c1_tready(st_h2c1_r), .m_h2c1_tdata(st_h2c1_d), .m_h2c1_tkeep(), .m_h2c1_tlast(st_h2c1_l),
        .m_evt_tvalid(st_evt_v), .m_evt_tready(st_evt_r), .m_evt_tdata(st_evt_d), .m_evt_tkeep(), .m_evt_tlast(st_evt_l),
        .s_c2h0_tvalid(st_c2h0_v), .s_c2h0_tready(st_c2h0_r), .s_c2h0_tdata(st_c2h0_d), .s_c2h0_tkeep(k64), .s_c2h0_tlast(st_c2h0_l),
        .s_c2h1_tvalid(st_c2h1_v), .s_c2h1_tready(st_c2h1_r), .s_c2h1_tdata(st_c2h1_d), .s_c2h1_tkeep(k64), .s_c2h1_tlast(st_c2h1_l),
        .s_cmpt_tvalid(st_cmpt_v), .s_cmpt_tready(st_cmpt_r), .s_cmpt_tdata(st_cmpt_d), .s_cmpt_tkeep(k64), .s_cmpt_tlast(st_cmpt_l),
        .s_cmd_tvalid(st_cmd_v), .s_cmd_tready(st_cmd_r), .s_cmd_tdata(st_cmd_d), .s_cmd_tkeep(k32), .s_cmd_tlast(st_cmd_l),
        .status(st_status));

    qdma_noc_rm dut_rm (
        .clk(rm_clk), .rstn(rstn_rm),
        .u_h2c_tdata(u_h2c_tdata), .u_h2c_tvalid(u_h2c_tvalid), .u_h2c_tready(1'b1), .u_h2c_tlast(u_h2c_tlast),
        .u_h2c_qid(u_h2c_qid), .u_h2c_port_id(), .u_h2c_err(), .u_h2c_mdata(),
        .u_h2c_mty(), .u_h2c_zero_byte(), .u_h2c_tcrc(),
        .u_c2h_tdata(u_c2h_tdata), .u_c2h_tvalid(u_c2h_tvalid), .u_c2h_tready(u_c2h_tready), .u_c2h_tlast(u_c2h_tlast),
        .u_c2h_ctrl_len(u_c2h_ctrl_len), .u_c2h_ctrl_qid(u_c2h_ctrl_qid), .u_c2h_ctrl_port_id(3'd0),
        .u_c2h_ctrl_marker(1'b0), .u_c2h_ctrl_has_cmpt(1'b1),
        .u_cmpt_data(512'd0), .u_cmpt_tvalid(1'b0), .u_cmpt_tready(), .u_cmpt_size(2'd0),
        .u_cmpt_col_idx(3'd0), .u_cmpt_err_idx(3'd0), .u_cmpt_qid(13'd0),
        .u_cmpt_cmpt_type(2'd0), .u_cmpt_wait_pld_pkt_id(16'd0),
        .u_cmpt_port_id(3'd0), .u_cmpt_marker(1'b0), .u_cmpt_user_trig(1'b0), .u_cmpt_no_wrb_marker(1'b0),
        .u_c2h_sts_valid(), .u_c2h_sts_drop(), .u_c2h_sts_qid(), .u_c2h_sts_last(), .u_c2h_sts_status_cmp(),
        .u_c2h_sts_error(), .u_dsc_sts_valid(), .u_dsc_sts_byp(), .u_dsc_sts_dir(), .u_dsc_sts_mm(),
        .u_dsc_sts_qid(), .u_dsc_sts_avl(), .u_dsc_sts_pidx(), .u_dsc_sts_port_id(), .u_dsc_sts_qinv(),
        .u_dsc_sts_irq_arm(), .u_dsc_sts_error(), .u_dsc_sts_qen(),
        .u_qsts_vld(), .u_qsts_op(), .u_qsts_data(), .u_qsts_port_id(), .u_qsts_qid(), .u_evt_overflow(),
        .u_irq_valid(1'b0), .u_irq_vec(11'd0), .u_irq_fnc(13'd0), .u_irq_ack(), .u_irq_fail(),
        .u_crdt_valid(1'b0), .u_crdt_rdy(), .u_crdt_dir(1'b0), .u_crdt_crdt(16'd0), .u_crdt_qid(12'd0), .u_crdt_fence(1'b0),
        .s_h2c0_tvalid(rm_h2c0_v), .s_h2c0_tready(rm_h2c0_r), .s_h2c0_tdata(rm_h2c0_d), .s_h2c0_tkeep(k64), .s_h2c0_tlast(rm_h2c0_l),
        .s_h2c1_tvalid(rm_h2c1_v), .s_h2c1_tready(rm_h2c1_r), .s_h2c1_tdata(rm_h2c1_d), .s_h2c1_tkeep(k64), .s_h2c1_tlast(rm_h2c1_l),
        .s_evt_tvalid(rm_evt_v), .s_evt_tready(rm_evt_r), .s_evt_tdata(rm_evt_d), .s_evt_tkeep(k32), .s_evt_tlast(rm_evt_l),
        .m_c2h0_tvalid(rm_c2h0_v), .m_c2h0_tready(rm_c2h0_r), .m_c2h0_tdata(rm_c2h0_d), .m_c2h0_tkeep(), .m_c2h0_tlast(rm_c2h0_l),
        .m_c2h1_tvalid(rm_c2h1_v), .m_c2h1_tready(rm_c2h1_r), .m_c2h1_tdata(rm_c2h1_d), .m_c2h1_tkeep(), .m_c2h1_tlast(rm_c2h1_l),
        .m_cmpt_tvalid(rm_cmpt_v), .m_cmpt_tready(rm_cmpt_r), .m_cmpt_tdata(rm_cmpt_d), .m_cmpt_tkeep(), .m_cmpt_tlast(rm_cmpt_l),
        .m_cmd_tvalid(rm_cmd_v), .m_cmd_tready(rm_cmd_r), .m_cmd_tdata(rm_cmd_d), .m_cmd_tkeep(), .m_cmd_tlast(rm_cmd_l),
        .status(rm_status));

    // the NoC is never reset after power-up
    noc_ch #(512) n_h2c0 (dma_clk, rstn_noc, st_h2c0_v, st_h2c0_r, st_h2c0_d, st_h2c0_l, rm_clk, rm_h2c0_v, rm_h2c0_r, rm_h2c0_d, rm_h2c0_l);
    noc_ch #(512) n_h2c1 (dma_clk, rstn_noc, st_h2c1_v, st_h2c1_r, st_h2c1_d, st_h2c1_l, rm_clk, rm_h2c1_v, rm_h2c1_r, rm_h2c1_d, rm_h2c1_l);
    noc_ch #(256) n_evt  (dma_clk, rstn_noc, st_evt_v,  st_evt_r,  st_evt_d,  st_evt_l,  rm_clk, rm_evt_v,  rm_evt_r,  rm_evt_d,  rm_evt_l);
    noc_ch #(512) n_c2h0 (rm_clk, rstn_noc, rm_c2h0_v, rm_c2h0_r, rm_c2h0_d, rm_c2h0_l, dma_clk, st_c2h0_v, st_c2h0_r, st_c2h0_d, st_c2h0_l);
    noc_ch #(512) n_c2h1 (rm_clk, rstn_noc, rm_c2h1_v, rm_c2h1_r, rm_c2h1_d, rm_c2h1_l, dma_clk, st_c2h1_v, st_c2h1_r, st_c2h1_d, st_c2h1_l);
    noc_ch #(512) n_cmpt (rm_clk, rstn_noc, rm_cmpt_v, rm_cmpt_r, rm_cmpt_d, rm_cmpt_l, dma_clk, st_cmpt_v, st_cmpt_r, st_cmpt_d, st_cmpt_l);
    noc_ch #(256) n_cmd  (rm_clk, rstn_noc, rm_cmd_v,  rm_cmd_r,  rm_cmd_d,  rm_cmd_l,  dma_clk, st_cmd_v,  st_cmd_r,  st_cmd_d,  st_cmd_l);
    initial begin
        #1;
        n_h2c1.lat_ns = 140.0; n_c2h0.lat_ns = 150.0;   // unequal port latency
    end

    integer errors = 0;
    task automatic fail(input string s);
        errors = errors + 1;
        if (errors <= 20) $display("[%0t] ERROR %s", $time, s);
    endtask
    function automatic [511:0] pat(input integer id, input integer k);
        integer i;
        for (i = 0; i < 16; i = i + 1) pat[32*i +: 32] = {id[15:0], k[7:0], i[7:0]};
    endfunction

    // expected packets: {id, beats}
    int c2h_q[$], h2c_q[$];
    int n_c2h = 0, n_h2c = 0;

    // ---- c2h: RM user -> CPM ----
    task automatic send_c2h(input integer id, input integer nb);
        integer k;
        c2h_q.push_back(id * 16 + nb);
        for (k = 0; k < nb; k = k + 1) begin
            @(posedge rm_clk);
            u_c2h_tvalid <= 1'b1; u_c2h_tdata <= pat(id, k); u_c2h_tlast <= (k == nb - 1);
            u_c2h_ctrl_len <= nb * 64; u_c2h_ctrl_qid <= id[11:0];
            @(posedge rm_clk); while (!u_c2h_tready) @(posedge rm_clk);
            u_c2h_tvalid <= 1'b0;
        end
    endtask
    integer cb = 0, cexp = 0;
    always @(posedge dma_clk) if (rstn_st && cpm_c2h_tvalid && cpm_c2h_tready) begin
        if (cb == 0) begin
            if (c2h_q.size() == 0) begin fail("c2h: packet with none expected"); cexp = -1; end
            else cexp = c2h_q.pop_front();
        end
        if (cexp >= 0) begin
            // qdma_noc_rm pads an even number of beats with a zero beat
            int nb, nt;
            nb = cexp % 16;
            nt = (nb % 2 == 0) ? nb + 1 : nb;
            if (cpm_c2h_ctrl_len != nt * 64)
                fail($sformatf("c2h id %0d: ctrl_len %0d, want %0d", cexp / 16, cpm_c2h_ctrl_len, nt * 64));
            if (cpm_c2h_tdata !== ((cb < nb) ? pat(cexp / 16, cb) : 512'd0))
                fail($sformatf("c2h id %0d beat %0d: data", cexp / 16, cb));
            if (cpm_c2h_tlast != (cb == nt - 1))
                fail($sformatf("c2h id %0d beat %0d: tlast %0b", cexp / 16, cb, cpm_c2h_tlast));
        end
        if (cpm_c2h_tlast) begin cb = 0; n_c2h = n_c2h + 1; end else cb = cb + 1;
    end

    // ---- h2c: CPM -> RM user ----
    task automatic send_h2c(input integer id, input integer nb);
        integer k;
        h2c_q.push_back(id * 16 + nb);
        for (k = 0; k < nb; k = k + 1) begin
            @(posedge dma_clk);
            cpm_h2c_tvalid <= 1'b1; cpm_h2c_tdata <= pat(id, k); cpm_h2c_tlast <= (k == nb - 1);
            cpm_h2c_qid <= id[11:0];
            @(posedge dma_clk); while (!cpm_h2c_tready) @(posedge dma_clk);
            cpm_h2c_tvalid <= 1'b0;
        end
    endtask
    integer hb = 0, hexp = 0;
    always @(posedge rm_clk) if (rstn_rm && u_h2c_tvalid) begin
        if (hb == 0) begin
            if (h2c_q.size() == 0) begin fail("h2c: packet with none expected"); hexp = -1; end
            else hexp = h2c_q.pop_front();
        end
        if (hexp >= 0) begin
            if (u_h2c_tdata !== pat(hexp / 16, hb))
                fail($sformatf("h2c id %0d beat %0d: data", hexp / 16, hb));
            if (u_h2c_tlast != (hb == hexp % 16 - 1))
                fail($sformatf("h2c id %0d beat %0d: tlast %0b", hexp / 16, hb, u_h2c_tlast));
            if (u_h2c_tlast && u_h2c_qid != (hexp / 16) % 4096)
                fail($sformatf("h2c id %0d: qid %0d", hexp / 16, u_h2c_qid));
        end
        if (u_h2c_tlast) begin hb = 0; n_h2c = n_h2c + 1; end else hb = hb + 1;
    end

    // one phase: packets with an odd total of NoC beats in each direction
    // (c2h: header + data, h2c: data + trailer), then wait until idle
    integer next_id = 1;
    task automatic phase(input string name);
        integer ic, ih, nbc, nbh, tot_c, tot_h, n, t;
        n = 3 + $urandom % 6;
        tot_c = 0; tot_h = 0;
        fork
            begin
                for (ic = 0; ic < n; ic = ic + 1) begin
                    nbc = 1 + $urandom % 5;
                    if (ic == n - 1 && (tot_c + 1 + nbc) % 2 == 0) nbc = (nbc == 5) ? 4 : nbc + 1;
                    tot_c = tot_c + 1 + nbc;
                    send_c2h(next_id + ic, nbc);
                end
            end
            begin
                for (ih = 0; ih < n; ih = ih + 1) begin
                    nbh = 1 + $urandom % 5;
                    if (ih == n - 1 && (tot_h + nbh + 1) % 2 == 0) nbh = (nbh == 5) ? 4 : nbh + 1;
                    tot_h = tot_h + nbh + 1;
                    send_h2c(next_id + 100 + ih, nbh);
                end
            end
        join
        next_id = next_id + 1000;
        t = 0;
        while ((c2h_q.size() || h2c_q.size() || cb || hb) && t < 20000) begin @(posedge dma_clk); t = t + 1; end
        repeat (200) @(posedge dma_clk);
        if (c2h_q.size() || h2c_q.size()) fail($sformatf("%s: %0d c2h, %0d h2c packets never arrived", name, c2h_q.size(), h2c_q.size()));
        if (st_status[0]) fail($sformatf("%s: static c2h framing error", name));
        if (rm_status[0]) fail($sformatf("%s: RM h2c framing error", name));
        $display("[%0t] %s: %0d+%0d packets, NoC beats c2h %0d h2c %0d, c2h done %0d, h2c done %0d, errors %0d",
                 $time, name, n, n, tot_c, tot_h, n_c2h, n_h2c, errors);
    endtask

    task automatic reset_rm;
        @(posedge rm_clk); rstn_rm <= 1'b0; repeat (20) @(posedge rm_clk); rstn_rm <= 1'b1;
        hb = 0; repeat (20) @(posedge rm_clk);
    endtask
    task automatic reset_st;
        @(posedge dma_clk); rstn_st <= 1'b0; repeat (20) @(posedge dma_clk); rstn_st <= 1'b1;
        cb = 0; repeat (20) @(posedge dma_clk);
    endtask

    initial begin
        repeat (20) @(posedge dma_clk);
        rstn_noc = 1; rstn_st = 1; rstn_rm = 1;
        repeat (20) @(posedge dma_clk);
        phase("start");
        reset_rm;               phase("after RM reset");
        phase("RM reset, more");
        reset_st;               phase("after static reset");
        reset_rm; reset_st;     phase("after both");
        reset_st;               phase("after static reset 2");
        reset_rm;               phase("after RM reset 2");
        if (errors == 0) $display("PASS (resets)");
        else             $display("FAIL (resets): %0d errors", errors);
        $finish;
    end
    initial begin
        #2000000;
        $display("FAIL (resets): timeout");
        $finish;
    end
endmodule
