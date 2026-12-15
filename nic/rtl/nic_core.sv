`timescale 1ns / 1ps

// nic_core: the NIC datapath of the NIC RM, between qdma_noc_rm (the CPM5
// QDMA streams over the NoC) and two DCMAC ports (dcmac_rx_path /
// dcmac_tx_path, 1024-bit AXIS, frames without FCS). One clock (service_clk,
// 250 MHz); the DCMAC clock crossing is in dcmac_rx_path / dcmac_tx_path.
//
// Ports: index 0 = QSFP0 (DCMAC0), index 1 = QSFP2 (DCMAC1). Lab setup: a
// cable QSFP0 <-> QSFP2.
//
//   H2C (1024) -> store and forward (the shell gives the qid on the tlast
//               beat only) -> port by queue id (TX_QBASE / TX_QCNT per port; no
//               match: dropped, counted) -> frame arbiter with the hairpin
//               stream -> m_axis_tx (dcmac_tx_path pads to 60 B)
//   s_axis_rx (1024) -> hairpin (PCTRL.hairpin: the frame goes back out of
//               the same port, optional MAC swap) or -> RSS hash of the first
//               beat -> nic_rxq
//               (MAC filter, length, store and forward; too long, shorter
//               than 14 B or malformed (a beat before the last that is not
//               full, or an empty last beat) dropped, so that every C2H packet
//               has exactly the beats its ctrl_len says)
//               -> C2H frame arbiter -> C2H on RX_QID | (hash & (RX_QCNT - 1))
//               of the port -> checksum of the C2H beats -> completion entry
//               (queued after the packet's last beat)
//
// The QDMA streams are 1024 bits (qdma_noc_rm WIDE = 1): two 512-bit halves
// per beat, *_thi = the high half has data. At 250 MHz that is 256 Gb/s per
// direction, above the 200 Gb/s of the CPM side (VERSION 0x00010006; before,
// 512 bits, 128 Gb/s per direction).
//
// RSS (VERSION 0x00010004): Toeplitz hash with Microsoft's default 40-byte key
// over src addr | dst addr | src port | dst port (wire order) for IPv4 (no
// options, not a fragment) and IPv6 TCP/UDP; over the addresses only for other
// IPv4 / IPv6 frames (hash type 1); no hash (type 0, queue RX_QID) otherwise.
// IPv6 extension headers are not followed (type 1).
//
// Completion entry (CMPT_SIZE, default 1 = 16 B), as qnoc_lb writes it and
// libqdma parses it: [2:0] 0, [3] desc_used, [19:4] length (the frame's; 64 B
// more when the C2H padding adds a 4 KiB buffer, see c_clen), [20] eot, plus
// [21] port (0 QSFP0, 1 QSFP2), [22] multicast/broadcast destination,
// [24:23] hash type (0 none, 1 addresses, 2 4-tuple), [25] checksum valid,
// [47:32] checksum: the 16-bit ones' complement sum, folded and not inverted, of
// the frame's bytes 14 .. length - 1 as big-endian 16-bit words (Linux
// CHECKSUM_COMPLETE over what follows the Ethernet header), [95:64] RSS hash.
// The C2H packet itself (c2h_ctrl_len) is the frame padded with zeros to whole
// 64 B beats; the host takes the frame length from the completion. The static
// derives mty from ctrl_len on every beat, and a non-zero mty on a beat that is
// not the last makes CPM5 latch a fatal WPL data parity error (hardware,
// 2026-11-16: 1504 B frames; AMD's example design drives mty 0 there), so the
// RM keeps mty at 0.
// wait_pld_pkt_id comes from one counter (PKT_ID; the CPM counts from 1 after
// its reset).
//
// Registers (AXI4-Lite, 64 KiB, 32-bit; 64-bit counters LO at a, HI at a + 4,
// cleared by CTRL.clear):
//   0x000 ID 0x4E494331 ("NIC1")  0x004 VERSION (0x00010006: 1024-bit QDMA
//         streams, RXQ_PEAK in 64 B units of a 128 B-beat buffer; 0x00010005: 802.3x pause, flow
//         control and stall counters; 0x00010004: RSS, RX checksum,
//         RX_QCNT, FEATURES, jumbo H2C, PCTRL resets to 0; 0x00010003: H2C store and forward, port from the tlast-beat qid; 0x00010002: C2H padded to 64 B; 0x00010001: RX_MALFORMED)  0x008 SCRATCH  0x00C BUILD
//   0x010 CYCLES (64)
//   0x020 CTRL     [0] clear counters (self-clearing)
//   0x024 PKT_ID   [15:0] next wait_pld_pkt_id (write to set)
//   0x028 MAX_LEN  [15:0] longest frame to the host, bytes (default 4096 = one
//                  SLASH C2H buffer; longer frames take several C2H buffers;
//                  at most RXQ_BEATS * 128)
//   0x02C CMPT_SIZE [1:0]
//   0x030 H2C_NOPORT (64)  H2C packets whose qid matches no port
//   0x038 H2C_ZERO   (64)  zero-byte / error H2C packets, dropped
//   0x040 STS_OK (64)  0x048 STS_DROP (64)  0x050 STS_ERR (64)   C2H status
//         (CPM5 gives one status per C2H buffer: a frame over one buffer,
//         e.g. jumbo in 4 KiB buffers, counts once per buffer here and once
//         in CMPT_SENT)
//   0x058 CMPT_SENT (64)  one per frame
//   0x060 EVT     [0] event overflow (sticky) [1] framing error (sticky)
//   0x064 FEATURES (R) [0] RSS [1] RX checksum [2] jumbo (H2C packets up to
//                  H2C_MAXB * 64 = 10240 B) [3] 802.3x pause (PAUSE_CTRL)
//   0x068 C2H_STALL (64)  cycles with C2H data offered and not taken by the shell
//   0x070 CMPT_STALL (64) cycles with a completion offered and not taken
//   0x078 CMPT_WAIT (64)  cycles a frame waits to start because KD completions
//                         are outstanding
// Per port p at 0x100 + 0x100 * p:
//   +0x00 PCTRL    [0] rx_en [1] tx_en [2] promiscuous [3] hairpin
//                  [4] hairpin MAC swap   (reset: 0, the port is quiet until
//                  software opens it; before 0x00010004 rx_en, tx_en: a peer's
//                  frames went to unstarted C2H queues and stalled the C2H engine)
//   +0x04 RX_QID   [11:0] first C2H queue of the port (a multiple of RX_QCNT)
//   +0x24 RX_QCNT  [6:0] C2H queues of the port, a power of two 1 .. 64 (reset 1)
//   +0x08 TX_QBASE [11:0]  +0x0C TX_QCNT [12:0] (H2C qids base .. base+cnt-1)
//   +0x10 MAC_LO   bytes 2..5 of the MAC ([31:24] byte 2)
//   +0x14 MAC_HI   [15:0] bytes 0..1 ([15:8] byte 0)
//   +0x18 PHY_CTRL [15:0] to the DCMAC hierarchy, as eth_test's PHY_CTRL
//   +0x1C PHY_STATUS (R)   +0x20 RX_DROPS (R) from dcmac_rx_path
//   +0x28 PAUSE_CTRL [0] send pause (XOFF) while the DCMAC RX buffer holds at
//                  least [13:4] beats of 128 B, until it is down to [25:16] beats
//                  [1] honour received pause (hold TX frame starts)
//                  (reset 0x00400800: both off, 128 / 64 beats; the DCMAC's pause
//                  registers are set by the host, see nic_raw.py pause)
//   +0x2C RX_OVF (R)  frames the DCMAC RX buffer lost to overflow (32 bits, wraps)
//   +0x30 RXQ_PEAK (R) most 64 B beats held in the port's nic_rxq since the
//                  last CTRL.clear
//   +0x40 TX_FRAMES  +0x48 TX_BYTES      (to the DCMAC, H2C and hairpin)
//   +0x50 RX_FRAMES  +0x58 RX_BYTES      (from the DCMAC)
//   +0x60 RX_HOST    (frames queued for C2H)
//   +0x68 RX_FILTERED (MAC filter or rx_en 0)  +0x70 RX_TOOLONG
//   +0x78 HAIRPIN    (frames sent back)        +0x80 TX_H2C (frames from H2C)
//   +0x88 TX_DROP    (H2C frames while tx_en 0)
//   +0x90 C2H_DROP   (C2H status drop on a queue of the port: no descriptor)
//   +0x98 RX_MALFORMED (shorter than 14 B, or beats not matching the length)
//   +0xA0 XOFF_CYC  (cycles this port asked for pause)
//   +0xA8 PAUSED_CYC (cycles this port's TX was held by a received pause)
module nic_core #(
    parameter integer BUILD     = 1,
    parameter integer RXQ_BEATS = 256        // per-port RX buffer, 128 B beats (power of two)
) (
    input  logic          clk,
    input  logic          rstn,

    // qdma_noc_rm user side
    input  logic [1023:0] h2c_tdata,
    input  logic          h2c_thi,
    input  logic          h2c_tvalid,
    output logic          h2c_tready,
    input  logic          h2c_tlast,
    input  logic [11:0]   h2c_qid,
    input  logic          h2c_err,
    input  logic [5:0]    h2c_mty,
    input  logic          h2c_zero_byte,

    output logic [1023:0] c2h_tdata,
    output logic          c2h_thi,
    output logic          c2h_tvalid,
    input  logic          c2h_tready,
    output logic          c2h_tlast,
    output logic [15:0]   c2h_ctrl_len,
    output logic [11:0]   c2h_ctrl_qid,
    output logic          c2h_ctrl_has_cmpt,

    output logic [511:0]  cmpt_data,
    output logic          cmpt_tvalid,
    input  logic          cmpt_tready,
    output logic [1:0]    cmpt_size,
    output logic [12:0]   cmpt_qid,
    output logic [15:0]   cmpt_wait_pld_pkt_id,

    input  logic          c2h_sts_valid,
    input  logic          c2h_sts_drop,
    input  logic          c2h_sts_error,
    input  logic [11:0]   c2h_sts_qid,
    input  logic          evt_overflow,
    input  logic          noc_status,
    input  logic [287:0]  noc_dbg,        // qdma_noc_rm dbg (page 0x0F)

    // Ethernet ports (0: QSFP0, 1: QSFP2)
    input  logic [1023:0] rx0_tdata,  input  logic [127:0] rx0_tkeep,  input  logic rx0_tlast,
    input  logic          rx0_tvalid, output logic         rx0_tready,
    output logic [1023:0] tx0_tdata,  output logic [127:0] tx0_tkeep,  output logic tx0_tlast,
    output logic          tx0_tvalid, input  logic         tx0_tready,
    input  logic [15:0]   rx0_drop_count,
    output logic [15:0]   phy0_ctrl,
    input  logic [15:0]   phy0_status,
    output logic [31:0]   fc0_ctrl,       // PAUSE_CTRL, to dcmac_rx_path / dcmac_tx_path
    input  logic [32:0]   fc0_rx,         // dcmac_rx_path fc_status: {xoff, overflow frames}
    input  logic          fc0_txp,        // dcmac_tx_path tx_paused

    input  logic [1023:0] rx1_tdata,  input  logic [127:0] rx1_tkeep,  input  logic rx1_tlast,
    input  logic          rx1_tvalid, output logic         rx1_tready,
    output logic [1023:0] tx1_tdata,  output logic [127:0] tx1_tkeep,  output logic tx1_tlast,
    output logic          tx1_tvalid, input  logic         tx1_tready,
    input  logic [15:0]   rx1_drop_count,
    output logic [15:0]   phy1_ctrl,
    input  logic [15:0]   phy1_status,
    output logic [31:0]   fc1_ctrl,
    input  logic [32:0]   fc1_rx,
    input  logic          fc1_txp,

    // registers
    input  logic [15:0]   s_axil_awaddr,
    input  logic          s_axil_awvalid,
    output logic          s_axil_awready,
    input  logic [31:0]   s_axil_wdata,
    input  logic          s_axil_wvalid,
    output logic          s_axil_wready,
    output logic [1:0]    s_axil_bresp,
    output logic          s_axil_bvalid,
    input  logic          s_axil_bready,
    input  logic [15:0]   s_axil_araddr,
    input  logic          s_axil_arvalid,
    output logic          s_axil_arready,
    output logic [31:0]   s_axil_rdata,
    output logic [1:0]    s_axil_rresp,
    output logic          s_axil_rvalid,
    input  logic          s_axil_rready
);
    localparam integer NP = 2;

    // ------------------------------------------------------------ configuration
    logic        clear;
    logic [15:0] max_len, pkt_id;
    logic [1:0]  cmpt_size_r;
    logic        pkt_id_wr;
    logic [15:0] pkt_id_wdata;
    logic [NP-1:0] rx_en, tx_en, promisc, hairpin, hp_swap;
    logic [11:0] rx_qid   [NP];
    logic [6:0]  rx_qcnt  [NP];
    logic [5:0]  rx_qmask [NP];             // rx_qcnt - 1
    logic [11:0] tx_qbase [NP];
    logic [12:0] tx_qcnt  [NP];
    logic [47:0] mac      [NP];
    logic [15:0] phy_ctrl_r [NP];
    logic [31:0] fc_ctrl_r  [NP];
    localparam logic [31:0] FC_RESET = 32'h0040_0800;   // off; XOFF at 128 beats, XON at 64

    assign phy0_ctrl = phy_ctrl_r[0];
    assign phy1_ctrl = phy_ctrl_r[1];
    assign fc0_ctrl = fc_ctrl_r[0];
    assign fc1_ctrl = fc_ctrl_r[1];
    logic [32:0] fc_rx [NP];
    logic [NP-1:0] fc_txp;
    assign fc_rx[0] = fc0_rx;  assign fc_rx[1] = fc1_rx;
    assign fc_txp = {fc1_txp, fc0_txp};

    // port arrays of the Ethernet side
    logic [1023:0] rx_tdata [NP];  logic [127:0] rx_tkeep [NP];
    logic [NP-1:0] rx_tlast, rx_tvalid, rx_tready;
    logic [1023:0] tx_tdata [NP];  logic [127:0] tx_tkeep [NP];
    logic [NP-1:0] tx_tlast, tx_tvalid, tx_tready;
    logic [15:0]   phy_status [NP], rx_drops [NP];

    assign rx_tdata[0] = rx0_tdata;  assign rx_tkeep[0] = rx0_tkeep;
    assign rx_tlast[0] = rx0_tlast;  assign rx_tvalid[0] = rx0_tvalid;  assign rx0_tready = rx_tready[0];
    assign rx_tdata[1] = rx1_tdata;  assign rx_tkeep[1] = rx1_tkeep;
    assign rx_tlast[1] = rx1_tlast;  assign rx_tvalid[1] = rx1_tvalid;  assign rx1_tready = rx_tready[1];
    assign tx0_tdata = tx_tdata[0];  assign tx0_tkeep = tx_tkeep[0];  assign tx0_tlast = tx_tlast[0];
    assign tx0_tvalid = tx_tvalid[0];  assign tx_tready[0] = tx0_tready;
    assign tx1_tdata = tx_tdata[1];  assign tx1_tkeep = tx_tkeep[1];  assign tx1_tlast = tx_tlast[1];
    assign tx1_tvalid = tx_tvalid[1];  assign tx_tready[1] = tx1_tready;
    assign phy_status[0] = phy0_status;  assign phy_status[1] = phy1_status;
    assign rx_drops[0] = rx0_drop_count;  assign rx_drops[1] = rx1_drop_count;

    // bytes of a contiguous keep (frames are contiguous from byte 0)
    function automatic [7:0] keep_bytes128(input [127:0] k);
        keep_bytes128 = 8'd0;
        for (int i = 0; i < 128; i++) if (k[i]) keep_bytes128 = 8'(i + 1);
    endfunction

    // ------------------------------------------------------------ RSS (Toeplitz)
    // Key bit i of the stream is RSS_KEY[319 - i]. An input bit at stream
    // position i adds key bits i .. i + 31. The input stream is src addr, dst
    // addr, src port, dst port as on the wire, so the hash of the addresses is
    // one part and the ports add a second part (offset 64 for IPv4, 256 for IPv6).
    localparam logic [319:0] RSS_KEY =
        320'h6d5a56da_255b0ec2_4167253d_43a38fb0_d0ca2bcb_ae7b30b4_77cb2da3_8030f20c_6a42b73b_beac01fa;
    function automatic [31:0] rss_a4(input logic [63:0] a);       // stream bits 0 .. 63
        rss_a4 = '0;
        for (int i = 0; i < 64; i++) if (a[63 - i]) rss_a4 ^= RSS_KEY[319 - i -: 32];
    endfunction
    function automatic [31:0] rss_p4(input logic [31:0] a);       // stream bits 64 .. 95
        rss_p4 = '0;
        for (int i = 0; i < 32; i++) if (a[31 - i]) rss_p4 ^= RSS_KEY[319 - 64 - i -: 32];
    endfunction
    function automatic [31:0] rss_a6(input logic [255:0] a);      // stream bits 0 .. 255
        rss_a6 = '0;
        for (int i = 0; i < 256; i++) if (a[255 - i]) rss_a6 ^= RSS_KEY[319 - i -: 32];
    endfunction
    function automatic [31:0] rss_p6(input logic [31:0] a);       // stream bits 256 .. 287
        rss_p6 = '0;
        for (int i = 0; i < 32; i++) if (a[31 - i]) rss_p6 ^= RSS_KEY[319 - 256 - i -: 32];
    endfunction
    // the frame's byte n of a 512-bit beat
    function automatic [7:0] by(input logic [511:0] d, input int n);
        by = d[8*n +: 8];
    endfunction

    // ------------------------------------------------------------ H2C store and forward
    // qdma_noc_rm gives qid, err, zero_byte and mty only on the tlast beat (they
    // travel in the trailer), so a packet's port is known at its end: each packet
    // is buffered whole and leaves with its tlast-beat fields on every beat.
    logic [1023:0] hs_tdata;
    logic          hs_thi, hs_tvalid, hs_tready, hs_tlast, hs_err, hs_zero_byte;
    logic [11:0]   hs_qid;
    logic [5:0]    hs_mty;
    logic [31:0]   sf_dbg;
    // 32 KiB of buffer; packets up to 80 beats of 128 B (10240 B: a 9000 B MTU frame)
    nic_h2c_sf #(.BEATS(256), .MAXB(80)) u_h2c_sf (
        .clk(clk), .rstn(rstn),
        .s_tdata(h2c_tdata), .s_thi(h2c_thi), .s_tlast(h2c_tlast), .s_tvalid(h2c_tvalid), .s_tready(h2c_tready),
        .s_qid(h2c_qid), .s_err(h2c_err), .s_zero_byte(h2c_zero_byte), .s_mty(h2c_mty),
        .m_tdata(hs_tdata), .m_thi(hs_thi), .m_tlast(hs_tlast), .m_tvalid(hs_tvalid), .m_tready(hs_tready),
        .m_qid(hs_qid), .m_err(hs_err), .m_zero_byte(hs_zero_byte), .m_mty(hs_mty), .dbg(sf_dbg));

    // ------------------------------------------------------------ H2C -> port
    // The port is chosen on the first beat of a packet (from the stored packet's
    // tlast-beat qid) and held to its tlast.
    logic        h_sop;
    logic [1:0]  h_sel, h_sel_q;          // 0/1 port, 2 drop
    logic        h2c_fire;
    logic [NP-1:0] pk_ready;
    logic [NP-1:0] h_match;
    always_comb begin
        for (int p = 0; p < NP; p++)
            h_match[p] = ({1'b0, hs_qid} >= {1'b0, tx_qbase[p]}) &&
                         ({1'b0, hs_qid} < {1'b0, tx_qbase[p]} + tx_qcnt[p]);
        if (hs_zero_byte || hs_err)       h_sel = 2'd2;
        else if (h_match[0] && tx_en[0])     h_sel = 2'd0;
        else if (h_match[1] && tx_en[1])     h_sel = 2'd1;
        else                                 h_sel = 2'd2;
    end
    logic [1:0] h_cur;
    assign h_cur = h_sop ? h_sel : h_sel_q;
    assign hs_tready = (h_cur == 2'd2) ? 1'b1 : pk_ready[h_cur[0]];
    assign h2c_fire   = hs_tvalid && hs_tready;

    // per-port output register; tkeep from thi and mty (mty: empty bytes of
    // the last half)
    logic [1023:0] pk_tdata [NP];  logic [127:0] pk_tkeep [NP];
    logic [NP-1:0] pk_tlast, pk_tvalid, pk_tready;
    logic [127:0]  h_keep;
    always_comb begin
        for (int b = 0; b < 64; b++) begin
            h_keep[b]      = !hs_tlast || hs_thi || (b < 64 - hs_mty);
            h_keep[64 + b] = !hs_tlast || (hs_thi && (b < 64 - hs_mty));
        end
    end
    for (genvar p = 0; p < NP; p++) begin : g_pack
        logic in_v;
        assign in_v = hs_tvalid && h_cur == 2'(p);
        assign pk_ready[p] = !pk_tvalid[p] || pk_tready[p];
        always_ff @(posedge clk) begin
            if (!rstn) begin
                pk_tvalid[p] <= 1'b0; pk_tlast[p] <= 1'b0;
            end else begin
                if (pk_tvalid[p] && pk_tready[p]) pk_tvalid[p] <= 1'b0;
                if (in_v && pk_ready[p]) begin
                    pk_tdata[p] <= hs_tdata; pk_tkeep[p] <= h_keep;
                    pk_tlast[p] <= hs_tlast; pk_tvalid[p] <= 1'b1;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (!rstn) begin
            h_sop <= 1'b1; h_sel_q <= 2'd2;
        end else if (h2c_fire) begin
            h_sop <= hs_tlast;
            if (h_sop) h_sel_q <= h_sel;
        end
    end

    // ------------------------------------------------------------ RX: hairpin split
    // hp_*: frames going back out of the same port; ru_*: frames to the host path
    logic [1023:0] hp_tdata [NP];  logic [127:0] hp_tkeep [NP];
    logic [NP-1:0] hp_tlast, hp_tvalid, hp_tready;
    logic [1023:0] ru_tdata [NP];  logic [127:0] ru_tkeep [NP];
    logic [NP-1:0] ru_tlast, ru_tvalid, ru_tready;
    logic [NP-1:0] r_sop, r_hp_q, r_hp;

    for (genvar p = 0; p < NP; p++) begin : g_rxsplit
        assign r_hp[p] = r_sop[p] ? hairpin[p] : r_hp_q[p];
        logic [1023:0] d;
        always_comb begin
            d = rx_tdata[p];
            if (r_sop[p] && hp_swap[p]) begin     // dst <-> src (bytes 0..5 and 6..11)
                d[47:0]  = rx_tdata[p][95:48];
                d[95:48] = rx_tdata[p][47:0];
            end
        end
        assign hp_tdata[p] = d;                 assign hp_tkeep[p] = rx_tkeep[p];
        assign hp_tlast[p] = rx_tlast[p];       assign hp_tvalid[p] = rx_tvalid[p] && r_hp[p];
        assign ru_tdata[p] = rx_tdata[p];       assign ru_tkeep[p] = rx_tkeep[p];
        assign ru_tlast[p] = rx_tlast[p];       assign ru_tvalid[p] = rx_tvalid[p] && !r_hp[p];
        assign rx_tready[p] = r_hp[p] ? hp_tready[p] : ru_tready[p];
        always_ff @(posedge clk) begin
            if (!rstn) begin
                r_sop[p] <= 1'b1; r_hp_q[p] <= 1'b0;
            end else if (rx_tvalid[p] && rx_tready[p]) begin
                r_sop[p] <= rx_tlast[p];
                if (r_sop[p]) r_hp_q[p] <= hairpin[p];
            end
        end
    end

    // ------------------------------------------------------------ TX: frame arbiter (H2C, hairpin)
    logic [NP-1:0] t_busy, t_src;          // t_src: 0 H2C, 1 hairpin
    logic [NP-1:0] t_cur;                  // source of the beat on tx_* now
    for (genvar p = 0; p < NP; p++) begin : g_txarb
        logic pick_hp, last_hp;
        // round robin at frame boundaries
        assign pick_hp = hp_tvalid[p] && (!pk_tvalid[p] || !last_hp);
        logic src;
        assign src = t_busy[p] ? t_src[p] : pick_hp;
        assign t_cur[p] = src;
        assign tx_tvalid[p] = src ? hp_tvalid[p] : pk_tvalid[p];
        assign tx_tdata[p]  = src ? hp_tdata[p]  : pk_tdata[p];
        assign tx_tkeep[p]  = src ? hp_tkeep[p]  : pk_tkeep[p];
        assign tx_tlast[p]  = src ? hp_tlast[p]  : pk_tlast[p];
        assign hp_tready[p] = src && tx_tready[p];
        assign pk_tready[p] = !src && tx_tready[p];
        always_ff @(posedge clk) begin
            if (!rstn) begin
                t_busy[p] <= 1'b0; t_src[p] <= 1'b0; last_hp <= 1'b0;
            end else if (tx_tvalid[p] && tx_tready[p]) begin
                t_busy[p] <= !tx_tlast[p];
                if (!t_busy[p]) begin t_src[p] <= src; last_hp <= src; end
            end
        end
    end

    // ------------------------------------------------------------ RX: nic_rxq (1024-bit beats)
    logic [1023:0] q_tdata [NP];
    logic [NP-1:0] q_thi, q_tlast, q_tvalid, q_tready;
    logic [15:0]   q_len [NP], q_lenp [NP];   // frame length; padded to 64 B
    logic [NP-1:0] q_mcast;
    localparam integer MW = 40;              // per-frame meta: {queue offset 6, hash type 2, hash 32}
    logic [MW-1:0] q_meta [NP];
    logic [NP-1:0] rq_host, rq_filt, rq_long, rq_bad;    // one-cycle events from nic_rxq
    logic [15:0]   rq_level [NP];                         // nic_rxq bytes held / 64

    for (genvar p = 0; p < NP; p++) begin : g_rxq
        // register slice: the DCMAC RX CDC FIFO's block RAM output reaches
        // nic_rxq's filter/length logic and its ready only through registers
        // (build 2 failed at -0.26 ns on that path)
        // bytes outside tkeep are zeroed: the padding of the last beat reaches the host
        logic [1023:0] x_kmask;
        always_comb for (int i = 0; i < 128; i++) x_kmask[8*i +: 8] = {8{ru_tkeep[p][i]}};
        logic [1023:0] y_tdata, s_tdata;
        logic [127:0]  y_tkeep, s_tkeep;
        logic          y_tlast, y_tvalid, y_tready, s_tlast, s_tvalid, s_tready;
        logic [7:0]    s_kb;
        qnoc_fifo #(.W(1153), .DEPTH(2)) u_rx_slice (
            .clk(clk), .rstn(rstn),
            .s_valid(ru_tvalid[p]), .s_ready(ru_tready[p]), .s_data({ru_tlast[p], ru_tkeep[p], ru_tdata[p] & x_kmask}),
            .m_valid(y_tvalid), .m_ready(y_tready), .m_data({y_tlast, y_tkeep, y_tdata}));
        // RSS, first half: the frame class and the Toeplitz parts of every beat
        // (only a frame's first beat is used), registered in the second slice.
        // IPv4: version 4, ethertype 0x0800; 4-tuple for TCP / UDP with IHL 5
        // and neither MF nor a fragment offset. IPv6: ethertype 0x86DD, version
        // 6; 4-tuple when the next header is TCP / UDP.
        logic [95:0]  r4_in;                 // bytes 26 .. 37: src, dst, sport, dport
        logic [287:0] r6_in;                 // bytes 22 .. 57
        always_comb begin
            for (int i = 0; i < 12; i++) r4_in[95 - 8*i -: 8] = by(y_tdata[511:0], 26 + i);
            for (int i = 0; i < 36; i++) r6_in[287 - 8*i -: 8] = by(y_tdata[511:0], 22 + i);
        end
        logic y_is4, y_l4_4, y_is6, y_l4_6;
        logic [15:0] y_et;
        logic [7:0]  y_b14, y_b20, y_b21, y_b23;
        always_comb begin
            y_et  = {by(y_tdata[511:0], 12), by(y_tdata[511:0], 13)};
            y_b14 = by(y_tdata[511:0], 14);  y_b20 = by(y_tdata[511:0], 20);
            y_b21 = by(y_tdata[511:0], 21);  y_b23 = by(y_tdata[511:0], 23);
            y_is4  = y_et == 16'h0800 && y_b14[7:4] == 4'd4;
            y_l4_4 = y_is4 && y_b14[3:0] == 4'd5 && !y_b20[5] && {y_b20[4:0], y_b21} == 13'd0 &&
                     (y_b23 == 8'd6 || y_b23 == 8'd17);
            y_is6  = y_et == 16'h86DD && y_b14[7:4] == 4'd6;
            y_l4_6 = y_is6 && (y_b20 == 8'd6 || y_b20 == 8'd17);
        end
        logic [131:0] y_rss, s_rss;          // {is4, l4_4, is6, l4_6, a4, p4, a6, p6}
        assign y_rss = {y_is4, y_l4_4, y_is6, y_l4_6, rss_a4(r4_in[95:32]), rss_p4(r4_in[31:0]),
                        rss_a6(r6_in[287:32]), rss_p6(r6_in[31:0])};

        // second slice: carries the beat's byte count, so that nic_rxq's
        // commit (the packet FIFO write) does not wait on the tkeep encoder
        // (build 4 routed at -0.146 ns on that path); and the RSS parts
        qnoc_fifo #(.W(1161 + 132), .DEPTH(2)) u_rx_slice2 (
            .clk(clk), .rstn(rstn),
            .s_valid(y_tvalid), .s_ready(y_tready), .s_data({y_rss, keep_bytes128(y_tkeep), y_tlast, y_tkeep, y_tdata}),
            .m_valid(s_tvalid), .m_ready(s_tready), .m_data({s_rss, s_kb, s_tlast, s_tkeep, s_tdata}));

        // RSS, second half: pick the hash; the queue offset uses RX_QCNT
        logic [31:0]  s_hash, s_a4, s_p4, s_a6, s_p6;
        logic [1:0]   s_htype;
        logic [5:0]   s_qoff;
        assign {s_a4, s_p4, s_a6, s_p6} = s_rss[127:0];
        always_comb begin
            if (s_rss[131])      begin s_htype = s_rss[130] ? 2'd2 : 2'd1; s_hash = s_rss[130] ? s_a4 ^ s_p4 : s_a4; end
            else if (s_rss[129]) begin s_htype = s_rss[128] ? 2'd2 : 2'd1; s_hash = s_rss[128] ? s_a6 ^ s_p6 : s_a6; end
            else                 begin s_htype = 2'd0; s_hash = '0; end
            s_qoff = s_hash[5:0] & rx_qmask[p];
        end

        nic_rxq #(.BEATS(RXQ_BEATS), .MW(MW)) u_rxq (
            .clk(clk), .rstn(rstn),
            .rx_en(rx_en[p]), .promisc(promisc[p]), .mac(mac[p]), .max_len(max_len),
            .s_tdata(s_tdata), .s_tkeep(s_tkeep), .s_kb(s_kb), .s_tlast(s_tlast), .s_tvalid(s_tvalid), .s_tready(s_tready),
            .s_meta({s_qoff, s_htype, s_hash}),
            .m_tdata(q_tdata[p]), .m_thi(q_thi[p]), .m_tlast(q_tlast[p]), .m_tvalid(q_tvalid[p]), .m_tready(q_tready[p]),
            .m_len(q_len[p]), .m_len_pad(q_lenp[p]), .m_mcast(q_mcast[p]), .m_meta(q_meta[p]),
            .ev_host(rq_host[p]), .ev_filtered(rq_filt[p]), .ev_toolong(rq_long[p]), .ev_malformed(rq_bad[p]),
            .level(rq_level[p])
        );
    end

    // ------------------------------------------------------------ C2H: frame arbiter + completion
    // The completion of a packet is queued after its last beat, once the
    // checksum of its beats is known: a packet's header fields wait in u_chdr
    // from its first beat. A packet starts only when its completion is sure to
    // fit (k_cnt: completions started and not yet taken by the shell, at most
    // the depth of u_cmpt) and u_chdr has room.
    localparam integer KD = 16;             // u_cmpt depth
    logic        c_busy, c_src, c_last_src, c_pick;
    logic        c_go, c_sop;
    logic        h_in_ready, h_out_valid;
    logic [80:0] h_in, h_out;               // {hash 32, hash type 2, mcast, port, qid 13, pkt id 16, len 16}
    logic        k_in_valid, k_in_ready, k_out_valid;
    logic [96:0] k_in, k_out;               // {csum 16, h_out}
    logic [4:0]  k_cnt;
    logic        k_room;
    assign k_room = k_cnt != 5'(KD);
    assign c_pick = c_busy ? c_src : (q_tvalid[1] && (!q_tvalid[0] || !c_last_src));
    assign c_go   = !c_sop || (h_in_ready && k_room);
    assign c2h_tvalid        = q_tvalid[c_pick] && c_go;
    assign c2h_tdata         = q_tdata[c_pick];
    assign c2h_thi           = q_thi[c_pick];
    assign c2h_tlast         = q_tlast[c_pick];
    assign c2h_ctrl_len      = q_lenp[c_pick];     // whole beats: mty 0 (see the header)
    // RX_QID is a multiple of RX_QCNT: the queue offset is ORed in
    assign c2h_ctrl_qid      = rx_qid[c_pick] | {6'd0, q_meta[c_pick][39:34]};
    assign c2h_ctrl_has_cmpt = 1'b1;
    assign q_tready[0] = c2h_tready && c_go && c_pick == 1'b0;
    assign q_tready[1] = c2h_tready && c_go && c_pick == 1'b1;
    logic c2h_fire;
    assign c2h_fire = c2h_tvalid && c2h_tready;

    // completion length: the frame's, except when qdma_noc_rm's zero beat (it
    // pads a packet of an even number N of 64 B beats) adds a 4 KiB C2H buffer,
    // i.e. N a multiple of 64: then the padded length, 64 (N + 1), so that the
    // host counts the buffers the packet took (the extra bytes are zero; the
    // IP stack trims them, and the checksum does not change)
    logic [15:0] c_clen;
    assign c_clen = (q_lenp[c_pick][11:6] == 6'd0) ? q_lenp[c_pick] + 16'd64 : q_len[c_pick];
    assign h_in = {q_meta[c_pick][33:0], q_mcast[c_pick], c_pick, 1'b0, c2h_ctrl_qid, pkt_id, c_clen};
    qnoc_fifo #(.W(81), .DEPTH(8)) u_chdr (
        .clk(clk), .rstn(rstn), .s_valid(c2h_fire && c_sop), .s_ready(h_in_ready), .s_data(h_in),
        .m_valid(h_out_valid), .m_ready(k_in_valid), .m_data(h_out));

    // checksum: the beats' big-endian 16-bit words, without the Ethernet header
    // (words 0 .. 6 of the first beat); the C2H padding (and an empty high
    // half) is zero.
    // c0: words; c1: 16 sums of 4; c2: 4 sums of 4; c3: the beat; c4: the packet
    // so far; c5: first fold (on the last beat); then the completion is queued
    // with the second fold.
    logic        c0_v, c0_first, c0_last;
    logic [15:0] c0_w [64];
    logic        c1_v, c1_first, c1_last;
    logic [17:0] c1_s [16];
    logic        c2_v, c2_first, c2_last;
    logic [19:0] c2_s [4];
    logic        c3_v, c3_first, c3_last;
    logic [21:0] c3_s;
    logic        c4_v, c4_last;
    logic [31:0] c4_acc;
    logic        c5_v;
    logic [16:0] c5_f;
    always_ff @(posedge clk) begin
        for (int k = 0; k < 64; k++)
            c0_w[k] <= (c_sop && k < 7) ? 16'd0 : {c2h_tdata[16*k +: 8], c2h_tdata[16*k + 8 +: 8]};
        c0_first <= c_sop; c0_last <= c2h_tlast;
        for (int k = 0; k < 16; k++)
            c1_s[k] <= 18'(c0_w[4*k]) + 18'(c0_w[4*k + 1]) + 18'(c0_w[4*k + 2]) + 18'(c0_w[4*k + 3]);
        c1_first <= c0_first; c1_last <= c0_last;
        for (int k = 0; k < 4; k++)
            c2_s[k] <= 20'(c1_s[4*k]) + 20'(c1_s[4*k + 1]) + 20'(c1_s[4*k + 2]) + 20'(c1_s[4*k + 3]);
        c2_first <= c1_first; c2_last <= c1_last;
        c3_s <= 22'(c2_s[0]) + 22'(c2_s[1]) + 22'(c2_s[2]) + 22'(c2_s[3]);
        c3_first <= c2_first; c3_last <= c2_last;
        if (c3_v) c4_acc <= (c3_first ? 32'd0 : c4_acc) + 32'(c3_s);
        c4_last <= c3_last;
        c5_f <= 17'(c4_acc[15:0]) + 17'(c4_acc[31:16]);
        if (!rstn) begin
            c0_v <= 1'b0; c1_v <= 1'b0; c2_v <= 1'b0; c3_v <= 1'b0; c4_v <= 1'b0; c5_v <= 1'b0;
        end else begin
            c0_v <= c2h_fire; c1_v <= c0_v; c2_v <= c1_v; c3_v <= c2_v; c4_v <= c3_v;
            c5_v <= c4_v && c4_last;
        end
    end
    logic [15:0] csum;
    assign csum = c5_f[15:0] + 16'(c5_f[16]);

    assign k_in_valid = c5_v;               // u_chdr holds this packet's header (pushed at its first beat)
    assign k_in = {csum, h_out};
    qnoc_fifo #(.W(97), .DEPTH(KD)) u_cmpt (
        .clk(clk), .rstn(rstn), .s_valid(k_in_valid), .s_ready(k_in_ready), .s_data(k_in),
        .m_valid(k_out_valid), .m_ready(cmpt_tready), .m_data(k_out));
    assign cmpt_tvalid          = k_out_valid;
    assign cmpt_size            = cmpt_size_r;
    assign cmpt_qid             = k_out[44:32];
    assign cmpt_wait_pld_pkt_id = k_out[31:16];
    always_comb begin
        cmpt_data        = '0;
        cmpt_data[3]     = 1'b1;              // desc_used
        cmpt_data[19:4]  = k_out[15:0];       // length
        cmpt_data[20]    = 1'b1;              // eot
        cmpt_data[21]    = k_out[45];         // port
        cmpt_data[22]    = k_out[46];         // multicast / broadcast
        cmpt_data[24:23] = k_out[80:79];      // hash type
        cmpt_data[25]    = 1'b1;              // checksum valid
        cmpt_data[47:32] = k_out[96:81];      // checksum
        cmpt_data[95:64] = k_out[78:47];      // hash
    end

    always_ff @(posedge clk) begin
        if (!rstn) begin
            c_busy <= 1'b0; c_src <= 1'b0; c_last_src <= 1'b0; c_sop <= 1'b1; pkt_id <= 16'd1;
            k_cnt <= '0;
        end else begin
            if (c2h_fire) begin
                c_sop  <= c2h_tlast;
                c_busy <= !c2h_tlast;
                if (!c_busy) begin c_src <= c_pick; c_last_src <= c_pick; end
            end
            if (pkt_id_wr) pkt_id <= pkt_id_wdata;
            else if (c2h_fire && c_sop) pkt_id <= pkt_id + 1'b1;
            k_cnt <= k_cnt + ((c2h_fire && c_sop) ? 5'd1 : 5'd0) - ((cmpt_tvalid && cmpt_tready) ? 5'd1 : 5'd0);
        end
    end

    // synthesis translate_off
    always @(posedge clk) if (rstn) begin
        if (k_in_valid && (!k_in_ready || !h_out_valid)) begin
            $display("FAIL: nic_core completion queue overrun or header missing at %0t", $time);
            $fatal(1);
        end
    end
    // synthesis translate_on

    // ------------------------------------------------------------ counters
    logic [63:0] cycles, h2c_noport, h2c_zero, sts_ok, sts_drop, sts_err, cmpt_sent;
    logic [63:0] c_txf [NP], c_txb [NP], c_rxf [NP], c_rxb [NP], c_host [NP], c_filt [NP];
    logic [63:0] c_long [NP], c_hp [NP], c_txh [NP], c_txdrop [NP], c_c2hdrop [NP], c_bad [NP];
    logic [63:0] c_xoff [NP], c_paused [NP];
    logic [63:0] c2h_stall, cmpt_stall, cmpt_wait;
    logic [15:0] rq_peak [NP];
    logic        evt_ovf, framing;
    logic [NP-1:0] r_cnt_sop;

    always_ff @(posedge clk) begin
        if (!rstn || clear) begin
            cycles <= '0; h2c_noport <= '0; h2c_zero <= '0; sts_ok <= '0; sts_drop <= '0; sts_err <= '0;
            cmpt_sent <= '0; c2h_stall <= '0; cmpt_stall <= '0; cmpt_wait <= '0;
            for (int p = 0; p < NP; p++) begin
                c_xoff[p] <= '0; c_paused[p] <= '0; rq_peak[p] <= '0;
                c_txf[p] <= '0; c_txb[p] <= '0; c_rxf[p] <= '0; c_rxb[p] <= '0; c_host[p] <= '0;
                c_filt[p] <= '0; c_long[p] <= '0; c_hp[p] <= '0; c_txh[p] <= '0; c_txdrop[p] <= '0;
                c_c2hdrop[p] <= '0; c_bad[p] <= '0;
            end
        end else begin
            cycles <= cycles + 1'b1;
            if (h2c_fire && h_sop && h_sel == 2'd2) begin
                if (hs_zero_byte || hs_err) begin
                    h2c_zero <= h2c_zero + 1'b1;
                end else if (h_match[0] && !tx_en[0]) begin
                    c_txdrop[0] <= c_txdrop[0] + 1'b1;
                end else if (h_match[1] && !tx_en[1]) begin
                    c_txdrop[1] <= c_txdrop[1] + 1'b1;
                end else begin
                    h2c_noport <= h2c_noport + 1'b1;
                end
            end
            if (cmpt_tvalid && cmpt_tready) cmpt_sent <= cmpt_sent + 1'b1;
            if (c2h_tvalid && !c2h_tready)  c2h_stall <= c2h_stall + 1'b1;
            if (cmpt_tvalid && !cmpt_tready) cmpt_stall <= cmpt_stall + 1'b1;
            if (q_tvalid[c_pick] && c_sop && !k_room) cmpt_wait <= cmpt_wait + 1'b1;
            if (c2h_sts_valid) begin
                if (c2h_sts_drop) begin
                    sts_drop <= sts_drop + 1'b1;
                    for (int p = 0; p < NP; p++)
                        if ((c2h_sts_qid | {6'd0, rx_qmask[p]}) == (rx_qid[p] | {6'd0, rx_qmask[p]}))
                            c_c2hdrop[p] <= c_c2hdrop[p] + 1'b1;
                end else if (c2h_sts_error) sts_err <= sts_err + 1'b1;
                else sts_ok <= sts_ok + 1'b1;
            end
            for (int p = 0; p < NP; p++) begin
                if (tx_tvalid[p] && tx_tready[p]) begin
                    c_txb[p] <= c_txb[p] + keep_bytes128(tx_tkeep[p]);
                    if (tx_tlast[p]) begin
                        c_txf[p] <= c_txf[p] + 1'b1;
                        if (t_cur[p]) c_hp[p] <= c_hp[p] + 1'b1;
                        else          c_txh[p] <= c_txh[p] + 1'b1;
                    end
                end
                if (rx_tvalid[p] && rx_tready[p]) begin
                    c_rxb[p] <= c_rxb[p] + keep_bytes128(rx_tkeep[p]);
                    if (rx_tlast[p]) c_rxf[p] <= c_rxf[p] + 1'b1;
                end
                if (rq_host[p]) c_host[p] <= c_host[p] + 1'b1;
                if (rq_filt[p]) c_filt[p] <= c_filt[p] + 1'b1;
                if (rq_long[p]) c_long[p] <= c_long[p] + 1'b1;
                if (rq_bad[p])  c_bad[p]  <= c_bad[p] + 1'b1;
                if (fc_rx[p][32]) c_xoff[p] <= c_xoff[p] + 1'b1;
                if (fc_txp[p])    c_paused[p] <= c_paused[p] + 1'b1;
                if (rq_level[p] > rq_peak[p]) rq_peak[p] <= rq_level[p];
            end
        end
    end

    always_ff @(posedge clk) begin
        if (!rstn) begin evt_ovf <= 1'b0; framing <= 1'b0; end
        else begin
            if (evt_overflow) evt_ovf <= 1'b1;
            if (noc_status)   framing <= 1'b1;
        end
    end

    // ------------------------------------------------------------ AXI4-Lite
    logic        aw_ok, w_ok;
    logic [15:0] aw_addr;
    logic [31:0] w_data, scratch;
    assign s_axil_awready = !aw_ok && !s_axil_bvalid;
    assign s_axil_wready  = !w_ok && !s_axil_bvalid;
    assign s_axil_bresp   = 2'b00;
    assign s_axil_rresp   = 2'b00;
    logic do_wr;
    assign do_wr = aw_ok && w_ok && !s_axil_bvalid;

    always_ff @(posedge clk) begin
        if (!rstn) begin
            aw_ok <= 1'b0; w_ok <= 1'b0; s_axil_bvalid <= 1'b0; clear <= 1'b0; scratch <= '0;
            max_len <= 16'd4096; cmpt_size_r <= 2'd1; pkt_id_wr <= 1'b0; pkt_id_wdata <= '0;
            rx_en <= '0; tx_en <= '0; promisc <= '0; hairpin <= '0; hp_swap <= '0;
            for (int p = 0; p < NP; p++) begin
                rx_qid[p] <= 12'(p); tx_qbase[p] <= 12'(p); tx_qcnt[p] <= 13'd1;
                rx_qcnt[p] <= 7'd1; rx_qmask[p] <= 6'd0;
                mac[p] <= {40'h02_0A_35_00_00, 8'(p)}; phy_ctrl_r[p] <= '0; fc_ctrl_r[p] <= FC_RESET;
            end
        end else begin
            clear <= 1'b0; pkt_id_wr <= 1'b0;
            if (s_axil_awvalid && s_axil_awready) begin aw_ok <= 1'b1; aw_addr <= s_axil_awaddr; end
            if (s_axil_wvalid && s_axil_wready) begin w_ok <= 1'b1; w_data <= s_axil_wdata; end
            if (s_axil_bvalid && s_axil_bready) s_axil_bvalid <= 1'b0;
            if (do_wr) begin
                aw_ok <= 1'b0; w_ok <= 1'b0; s_axil_bvalid <= 1'b1;
                case ({aw_addr[15:2], 2'b00})
                    16'h008: scratch <= w_data;
                    16'h020: clear <= w_data[0];
                    16'h024: begin pkt_id_wr <= 1'b1; pkt_id_wdata <= w_data[15:0]; end
                    16'h028: max_len <= w_data[15:0];
                    16'h02C: cmpt_size_r <= w_data[1:0];
                    default: ;
                endcase
                for (int p = 0; p < NP; p++) begin
                    if (aw_addr[15:8] == 8'(1 + p)) case ({aw_addr[7:2], 2'b00})
                        8'h00: begin
                            rx_en[p] <= w_data[0]; tx_en[p] <= w_data[1]; promisc[p] <= w_data[2];
                            hairpin[p] <= w_data[3]; hp_swap[p] <= w_data[4];
                        end
                        8'h04: rx_qid[p] <= w_data[11:0];
                        8'h08: tx_qbase[p] <= w_data[11:0];
                        8'h0C: tx_qcnt[p] <= w_data[12:0];
                        8'h10: mac[p][31:0] <= w_data;
                        8'h14: mac[p][47:32] <= w_data[15:0];
                        8'h18: phy_ctrl_r[p] <= w_data[15:0];
                        8'h28: fc_ctrl_r[p] <= w_data & 32'h03FF_3FF3;
                        8'h24: begin
                            rx_qcnt[p]  <= w_data[6:0];
                            rx_qmask[p] <= (w_data[6:0] == 7'd0) ? 6'd0 : 6'(w_data[6:0] - 7'd1);
                        end
                        default: ;
                    endcase
                end
            end
        end
    end

    // debug (page 0x0F): H2C beats into nic_core and out of the store and forward,
    // live H2C/TX handshakes; words 0x00-0x20 are qdma_noc_rm's dbg
    logic [31:0] d_h2c_in, d_sf_out, d_live;
    always_ff @(posedge clk) begin
        if (!rstn) begin
            d_h2c_in <= '0; d_sf_out <= '0;
        end else begin
            if (h2c_tvalid && h2c_tready) d_h2c_in <= d_h2c_in + 1'b1;
            if (hs_tvalid && hs_tready)   d_sf_out <= d_sf_out + 1'b1;
        end
        d_live <= {16'd0, 2'(h_sel_q), 2'(h_cur), h_sop, pk_ready[1], pk_ready[0], pk_tvalid[1], pk_tvalid[0],
                   tx0_tvalid, tx0_tready, fc0_txp, h2c_tvalid, h2c_tready, hs_tvalid, hs_tready};
    end

    // reads: one register stage
    logic [63:0] rd64;
    logic [31:0] rd32;
    logic        is64;
    always_comb begin
        rd64 = '0; rd32 = '0; is64 = 1'b0;
        if (s_axil_araddr[15:8] == 8'h00) begin
            case ({s_axil_araddr[7:3], 3'b000})
                8'h10: begin rd64 = cycles;     is64 = 1'b1; end
                8'h30: begin rd64 = h2c_noport; is64 = 1'b1; end
                8'h38: begin rd64 = h2c_zero;   is64 = 1'b1; end
                8'h40: begin rd64 = sts_ok;     is64 = 1'b1; end
                8'h48: begin rd64 = sts_drop;   is64 = 1'b1; end
                8'h50: begin rd64 = sts_err;    is64 = 1'b1; end
                8'h58: begin rd64 = cmpt_sent;  is64 = 1'b1; end
                8'h68: begin rd64 = c2h_stall;  is64 = 1'b1; end
                8'h70: begin rd64 = cmpt_stall; is64 = 1'b1; end
                8'h78: begin rd64 = cmpt_wait;  is64 = 1'b1; end
                default: ;
            endcase
            case ({s_axil_araddr[7:2], 2'b00})
                8'h00: rd32 = 32'h4E49_4331;
                8'h04: rd32 = 32'h0001_0006;
                8'h08: rd32 = scratch;
                8'h0C: rd32 = BUILD;
                8'h24: rd32 = {16'd0, pkt_id};
                8'h28: rd32 = {16'd0, max_len};
                8'h2C: rd32 = {30'd0, cmpt_size_r};
                8'h60: rd32 = {30'd0, framing, evt_ovf};
                8'h64: rd32 = 32'h0000_000F;     // FEATURES: RSS, RX checksum, jumbo, pause
                default: ;
            endcase
        end
        if (s_axil_araddr[15:8] == 8'h0F) begin
            case ({s_axil_araddr[7:2], 2'b00})
                8'h00: rd32 = noc_dbg[31:0];
                8'h04: rd32 = noc_dbg[63:32];
                8'h08: rd32 = noc_dbg[95:64];
                8'h0C: rd32 = noc_dbg[127:96];
                8'h10: rd32 = noc_dbg[159:128];
                8'h14: rd32 = noc_dbg[191:160];
                8'h18: rd32 = noc_dbg[223:192];
                8'h1C: rd32 = noc_dbg[255:224];
                8'h20: rd32 = noc_dbg[287:256];
                8'h24: rd32 = d_h2c_in;
                8'h28: rd32 = d_sf_out;
                8'h2C: rd32 = sf_dbg;
                8'h30: rd32 = d_live;
                default: ;
            endcase
        end
        for (int p = 0; p < NP; p++) begin
            if (s_axil_araddr[15:8] == 8'(1 + p)) begin
                case ({s_axil_araddr[7:3], 3'b000})
                    8'h40: begin rd64 = c_txf[p];     is64 = 1'b1; end
                    8'h48: begin rd64 = c_txb[p];     is64 = 1'b1; end
                    8'h50: begin rd64 = c_rxf[p];     is64 = 1'b1; end
                    8'h58: begin rd64 = c_rxb[p];     is64 = 1'b1; end
                    8'h60: begin rd64 = c_host[p];    is64 = 1'b1; end
                    8'h68: begin rd64 = c_filt[p];    is64 = 1'b1; end
                    8'h70: begin rd64 = c_long[p];    is64 = 1'b1; end
                    8'h78: begin rd64 = c_hp[p];      is64 = 1'b1; end
                    8'h80: begin rd64 = c_txh[p];     is64 = 1'b1; end
                    8'h88: begin rd64 = c_txdrop[p];  is64 = 1'b1; end
                    8'h90: begin rd64 = c_c2hdrop[p]; is64 = 1'b1; end
                    8'h98: begin rd64 = c_bad[p];     is64 = 1'b1; end
                    8'hA0: begin rd64 = c_xoff[p];    is64 = 1'b1; end
                    8'hA8: begin rd64 = c_paused[p];  is64 = 1'b1; end
                    default: ;
                endcase
                case ({s_axil_araddr[7:2], 2'b00})
                    8'h00: rd32 = {27'd0, hp_swap[p], hairpin[p], promisc[p], tx_en[p], rx_en[p]};
                    8'h04: rd32 = {20'd0, rx_qid[p]};
                    8'h08: rd32 = {20'd0, tx_qbase[p]};
                    8'h0C: rd32 = {19'd0, tx_qcnt[p]};
                    8'h10: rd32 = mac[p][31:0];
                    8'h14: rd32 = {16'd0, mac[p][47:32]};
                    8'h18: rd32 = {16'd0, phy_ctrl_r[p]};
                    8'h1C: rd32 = {16'd0, phy_status[p]};
                    8'h20: rd32 = {16'd0, rx_drops[p]};
                    8'h24: rd32 = {25'd0, rx_qcnt[p]};
                    8'h28: rd32 = fc_ctrl_r[p];
                    8'h2C: rd32 = fc_rx[p][31:0];
                    8'h30: rd32 = {16'd0, rq_peak[p]};
                    default: ;
                endcase
            end
        end
    end

    always_ff @(posedge clk) begin
        if (!rstn) begin
            s_axil_arready <= 1'b0; s_axil_rvalid <= 1'b0; s_axil_rdata <= '0;
        end else begin
            s_axil_arready <= 1'b0;
            if (s_axil_rvalid && s_axil_rready) s_axil_rvalid <= 1'b0;
            if (s_axil_arvalid && !s_axil_arready && !s_axil_rvalid) begin
                s_axil_arready <= 1'b1;
                s_axil_rvalid  <= 1'b1;
                s_axil_rdata   <= is64 ? (s_axil_araddr[2] ? rd64[63:32] : rd64[31:0]) : rd32;
            end
        end
    end
endmodule

// nic_rxq: per-port RX to the host. 1024-bit frames in (contiguous keep from
// byte 0; every beat but the last is full, as the DCMAC's seg_to_unseg
// converter gives them), MAC filter on the first beat, length counted, frames
// longer than max_len dropped, store and forward so that the length is known
// on the first C2H beat. Frames shorter than 14 B, with a beat before the last
// that is not full, or with an empty last beat are dropped as malformed: the
// static derives mty and the payload CRC from ctrl_len, and a C2H packet whose
// beats do not match it is a fatal QDMA error (WPL data parity, 2026-11-15).
// Frames that are dropped are consumed without being stored. The input is
// back-pressured when the buffer is full (dcmac_rx_path absorbs it, and its
// FCS filter drops frames that do not fit). m_thi: the beat's high half has
// data (always but on a last beat of at most 64 bytes).
module nic_rxq #(
    parameter integer BEATS = 256,           // 128 B beats, power of two
    parameter integer MW    = 1              // s_meta: taken from a frame's first beat, out with the frame
) (
    input  logic          clk,
    input  logic          rstn,
    input  logic          rx_en,
    input  logic          promisc,
    input  logic [47:0]   mac,               // [47:40] byte 0
    input  logic [15:0]   max_len,

    input  logic [1023:0] s_tdata,
    input  logic [127:0]  s_tkeep,
    input  logic [7:0]    s_kb,              // bytes in the beat, keep_bytes128(s_tkeep), a stage earlier
    input  logic          s_tlast,
    input  logic          s_tvalid,
    output logic          s_tready,
    input  logic [MW-1:0] s_meta,

    output logic [1023:0] m_tdata,
    output logic          m_thi,
    output logic          m_tlast,
    output logic          m_tvalid,
    input  logic          m_tready,
    output logic [15:0]   m_len,
    output logic [15:0]   m_len_pad,         // m_len rounded up to whole 64 B
    output logic          m_mcast,
    output logic [MW-1:0] m_meta,

    output logic          ev_host,
    output logic          ev_filtered,
    output logic          ev_toolong,
    output logic          ev_malformed,
    output logic [15:0]   level              // bytes held / 64
);
    function automatic [7:0] kb128(input [127:0] k);
        kb128 = 8'd0;
        for (int i = 0; i < 128; i++) if (k[i]) kb128 = 8'(i + 1);
    endfunction
    localparam integer A = $clog2(BEATS);
    logic [1025:0] mem [0:BEATS-1];         // {last, hi, data}
    logic [A:0]    wr, wr_start, rd;        // wr_start: first beat of the frame being written
    logic [A:0]    used;
    assign used  = wr - rd;
    assign level = 16'({used, 1'b0});

    // first-beat decisions
    logic         sop, keep_q, mcast_q;
    logic [47:0]  dst;
    always_comb for (int i = 0; i < 6; i++) dst[47 - 8*i -: 8] = s_tdata[8*i +: 8];
    logic accept_now, mcast_now;
    assign mcast_now  = s_tdata[0];
    assign accept_now = rx_en && (promisc || mcast_now || dst == mac);
    logic keep_cur;
    assign keep_cur = sop ? accept_now : keep_q;

    // length so far (with this beat)
    logic [15:0] len_q, len_now;
    assign len_now = (sop ? 16'd0 : len_q) + {8'd0, s_kb};
    logic long_q;

    // The checks below decide commit (the packet FIFO write), so they avoid
    // the 16-bit carry of len_now (build 4 routed at -0.146 ns through it);
    // each is equal to the plain formula in the comment (checked in
    // simulation, below).
    // too long: len_now > max_len. room_q = max_len - len_q (17-bit signed).
    logic [16:0] room_q;
    logic too_long_now;
    assign too_long_now = sop ? ((max_len[15:8] == 8'd0) && (s_kb > max_len[7:0]))
                              : (room_q[16] || ((room_q[15:8] == 8'd0) && (s_kb > room_q[7:0])));
    // malformed: shorter than 14 B (only the first beat can make it), a beat
    // before the last that is not full (seen on an earlier beat: part_q), or an
    // empty last beat
    logic part_q, full_now;
    assign full_now = (s_kb == 8'd128);
    logic malformed_now;
    assign malformed_now = (sop && s_kb < 8'd14) || (!sop && part_q) || (s_tlast ? (s_kb == 8'd0) : !full_now);
    logic bad_now;
    assign bad_now = too_long_now || long_q || malformed_now;

    // packet FIFO {meta, mcast, len padded to 64 B, len}
    logic [MW-1:0] meta_q;
    logic p_in_valid, p_in_ready, p_out_valid, p_out_ready;
    logic [MW+32:0] p_in, p_out;
    qnoc_fifo #(.W(MW + 33), .DEPTH(16)) u_pkt (
        .clk(clk), .rstn(rstn), .s_valid(p_in_valid), .s_ready(p_in_ready), .s_data(p_in),
        .m_valid(p_out_valid), .m_ready(p_out_ready), .m_data(p_out));

    // write: a stored beat needs room; the last beat of a kept frame also needs packet FIFO room
    logic store;                              // this beat goes into the buffer
    assign store = keep_cur && !(long_q && !sop);
    assign s_tready = (!store || (used != BEATS[A:0])) && (!s_tlast || !keep_cur || p_in_ready);
    logic s_fire;
    assign s_fire = s_tvalid && s_tready;

    logic commit, discard;
    assign commit  = s_fire && s_tlast && keep_cur && !bad_now;
    assign discard = s_fire && s_tlast && keep_cur && bad_now;
    assign p_in_valid = commit;
    logic [9:0] h64;                          // 64 B units of the frame
    assign h64 = len_now[15:6] + {9'd0, |len_now[5:0]};
    assign p_in = {sop ? s_meta : meta_q, sop ? mcast_now : mcast_q, {h64, 6'd0}, len_now};

    always_ff @(posedge clk) begin
        if (store && s_fire)
            mem[wr[A-1:0]] <= {s_tlast, !s_tlast || (s_kb > 8'd64), s_tdata};
    end

    always_ff @(posedge clk) begin
        if (!rstn) begin
            wr <= '0; wr_start <= '0; sop <= 1'b1; keep_q <= 1'b0; mcast_q <= 1'b0; len_q <= '0;
            long_q <= 1'b0; ev_host <= 1'b0; ev_filtered <= 1'b0; ev_toolong <= 1'b0;
            ev_malformed <= 1'b0; room_q <= '0; part_q <= 1'b0; meta_q <= '0;
        end else begin
            ev_host <= 1'b0; ev_filtered <= 1'b0; ev_toolong <= 1'b0; ev_malformed <= 1'b0;
            if (s_fire) begin
                sop    <= s_tlast;
                len_q  <= len_now;
                room_q <= {1'b0, max_len} - {1'b0, len_now};
                part_q <= (!sop && part_q) || !full_now;
                if (sop) begin keep_q <= accept_now; mcast_q <= mcast_now; meta_q <= s_meta; end
                // once too long, stop storing the rest of the frame
                if (keep_cur && too_long_now) long_q <= 1'b1;
                if (s_tlast) long_q <= 1'b0;
                if (store) wr <= wr + 1'b1;
                if (commit) begin
                    wr_start <= wr + 1'b1;
                    ev_host <= 1'b1;
                end
                if (discard) begin
                    wr <= wr_start;              // drop what was stored of the frame
                    if (too_long_now || long_q) ev_toolong <= 1'b1;
                    else                        ev_malformed <= 1'b1;
                end
                if (s_tlast && !keep_cur) ev_filtered <= 1'b1;
            end
        end
    end

    // read side: block RAM read (latency 1) into a 4-entry output FIFO. A read
    // reaches the FIFO two cycles after it is issued, so up to three are in
    // flight at full rate (builds 10 and earlier: a 2-entry FIFO and two in
    // flight, one beat every 1.5 cycles; NIC RM build 11).
    logic [A:0]    committed;                 // write pointer of complete frames
    always_ff @(posedge clk) begin
        if (!rstn) committed <= '0;
        else if (commit) committed <= wr + 1'b1;
    end
    logic          o_ready;
    logic [1025:0] o_data_in, o_data;
    logic          o_valid;
    logic          rd_pend;
    logic [2:0]    o_cnt;
    logic          can_read;
    assign can_read = (rd != committed) && (o_cnt + {2'd0, rd_pend} < 3'd3);
    always_ff @(posedge clk) begin
        if (!rstn) begin
            rd <= '0; rd_pend <= 1'b0;
        end else begin
            rd_pend <= can_read;
            if (can_read) rd <= rd + 1'b1;
        end
    end
    always_ff @(posedge clk) o_data_in <= mem[rd[A-1:0]];
    qnoc_fifo #(.W(1026), .DEPTH(4)) u_out (
        .clk(clk), .rstn(rstn), .s_valid(rd_pend), .s_ready(), .s_data(o_data_in),
        .m_valid(o_valid), .m_ready(o_ready), .m_data(o_data));
    always_ff @(posedge clk) begin
        if (!rstn) o_cnt <= '0;
        else o_cnt <= o_cnt + (rd_pend ? 3'd1 : 3'd0) - ((o_valid && o_ready) ? 3'd1 : 3'd0);
    end

    // a frame leaves only when its packet entry is there (always true once committed)
    assign m_tvalid    = o_valid && p_out_valid;
    assign m_tdata     = o_data[1023:0];
    assign m_thi       = o_data[1024];
    assign m_tlast     = o_data[1025];
    assign m_len       = p_out[15:0];
    assign m_len_pad   = p_out[31:16];
    assign m_mcast     = p_out[32];
    assign m_meta      = p_out[MW+32:33];
    assign o_ready     = m_tready && p_out_valid;
    assign p_out_ready = m_tready && o_valid && o_data[1025];

    // synthesis translate_off
    // the timing-friendly checks above against the plain formulas
    logic        ref_part;
    always @(posedge clk) begin
        if (!rstn) ref_part = 1'b0;
        else if (s_tvalid && s_tready) begin
            if (s_kb !== kb128(s_tkeep) ||
                too_long_now !== (len_now > max_len) ||
                malformed_now !== ((len_now < 16'd14 && sop) || (sop ? 1'b0 : ref_part) ||
                                   (s_tlast ? s_kb == 8'd0 : s_kb != 8'd128))) begin
                $display("FAIL: nic_rxq check mismatch at %0t: kb %0d/%0d len %0d max %0d too_long %b malformed %b",
                         $time, s_kb, kb128(s_tkeep), len_now, max_len, too_long_now, malformed_now);
                $fatal(1);
            end
            ref_part = (sop ? 1'b0 : ref_part) || (s_kb != 8'd128);
            if (s_tlast) ref_part = 1'b0;
        end
    end
    // synthesis translate_on
endmodule

// nic_h2c_sf: H2C store and forward, 1024-bit beats (thi: the high half has
// data). The shell (qdma_noc_rm) gives qid, err, zero_byte and mty with the
// tlast beat only, so whole packets are buffered and each leaves with those
// fields valid on all its beats. A packet longer than MAXB beats (libqdma
// never sends one: one descriptor of at most 4 KiB per packet; the default
// leaves room for 10 KiB frames) is not stored: it leaves as its tlast beat
// alone with err set, so nic_core drops and counts it (H2C_ZERO) instead of the
// buffer filling up.
module nic_h2c_sf #(
    parameter integer BEATS = 256,          // buffer, 128 B beats (power of two)
    parameter integer MAXB  = 80            // longest packet stored, below BEATS
) (
    input  logic          clk,
    input  logic          rstn,
    input  logic [1023:0] s_tdata,
    input  logic          s_thi,
    input  logic          s_tlast,
    input  logic          s_tvalid,
    output logic          s_tready,
    input  logic [11:0]   s_qid,
    input  logic          s_err,
    input  logic          s_zero_byte,
    input  logic [5:0]    s_mty,
    output logic [1023:0] m_tdata,
    output logic          m_thi,
    output logic          m_tlast,
    output logic          m_tvalid,
    input  logic          m_tready,
    output logic [11:0]   m_qid,
    output logic          m_err,
    output logic          m_zero_byte,
    output logic [5:0]    m_mty,
    output logic [31:0]   dbg              // live state (debug)
);
    localparam integer A = $clog2(BEATS);
    localparam integer NB = $clog2(MAXB + 1);
    logic [1025:0] mem [0:BEATS-1];         // {last, hi, data}
    logic [A:0]   wr, wr_start, rd, committed;
    logic [A:0]   used;
    assign used = wr - rd;

    // beats of the packet being written; too long: drop it, keep only its tlast beat
    logic [NB-1:0] nb_q;                    // beats so far (saturates at MAXB)
    logic         sop, long_q, long_now;
    assign long_now = long_q || (!sop && nb_q == NB'(MAXB));

    // packet FIFO {zero_byte, err, mty, qid}
    logic p_in_ready, p_out_valid, p_out_ready, p_in_valid;
    logic [19:0] p_in, p_out;
    qnoc_fifo #(.W(20), .DEPTH(16)) u_pkt (
        .clk(clk), .rstn(rstn), .s_valid(p_in_valid), .s_ready(p_in_ready), .s_data(p_in),
        .m_valid(p_out_valid), .m_ready(p_out_ready), .m_data(p_out));

    logic store, s_fire;
    assign store    = !long_now || s_tlast;
    assign s_tready = (!store || (used != BEATS[A:0])) && (!s_tlast || p_in_ready);
    assign s_fire   = s_tvalid && s_tready;
    assign p_in_valid = s_fire && s_tlast;
    assign p_in       = {s_zero_byte, s_err || long_now, s_mty, s_qid};

    logic [A:0] wa;                          // a too-long packet's tlast beat goes to its start
    assign wa = long_now ? wr_start : wr;
    always_ff @(posedge clk) begin
        if (s_fire && store)
            mem[wa[A-1:0]] <= {s_tlast, s_thi, s_tdata};
    end

    always_ff @(posedge clk) begin
        if (!rstn) begin
            wr <= '0; wr_start <= '0; committed <= '0; sop <= 1'b1; long_q <= 1'b0; nb_q <= '0;
        end else if (s_fire) begin
            sop  <= s_tlast;
            nb_q <= sop ? NB'(1) : (nb_q == NB'(MAXB) ? nb_q : nb_q + 1'b1);
            if (s_tlast) begin
                long_q    <= 1'b0;
                wr        <= wa + 1'b1;
                wr_start  <= wa + 1'b1;
                committed <= wa + 1'b1;
            end else if (long_now) begin
                long_q <= 1'b1;
                wr     <= wr_start;              // free what was stored of it
            end else begin
                wr <= wr + 1'b1;
            end
        end
    end

    // read side: block RAM read (latency 1) into a 4-entry output FIFO
    logic          o_ready, o_valid, rd_pend, can_read;
    logic [1025:0] o_data_in, o_data;
    logic [2:0]    o_cnt;
    assign can_read = (rd != committed) && (o_cnt + {2'd0, rd_pend} < 3'd3);
    always_ff @(posedge clk) begin
        if (!rstn) begin
            rd <= '0; rd_pend <= 1'b0;
        end else begin
            rd_pend <= can_read;
            if (can_read) rd <= rd + 1'b1;
        end
    end
    always_ff @(posedge clk) o_data_in <= mem[rd[A-1:0]];
    qnoc_fifo #(.W(1026), .DEPTH(4)) u_out (
        .clk(clk), .rstn(rstn), .s_valid(rd_pend), .s_ready(), .s_data(o_data_in),
        .m_valid(o_valid), .m_ready(o_ready), .m_data(o_data));
    always_ff @(posedge clk) begin
        if (!rstn) o_cnt <= '0;
        else o_cnt <= o_cnt + (rd_pend ? 3'd1 : 3'd0) - ((o_valid && o_ready) ? 3'd1 : 3'd0);
    end

    // a packet's beats are read only once it is committed, with its entry already queued
    assign m_tvalid    = o_valid && p_out_valid;
    assign m_tdata     = o_data[1023:0];
    assign m_thi       = o_data[1024];
    assign m_tlast     = o_data[1025];
    assign m_qid       = p_out[11:0];
    assign m_mty       = p_out[17:12];
    assign m_err       = p_out[18];
    assign m_zero_byte = p_out[19];
    assign o_ready     = m_tready && p_out_valid;
    assign p_out_ready = m_tready && o_valid && o_data[1025];
    // [8:0] used beats, [15:9] beats of the packet being written, [16] m_tvalid [17] m_tready
    // [18] s_tvalid [19] s_tready [20] committed beats waiting [21] sop [22] long [23] p_in_ready
    // [24] p_out_valid [25] o_valid [28:26] o_cnt [29] rd_pend
    assign dbg = {2'd0, rd_pend, o_cnt, o_valid, p_out_valid, p_in_ready, long_q, sop,
                  (rd != committed), s_tready, s_tvalid, m_tready, m_tvalid, 7'(nb_q), 9'(used)};
endmodule
