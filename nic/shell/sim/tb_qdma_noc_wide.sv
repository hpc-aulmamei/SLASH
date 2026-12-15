// qdma_noc_rm WIDE = 1 (1024-bit h2c / c2h user streams) against the static
// half (qdma_noc_bridge) through the NoC model of tb_qdma_noc.sv.
//   +MODE=stress (default): random stalls on the CPM and user sides and in the
//     NoC, random lengths (c2h 1 .. 9018 B, h2c 1 .. 160 beats with mty), and
//     independent resets of the two halves between phases (at idle).
//   +MODE=perf: no stalls, RM clock 250 MHz, 9018 B c2h packets and 141-beat
//     h2c packets; reports 512-bit beats per DMA cycle on the CPM side.
// Checks: every 512-bit half (data), c2h ctrl_len / beat count / tlast, h2c
// thi / tlast / mty / qid, and the sticky framing flags of both halves.
//   run_tb_qdma_noc_wide.sh <work dir> [stress|perf ...]
`timescale 1ns / 1ps

module tb_qdma_noc_wide;
    string mode;
    bit    perf;
    integer p_st;
    real   rm_half;
    reg dma_clk = 0, rm_clk = 0;
    always #1.282 dma_clk = ~dma_clk;          // 390 MHz
    initial begin
        if (!$value$plusargs("MODE=%s", mode)) mode = "stress";
        perf    = (mode == "perf");
        rm_half = perf ? 2.0 : 1.667;          // 250 / 300 MHz
        p_st    = perf ? 0 : 25;
    end
    always #(rm_half) rm_clk = ~rm_clk;
    reg rstn_noc = 0, rstn_st = 0, rstn_rm = 0;

    // CPM side
    reg  [511:0] cpm_h2c_tdata = 0; reg cpm_h2c_tvalid = 0, cpm_h2c_tlast = 0; wire cpm_h2c_tready;
    reg  [11:0]  cpm_h2c_qid = 0; reg [5:0] cpm_h2c_mty = 0;
    wire [511:0] cpm_c2h_tdata; wire [31:0] cpm_c2h_tcrc; wire cpm_c2h_ctrl_marker; wire [2:0] cpm_c2h_ctrl_port_id;
    wire [15:0]  cpm_c2h_ctrl_len; wire [11:0] cpm_c2h_ctrl_qid; wire cpm_c2h_ctrl_has_cmpt; wire [5:0] cpm_c2h_mty;
    wire         cpm_c2h_tvalid, cpm_c2h_tlast; wire [6:0] cpm_c2h_ecc;
    reg          cpm_c2h_tready = 0;
    wire [3:0]   st_status;
    // user side (WIDE)
    wire [1023:0] u_h2c_tdata; wire u_h2c_thi, u_h2c_tvalid, u_h2c_tlast; reg u_h2c_tready = 0;
    wire [11:0]   u_h2c_qid; wire [5:0] u_h2c_mty;
    reg  [1023:0] u_c2h_tdata = 0; reg u_c2h_thi = 0, u_c2h_tvalid = 0, u_c2h_tlast = 0; wire u_c2h_tready;
    reg  [15:0]   u_c2h_ctrl_len = 0; reg [11:0] u_c2h_ctrl_qid = 0;
    wire [0:0]    rm_status;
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
        .cpm_cmpt_data(), .cpm_cmpt_dpar(), .cpm_cmpt_tvalid(), .cpm_cmpt_tready(1'b1), .cpm_cmpt_size(),
        .cpm_cmpt_col_idx(), .cpm_cmpt_err_idx(), .cpm_cmpt_qid(), .cpm_cmpt_cmpt_type(),
        .cpm_cmpt_wait_pld_pkt_id(), .cpm_cmpt_port_id(), .cpm_cmpt_marker(), .cpm_cmpt_user_trig(),
        .cpm_cmpt_no_wrb_marker(),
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

    qdma_noc_rm #(.WIDE(1)) dut_rm (
        .clk(rm_clk), .rstn(rstn_rm),
        .u_h2c_tdata(u_h2c_tdata), .u_h2c_thi(u_h2c_thi), .u_h2c_tvalid(u_h2c_tvalid), .u_h2c_tready(u_h2c_tready),
        .u_h2c_tlast(u_h2c_tlast), .u_h2c_qid(u_h2c_qid), .u_h2c_port_id(), .u_h2c_err(), .u_h2c_mdata(),
        .u_h2c_mty(u_h2c_mty), .u_h2c_zero_byte(), .u_h2c_tcrc(),
        .u_c2h_tdata(u_c2h_tdata), .u_c2h_thi(u_c2h_thi), .u_c2h_tvalid(u_c2h_tvalid), .u_c2h_tready(u_c2h_tready),
        .u_c2h_tlast(u_c2h_tlast), .u_c2h_ctrl_len(u_c2h_ctrl_len), .u_c2h_ctrl_qid(u_c2h_ctrl_qid),
        .u_c2h_ctrl_port_id(3'd0), .u_c2h_ctrl_marker(1'b0), .u_c2h_ctrl_has_cmpt(1'b1),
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

    noc_ch #(512) n_h2c0 (dma_clk, rstn_noc, st_h2c0_v, st_h2c0_r, st_h2c0_d, st_h2c0_l, rm_clk, rm_h2c0_v, rm_h2c0_r, rm_h2c0_d, rm_h2c0_l);
    noc_ch #(512) n_h2c1 (dma_clk, rstn_noc, st_h2c1_v, st_h2c1_r, st_h2c1_d, st_h2c1_l, rm_clk, rm_h2c1_v, rm_h2c1_r, rm_h2c1_d, rm_h2c1_l);
    noc_ch #(256) n_evt  (dma_clk, rstn_noc, st_evt_v,  st_evt_r,  st_evt_d,  st_evt_l,  rm_clk, rm_evt_v,  rm_evt_r,  rm_evt_d,  rm_evt_l);
    noc_ch #(512) n_c2h0 (rm_clk, rstn_noc, rm_c2h0_v, rm_c2h0_r, rm_c2h0_d, rm_c2h0_l, dma_clk, st_c2h0_v, st_c2h0_r, st_c2h0_d, st_c2h0_l);
    noc_ch #(512) n_c2h1 (rm_clk, rstn_noc, rm_c2h1_v, rm_c2h1_r, rm_c2h1_d, rm_c2h1_l, dma_clk, st_c2h1_v, st_c2h1_r, st_c2h1_d, st_c2h1_l);
    noc_ch #(512) n_cmpt (rm_clk, rstn_noc, rm_cmpt_v, rm_cmpt_r, rm_cmpt_d, rm_cmpt_l, dma_clk, st_cmpt_v, st_cmpt_r, st_cmpt_d, st_cmpt_l);
    noc_ch #(256) n_cmd  (rm_clk, rstn_noc, rm_cmd_v,  rm_cmd_r,  rm_cmd_d,  rm_cmd_l,  dma_clk, st_cmd_v,  st_cmd_r,  st_cmd_d,  st_cmd_l);
    initial begin
        #1;
        if (!perf) begin
            n_h2c0.p_stall = 15; n_h2c1.p_stall = 15; n_c2h0.p_stall = 15; n_c2h1.p_stall = 15;
            n_h2c1.lat_ns = 140.0; n_c2h0.lat_ns = 150.0;
        end
    end

    integer errors = 0;
    task automatic fail(input string s);
        errors = errors + 1;
        if (errors <= 20) $display("[%0t] ERROR %s", $time, s);
    endtask
    function automatic [511:0] pat(input integer id, input integer k);
        integer i;
        for (i = 0; i < 16; i = i + 1) pat[32*i +: 32] = {id[15:0], k[7:0], i[7:0]} ^ (32'h9e3779b9 * (k + 1));
    endfunction

    function automatic [511:0] lastmask(input integer len, input integer k);
        integer b;
        for (b = 0; b < 64; b = b + 1) lastmask[8*b +: 8] = (64 * k + b < len) ? 8'hFF : 8'h00;
    endfunction
    // expected: c2h {id, len}; h2c {id, halves, mty}
    typedef struct { int id; int len; } c2h_t;
    typedef struct { int id; int nh; int mty; } h2c_t;
    c2h_t c2h_q[$];
    h2c_t h2c_q[$];
    int n_c2h = 0, n_h2c = 0;
    longint c2h_beats = 0, h2c_beats = 0, cyc = 0;

    // ---- c2h source (RM user, 1024-bit) ----
    task automatic send_c2h(input integer id, input integer len);
        integer nh, k;
        nh = (len + 63) / 64;
        c2h_q.push_back('{id, len});
        for (k = 0; k < nh; k = k + 2) begin
            @(posedge rm_clk);
            while (!perf && ($urandom % 100) < p_st) @(posedge rm_clk);
            u_c2h_tvalid <= 1'b1;
            u_c2h_tdata  <= {(k + 1 < nh) ? pat(id, k + 1) : 512'd0, pat(id, k)};
            u_c2h_thi    <= (k + 1 < nh);
            u_c2h_tlast  <= (k + 2 >= nh);
            u_c2h_ctrl_len <= len; u_c2h_ctrl_qid <= id[11:0];
            @(posedge rm_clk); while (!u_c2h_tready) @(posedge rm_clk);
            u_c2h_tvalid <= 1'b0;
        end
    endtask
    // the perf source keeps valid up across beats
    task automatic send_c2h_fast(input integer id, input integer len);
        integer nh, k;
        nh = (len + 63) / 64;
        c2h_q.push_back('{id, len});
        for (k = 0; k < nh; k = k + 2) begin
            u_c2h_tvalid <= 1'b1;
            u_c2h_tdata  <= {(k + 1 < nh) ? pat(id, k + 1) : 512'd0, pat(id, k)};
            u_c2h_thi    <= (k + 1 < nh);
            u_c2h_tlast  <= (k + 2 >= nh);
            u_c2h_ctrl_len <= len; u_c2h_ctrl_qid <= id[11:0];
            @(posedge rm_clk); while (!u_c2h_tready) @(posedge rm_clk);
        end
        u_c2h_tvalid <= 1'b0;                 // the next call sets it again in the same step
    endtask
    // ---- c2h sink (CPM, 512-bit) ----
    integer cb = 0; c2h_t ce;
    always @(posedge dma_clk) begin
        if (!rstn_st) cb = 0;
        else if (cpm_c2h_tvalid && cpm_c2h_tready) begin
            c2h_beats = c2h_beats + 1;
            if (cb == 0) begin
                if (c2h_q.size() == 0) begin fail("c2h: packet with none expected"); ce = '{-1, 64}; end
                else ce = c2h_q.pop_front();
            end
            if (ce.id >= 0) begin
                // qdma_noc_rm pads an even number nh of beats with a zero beat
                int nh, nt, elen;
                logic [511:0] ed;
                nh = (ce.len + 63) / 64;
                nt = (nh % 2 == 0) ? nh + 1 : nh;
                elen = (nh % 2 == 0) ? 64 * nt : ce.len;
                // the static zeroes the bytes past ctrl_len in the last beat
                ed = (cb >= nh) ? 512'd0 : (pat(ce.id, cb) & lastmask(elen, cb));
                if (cpm_c2h_ctrl_len != elen)
                    fail($sformatf("c2h id %0d: ctrl_len %0d, want %0d", ce.id, cpm_c2h_ctrl_len, elen));
                if (cpm_c2h_tdata !== ed)
                    fail($sformatf("c2h id %0d beat %0d: data", ce.id, cb));
                if (cpm_c2h_tlast != (cb == nt - 1))
                    fail($sformatf("c2h id %0d beat %0d of %0d: tlast %0b", ce.id, cb, nt, cpm_c2h_tlast));
            end
            if (cpm_c2h_tlast) begin cb = 0; n_c2h = n_c2h + 1; end else cb = cb + 1;
        end
        cpm_c2h_tready <= perf || (($urandom % 100) >= p_st);
    end

    // ---- h2c source (CPM, 512-bit) ----
    task automatic send_h2c(input integer id, input integer nh, input integer mty);
        integer k;
        h2c_q.push_back('{id, nh, mty});
        for (k = 0; k < nh; k = k + 1) begin
            if (!perf) begin
                @(posedge dma_clk);
                while (($urandom % 100) < p_st) @(posedge dma_clk);
            end
            cpm_h2c_tvalid <= 1'b1; cpm_h2c_tdata <= pat(id, k); cpm_h2c_tlast <= (k == nh - 1);
            cpm_h2c_qid <= id[11:0]; cpm_h2c_mty <= (k == nh - 1) ? mty[5:0] : 6'd0;
            @(posedge dma_clk); while (!cpm_h2c_tready) @(posedge dma_clk);
            if (!perf) cpm_h2c_tvalid <= 1'b0;
        end
        if (perf) cpm_h2c_tvalid <= 1'b0;
    endtask
    // ---- h2c sink (RM user, 1024-bit) ----
    integer hh = 0; h2c_t he;
    always @(posedge rm_clk) begin
        if (!rstn_rm) hh = 0;
        else if (u_h2c_tvalid && u_h2c_tready) begin
            h2c_beats = h2c_beats + (u_h2c_thi ? 2 : 1);
            if (hh == 0) begin
                if (h2c_q.size() == 0) begin fail("h2c: packet with none expected"); he = '{-1, 2, 0}; end
                else he = h2c_q.pop_front();
            end
            if (he.id >= 0) begin
                if (u_h2c_tdata[511:0] !== pat(he.id, hh))
                    fail($sformatf("h2c id %0d half %0d: data", he.id, hh));
                if (u_h2c_thi != (hh + 1 < he.nh))
                    fail($sformatf("h2c id %0d half %0d of %0d: thi %0b", he.id, hh, he.nh, u_h2c_thi));
                else if (u_h2c_thi && u_h2c_tdata[1023:512] !== pat(he.id, hh + 1))
                    fail($sformatf("h2c id %0d half %0d: data", he.id, hh + 1));
                if (u_h2c_tlast != (hh + 2 >= he.nh))
                    fail($sformatf("h2c id %0d half %0d of %0d: tlast %0b", he.id, hh, he.nh, u_h2c_tlast));
                if (u_h2c_tlast && (u_h2c_mty != he.mty || u_h2c_qid != he.id % 4096))
                    fail($sformatf("h2c id %0d: mty %0d qid %0d, want %0d %0d", he.id, u_h2c_mty, u_h2c_qid, he.mty, he.id % 4096));
            end
            if (u_h2c_tlast) begin hh = 0; n_h2c = n_h2c + 1; end else hh = hh + 2;
        end
        u_h2c_tready <= perf || (($urandom % 100) >= p_st);
    end
    always @(posedge dma_clk) cyc = cyc + 1;
    longint h_idle = 0, h_bp = 0, c_bp = 0;
    always @(posedge dma_clk) begin
        if (!cpm_h2c_tvalid) h_idle = h_idle + 1;
        else if (!cpm_h2c_tready) h_bp = h_bp + 1;
    end
    always @(posedge rm_clk) if (u_c2h_tvalid && !u_c2h_tready) c_bp = c_bp + 1;

    integer next_id = 1;
    task automatic phase(input string name, input integer n);
        integer ic, ih, len, nh, t;
        fork
            for (ic = 0; ic < n; ic = ic + 1) begin
                case ($urandom % 4)
                    0: len = 1 + $urandom % 128;
                    1: len = 1 + $urandom % 1600;
                    2: len = 8900 + $urandom % 119;
                    default: len = 1 + $urandom % 9018;
                endcase
                send_c2h(next_id + ic, len);
            end
            for (ih = 0; ih < n; ih = ih + 1) begin
                nh = ($urandom % 3 == 0) ? 1 + $urandom % 4 : 1 + $urandom % 160;
                send_h2c(next_id + 5000 + ih, nh, $urandom % 64);
            end
        join
        next_id = next_id + 10000;
        t = 0;
        while ((c2h_q.size() || h2c_q.size() || cb || hh) && t < 200000) begin @(posedge dma_clk); t = t + 1; end
        repeat (300) @(posedge dma_clk);
        if (c2h_q.size() || h2c_q.size()) fail($sformatf("%s: %0d c2h, %0d h2c packets never arrived", name, c2h_q.size(), h2c_q.size()));
        if (st_status[0]) fail($sformatf("%s: static c2h framing error", name));
        if (rm_status[0]) fail($sformatf("%s: RM h2c framing error", name));
        $display("[%0t] %s: c2h done %0d, h2c done %0d, errors %0d", $time, name, n_c2h, n_h2c, errors);
    endtask
    task automatic reset_rm;
        @(posedge rm_clk); rstn_rm <= 1'b0; repeat (20) @(posedge rm_clk); rstn_rm <= 1'b1; repeat (20) @(posedge rm_clk);
    endtask
    task automatic reset_st;
        @(posedge dma_clk); rstn_st <= 1'b0; repeat (20) @(posedge dma_clk); rstn_st <= 1'b1; repeat (20) @(posedge dma_clk);
    endtask

    longint c0, h0, y0;
    integer i;
    initial begin
        repeat (20) @(posedge dma_clk);
        rstn_noc = 1; rstn_st = 1; rstn_rm = 1;
        repeat (20) @(posedge dma_clk);
        if (!perf) begin
            phase("stress 1", 300);
            reset_rm;           phase("after RM reset", 200);
            reset_st;           phase("after static reset", 200);
            reset_rm; reset_st; phase("after both", 200);
        end else begin
            // c2h alone, then h2c alone, then both: 9018 B frames / 141-beat packets
            fork
                for (i = 0; i < 400; i = i + 1) send_c2h_fast(i + 1, 9018);
                begin
                    repeat (3000) @(posedge dma_clk);
                    c0 = c2h_beats; y0 = cyc;
                    repeat (20000) @(posedge dma_clk);
                    $display("PERF c2h 9018 B: %0.3f beats/DMA cycle", real'(c2h_beats - c0) / real'(cyc - y0));
                end
            join
            u_c2h_tvalid <= 1'b0;
            repeat (3000) @(posedge dma_clk);
            fork
                for (i = 0; i < 400; i = i + 1) send_h2c(i + 20000, 141, 10);
                begin
                    repeat (3000) @(posedge dma_clk);
                    h0 = h2c_beats; y0 = cyc;
                    repeat (20000) @(posedge dma_clk);
                    $display("PERF h2c 141 beats: %0.3f beats/DMA cycle", real'(h2c_beats - h0) / real'(cyc - y0));
                end
            join
            repeat (5000) @(posedge dma_clk);
            fork
                for (i = 0; i < 300; i = i + 1) send_c2h_fast(i + 40000, 9018);
                for (i = 0; i < 300; i = i + 1) send_h2c(i + 50000, 141, 10);
                begin
                    repeat (3000) @(posedge dma_clk);
                    c0 = c2h_beats; h0 = h2c_beats; y0 = cyc; h_idle = 0; h_bp = 0; c_bp = 0;
                    repeat (20000) @(posedge dma_clk);
                    $display("PERF both: h2c source idle %0d, h2c backpressured %0d DMA cycles; c2h backpressured %0d RM cycles", h_idle, h_bp, c_bp);
                    $display("PERF both: %0d c2h / %0d h2c beats in %0d cycles", c2h_beats - c0, h2c_beats - h0, cyc - y0);
                    $display("PERF both: c2h %0.3f, h2c %0.3f beats/DMA cycle",
                             real'(c2h_beats - c0) / real'(cyc - y0), real'(h2c_beats - h0) / real'(cyc - y0));
                end
            join
            u_c2h_tvalid <= 1'b0;
            repeat (20000) @(posedge dma_clk);
            if (c2h_q.size() || h2c_q.size()) fail($sformatf("perf: %0d c2h, %0d h2c packets never arrived", c2h_q.size(), h2c_q.size()));
        end
        if (errors == 0) $display("PASS (%s)", mode);
        else             $display("FAIL (%s): %0d errors", mode, errors);
        $finish;
    end
    initial begin
        #20000000;
        $display("FAIL (%s): timeout", mode);
        $finish;
    end
endmodule
