// QDMA streaming over the NoC, RM side: the counterpart of qdma_noc_static
// for logic in the service-layer RM (formats are documented there).
//
// Runs on any RM clock (the NoC crosses the clock domain). With two 512-bit
// ports per direction, the RM clock needs to be at least about 200 MHz for
// 25 GB/s.
//
// User interface (u_*):
//   h2c   stream out; qid, port_id, err, mdata, mty, zero_byte, tcrc are valid
//         on the tlast beat (they arrive in the trailer).
//   c2h   stream in; ctrl_len, ctrl_qid, ctrl_port_id, ctrl_marker,
//         ctrl_has_cmpt are taken on the first beat. ctrl_len must be at least
//         1 and match the bytes sent; the static derives mty, tcrc and the ECC.
//         Padding: the static merges c2h with one port counter across packets,
//         so every packet must have an even number of NoC beats (header + N
//         beats of 64 B, N = ceil(ctrl_len / 64)). When N is even, one zero beat
//         is appended and the CPM gets ctrl_len = 64 * (N + 1): 64 more bytes
//         reach the host buffer (and the bytes between ctrl_len and the end of
//         its last beat). That changes the number of 4 KiB C2H buffers the packet
//         takes only when N is a multiple of 64; a completion should then give
//         the padded length (nic_core does).
//
// WIDE = 1: h2c and c2h are 1024 bits, two 512-bit halves per beat ([511:0]
// first), so that one RM clock cycle carries two NoC beats (250 MHz x 1024 bits
// is above the 390 MHz x 512 bits of the CPM side). u_h2c_thi / u_c2h_thi: the
// high half has data; it is 1 on every beat but the last, where it is 0 when
// the packet has an odd number of 512-bit beats. For h2c, mty counts the empty
// bytes of the last half. For c2h, ctrl_len gives the bytes, so the 512-bit
// beats of the packet are ceil(ctrl_len / 64). WIDE = 0: 512 bits, u_h2c_thi
// is 0 and u_c2h_thi is not used.
//   cmpt  one entry per handshake, size 0-3 = 8/16/32/64 bytes (data[255:0]
//         for sizes 0-2); the static computes dpar.
//   c2h_sts, dsc_sts, qsts: one-cycle valid pulses; evt_overflow is sticky.
//   irq   raise valid with vec/fnc stable, keep it until ack or fail (one
//         cycle), then drop it for at least one cycle.
//   crdt  valid/rdy.
`timescale 1ns / 1ps

module qdma_noc_rm #(
    parameter integer WIDE = 0,
    // WIDE: depth of the block-RAM FIFO in front of each h2c port
    parameter integer HDEPTH = 512
) (
    input  wire         clk,
    input  wire         rstn,

    output wire [512*WIDE+511:0] u_h2c_tdata,
    output wire         u_h2c_thi,
    output wire         u_h2c_tvalid,
    input  wire         u_h2c_tready,
    output wire         u_h2c_tlast,
    output wire [11:0]  u_h2c_qid,
    output wire [2:0]   u_h2c_port_id,
    output wire         u_h2c_err,
    output wire [31:0]  u_h2c_mdata,
    output wire [5:0]   u_h2c_mty,
    output wire         u_h2c_zero_byte,
    output wire [31:0]  u_h2c_tcrc,

    input  wire [512*WIDE+511:0] u_c2h_tdata,
    input  wire         u_c2h_thi,
    input  wire         u_c2h_tvalid,
    output wire         u_c2h_tready,
    input  wire         u_c2h_tlast,
    input  wire [15:0]  u_c2h_ctrl_len,
    input  wire [11:0]  u_c2h_ctrl_qid,
    input  wire [2:0]   u_c2h_ctrl_port_id,
    input  wire         u_c2h_ctrl_marker,
    input  wire         u_c2h_ctrl_has_cmpt,

    input  wire [511:0] u_cmpt_data,
    input  wire         u_cmpt_tvalid,
    output wire         u_cmpt_tready,
    input  wire [1:0]   u_cmpt_size,
    input  wire [2:0]   u_cmpt_col_idx,
    input  wire [2:0]   u_cmpt_err_idx,
    input  wire [12:0]  u_cmpt_qid,
    input  wire [1:0]   u_cmpt_cmpt_type,
    input  wire [15:0]  u_cmpt_wait_pld_pkt_id,
    input  wire [2:0]   u_cmpt_port_id,
    input  wire         u_cmpt_marker,
    input  wire         u_cmpt_user_trig,
    input  wire         u_cmpt_no_wrb_marker,

    output wire         u_c2h_sts_valid,
    output wire         u_c2h_sts_drop,
    output wire [11:0]  u_c2h_sts_qid,
    output wire         u_c2h_sts_last,
    output wire         u_c2h_sts_status_cmp,
    output wire         u_c2h_sts_error,

    output wire         u_dsc_sts_valid,
    output wire         u_dsc_sts_byp,
    output wire         u_dsc_sts_dir,
    output wire         u_dsc_sts_mm,
    output wire [11:0]  u_dsc_sts_qid,
    output wire [15:0]  u_dsc_sts_avl,
    output wire [15:0]  u_dsc_sts_pidx,
    output wire [2:0]   u_dsc_sts_port_id,
    output wire         u_dsc_sts_qinv,
    output wire         u_dsc_sts_irq_arm,
    output wire         u_dsc_sts_error,
    output wire         u_dsc_sts_qen,

    output wire         u_qsts_vld,
    output wire [7:0]   u_qsts_op,
    output wire [63:0]  u_qsts_data,
    output wire [2:0]   u_qsts_port_id,
    output wire [12:0]  u_qsts_qid,

    output wire         u_evt_overflow,

    input  wire         u_irq_valid,
    input  wire [10:0]  u_irq_vec,
    input  wire [12:0]  u_irq_fnc,
    output reg          u_irq_ack,
    output reg          u_irq_fail,

    input  wire         u_crdt_valid,
    output wire         u_crdt_rdy,
    input  wire         u_crdt_dir,
    input  wire [15:0]  u_crdt_crdt,
    input  wire [11:0]  u_crdt_qid,
    input  wire         u_crdt_fence,

    // ---- NoC streams ----
    input  wire         s_h2c0_tvalid,
    output wire         s_h2c0_tready,
    input  wire [511:0] s_h2c0_tdata,
    input  wire [63:0]  s_h2c0_tkeep,
    input  wire         s_h2c0_tlast,
    input  wire         s_h2c1_tvalid,
    output wire         s_h2c1_tready,
    input  wire [511:0] s_h2c1_tdata,
    input  wire [63:0]  s_h2c1_tkeep,
    input  wire         s_h2c1_tlast,
    input  wire         s_evt_tvalid,
    output wire         s_evt_tready,
    input  wire [255:0] s_evt_tdata,
    input  wire [31:0]  s_evt_tkeep,
    input  wire         s_evt_tlast,

    output wire         m_c2h0_tvalid,
    input  wire         m_c2h0_tready,
    output wire [511:0] m_c2h0_tdata,
    output wire [63:0]  m_c2h0_tkeep,
    output wire         m_c2h0_tlast,
    output wire         m_c2h1_tvalid,
    input  wire         m_c2h1_tready,
    output wire [511:0] m_c2h1_tdata,
    output wire [63:0]  m_c2h1_tkeep,
    output wire         m_c2h1_tlast,
    output wire         m_cmpt_tvalid,
    input  wire         m_cmpt_tready,
    output wire [511:0] m_cmpt_tdata,
    output wire [63:0]  m_cmpt_tkeep,
    output wire         m_cmpt_tlast,
    output wire         m_cmd_tvalid,
    input  wire         m_cmd_tready,
    output wire [255:0] m_cmd_tdata,
    output wire [31:0]  m_cmd_tkeep,
    output wire         m_cmd_tlast,

    // sticky: [0] h2c framing error
    output wire [0:0]   status,
    // debug (read through nic_core page 0x0F; WIDE only, 0 with WIDE = 0): 32-bit
    // words [0] h2c0 beats in, [1] h2c1 beats in, [2] h2c0 trailers, [3] h2c1
    // trailers, [4] u_h2c beats out, [5] u_h2c packets out, [6] c2h0 beats out,
    // [7] c2h1 beats out, [8] live h2c/c2h handshake and merge state ([31:28]
    // {h2c1 deep FIFO full, not empty, h2c0 deep FIFO full, not empty})
    output wire [287:0] dbg
);
    assign m_c2h0_tkeep = {64{1'b1}};
    assign m_c2h1_tkeep = {64{1'b1}};
    assign m_cmpt_tkeep = {64{1'b1}};
    assign m_cmd_tkeep  = {32{1'b1}};
    assign m_cmd_tlast  = 1'b1;

    reg h_ferr;
    generate if (WIDE == 0) begin : g_narrow
        // =====================================================================
        // H2C: merge h2c0/h2c1; a data beat leaves once the beat after it is
        // known, so the last one carries the trailer fields
        // =====================================================================
        wire         h0_v, h1_v;
        wire [512:0] h0_d, h1_d;
        wire         h0_pop, h1_pop;
        qnoc_skid #(.W(513)) u_hs0 (.clk(clk), .rstn(rstn),
            .s_valid(s_h2c0_tvalid), .s_ready(s_h2c0_tready), .s_data({s_h2c0_tlast, s_h2c0_tdata}),
            .m_valid(h0_v), .m_ready(h0_pop), .m_data(h0_d));
        qnoc_skid #(.W(513)) u_hs1 (.clk(clk), .rstn(rstn),
            .s_valid(s_h2c1_tvalid), .s_ready(s_h2c1_tready), .s_data({s_h2c1_tlast, s_h2c1_tdata}),
            .m_valid(h1_v), .m_ready(h1_pop), .m_data(h1_d));
        reg          h_sel;
        wire         cur_v = h_sel ? h1_v : h0_v;
        wire [512:0] cur_d = h_sel ? h1_d : h0_d;
        wire         nxt_v = h_sel ? h0_v : h1_v;
        wire [512:0] nxt_d = h_sel ? h0_d : h1_d;
        wire         ho_ready;
        wire         h_stray = cur_v & cur_d[512];          // a trailer where data belongs
        wire         h_out   = cur_v & ~cur_d[512] & nxt_v & ho_ready;
        wire         h_end   = nxt_d[512];
        assign h0_pop = (h_out & (~h_sel | h_end)) | (h_stray & ~h_sel);
        assign h1_pop = (h_out & ( h_sel | h_end)) | (h_stray &  h_sel);
        always @(posedge clk) begin
            if (!rstn) begin
                h_sel  <= 1'b0;
                h_ferr <= 1'b0;
            end else begin
                // every packet starts on port 0 (qdma_noc_static.v)
                if (h_out)
                    h_sel <= h_end ? 1'b0 : ~h_sel;
                if (h_stray) begin
                    h_sel  <= 1'b0;                     // a trailer ends a packet
                    h_ferr <= 1'b1;
                end
                if (h_out && h_end && nxt_d[511:508] != 4'hA)
                    h_ferr <= 1'b1;
            end
        end
        // {tcrc, zero_byte, mty, mdata, err, port_id, qid} = trailer[87:56], [54:0]
        wire [86:0] h_meta = h_end ? {nxt_d[87:56], nxt_d[54:0]} : 87'd0;
        wire [599:0] ho_d;
        qnoc_skid #(.W(600)) u_ho (.clk(clk), .rstn(rstn),
            .s_valid(h_out), .s_ready(ho_ready), .s_data({h_meta, h_end, cur_d[511:0]}),
            .m_valid(u_h2c_tvalid), .m_ready(u_h2c_tready), .m_data(ho_d));
        assign u_h2c_tdata     = ho_d[511:0];
        assign u_h2c_tlast     = ho_d[512];
        assign u_h2c_qid       = ho_d[524:513];
        assign u_h2c_port_id   = ho_d[527:525];
        assign u_h2c_err       = ho_d[528];
        assign u_h2c_mdata     = ho_d[560:529];
        assign u_h2c_mty       = ho_d[566:561];
        assign u_h2c_zero_byte = ho_d[567];
        assign u_h2c_tcrc      = ho_d[599:568];

        // =====================================================================
        // C2H: header + data, split over c2h0/c2h1
        // =====================================================================
        // Every packet starts on port 0: the header there, data beat j on port
        // (j + 1) mod 2, and with N even a zero beat (index N, port 1) next to
        // the last one, so header + data is even (see the padding note above).
        reg  c_sel, c_first, c_pad;
        wire cq0_ready, cq1_ready;
        assign u_c2h_tready = cq0_ready & cq1_ready;
        wire c_acc = u_c2h_tvalid & u_c2h_tready;
        wire [9:0]  c_n    = u_c2h_ctrl_len[15:6] + {9'd0, |u_c2h_ctrl_len[5:0]};
        wire        c_padn = c_first ? ~c_n[0] : c_pad;
        wire [15:0] c_len  = c_n[0] ? u_c2h_ctrl_len : {c_n + 10'd1, 6'd0};
        wire [512:0] c_hdr = {1'b0, 4'hC, 475'd0, u_c2h_ctrl_has_cmpt, u_c2h_ctrl_marker,
                              u_c2h_ctrl_port_id, u_c2h_ctrl_qid, c_len};
        wire [512:0] c_dat = {u_c2h_tlast & ~c_padn, u_c2h_tdata};
        wire         c_pb  = u_c2h_tlast & c_padn;              // the zero beat goes with this one
        wire cq0_push = c_acc & (~c_sel | c_first);
        wire cq1_push = c_acc & ( c_sel | c_first | c_pb);
        wire [512:0] cq0_in = c_first ? c_hdr : c_dat;
        wire [512:0] cq1_in = (c_pb && !c_first && !c_sel) ? {1'b1, 512'd0} : c_dat;
        always @(posedge clk) begin
            if (!rstn) begin
                c_sel   <= 1'b0;
                c_first <= 1'b1;
                c_pad   <= 1'b0;
            end else if (c_acc) begin
                c_sel   <= u_c2h_tlast ? 1'b0 : (c_first ? c_sel : ~c_sel);
                c_first <= u_c2h_tlast;
                if (c_first) c_pad <= ~c_n[0];
            end
        end
        wire         cf0_v, cf1_v, cs0_r, cs1_r;
        wire [512:0] cf0_d, cf1_d, cs0_d, cs1_d;
        qnoc_fifo #(.W(513), .DEPTH(4)) u_cq0 (.clk(clk), .rstn(rstn),
            .s_valid(cq0_push), .s_ready(cq0_ready), .s_data(cq0_in),
            .m_valid(cf0_v), .m_ready(cs0_r), .m_data(cf0_d));
        qnoc_fifo #(.W(513), .DEPTH(4)) u_cq1 (.clk(clk), .rstn(rstn),
            .s_valid(cq1_push), .s_ready(cq1_ready), .s_data(cq1_in),
            .m_valid(cf1_v), .m_ready(cs1_r), .m_data(cf1_d));
        qnoc_skid #(.W(513)) u_cs0 (.clk(clk), .rstn(rstn),
            .s_valid(cf0_v), .s_ready(cs0_r), .s_data(cf0_d),
            .m_valid(m_c2h0_tvalid), .m_ready(m_c2h0_tready), .m_data(cs0_d));
        qnoc_skid #(.W(513)) u_cs1 (.clk(clk), .rstn(rstn),
            .s_valid(cf1_v), .s_ready(cs1_r), .s_data(cf1_d),
            .m_valid(m_c2h1_tvalid), .m_ready(m_c2h1_tready), .m_data(cs1_d));
        assign {m_c2h0_tlast, m_c2h0_tdata} = cs0_d;
        assign {m_c2h1_tlast, m_c2h1_tdata} = cs1_d;

        assign u_h2c_thi = 1'b0;
        assign dbg = 288'd0;
    end else begin : g_wide
        // =================================================================
        // H2C, WIDE: one beat of each port per cycle. At a packet start
        // (the merge is always at one) port 0 holds data beat 2k and port 1
        // beat 2k + 1 or the trailer. Whether 2k + 1 is the last data beat is
        // known from port 0's next entry, so port 0 is read two deep.
        // =================================================================
        wire         p0_v0, p0_v1, p1_v0;
        wire [512:0] p0_d0, p0_d1, p1_d0, p1_d1;
        wire         p1_v1;
        wire [1:0]   p0_pop;
        wire         p1_pop;
        wire [7:0]   hp0_cnt, hp1_cnt;
        // Each port first goes into a deep block-RAM FIFO. The NoC may carry
        // both ports through shared buffers: if the merge stops taking port 1
        // while it waits for port 0, port-1 beats back up into the NoC and can
        // block the very port-0 beats it waits for (seen on hardware with RM
        // 13: port 1 eight entries deep, port 0 one, the CPM stopped). The
        // deep FIFOs keep taking both ports far beyond the NoC's own buffering,
        // so the skew between the ports never reaches back into the NoC.
        // On the hpin static the two h2c NSUs sit in different NoC columns
        // (X0Y5, X1Y8), about two clock regions apart, so each port has two
        // skid stages between its FIFO (placed at its NSU) and the merge.
        wire         hd0_v, hd1_v, hd0_r, hd1_r, hk0_v, hk1_v, hk0_r, hk1_r;
        wire         hj0_v, hj1_v, hj0_r, hj1_r;
        wire [512:0] hd0_d, hd1_d, hk0_d, hk1_d, hj0_d, hj1_d;
        wire         hd0_full, hd1_full, hd0_any, hd1_any;
        qnoc_rm_bfifo #(.W(513), .DEPTH(HDEPTH)) u_hd0 (.clk(clk), .rstn(rstn),
            .s_valid(s_h2c0_tvalid), .s_ready(s_h2c0_tready), .s_data({s_h2c0_tlast, s_h2c0_tdata}),
            .m_valid(hd0_v), .m_ready(hd0_r), .m_data(hd0_d), .full(hd0_full), .any(hd0_any));
        qnoc_rm_bfifo #(.W(513), .DEPTH(HDEPTH)) u_hd1 (.clk(clk), .rstn(rstn),
            .s_valid(s_h2c1_tvalid), .s_ready(s_h2c1_tready), .s_data({s_h2c1_tlast, s_h2c1_tdata}),
            .m_valid(hd1_v), .m_ready(hd1_r), .m_data(hd1_d), .full(hd1_full), .any(hd1_any));
        qnoc_skid #(.W(513)) u_hj0 (.clk(clk), .rstn(rstn),
            .s_valid(hd0_v), .s_ready(hd0_r), .s_data(hd0_d),
            .m_valid(hj0_v), .m_ready(hj0_r), .m_data(hj0_d));
        qnoc_skid #(.W(513)) u_hj1 (.clk(clk), .rstn(rstn),
            .s_valid(hd1_v), .s_ready(hd1_r), .s_data(hd1_d),
            .m_valid(hj1_v), .m_ready(hj1_r), .m_data(hj1_d));
        qnoc_skid #(.W(513)) u_hk0 (.clk(clk), .rstn(rstn),
            .s_valid(hj0_v), .s_ready(hj0_r), .s_data(hj0_d),
            .m_valid(hk0_v), .m_ready(hk0_r), .m_data(hk0_d));
        qnoc_skid #(.W(513)) u_hk1 (.clk(clk), .rstn(rstn),
            .s_valid(hj1_v), .s_ready(hj1_r), .s_data(hj1_d),
            .m_valid(hk1_v), .m_ready(hk1_r), .m_data(hk1_d));
        qnoc_rm_peek2 #(.W(513), .DEPTH(8)) u_hp0 (.clk(clk), .rstn(rstn),
            .s_valid(hk0_v), .s_ready(hk0_r), .s_data(hk0_d),
            .v0(p0_v0), .d0(p0_d0), .v1(p0_v1), .d1(p0_d1), .pop(p0_pop), .count(hp0_cnt));
        qnoc_rm_peek2 #(.W(513), .DEPTH(8)) u_hp1 (.clk(clk), .rstn(rstn),
            .s_valid(hk1_v), .s_ready(hk1_r), .s_data(hk1_d),
            .v0(p1_v0), .d0(p1_d0), .v1(p1_v1), .d1(p1_d1), .pop({1'b0, p1_pop}), .count(hp1_cnt));
        wire         ho_ready;
        wire         t0 = p0_d0[512], t1 = p1_d0[512], t2 = p0_d1[512];
        // a: two data beats, the next port-0 entry known; b: one data beat, then the trailer
        wire         w_two  = p0_v0 & ~t0 & p1_v0 & ~t1 & p0_v1;
        wire         w_one  = p0_v0 & ~t0 & p1_v0 &  t1;
        wire         w_out  = (w_two | w_one) & ho_ready;
        wire         w_stray = p0_v0 & t0;                    // a trailer on port 0 at a packet start
        wire         w_last = w_one | t2;
        wire [511:0] w_trl  = w_one ? p1_d0[511:0] : p0_d1[511:0];
        assign p0_pop = w_stray ? 2'd1 : !w_out ? 2'd0 : (w_two & t2) ? 2'd2 : 2'd1;
        assign p1_pop = w_out;
        always @(posedge clk) begin
            if (!rstn)
                h_ferr <= 1'b0;
            else if (w_stray || (w_out && w_last && w_trl[511:508] != 4'hA))
                h_ferr <= 1'b1;
        end
        // {tcrc, zero_byte, mty, mdata, err, port_id, qid} = trailer[87:56], [54:0]
        wire [86:0]  w_meta = w_last ? {w_trl[87:56], w_trl[54:0]} : 87'd0;
        wire [1112:0] ho_d;
        qnoc_skid #(.W(1113)) u_ho (.clk(clk), .rstn(rstn),
            .s_valid(w_out), .s_ready(ho_ready),
            .s_data({w_meta, w_two, w_last, (w_two ? p1_d0[511:0] : 512'd0), p0_d0[511:0]}),
            .m_valid(u_h2c_tvalid), .m_ready(u_h2c_tready), .m_data(ho_d));
        assign u_h2c_tdata     = ho_d[1023:0];
        assign u_h2c_tlast     = ho_d[1024];
        assign u_h2c_thi       = ho_d[1025];
        assign u_h2c_qid       = ho_d[1037:1026];
        assign u_h2c_port_id   = ho_d[1040:1038];
        assign u_h2c_err       = ho_d[1041];
        assign u_h2c_mdata     = ho_d[1073:1042];
        assign u_h2c_mty       = ho_d[1079:1074];
        assign u_h2c_zero_byte = ho_d[1080];
        assign u_h2c_tcrc      = ho_d[1112:1081];

        // debug counters and live state (no effect on the datapath)
        reg [31:0] d_b0, d_b1, d_t0, d_t1, d_ob, d_op, d_c0, d_c1;
        always @(posedge clk) begin
            if (!rstn) begin
                d_b0 <= 0; d_b1 <= 0; d_t0 <= 0; d_t1 <= 0; d_ob <= 0; d_op <= 0; d_c0 <= 0; d_c1 <= 0;
            end else begin
                if (s_h2c0_tvalid && s_h2c0_tready) begin d_b0 <= d_b0 + 1; if (s_h2c0_tlast) d_t0 <= d_t0 + 1; end
                if (s_h2c1_tvalid && s_h2c1_tready) begin d_b1 <= d_b1 + 1; if (s_h2c1_tlast) d_t1 <= d_t1 + 1; end
                if (u_h2c_tvalid && u_h2c_tready) begin d_ob <= d_ob + 1; if (u_h2c_tlast) d_op <= d_op + 1; end
                if (m_c2h0_tvalid && m_c2h0_tready) d_c0 <= d_c0 + 1;
                if (m_c2h1_tvalid && m_c2h1_tready) d_c1 <= d_c1 + 1;
            end
        end
        reg [31:0] d_live;
        always @(posedge clk)
            d_live <= {hd1_full, hd1_any, hd0_full, hd0_any, hp1_cnt[3:0], hp0_cnt[3:0],
                       m_c2h1_tready, m_c2h1_tvalid, m_c2h0_tready, m_c2h0_tvalid,
                       u_h2c_tready, u_h2c_tvalid, ho_ready, w_stray, w_one, w_two,
                       t2, t1, t0, p1_v0, p0_v1, p0_v0,
                       s_h2c1_tready, s_h2c1_tvalid, s_h2c0_tready, s_h2c0_tvalid};
        assign dbg = {d_live, d_c1, d_c0, d_op, d_ob, d_t1, d_t0, d_b1, d_b0};

        // =================================================================
        // C2H, WIDE: every packet starts on port 0 with its header; data beat
        // j goes to port (j + 1) mod 2, so a 1024-bit beat sends its low half
        // to port 1 and its high half to port 0, after the header on a first
        // beat (port 0 takes two entries then; port 1 two on a padded last beat).
        // =================================================================
        // N even (then the last beat has thi): the zero beat (index N) goes to
        // port 1 after the last beat's low half (see the padding note above)
        reg  c_first, c_pad;
        wire q0_room2, q1_room2;
        assign u_c2h_tready = q0_room2 & q1_room2;
        wire c_acc = u_c2h_tvalid & u_c2h_tready;
        wire [9:0]  c_n    = u_c2h_ctrl_len[15:6] + {9'd0, |u_c2h_ctrl_len[5:0]};
        wire        c_padn = c_first ? ~c_n[0] : c_pad;
        wire [15:0] c_len  = c_n[0] ? u_c2h_ctrl_len : {c_n + 10'd1, 6'd0};
        wire [512:0] c_hdr = {1'b0, 4'hC, 475'd0, u_c2h_ctrl_has_cmpt, u_c2h_ctrl_marker,
                              u_c2h_ctrl_port_id, u_c2h_ctrl_qid, c_len};
        wire [512:0] c_lo  = {u_c2h_tlast & ~u_c2h_thi, u_c2h_tdata[511:0]};
        wire [512:0] c_hi  = {u_c2h_tlast & ~c_padn,    u_c2h_tdata[1023:512]};
        always @(posedge clk) begin
            if (!rstn) begin
                c_first <= 1'b1;
                c_pad   <= 1'b0;
            end else if (c_acc) begin
                c_first <= u_c2h_tlast;
                if (c_first) c_pad <= ~c_n[0];
            end
        end
        wire         cf0_v, cf1_v, cs0_r, cs1_r;
        wire [512:0] cf0_d, cf1_d, cs0_d, cs1_d;
        // port 0: the header (first beat) and the high half, in that order
        qnoc_rm_fifo2 #(.W(513), .DEPTH(8)) u_cq0 (.clk(clk), .rstn(rstn),
            .s_valid0(c_acc & (c_first | u_c2h_thi)), .s_data0(c_first ? c_hdr : c_hi),
            .s_valid1(c_acc & c_first & u_c2h_thi), .s_data1(c_hi), .s_room2(q0_room2),
            .m_valid(cf0_v), .m_ready(cs0_r), .m_data(cf0_d));
        // port 1: the low half, and the zero beat after a last beat
        qnoc_rm_fifo2 #(.W(513), .DEPTH(8)) u_cq1 (.clk(clk), .rstn(rstn),
            .s_valid0(c_acc), .s_data0(c_lo),
            .s_valid1(c_acc & u_c2h_tlast & c_padn), .s_data1({1'b1, 512'd0}), .s_room2(q1_room2),
            .m_valid(cf1_v), .m_ready(cs1_r), .m_data(cf1_d));
        qnoc_skid #(.W(513)) u_cs0 (.clk(clk), .rstn(rstn),
            .s_valid(cf0_v), .s_ready(cs0_r), .s_data(cf0_d),
            .m_valid(m_c2h0_tvalid), .m_ready(m_c2h0_tready), .m_data(cs0_d));
        qnoc_skid #(.W(513)) u_cs1 (.clk(clk), .rstn(rstn),
            .s_valid(cf1_v), .s_ready(cs1_r), .s_data(cf1_d),
            .m_valid(m_c2h1_tvalid), .m_ready(m_c2h1_tready), .m_data(cs1_d));
        assign {m_c2h0_tlast, m_c2h0_tdata} = cs0_d;
        assign {m_c2h1_tlast, m_c2h1_tdata} = cs1_d;
    end endgenerate

    // =====================================================================
    // CMPT: one beat (8-32 B) or two (64 B)
    // =====================================================================
    reg          k_hv, k_ph;
    reg  [511:0] k_hd;
    reg  [44:0]  k_hf;
    wire         ks_ready;
    wire         k_long = (k_hf[1:0] == 2'd3);
    wire         k_emit = k_hv & ks_ready;
    wire         k_done = k_emit & (~k_long | k_ph);
    assign u_cmpt_tready = ~k_hv | k_done;
    wire [44:0] u_f = {u_cmpt_no_wrb_marker, u_cmpt_user_trig, u_cmpt_marker, u_cmpt_port_id,
                       u_cmpt_wait_pld_pkt_id, u_cmpt_cmpt_type, u_cmpt_qid, u_cmpt_err_idx,
                       u_cmpt_col_idx, u_cmpt_size};
    always @(posedge clk) begin
        if (!rstn) begin
            k_hv <= 1'b0;
            k_ph <= 1'b0;
        end else begin
            if (k_emit)
                k_ph <= k_long & ~k_ph;
            if (u_cmpt_tvalid && u_cmpt_tready) begin
                k_hv <= 1'b1;
                k_hd <= u_cmpt_data;
                k_hf <= u_f;
            end else if (k_done) begin
                k_hv <= 1'b0;
            end
        end
    end
    wire [512:0] k_beat = !k_long ? {1'b1, 4'h0, 207'd0, k_hf, k_hd[255:0]}
                        : k_ph    ? {1'b1, 467'd0, k_hf}
                        :           {1'b0, k_hd};
    wire [512:0] ks_d;
    qnoc_skid #(.W(513)) u_ks (.clk(clk), .rstn(rstn),
        .s_valid(k_emit), .s_ready(ks_ready), .s_data(k_beat),
        .m_valid(m_cmpt_tvalid), .m_ready(m_cmpt_tready), .m_data(ks_d));
    assign {m_cmpt_tlast, m_cmpt_tdata} = ks_d;

    // =====================================================================
    // EVT
    // =====================================================================
    reg         e_v;
    reg [163:0] e_d;
    reg         e_ovf;
    assign s_evt_tready = 1'b1;
    always @(posedge clk) begin
        if (!rstn) begin
            e_v   <= 1'b0;
            e_ovf <= 1'b0;
        end else begin
            e_v <= s_evt_tvalid;
            if (s_evt_tvalid && s_evt_tdata[163])
                e_ovf <= 1'b1;
        end
        e_d <= s_evt_tdata[163:0];
    end
    assign u_c2h_sts_valid      = e_v & e_d[0];
    assign u_c2h_sts_drop       = e_d[1];
    assign u_c2h_sts_qid        = e_d[13:2];
    assign u_c2h_sts_last       = e_d[14];
    assign u_c2h_sts_status_cmp = e_d[15];
    assign u_c2h_sts_error      = e_d[16];
    assign u_dsc_sts_valid      = e_v & e_d[17];
    assign u_dsc_sts_byp        = e_d[18];
    assign u_dsc_sts_dir        = e_d[19];
    assign u_dsc_sts_mm         = e_d[20];
    assign u_dsc_sts_qid        = e_d[32:21];
    assign u_dsc_sts_avl        = e_d[48:33];
    assign u_dsc_sts_pidx       = e_d[64:49];
    assign u_dsc_sts_port_id    = e_d[67:65];
    assign u_dsc_sts_qinv       = e_d[68];
    assign u_dsc_sts_irq_arm    = e_d[69];
    assign u_dsc_sts_error      = e_d[70];
    assign u_dsc_sts_qen        = e_d[71];
    assign u_qsts_vld           = e_v & e_d[72];
    assign u_qsts_op            = e_d[80:73];
    assign u_qsts_data          = e_d[144:81];
    assign u_qsts_port_id       = e_d[147:145];
    assign u_qsts_qid           = e_d[160:148];
    assign u_evt_overflow       = e_ovf;
    wire   e_ack  = e_v & e_d[161];
    wire   e_fail = e_v & e_d[162];

    // =====================================================================
    // CMD: credits and interrupt requests
    // =====================================================================
    reg  [1:0] i_st;                   // 0 idle, 1 request pending, 2 waiting for the answer, 3 waiting for valid low
    wire       ms_ready;
    wire       i_req  = (i_st == 2'd1);
    wire       m_send = (u_crdt_valid | i_req) & ms_ready;
    assign u_crdt_rdy = ms_ready;
    always @(posedge clk) begin
        if (!rstn) begin
            i_st       <= 2'd0;
            u_irq_ack  <= 1'b0;
            u_irq_fail <= 1'b0;
        end else begin
            u_irq_ack  <= 1'b0;
            u_irq_fail <= 1'b0;
            case (i_st)
                2'd0: if (u_irq_valid) i_st <= 2'd1;
                2'd1: if (m_send) i_st <= 2'd2;
                2'd2: if (e_ack || e_fail) begin
                    u_irq_ack  <= e_ack;
                    u_irq_fail <= e_fail & ~e_ack;
                    i_st       <= 2'd3;
                end
                default: if (!u_irq_valid) i_st <= 2'd0;
            endcase
        end
    end
    wire [255:0] m_beat = {4'hD, 196'd0, u_irq_fnc, u_irq_vec, i_req,
                           u_crdt_fence, u_crdt_qid, u_crdt_crdt, u_crdt_dir, u_crdt_valid};
    qnoc_skid #(.W(256)) u_ms (.clk(clk), .rstn(rstn),
        .s_valid(m_send), .s_ready(ms_ready), .s_data(m_beat),
        .m_valid(m_cmd_tvalid), .m_ready(m_cmd_tready), .m_data(m_cmd_tdata));

    assign status = h_ferr;
endmodule

// FIFO in block RAM for qdma_noc_rm WIDE (h2c ports): first-word fall-through,
// the read registered at the RAM, so m_data comes straight from the RAM output.
// full / any: no room / at least one entry (debug).
module qnoc_rm_bfifo #(
    parameter integer W     = 8,
    parameter integer DEPTH = 512
) (
    input  wire         clk,
    input  wire         rstn,
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [W-1:0] s_data,
    output wire         m_valid,
    input  wire         m_ready,
    output wire [W-1:0] m_data,
    output wire         full,
    output wire         any
);
    localparam integer A = $clog2(DEPTH);
    (* ram_style = "block" *) reg [W-1:0] mem [0:DEPTH-1];
    reg [A:0]   wr, rd;
    reg         o_v;
    reg [W-1:0] o_d;
    wire empty = (wr == rd);
    assign full    = (wr[A] != rd[A]) && (wr[A-1:0] == rd[A-1:0]);
    assign s_ready = ~full;
    assign m_valid = o_v;
    assign m_data  = o_d;
    assign any     = ~empty | o_v;
    // a write never hits the read address: reads need a non-empty FIFO and
    // writes a non-full one, and the two addresses are equal only when one of
    // those holds
    wire rd_en = ~empty & (~o_v | m_ready);
    always @(posedge clk) begin
        if (s_valid && !full)
            mem[wr[A-1:0]] <= s_data;
        if (rd_en)
            o_d <= mem[rd[A-1:0]];
    end
    always @(posedge clk) begin
        if (!rstn) begin
            wr  <= 0;
            rd  <= 0;
            o_v <= 1'b0;
        end else begin
            if (s_valid && !full)
                wr <= wr + 1'b1;
            if (rd_en)
                rd <= rd + 1'b1;
            if (rd_en)
                o_v <= 1'b1;
            else if (m_ready)
                o_v <= 1'b0;
        end
    end
endmodule

// FIFO for qdma_noc_rm WIDE: the head and the entry after it are visible, and
// up to two entries leave per cycle (pop must not exceed the valid entries).
// DEPTH a power of two; s_ready = not full, from registers.
module qnoc_rm_peek2 #(
    parameter integer W     = 8,
    parameter integer DEPTH = 8
) (
    input  wire         clk,
    input  wire         rstn,
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [W-1:0] s_data,
    output wire         v0,
    output wire [W-1:0] d0,
    output wire         v1,
    output wire [W-1:0] d1,
    input  wire [1:0]   pop,
    output wire [7:0]   count               // entries held (debug)
);
    localparam integer A = $clog2(DEPTH);
    reg [W-1:0] mem [0:DEPTH-1];
    reg [A:0]   wr, rd;
    wire [A:0]  cnt = wr - rd;
    assign count = cnt;
    wire [A:0]  rd1 = rd + 1'b1;
    assign s_ready = (cnt != DEPTH[A:0]);
    assign v0 = (cnt != 0);
    assign v1 = (cnt > 1);
    assign d0 = mem[rd[A-1:0]];
    assign d1 = mem[rd1[A-1:0]];
    always @(posedge clk) begin
        if (!rstn) begin
            wr <= 0;
            rd <= 0;
        end else begin
            if (s_valid && s_ready) begin
                mem[wr[A-1:0]] <= s_data;
                wr <= wr + 1'b1;
            end
            rd <= rd + pop;
        end
    end
endmodule

// FIFO for qdma_noc_rm WIDE: one or two entries in per cycle (s_valid1 only
// with s_valid0; entry 0 first), one out. s_room2: room for two, from registers.
module qnoc_rm_fifo2 #(
    parameter integer W     = 8,
    parameter integer DEPTH = 8
) (
    input  wire         clk,
    input  wire         rstn,
    input  wire         s_valid0,
    input  wire [W-1:0] s_data0,
    input  wire         s_valid1,
    input  wire [W-1:0] s_data1,
    output wire         s_room2,
    output wire         m_valid,
    input  wire         m_ready,
    output wire [W-1:0] m_data
);
    localparam integer A = $clog2(DEPTH);
    reg [W-1:0] mem [0:DEPTH-1];
    reg [A:0]   wr, rd;
    wire [A:0]  cnt = wr - rd;
    wire [A:0]  wr1 = wr + 1'b1;
    reg         room2;
    assign s_room2 = room2;
    assign m_valid = (cnt != 0);
    assign m_data  = mem[rd[A-1:0]];
    wire [1:0]  n_in  = (s_valid0 ? 2'd1 : 2'd0) + (s_valid0 && s_valid1 ? 2'd1 : 2'd0);
    wire        n_out = m_valid && m_ready;
    wire [A:0]  cnt_n = cnt + n_in - n_out;
    always @(posedge clk) begin
        if (!rstn) begin
            wr <= 0;
            rd <= 0;
            room2 <= 1'b1;
        end else begin
            if (s_valid0) mem[wr[A-1:0]] <= s_data0;
            if (s_valid0 && s_valid1) mem[wr1[A-1:0]] <= s_data1;
            wr <= wr + n_in;
            if (n_out) rd <= rd + 1'b1;
            room2 <= (cnt_n <= DEPTH - 2);
        end
    end
    // synthesis translate_off
    always @(posedge clk) if (rstn && s_valid0 && !room2) begin
        $display("FAIL: qnoc_rm_fifo2 written without room at %0t", $time);
        $fatal(1);
    end
    // synthesis translate_on
endmodule
