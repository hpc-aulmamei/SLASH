`timescale 1ns / 1ps

// tb_nic_rxq_rate: nic_rxq throughput. Frames of LEN bytes back to back at the
// input (every cycle valid), the output always ready; prints the output beats
// per cycle once the buffer is busy. Store and forward should cost a few cycles
// per frame at most, so for 9000 B frames (71 beats of 128 B) the rate should
// be near 1. Since 0x00010006 a beat is 1024 bits.
module tb_nic_rxq_rate;
    parameter integer LEN = 9014;
    logic clk = 0, rstn = 0;
    always #2 clk = ~clk;

    logic [1023:0] s_tdata = '0;  logic [127:0] s_tkeep;  logic [7:0] s_kb;
    logic s_tlast, s_tvalid = 0, s_tready;
    logic [1023:0] m_tdata;  logic m_thi, m_tlast, m_tvalid, m_tready = 1;
    logic [15:0] m_len, m_len_pad, level;  logic m_mcast;  logic [15:0] m_meta;
    logic ev_host, ev_filtered, ev_toolong, ev_malformed;

    nic_rxq #(.BEATS(256), .MW(16)) dut (
        .clk(clk), .rstn(rstn), .rx_en(1'b1), .promisc(1'b1), .mac(48'h0), .max_len(16'd16384),
        .s_tdata(s_tdata), .s_tkeep(s_tkeep), .s_kb(s_kb), .s_tlast(s_tlast), .s_tvalid(s_tvalid),
        .s_tready(s_tready), .s_meta(16'h0),
        .m_tdata(m_tdata), .m_thi(m_thi), .m_tlast(m_tlast), .m_tvalid(m_tvalid), .m_tready(m_tready),
        .m_len(m_len), .m_len_pad(m_len_pad), .m_mcast(m_mcast), .m_meta(m_meta),
        .ev_host(ev_host), .ev_filtered(ev_filtered), .ev_toolong(ev_toolong), .ev_malformed(ev_malformed),
        .level(level));

    localparam integer NB = (LEN + 127) / 128;
    localparam integer LASTB = LEN - 128 * (NB - 1);
    int beat = 0;
    assign s_tlast = beat == NB - 1;
    always_comb begin
        s_kb = s_tlast ? 8'(LASTB) : 8'd128;
        for (int i = 0; i < 128; i++) s_tkeep[i] = i < s_kb;
    end
    always @(posedge clk) if (s_tvalid && s_tready) beat <= s_tlast ? 0 : beat + 1;

    longint cyc = 0, in_beats = 0, out_beats = 0, frames = 0;
    always @(posedge clk) if (rstn) begin
        cyc++;
        if (s_tvalid && s_tready) in_beats++;
        if (m_tvalid && m_tready) begin out_beats++; if (m_tlast) frames++; end
    end

    initial begin
        repeat (5) @(posedge clk);
        rstn = 1;
        repeat (2) @(posedge clk);
        s_tvalid = 1;
        repeat (2000) @(posedge clk);                 // fill: the buffer is busy from here on
        cyc = 0; in_beats = 0; out_beats = 0; frames = 0;
        repeat (20000) @(posedge clk);
        $display("RATE LEN %0d: in %0.3f beats/cycle, out %0.3f beats/cycle, %0d frames in %0d cycles, level %0d",
                 LEN, real'(in_beats) / cyc, real'(out_beats) / cyc, frames, cyc, level);
        $finish;
    end
endmodule
