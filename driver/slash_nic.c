/**
 * Copyright (C) 2026 Advanced Micro Devices, Inc. All rights reserved.
 * This program is free software; you can redistribute it and/or modify it under the terms of the
 * GNU General Public License as published by the Free Software Foundation; version 2.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without
 * even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
 * General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License along with this program; if
 * not, write to the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA
 * 02110-1301, USA.
 */

/**
 * @file slash_nic.c
 *
 * Network devices for the SLASH NIC RM (nic/rtl/nic_core.sv).
 *
 * nic_core sits at PF2 BAR2 + 0x0400_0000 and has two ports: port 0 = QSFP0
 * (DCMAC0, BAR2 + 0x0200_0000), port 1 = QSFP2 (DCMAC1, BAR2 + 0x0300_0000).
 * Each port becomes one netdev, sn<card>p<port>.
 *
 * Is the NIC RM loaded? (handoff-nic/NETDEV_PLAN.md, section 2.1)
 *   1. attach (sysfs `nic` on PF2) identifies nic_core: ID "NIC1", a known
 *      VERSION, SCRATCH write/read-back, CYCLES advancing, no all-ones read;
 *      otherwise no netdev is created;
 *   2. the attach lives as long as the PF1 and PF2 bindings: every RM reload
 *      removes the functions, which detaches;
 *   3. a 1 s watchdog re-reads ID and CYCLES; on a mismatch the netdevs are
 *      detached and unregistered and the driver stops touching BAR2.
 *
 * Datapath (PF1's libqdma, POLL_MODE, queues serviced by the driver only):
 *   - qpair ids 224..255 are reserved in slash_qdma at attach. Port p uses
 *     qids 224 + 16 p .. 224 + 16 p + N - 1 (N = nic_queues, 1..16): queue i
 *     of the port is H2C and C2H on qid 224 + 16 p + i (TX_QBASE, TX_QCNT N;
 *     RX_QID 224 + 16 p, RX_QCNT N when the RM hashes, else one C2H queue).
 *     The queues exist between ndo_open and ndo_stop.
 *   - nic_core 0x00010004 (FEATURES): Toeplitz RSS over the C2H queues of a
 *     port, the frame's checksum (CHECKSUM_COMPLETE) and the RSS hash in the
 *     completion entry, jumbo frames (MTU 9000).
 *   - TX: one H2C descriptor is one frame on the wire, so each frame is copied
 *     into a DMA buffer of a per-queue slot ring. The copy computes the L4
 *     checksum (NETIF_F_HW_CSUM) and cuts TSO super-frames into MSS segments
 *     (NETIF_F_TSO/TSO6, done here, one slot per segment). Frames are
 *     submitted in batches (one PIDX doorbell per xmit_more burst); fp_done
 *     frees the slots; BQL is reported from the NAPI poll.
 *   - RX: libqdma calls snic_rx_packet() for each completion while the NAPI
 *     poll services the C2H queue; the frame length comes from the
 *     completion entry (the RM pads the C2H data to 64 B beats). Short
 *     frames are copied; longer ones keep their C2H pages as skb frags (the
 *     headers are copied into the linear part).
 *   - Both directions are kept off libqdma's threads (patch 0005,
 *     uld_service); a per-port hrtimer (nic_poll_us) schedules the NAPI
 *     context of each queue that has work (patch 0008 peeks at the C2H
 *     completion ring). The NAPI contexts run threaded (nic_threaded), so the
 *     queues of a port are serviced on several CPUs. At ndo_open each NAPI
 *     thread is bound to the card's NUMA node (nic_napi_affinity): left to
 *     the scheduler they ran on the far socket of a 2-socket host, and the
 *     receive rate swung between 108 and 188 Gb/s.
 *   - With nic_irq (patch 0010, uld_irq) each C2H queue also raises an MSI-X
 *     interrupt on completions: the card's PF1 gets up to one vector per RX
 *     queue (shared round-robin when the function has fewer), the handler
 *     schedules the NAPI contexts of its vector, and the completion CIDX
 *     written at the end of the poll re-arms the queue. libqdma stays in
 *     POLL_MODE for every other queue. The hrtimer then only checks C2H
 *     every nic_irq_fallback_us (TX in flight is still checked every tick).
 *   - ndo_open programs the RM port (queues, MAC, MAX_LEN, PCTRL); ndo_stop
 *     clears PCTRL first, drains, then stops the queues.
 *
 * Locking: card->lock (attach, detach, watchdog) is taken before the RTNL
 * (register/unregister_netdev); netdev and ethtool callbacks never take
 * card->lock. The watchdog only try-locks card->lock, so detach can cancel
 * it synchronously while holding the lock. Each TX slot ring has one producer
 * (ndo_start_xmit, under its netdev_queue lock) and one consumer (fp_done,
 * always under the H2C queue's libqdma lock); the NAPI poll of the queue only
 * reads the counters (BQL, wake).
 */

#include "slash_nic.h"

#include "slash.h"
#include "libqdma_export.h"

#include <linux/cpumask.h>
#include <linux/delay.h>
#include <linux/dma-mapping.h>
#include <linux/etherdevice.h>
#include <linux/ethtool.h>
#include <linux/hrtimer.h>
#include <linux/if_vlan.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <linux/kernel.h>
#include <linux/list.h>
#include <linux/log2.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/netdevice.h>
#include <linux/rtnetlink.h>
#include <linux/sched.h>
#include <linux/skbuff.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/tcp.h>
#include <linux/topology.h>
#include <linux/u64_stats_sync.h>
#include <linux/workqueue.h>
#include <net/checksum.h>
#include <net/ip6_checksum.h>

/*
 * Kernel API differences are probed against the target kernel (kcompat/, SLASH_HAVE_*), not
 * taken from the kernel version: distribution kernels (RHEL) backport some of these APIs.
 */
#ifdef SLASH_HAVE_SKB_COPY_CSUM_4ARG
#define snic_copy_and_csum(skb, off, to, len) skb_copy_and_csum_bits(skb, off, to, len)
#else
#define snic_copy_and_csum(skb, off, to, len) skb_copy_and_csum_bits(skb, off, to, len, 0)
#endif

static unsigned int nic_poll_us = 5;
module_param(nic_poll_us, uint, 0644);
MODULE_PARM_DESC(nic_poll_us, "NIC netdev poll period in us (5..10000, read at ifup; default 5)");

/*
 * 16 queues per port: with 8, the receive threads of the busiest RSS queues
 * saturated (one way 153-178 Gb/s, some C2H drops); with 16, one way ran at
 * 193-195 Gb/s with no drops. Each C2H queue pins ring size x 4 KiB of host
 * memory (64 MiB at the default ring), so 16 queues hold ~1 GiB per port that
 * is up.
 */
static unsigned int nic_queues = 16;
module_param(nic_queues, uint, 0444);
MODULE_PARM_DESC(nic_queues, "NIC netdev queue pairs per port (1, 2, 4, 8 or 16; read at attach; default 16)");

static unsigned int nic_napi_affinity = 2;
module_param(nic_napi_affinity, uint, 0644);
MODULE_PARM_DESC(nic_napi_affinity,
                 "NIC NAPI threads: 0 scheduler's choice, 1 any CPU of the card's NUMA node, "
                 "2 one CPU each on that node, from its 9th CPU on (read at ifup; default 2)");

static bool nic_threaded = true;
module_param(nic_threaded, bool, 0444);
MODULE_PARM_DESC(nic_threaded, "NIC netdev NAPI in kernel threads (read at attach; default on)");

static unsigned int nic_rx_ring_idx = 15;
module_param(nic_rx_ring_idx, uint, 0644);
MODULE_PARM_DESC(nic_rx_ring_idx,
                 "NIC netdev C2H ring size index into the QDMA ring sizes (0..15, 15 = 16384, 13 = 8192; "
                 "read at ifup; default 15)");

static bool nic_pause = true;
module_param(nic_pause, bool, 0444);
MODULE_PARM_DESC(nic_pause, "NIC 802.3x pause, send and honour (nic_core 0x00010005; read at attach, "
                 "then ethtool -A; default on)");

static unsigned int nic_pause_quanta = 0x1000;
module_param(nic_pause_quanta, uint, 0644);
MODULE_PARM_DESC(nic_pause_quanta, "NIC pause quanta (512 bit times; read at ifup; default 0x1000: "
                 "10.5 us at 200G, 21 us at 100G)");

static unsigned int nic_pause_refresh = 0x800;
module_param(nic_pause_refresh, uint, 0644);
MODULE_PARM_DESC(nic_pause_refresh, "NIC pause refresh timer while XOFF holds (read at ifup; default 0x800)");

static unsigned int nic_pause_hi = 128;
module_param(nic_pause_hi, uint, 0644);
MODULE_PARM_DESC(nic_pause_hi, "NIC XOFF level, 128 B beats of the 512-beat DCMAC RX buffer (default 128)");

static unsigned int nic_pause_lo = 64;
module_param(nic_pause_lo, uint, 0644);
MODULE_PARM_DESC(nic_pause_lo, "NIC XON level, 128 B beats (default 64)");

static bool nic_irq = true;
module_param(nic_irq, bool, 0644);
MODULE_PARM_DESC(nic_irq, "NIC netdev C2H completion interrupts on PF1 MSI-X vectors (read at attach; "
                 "default on; off: polling only)");

static unsigned int nic_irq_trig = TRIG_MODE_ANY;
module_param(nic_irq_trig, uint, 0644);
MODULE_PARM_DESC(nic_irq_trig, "NIC C2H interrupt trigger: 1 every completion, 2 counter, 4 timer, "
                 "5 counter or timer (read at ifup; default 1)");

static unsigned int nic_irq_cnt_idx = 3;
module_param(nic_irq_cnt_idx, uint, 0644);
MODULE_PARM_DESC(nic_irq_cnt_idx, "NIC C2H interrupt counter threshold index (0..15, QDMA c2h_cnt_th: "
                 "2 4 8 16 24 32 48 64 ...; trigger 2 or 5; read at ifup; default 3)");

static unsigned int nic_irq_timer_idx = 3;
module_param(nic_irq_timer_idx, uint, 0644);
MODULE_PARM_DESC(nic_irq_timer_idx, "NIC C2H interrupt timer index (0..15, QDMA c2h_timer_cnt: "
                 "1 2 4 5 8 10 15 20 ...; trigger 4 or 5; read at ifup; default 3)");

static unsigned int nic_irq_fallback_us = 200;
module_param(nic_irq_fallback_us, uint, 0644);
MODULE_PARM_DESC(nic_irq_fallback_us, "NIC with interrupts: C2H checked by the poll timer every this "
                 "many us, in case an interrupt is missed (read at ifup; default 200)");

/* ─── RM register map (nic/rtl/nic_core.sv, nic/sw/nic_raw.py) ─────────── */

#define SNIC_BAR             2
#define SNIC_CORE_OFF        0x04000000u
#define SNIC_CORE_LEN        0x00010000u
#define SNIC_BAR_MIN_LEN     (SNIC_CORE_OFF + SNIC_CORE_LEN)

#define SNIC_ID              0x000
#define SNIC_VERSION         0x004
#define SNIC_SCRATCH         0x008
#define SNIC_BUILD           0x00C
#define SNIC_CYCLES          0x010          /* 64-bit, LO here */
#define SNIC_MAX_LEN         0x028          /* longest frame to the host, both ports */
#define SNIC_PKT_ID          0x024          /* [15:0] next wait_pld_pkt_id (write to set) */
#define SNIC_FEATURES        0x064          /* 0x00010004 on */
/*
 * CPM5 QDMA C2H_PLD_PKT_ID (PF1 BAR0): [15:0] id of the last C2H payload
 * packet, [31:16] id the completion engine waits for. Both count from reset.
 */
#define SNIC_QDMA_PLD_PKT_ID 0xBF4u
#define SNIC_FEAT_RSS        BIT(0)         /* RX_QCNT, Toeplitz hash in the completion */
#define SNIC_FEAT_RXCSUM     BIT(1)         /* frame checksum in the completion */
#define SNIC_FEAT_JUMBO      BIT(2)         /* H2C frames up to 10240 B, MAX_LEN up to 16384 */
#define SNIC_FEAT_PAUSE      BIT(3)         /* 0x00010005: 802.3x pause (PAUSE_CTRL), RX_OVF, XOFF/PAUSED cycles */

#define SNIC_ID_NIC1         0x4E494331u    /* "NIC1" */
#define SNIC_VERSION_MAJOR   1u
/*
 * 0x00010003: H2C store and forward. Before it, nic_core took the port from the
 * qid on a packet's first beat, but the shell gives the qid on the tlast beat
 * only: every frame longer than 64 B on a qid other than 0 was dropped
 * (H2C_NOPORT; hardware 2026-11-16, netdev b2).
 */
#define SNIC_VERSION_MIN     0x00010003u
/* 0x00010004: FEATURES, RX_QCNT, completion entry with checksum and hash */
#define SNIC_VERSION_FEAT    0x00010004u

#define SNIC_PORT(p)         (0x100u + 0x100u * (p))
#define SNIC_P_PCTRL         0x00
#define SNIC_P_RX_QID        0x04
#define SNIC_P_TX_QBASE      0x08
#define SNIC_P_TX_QCNT       0x0C
#define SNIC_P_MAC_LO        0x10           /* bytes 2..5, [31:24] byte 2 */
#define SNIC_P_MAC_HI        0x14           /* bytes 0..1, [15:8] byte 0 */
#define SNIC_P_PHY_STATUS    0x1C
#define SNIC_P_RX_DROPS      0x20           /* [11:0] bad FCS, [15:12] overflow */
#define SNIC_P_RX_QCNT       0x24           /* 0x00010004: C2H queues of the port (power of 2) */
#define SNIC_P_PAUSE_CTRL    0x28           /* 0x00010005: [0] send XOFF [1] honour pause, [13:4] XOFF / [25:16] XON level */
#define SNIC_P_RX_OVF        0x2C           /* 0x00010005: frames lost in the DCMAC RX buffer (32 bits) */
#define SNIC_PAUSE_TX        BIT(0)
#define SNIC_PAUSE_RX        BIT(1)
#define SNIC_PCTRL_RX_EN     BIT(0)
#define SNIC_PCTRL_TX_EN     BIT(1)
#define SNIC_PCTRL_PROMISC   BIT(2)
#define SNIC_PHY_RATE_100G   BIT(9)

/* completion entry (16 B), word 0 / word 1 (little endian) */
#define SNIC_CMPT_HTYPE_SHIFT 23            /* [24:23] 0 none, 1 L3, 2 L4 */
#define SNIC_CMPT_CSUM_OK    BIT_ULL(25)
#define SNIC_CMPT_CSUM_SHIFT 32             /* [47:32] ones' complement sum of bytes 14.. */

/* DCMAC port 0 block of each DCMAC (channel 0), read-only status used here */
static const u32 snic_dcmac_off[2] = { 0x02000000u, 0x03000000u };
#define SNIC_DCMAC_BLK       0x1000u
#define SNIC_DCMAC_BLK_LEN   0x1000u
#define SNIC_D_TX_MAC_RT     0x104          /* bit 0: TX MAC fault */
#define SNIC_D_RX_PHY_RT     0xC04          /* bit 0 status, bit 2 aligned */
#define SNIC_RD_BAD          0x0BAD0BADu    /* DCMAC register read while it reconfigures */
/* DCMAC channel registers for 802.3x global pause (PG369 register map, C0_* - 0x1000) */
#define SNIC_D_TX_FC_TIMER   0x060          /* [15:0] pause refresh timer */
#define SNIC_D_TX_FC_QUANTA8 0x074          /* [15:0] global pause quanta */
#define SNIC_D_TX_FC_DA_LSB  0x078          /* global pause DA [31:0] */
#define SNIC_D_TX_FC_DA_MSB  0x07C          /* [15:0] DA [47:32] */
#define SNIC_D_TX_FC_SA_LSB  0x080
#define SNIC_D_TX_FC_SA_MSB  0x084
#define SNIC_D_TX_FC_ETYPE   0x098          /* [15:0] ethertype, [31:16] opcode */
#define SNIC_D_RX_FC_REG1    0x0AC          /* [0] enable gcp [2] enable gpp [4] wait for ack
                                               [5] forward control; gcp checks [6] mcast DA
                                               [9] ethertype [10] opcode; gpp checks [16] [19] [20] */
#define SNIC_D_RX_FC_ETYPE   0x0B4          /* gpp: [15:0] ethertype, [31:16] opcode */
#define SNIC_D_RX_FC_GCP_TYPE 0x0B8         /* [15:0] gcp ethertype, [31:16] pcp ethertype */
#define SNIC_D_RX_FC_GCP_OP  0x0C0          /* [15:0] min, [31:16] max gcp opcode */
#define SNIC_D_RX_FC_ON      (BIT(0) | BIT(2) | BIT(6) | BIT(9) | BIT(10) | BIT(16) | BIT(19) | BIT(20))
#define SNIC_D_RX_FC_MDA_LSB 0x0CC          /* multicast DA [31:0] */
#define SNIC_D_RX_FC_MDA_MSB 0x0D0
#define SNIC_PAUSE_DA        0x0180C2000001ull
#define SNIC_PAUSE_ETYPE_OP  (0x0001u << 16 | 0x8808u)

#define SNIC_PORTS           2
#define SNIC_BUF_LEN         4096u          /* one C2H buffer; MAX_LEN of nic_core < 0x00010004 */
#define SNIC_MTU_MAX         (SNIC_BUF_LEN - ETH_HLEN)
#define SNIC_MTU_JUMBO       9000u
#define SNIC_RX_MAX          16384u         /* longest frame taken from a completion */
#define SNIC_FRAME_MIN       60u            /* without FCS */
#define SNIC_RX_COPYBREAK    256u           /* frames up to this are copied whole */
#define SNIC_RX_HDR          256u           /* at most this much header copied into the skb */
#define SNIC_WATCH_PERIOD    HZ

#define SNIC_QID_BASE        224u           /* port p: 224 + 16 p .. + nic_queues - 1 */
#define SNIC_MAXQ            16u            /* RM RX_QCNT allows up to 64 */
#define SNIC_QIDS            (SNIC_PORTS * SNIC_MAXQ)
#define SNIC_QID_PORT(p)     (SNIC_QID_BASE + SNIC_MAXQ * (p))
#define SNIC_MAXVEC          16u            /* MSI-X vectors used: one per RX queue, shared beyond 16 */
#define SNIC_NAPI_CPU0       8u             /* nic_napi_affinity 2: skip the node's first CPUs */
#define SNIC_TX_SLOTS        1024u          /* power of 2, below the H2C ring (2047) */
#define SNIC_TX_MAX_SEGS     128u           /* gso_max_segs: slots one skb may take */
#define SNIC_TX_STOP         (SNIC_TX_MAX_SEGS + 1)
#define SNIC_TX_WAKE         (2 * SNIC_TX_STOP)
#define SNIC_RSS_KEY_LEN     40u
#define SNIC_RSS_INDIR       128u

static const u8 snic_rss_key[SNIC_RSS_KEY_LEN] = {   /* the RM's fixed key (Microsoft's) */
    0x6d, 0x5a, 0x56, 0xda, 0x25, 0x5b, 0x0e, 0xc2, 0x41, 0x67, 0x25, 0x3d, 0x43, 0xa3,
    0x8f, 0xb0, 0xd0, 0xca, 0x2b, 0xcb, 0xae, 0x7b, 0x30, 0xb4, 0x77, 0xcb, 0x2d, 0xa3,
    0x80, 0x30, 0xf2, 0x0c, 0x6a, 0x42, 0xb7, 0x3b, 0xbe, 0xac, 0x01, 0xfa,
};

/* libqdma's ST ring sizes (global CSR defaults, eqdma_cpm5_set_default_global_csr) */
static const u16 snic_ring_sz[16] = {
    2049, 65, 129, 193, 257, 385, 513, 769, 1025, 1537, 3073, 4097, 6145, 8193, 12289, 16385,
};

/* per-port 64-bit counters of nic_core (LO at off, HI at off + 4) */
static const struct {
    const char *name;
    u32 off;
} snic_hw_stats[] = {
    { "hw_tx_frames",     0x40 }, { "hw_tx_bytes",     0x48 },
    { "hw_rx_frames",     0x50 }, { "hw_rx_bytes",     0x58 },
    { "hw_rx_host",       0x60 }, { "hw_rx_filtered",  0x68 },
    { "hw_rx_toolong",    0x70 }, { "hw_hairpin",      0x78 },
    { "hw_tx_h2c",        0x80 }, { "hw_tx_drop",      0x88 },
    { "hw_c2h_drop",      0x90 }, { "hw_rx_malformed", 0x98 },
    { "hw_xoff_cycles",   0xA0 }, { "hw_paused_cycles", 0xA8 },    /* 0 before 0x00010005 */
};
#define SNIC_HW_STATS        ARRAY_SIZE(snic_hw_stats)
enum { HW_TX_FRAMES, HW_TX_BYTES, HW_RX_FRAMES, HW_RX_BYTES, HW_RX_HOST, HW_RX_FILTERED,
       HW_RX_TOOLONG, HW_HAIRPIN, HW_TX_H2C, HW_TX_DROP, HW_C2H_DROP, HW_RX_MALFORMED };
static const char * const snic_sw_stats[] = {
    "rx_path_bad_fcs", "rx_path_overflow", "tx_dropped", "tx_errors", "rx_dropped",
    "rx_length_errors", "rx_queue_fault", "tx_tso_skbs", "tx_tso_segs", "tx_csum",
    "rx_csum_complete", "rx_frag_frames",
};
#define SNIC_SW_STATS        ARRAY_SIZE(snic_sw_stats)
static const char * const snic_q_stats[] = {
    "tx_packets", "tx_bytes", "rx_packets", "rx_bytes", "irqs",
};
#define SNIC_Q_STATS         ARRAY_SIZE(snic_q_stats)

/* ─── state ───────────────────────────────────────────────────────────── */

struct slash_nic_card;
struct slash_nic_port;
struct snic_q;

/* one TX frame: its own DMA-mapped buffer, request and one-entry SGL */
struct snic_tx_slot {
    struct qdma_request req;
    struct qdma_sw_sg sg;
    struct page *page;
    dma_addr_t dma;
    struct snic_q *q;
    unsigned int bql_bytes;             /* skb->len on the skb's last slot, else 0 */
};

/* one queue pair of a port: H2C and C2H on the same qid */
struct snic_q {
    struct slash_nic_port *pt;
    unsigned int idx;
    u32 qid;
    bool has_rx;                        /* a C2H queue (idx < port's RX queue count) */
    unsigned long qh_tx;                /* libqdma handles, QDMA_QUEUE_IDX_INVALID if none */
    unsigned long qh_rx;
    struct napi_struct napi;

    /* RX, NAPI */
    struct sk_buff_head rxq;            /* filled by snic_rx_packet() inside a service call */
    unsigned int rx_seen;               /* completions consumed since the last doorbell */
    bool rx_fault;                      /* the C2H queue reported an error: no more RX service */
    bool irq_on;                        /* C2H queue on MSI-X vector vec (ndo_open .. ndo_stop) */
    unsigned int vec;
    u64 irqs;                           /* interrupts that scheduled this queue (hard IRQ only) */

    /* TX */
    struct snic_tx_slot *tx;
    unsigned int tx_order;              /* slot buffer: PAGE_SIZE << tx_order */
    unsigned int tx_head;               /* written by xmit only */
    unsigned int tx_done;               /* written by fp_done only */
    unsigned long tx_done_bytes;        /* fp_done: BQL bytes of the completed slots */
    unsigned int bql_pkts;              /* NAPI: completions reported to BQL */
    unsigned long bql_bytes;
    struct qdma_request **pend;         /* xmit: built, not yet submitted */
    unsigned int npend;

    struct u64_stats_sync tx_syncp;     /* xmit */
    u64 tx_packets;
    u64 tx_bytes;
    u64 tx_dropped;
    u64 tso_skbs;
    u64 tso_segs;
    u64 tx_csum;
    struct u64_stats_sync rx_syncp;     /* NAPI */
    u64 rx_packets;
    u64 rx_bytes;
    u64 rx_dropped;
    u64 rx_length_errors;
    u64 rx_csum;
    u64 rx_frag;
    atomic64_t tx_errors;               /* fp_done with an error, failed submits */
};

struct slash_nic_port {
    struct slash_nic_card *card;
    unsigned int idx;
    struct net_device *ndev;
    void __iomem *dcmac;                /* DCMAC port 0 block */

    spinlock_t stats_lock;              /* the cached values below */
    u64 hw[SNIC_HW_STATS];
    u32 rx_drops;
    u32 rx_ovf;                         /* frames lost in the DCMAC RX buffer */
    bool rate_100g;
    bool pause_tx, pause_rx;            /* ethtool -A: send XOFF / honour received pause */

    /* datapath, between ndo_open and ndo_stop */
    unsigned int nq;                    /* queue pairs (TX queues) */
    unsigned int nrx;                   /* of which with a C2H queue */
    bool dp_up;                         /* xmit and wake allowed */
    bool rx_drain;                      /* ndo_stop: the RX callback drops */
    bool promisc;
    unsigned int mtu;                   /* ndev->mtu, for the other port's MAX_LEN */
    struct hrtimer timer;
    ktime_t period;
    unsigned int tick;                  /* timer ticks, for the C2H fallback check */
    unsigned int fb_ticks;              /* with interrupts: C2H checked every fb_ticks ticks */
    struct snic_q q[SNIC_MAXQ];
};

struct slash_nic_priv {
    struct slash_nic_port *port;
};

/* one MSI-X vector of PF1: the C2H queues with q->vec == idx */
struct snic_vec {
    struct slash_nic_card *card;
    unsigned int idx;
    bool requested;
    char name[32];
};

struct slash_nic_card {
    struct list_head node;
    int domain;
    unsigned int bus;
    unsigned int slot;
    int board;

    struct pci_dev *pf1;
    struct pci_dev *pf2;
    unsigned long qdma_handle;

    struct mutex lock;                  /* everything below */
    bool attached;
    bool healthy;                       /* RM reachable; read lock-free by netdev callbacks */
    bool attr;                          /* sysfs attribute created on pf2 */
    bool qids;                          /* qpair ids reserved in slash_qdma */
    unsigned int gen;                   /* attach count, for SCRATCH patterns */
    void __iomem *core;
    u32 version;
    u32 build;
    u32 features;                       /* FEATURES (0 before 0x00010004) */
    u32 last_cycles;
    char reason[128];                   /* why the last attach failed / detach happened */

    struct delayed_work watch;
    struct slash_nic_port port[SNIC_PORTS];

    unsigned int nvec;                  /* MSI-X vectors enabled on pf1 (0: polling only) */
    struct snic_vec vec[SNIC_MAXVEC];
};

static LIST_HEAD(snic_cards);
static DEFINE_MUTEX(snic_cards_lock);

/* ─── card registry ───────────────────────────────────────────────────── */

static bool snic_same_card(const struct slash_nic_card *c, const struct pci_dev *pdev)
{
    return c->domain == pci_domain_nr(pdev->bus) && c->bus == pdev->bus->number &&
           c->slot == PCI_SLOT(pdev->devfn);
}

static void snic_watch(struct work_struct *work);
static enum hrtimer_restart snic_timer_fn(struct hrtimer *t);

/* Find the card of @pdev, optionally creating it. Called with snic_cards_lock. */
static struct slash_nic_card *snic_card_get(struct pci_dev *pdev, bool create)
{
    struct slash_nic_card *c;
    unsigned int p, i;

    list_for_each_entry(c, &snic_cards, node)
        if (snic_same_card(c, pdev))
            return c;
    if (!create)
        return NULL;

    c = kzalloc(sizeof(*c), GFP_KERNEL);
    if (!c)
        return NULL;
    c->domain = pci_domain_nr(pdev->bus);
    c->bus = pdev->bus->number;
    c->slot = PCI_SLOT(pdev->devfn);
    c->board = -1;
    mutex_init(&c->lock);
    INIT_DELAYED_WORK(&c->watch, snic_watch);
    for (p = 0; p < SNIC_PORTS; p++) {
        struct slash_nic_port *pt = &c->port[p];

        pt->card = c;
        pt->idx = p;
        spin_lock_init(&pt->stats_lock);
        for (i = 0; i < SNIC_MAXQ; i++) {
            struct snic_q *q = &pt->q[i];

            q->pt = pt;
            q->idx = i;
            q->qh_tx = QDMA_QUEUE_IDX_INVALID;
            q->qh_rx = QDMA_QUEUE_IDX_INVALID;
            skb_queue_head_init(&q->rxq);
            u64_stats_init(&q->tx_syncp);
            u64_stats_init(&q->rx_syncp);
        }
#ifdef SLASH_HAVE_HRTIMER_SETUP
        hrtimer_setup(&pt->timer, snic_timer_fn, CLOCK_MONOTONIC, HRTIMER_MODE_REL);
#else
        hrtimer_init(&pt->timer, CLOCK_MONOTONIC, HRTIMER_MODE_REL);
        pt->timer.function = snic_timer_fn;
#endif
    }
    list_add_tail(&c->node, &snic_cards);
    return c;
}

/* Free @c once neither function is bound. Called with snic_cards_lock. */
static void snic_card_put(struct slash_nic_card *c)
{
    if (c->pf1 || c->pf2)
        return;
    /* detach already cancelled it; the watchdog only try-locks c->lock */
    cancel_delayed_work_sync(&c->watch);
    list_del(&c->node);
    mutex_destroy(&c->lock);
    kfree(c);
}

/* ─── register access ─────────────────────────────────────────────────── */

static inline u32 snic_rd(struct slash_nic_card *c, u32 off)
{
    return ioread32(c->core + off);
}

static inline void snic_wr(struct slash_nic_card *c, u32 off, u32 v)
{
    iowrite32(v, c->core + off);
}

static inline void snic_port_wr(struct slash_nic_port *pt, u32 off, u32 v)
{
    snic_wr(pt->card, SNIC_PORT(pt->idx) + off, v);
}

/* 64-bit counter, LO then HI: re-read when HI moved under us */
static u64 snic_rd64(void __iomem *base, u32 off)
{
    u32 hi, lo, hi2;

    hi = ioread32(base + off + 4);
    lo = ioread32(base + off);
    hi2 = ioread32(base + off + 4);
    if (hi2 != hi)
        lo = ioread32(base + off);
    return (u64)hi2 << 32 | lo;
}

/* ─── is the NIC RM loaded? ───────────────────────────────────────────── */

/*
 * Full identification (attach). Writes SCRATCH only after ID and VERSION
 * matched, and puts its old value back. Returns 0 or -ENODEV with the reason
 * in c->reason.
 */
static int snic_identify(struct slash_nic_card *c)
{
    u32 id, ver, build, saved, pat, cy0, cy1;
    int i;

    id = snic_rd(c, SNIC_ID);
    if (id == 0xFFFFFFFFu) {
        snprintf(c->reason, sizeof(c->reason),
                 "ID reads all ones: nothing answers at BAR2 + 0x%08x", SNIC_CORE_OFF);
        return -ENODEV;
    }
    if (id != SNIC_ID_NIC1) {
        snprintf(c->reason, sizeof(c->reason), "ID 0x%08x is not \"NIC1\" (0x%08x)", id,
                 SNIC_ID_NIC1);
        return -ENODEV;
    }
    ver = snic_rd(c, SNIC_VERSION);
    if (ver == 0xFFFFFFFFu || ver >> 16 != SNIC_VERSION_MAJOR || ver < SNIC_VERSION_MIN) {
        snprintf(c->reason, sizeof(c->reason),
                 "nic_core VERSION 0x%08x not supported (major %u, at least 0x%08x)", ver,
                 SNIC_VERSION_MAJOR, SNIC_VERSION_MIN);
        return -ENODEV;
    }
    build = snic_rd(c, SNIC_BUILD);

    saved = snic_rd(c, SNIC_SCRATCH);
    for (i = 0; i < 2; i++) {
        pat = i ? ~0xA5A55A5Au ^ (c->gen + 1) : 0xA5A55A5Au;
        snic_wr(c, SNIC_SCRATCH, pat);
        if (snic_rd(c, SNIC_SCRATCH) != pat) {
            snic_wr(c, SNIC_SCRATCH, saved);
            snprintf(c->reason, sizeof(c->reason),
                     "SCRATCH does not read back 0x%08x: not a live nic_core", pat);
            return -ENODEV;
        }
    }
    snic_wr(c, SNIC_SCRATCH, saved);

    cy0 = snic_rd(c, SNIC_CYCLES);
    udelay(20);
    cy1 = snic_rd(c, SNIC_CYCLES);
    if (cy0 == cy1 || cy1 == 0xFFFFFFFFu) {
        snprintf(c->reason, sizeof(c->reason),
                 "CYCLES does not advance (0x%08x, 0x%08x): the RM clock is stopped", cy0, cy1);
        return -ENODEV;
    }
    c->last_cycles = cy1;
    c->version = ver;
    c->build = build;
    c->features = 0;
    if (ver >= SNIC_VERSION_FEAT) {
        u32 f = snic_rd(c, SNIC_FEATURES);

        if (f != 0xFFFFFFFFu)
            c->features = f & (SNIC_FEAT_RSS | SNIC_FEAT_RXCSUM | SNIC_FEAT_JUMBO | SNIC_FEAT_PAUSE);
    }
    return 0;
}

/* Watchdog check: still nic_core, still clocked. No writes. */
static int snic_alive(struct slash_nic_card *c)
{
    u32 id = snic_rd(c, SNIC_ID);
    u32 cy = snic_rd(c, SNIC_CYCLES);

    if (id != SNIC_ID_NIC1) {
        snprintf(c->reason, sizeof(c->reason), "NIC RM gone: ID reads 0x%08x", id);
        return -ENODEV;
    }
    if (cy == c->last_cycles || cy == 0xFFFFFFFFu) {
        snprintf(c->reason, sizeof(c->reason), "NIC RM gone: CYCLES stuck at 0x%08x", cy);
        return -ENODEV;
    }
    c->last_cycles = cy;
    return 0;
}

/* ─── link and counters (watchdog context) ────────────────────────────── */

static bool snic_bad_read(u32 v)
{
    return v == 0xFFFFFFFFu || v == SNIC_RD_BAD;
}

static void snic_port_poll(struct slash_nic_port *pt)
{
    struct slash_nic_card *c = pt->card;
    void __iomem *pbase = c->core + SNIC_PORT(pt->idx);
    u32 rx = ioread32(pt->dcmac + SNIC_D_RX_PHY_RT);
    u32 tx = ioread32(pt->dcmac + SNIC_D_TX_MAC_RT);
    u32 st = ioread32(pbase + SNIC_P_PHY_STATUS);
    bool up = (rx & BIT(0)) && (rx & BIT(2)) && !(tx & BIT(0));
    u64 hw[SNIC_HW_STATS];
    u32 drops = ioread32(pbase + SNIC_P_RX_DROPS);
    u32 ovf = (c->features & SNIC_FEAT_PAUSE) ? ioread32(pbase + SNIC_P_RX_OVF) : drops >> 12 & 0xF;
    unsigned int i;

    /* the DCMAC answers 0x0bad0bad while nic_raw.py reconfigures it: no sample */
    if (snic_bad_read(rx) || snic_bad_read(tx) || snic_bad_read(st))
        return;

    for (i = 0; i < SNIC_HW_STATS; i++)
        hw[i] = snic_rd64(pbase, snic_hw_stats[i].off);

    spin_lock_bh(&pt->stats_lock);
    memcpy(pt->hw, hw, sizeof(hw));
    pt->rx_drops = drops;
    pt->rx_ovf = ovf;
    pt->rate_100g = !!(st & SNIC_PHY_RATE_100G);
    spin_unlock_bh(&pt->stats_lock);

    if (up && !netif_carrier_ok(pt->ndev)) {
        netif_carrier_on(pt->ndev);
        netdev_info(pt->ndev, "link up, %s\n", (st & SNIC_PHY_RATE_100G) ? "100G" : "200G");
    } else if (!up && netif_carrier_ok(pt->ndev)) {
        netif_carrier_off(pt->ndev);
        netdev_info(pt->ndev, "link down (rx phy 0x%03x, tx mac 0x%02x)\n", rx, tx);
    }
}

/* ─── attach / detach ─────────────────────────────────────────────────── */

static void snic_unmap(struct slash_nic_card *c)
{
    unsigned int p;

    for (p = 0; p < SNIC_PORTS; p++) {
        if (c->port[p].dcmac)
            pci_iounmap(c->pf2, c->port[p].dcmac);
        c->port[p].dcmac = NULL;
    }
    if (c->core)
        pci_iounmap(c->pf2, c->core);
    c->core = NULL;
}

/* No frame in or out of either port (RM reachable, c->core mapped). */
static void snic_ports_quiet(struct slash_nic_card *c)
{
    unsigned int p;

    for (p = 0; p < SNIC_PORTS; p++)
        snic_wr(c, SNIC_PORT(p) + SNIC_P_PCTRL, 0);
}

/*
 * Put nic_core's wait_pld_pkt_id counter in step with the CPM's payload
 * packet counter (ports quiet, no C2H traffic). Each completion names its
 * payload by this id. An RM reload resets nic_core's counter to 1 and leaves
 * the CPM's; a warm reboot resets the CPM's and leaves the RM's. Out of step,
 * a completion naming a past id takes a stale payload (fatal C2H length
 * mismatch, data parity, RAM double bit: hardware 2026-12-01/02), and one
 * naming a future id waits forever.
 */
static void snic_pkt_id_sync(struct slash_nic_card *c)
{
    u32 cpm = 0, have, want;
    int err;

    udelay(10);                     /* a C2H packet already started finishes */
    err = qdma_device_read_config_register(c->qdma_handle, SNIC_QDMA_PLD_PKT_ID, &cpm);
    if (err || cpm == 0xFFFFFFFFu) {
        dev_warn(&c->pf2->dev, "slash: nic: QDMA C2H_PLD_PKT_ID not readable (%d, 0x%08x); "
                 "nic_core PKT_ID left at %u\n", err, cpm, snic_rd(c, SNIC_PKT_ID) & 0xFFFFu);
        return;
    }
    want = ((cpm & 0xFFFFu) + 1u) & 0xFFFFu;
    have = snic_rd(c, SNIC_PKT_ID) & 0xFFFFu;
    if (have == want)
        return;
    snic_wr(c, SNIC_PKT_ID, want);
    dev_info(&c->pf2->dev, "slash: nic: C2H packet id: nic_core %u, QDMA last %u: set to %u (now %u)\n",
             have, cpm & 0xFFFFu, want, snic_rd(c, SNIC_PKT_ID) & 0xFFFFu);
}

/* MSI-X vector of PF1: schedule the NAPI context of each C2H queue on it */
static irqreturn_t snic_irq(int irq, void *data)
{
    struct snic_vec *sv = data;
    struct slash_nic_card *c = sv->card;
    unsigned int p, i;

    for (p = 0; p < SNIC_PORTS; p++) {
        struct slash_nic_port *pt = &c->port[p];

        for (i = 0; i < pt->nrx; i++) {
            struct snic_q *q = &pt->q[i];

            if (READ_ONCE(q->irq_on) && q->vec == sv->idx) {
                WRITE_ONCE(q->irqs, q->irqs + 1);
                napi_schedule(&q->napi);
            }
        }
    }
    return IRQ_HANDLED;
}

/* Free the vectors of snic_irq_setup(). Called with c->lock held, no queue on them. */
static void snic_irq_free(struct slash_nic_card *c)
{
    unsigned int v;
    bool any = false;

    for (v = 0; v < SNIC_MAXVEC; v++) {
        struct snic_vec *sv = &c->vec[v];

        if (!sv->requested)
            continue;
        free_irq(pci_irq_vector(c->pf1, v), sv);
        sv->requested = false;
        any = true;
    }
    if (any || c->nvec)
        pci_free_irq_vectors(c->pf1);
    c->nvec = 0;
}

/*
 * Up to one MSI-X vector of PF1 per RX queue (libqdma leaves MSI-X alone in
 * POLL_MODE), the queues spread over them round-robin. Called with c->lock
 * held, after the ports' RX queue counts are set and before any queue is
 * added. Without vectors the card polls only.
 */
static void snic_irq_setup(struct slash_nic_card *c)
{
    unsigned int p, i, v, g = 0, want = 0;
    int n, err = 0;

    c->nvec = 0;
    if (!READ_ONCE(nic_irq))
        return;
    for (p = 0; p < SNIC_PORTS; p++)
        want += c->port[p].nrx;
    want = min(want, SNIC_MAXVEC);
    n = pci_alloc_irq_vectors(c->pf1, 1, want, PCI_IRQ_MSIX);
    if (n < 0) {
        dev_warn(&c->pf2->dev, "slash: nic: no MSI-X vectors on %s (%d): polling only\n",
                 pci_name(c->pf1), n);
        return;
    }
    for (v = 0; v < (unsigned int)n; v++) {
        struct snic_vec *sv = &c->vec[v];

        sv->card = c;
        sv->idx = v;
        snprintf(sv->name, sizeof(sv->name), "slash_nic-%s-%u", pci_name(c->pf1), v);
        err = request_irq(pci_irq_vector(c->pf1, v), snic_irq, 0, sv->name, sv);
        if (err)
            break;
        sv->requested = true;
    }
    if (err) {
        dev_warn(&c->pf2->dev, "slash: nic: MSI-X vector %u of %s: request_irq %d: polling only\n",
                 v, pci_name(c->pf1), err);
        c->nvec = n;
        snic_irq_free(c);
        return;
    }
    c->nvec = n;
    for (p = 0; p < SNIC_PORTS; p++)
        for (i = 0; i < c->port[p].nrx; i++)
            c->port[p].q[i].vec = g++ % c->nvec;
    dev_info(&c->pf2->dev, "slash: nic: %u MSI-X vectors on %s for %u RX queues\n", c->nvec,
             pci_name(c->pf1), g);
}

static void snic_free_netdevs(struct slash_nic_card *c)
{
    unsigned int p, i;

    for (p = 0; p < SNIC_PORTS; p++) {
        struct slash_nic_port *pt = &c->port[p];
        struct net_device *ndev = pt->ndev;

        if (!ndev)
            continue;
        if (ndev->reg_state == NETREG_REGISTERED)
            unregister_netdev(ndev);    /* runs ndo_stop if it is up */
        for (i = 0; i < pt->nq; i++)
            netif_napi_del(&pt->q[i].napi);
        free_netdev(ndev);
        pt->ndev = NULL;
    }
}

/*
 * Tear down the netdevs and the BAR mappings. Called with c->lock held.
 * @from_watch: called by the watchdog itself, which must not cancel itself
 * (and which found the RM gone: c->healthy is already false).
 */
static void snic_detach_locked(struct slash_nic_card *c, bool from_watch, const char *why)
{
    unsigned int p;

    if (!c->attached)
        return;
    c->attached = false;
    if (!from_watch)
        cancel_delayed_work_sync(&c->watch);

    for (p = 0; p < SNIC_PORTS; p++)
        if (c->port[p].ndev)
            netif_carrier_off(c->port[p].ndev);
    /* no interrupt may schedule a NAPI context once the netdevs go */
    snic_irq_free(c);
    /* ndo_stop of an up port clears its PCTRL while the RM is still reachable */
    snic_free_netdevs(c);
    if (READ_ONCE(c->healthy))
        snic_ports_quiet(c);
    WRITE_ONCE(c->healthy, false);
    if (c->qids)
        slash_qdma_release_qids(c->pf1, SNIC_QID_BASE, SNIC_QIDS);
    c->qids = false;
    snic_unmap(c);
    if (why)
        strscpy(c->reason, why, sizeof(c->reason));
    dev_info(&c->pf2->dev, "slash: nic: detached (%s)\n", c->reason);
}

static void snic_watch(struct work_struct *work)
{
    struct slash_nic_card *c = container_of(to_delayed_work(work), struct slash_nic_card, watch);
    unsigned int p;

    /* detach holds the lock while it cancels us: never block on it */
    if (!mutex_trylock(&c->lock)) {
        schedule_delayed_work(&c->watch, HZ / 10);
        return;
    }
    if (!c->attached)
        goto out;

    if (snic_alive(c)) {
        /* stop using the RM at once, then take the ports down */
        WRITE_ONCE(c->healthy, false);
        for (p = 0; p < SNIC_PORTS; p++) {
            if (c->port[p].ndev) {
                netif_device_detach(c->port[p].ndev);
                netif_carrier_off(c->port[p].ndev);
            }
        }
        dev_err(&c->pf2->dev, "slash: nic: %s; detaching\n", c->reason);
        snic_detach_locked(c, true, NULL);
        goto out;
    }

    for (p = 0; p < SNIC_PORTS; p++)
        snic_port_poll(&c->port[p]);
    schedule_delayed_work(&c->watch, SNIC_WATCH_PERIOD);
out:
    mutex_unlock(&c->lock);
}

static const struct net_device_ops snic_netdev_ops;
static const struct ethtool_ops snic_ethtool_ops;
static int snic_poll(struct napi_struct *napi, int budget);

static struct net_device *snic_netdev_create(struct slash_nic_port *pt)
{
    struct slash_nic_card *c = pt->card;
    struct slash_nic_priv *priv;
    struct net_device *ndev;
    char name[IFNAMSIZ];
    u8 mac[ETH_ALEN] = { 0x02, 0x0a, 0x35, 0x00, 0x00, 0x00 };
    netdev_features_t tx = NETIF_F_SG | NETIF_F_HW_CSUM | NETIF_F_TSO | NETIF_F_TSO6;
    unsigned int i;

    snprintf(name, sizeof(name), "sn%dp%u", c->board, pt->idx);
    ndev = alloc_netdev_mqs(sizeof(*priv), name, NET_NAME_PREDICTABLE, ether_setup, pt->nq,
                            pt->nq);
    if (!ndev)
        return NULL;
    priv = netdev_priv(ndev);
    priv->port = pt;
    if (netif_set_real_num_rx_queues(ndev, pt->nrx)) {
        free_netdev(ndev);
        return NULL;
    }

    SET_NETDEV_DEV(ndev, &c->pf1->dev);
    ndev->netdev_ops = &snic_netdev_ops;
    ndev->ethtool_ops = &snic_ethtool_ops;
    ndev->dev_port = pt->idx;
    ndev->min_mtu = ETH_MIN_MTU;
    ndev->max_mtu = (c->features & SNIC_FEAT_JUMBO) ? SNIC_MTU_JUMBO : SNIC_MTU_MAX;
    ndev->mtu = ETH_DATA_LEN;
    ndev->priv_flags |= IFF_LIVE_ADDR_CHANGE;
    /* checksum and TSO are done by the driver while it copies into the H2C buffer */
    ndev->hw_features = tx;
    if (c->features & SNIC_FEAT_RXCSUM)
        ndev->hw_features |= NETIF_F_RXCSUM;
    if (c->features & SNIC_FEAT_RSS)
        ndev->hw_features |= NETIF_F_RXHASH;
    ndev->features = ndev->hw_features;
    ndev->vlan_features = tx;
#ifdef SLASH_HAVE_TSO_MAX_SEGS
    netif_set_tso_max_segs(ndev, SNIC_TX_MAX_SEGS);
#else
    ndev->gso_max_segs = SNIC_TX_MAX_SEGS;
#endif
    /* 02:0a:35:<card>:00:<port>: locally administered, stable across reloads */
    mac[3] = (u8)c->board;
    mac[5] = (u8)pt->idx;
#ifdef SLASH_HAVE_ETH_HW_ADDR_SET
    eth_hw_addr_set(ndev, mac);
#else
    memcpy(ndev->dev_addr, mac, ETH_ALEN);
#endif
    netif_carrier_off(ndev);
    for (i = 0; i < pt->nq; i++) {
#ifdef SLASH_HAVE_NAPI_ADD_NO_WEIGHT
        netif_napi_add(ndev, &pt->q[i].napi, snic_poll);
#else
        netif_napi_add(ndev, &pt->q[i].napi, snic_poll, NAPI_POLL_WEIGHT);
#endif
    }
    return ndev;
}

/* Called with c->lock held. */
static int snic_attach_locked(struct slash_nic_card *c)
{
    unsigned int p, i, nq;
    int err;

    if (c->attached)
        return 0;
    if (!c->pf1 || !c->pf2) {
        snprintf(c->reason, sizeof(c->reason), "PF%d not bound to slash", c->pf1 ? 2 : 1);
        return -ENODEV;
    }
    if (pci_resource_len(c->pf2, SNIC_BAR) < SNIC_BAR_MIN_LEN) {
        snprintf(c->reason, sizeof(c->reason), "PF2 BAR2 is 0x%llx bytes, too small for nic_core",
                 (unsigned long long)pci_resource_len(c->pf2, SNIC_BAR));
        return -ENODEV;
    }

    c->core = pci_iomap_range(c->pf2, SNIC_BAR, SNIC_CORE_OFF, SNIC_CORE_LEN);
    if (!c->core) {
        snprintf(c->reason, sizeof(c->reason), "cannot map BAR2 + 0x%08x", SNIC_CORE_OFF);
        return -ENOMEM;
    }
    err = snic_identify(c);
    if (err)
        goto err_unmap;

    nq = clamp_val(READ_ONCE(nic_queues), 1u, SNIC_MAXQ);
    nq = rounddown_pow_of_two(nq);
    for (p = 0; p < SNIC_PORTS; p++) {
        struct slash_nic_port *pt = &c->port[p];

        pt->dcmac = pci_iomap_range(c->pf2, SNIC_BAR, snic_dcmac_off[p] + SNIC_DCMAC_BLK,
                                    SNIC_DCMAC_BLK_LEN);
        if (!pt->dcmac) {
            snprintf(c->reason, sizeof(c->reason), "cannot map DCMAC%u registers", p);
            err = -ENOMEM;
            goto err_unmap;
        }
        memset(pt->hw, 0, sizeof(pt->hw));
        pt->promisc = false;
        pt->pause_tx = pt->pause_rx = READ_ONCE(nic_pause);
        pt->rx_ovf = 0;
        pt->mtu = ETH_DATA_LEN;
        pt->nq = nq;
        /* without the RM's hash every frame of the port goes to RX_QID */
        pt->nrx = (c->features & SNIC_FEAT_RSS) ? nq : 1;
        for (i = 0; i < SNIC_MAXQ; i++) {
            struct snic_q *q = &pt->q[i];

            q->qid = SNIC_QID_PORT(p) + i;
            q->has_rx = i < pt->nrx;
            q->tx_packets = q->tx_bytes = q->tx_dropped = 0;
            q->tso_skbs = q->tso_segs = q->tx_csum = 0;
            q->rx_packets = q->rx_bytes = q->rx_dropped = q->rx_length_errors = 0;
            q->rx_csum = q->rx_frag = 0;
            q->irqs = 0;
            q->irq_on = false;
            atomic64_set(&q->tx_errors, 0);
            q->rx_fault = false;
        }
    }

    err = slash_qdma_reserve_qids(c->pf1, SNIC_QID_BASE, SNIC_QIDS);
    if (err) {
        snprintf(c->reason, sizeof(c->reason), "QDMA queue ids %u..%u %s (%d)", SNIC_QID_BASE,
                 SNIC_QID_BASE + SNIC_QIDS - 1,
                 err == -EBUSY ? "in use by user queue pairs" : "not available", err);
        goto err_unmap;
    }
    c->qids = true;
    /* the ports stay quiet until their netdev is up (nic_raw.py leaves rx_en, tx_en set) */
    snic_ports_quiet(c);
    snic_pkt_id_sync(c);

    for (p = 0; p < SNIC_PORTS; p++) {
        c->port[p].ndev = snic_netdev_create(&c->port[p]);
        if (!c->port[p].ndev) {
            snprintf(c->reason, sizeof(c->reason), "netdev allocation failed");
            err = -ENOMEM;
            goto err_netdevs;
        }
    }
    snic_irq_setup(c);
    WRITE_ONCE(c->healthy, true);
    for (p = 0; p < SNIC_PORTS; p++) {
        err = register_netdev(c->port[p].ndev);
        if (err) {
            snprintf(c->reason, sizeof(c->reason), "register_netdev %s failed: %d",
                     c->port[p].ndev->name, err);
            goto err_netdevs;
        }
        if (nic_threaded) {
            int terr;

            rtnl_lock();
#if defined(SLASH_HAVE_NAPI_THREADED_ENUM)
            terr = dev_set_threaded(c->port[p].ndev, NETDEV_NAPI_THREADED_ENABLED);
#elif defined(SLASH_HAVE_DEV_SET_THREADED)
            terr = dev_set_threaded(c->port[p].ndev, true);
#else
            terr = -EOPNOTSUPP;
#endif
            rtnl_unlock();
            if (terr)
                netdev_warn(c->port[p].ndev, "threaded NAPI not available (%d)\n", terr);
        }
    }

    c->attached = true;
    c->gen++;
    c->reason[0] = '\0';
    schedule_delayed_work(&c->watch, 0);
    dev_info(&c->pf2->dev,
             "slash: nic: attached: nic_core version 0x%08x build %u features 0x%x, %s %s, "
             "%u queues (%u RX)\n",
             c->version, c->build, c->features, c->port[0].ndev->name, c->port[1].ndev->name, nq,
             c->port[0].nrx);
    return 0;

err_netdevs:
    snic_irq_free(c);
    snic_free_netdevs(c);
    WRITE_ONCE(c->healthy, false);
    slash_qdma_release_qids(c->pf1, SNIC_QID_BASE, SNIC_QIDS);
    c->qids = false;
err_unmap:
    snic_unmap(c);
    dev_err(&c->pf2->dev, "slash: nic: attach refused: %s\n", c->reason);
    return err;
}

/* ─── datapath ────────────────────────────────────────────────────────── */

static struct slash_nic_port *snic_port(struct net_device *ndev)
{
    return ((struct slash_nic_priv *)netdev_priv(ndev))->port;
}

static struct device *snic_dma_dev(struct slash_nic_port *pt)
{
    return &pt->card->pf1->dev;
}

static void snic_tx_ring_free(struct snic_q *q)
{
    struct device *dev = snic_dma_dev(q->pt);
    unsigned int i;

    kfree(q->pend);
    q->pend = NULL;
    if (!q->tx)
        return;
    for (i = 0; i < SNIC_TX_SLOTS; i++) {
        struct snic_tx_slot *s = &q->tx[i];

        if (!s->page)
            continue;
        if (s->dma)
            dma_unmap_page(dev, s->dma, PAGE_SIZE << q->tx_order, DMA_TO_DEVICE);
        __free_pages(s->page, q->tx_order);
    }
    kfree(q->tx);
    q->tx = NULL;
}

/* @order: each slot's buffer is PAGE_SIZE << order, one frame of up to that length */
static int snic_tx_ring_alloc(struct snic_q *q, unsigned int order)
{
    struct device *dev = snic_dma_dev(q->pt);
    int node = dev_to_node(dev);
    gfp_t gfp = GFP_KERNEL | (order ? __GFP_COMP : 0);
    unsigned int i;

    BUILD_BUG_ON(PAGE_SIZE < SNIC_BUF_LEN);
    BUILD_BUG_ON(SNIC_TX_SLOTS & (SNIC_TX_SLOTS - 1));
    BUILD_BUG_ON(SNIC_TX_SLOTS < 2 * SNIC_TX_WAKE);

    q->tx_order = order;
    q->npend = 0;
    q->pend = kcalloc_node(SNIC_TX_SLOTS, sizeof(*q->pend), GFP_KERNEL, node);
    q->tx = kcalloc_node(SNIC_TX_SLOTS, sizeof(*q->tx), GFP_KERNEL, node);
    if (!q->pend || !q->tx)
        goto err;
    for (i = 0; i < SNIC_TX_SLOTS; i++) {
        struct snic_tx_slot *s = &q->tx[i];
        dma_addr_t dma;

        s->q = q;
        s->page = alloc_pages_node(node, gfp, order);
        if (!s->page)
            goto err;
        dma = dma_map_page(dev, s->page, 0, PAGE_SIZE << order, DMA_TO_DEVICE);
        if (dma_mapping_error(dev, dma))
            goto err;
        s->dma = dma;
    }
    return 0;
err:
    snic_tx_ring_free(q);
    return -ENOMEM;
}

static unsigned int snic_tx_inflight(struct snic_q *q)
{
    return READ_ONCE(q->tx_head) - smp_load_acquire(&q->tx_done);
}

static unsigned int snic_tx_free(struct snic_q *q)
{
    return SNIC_TX_SLOTS - snic_tx_inflight(q);
}

/*
 * libqdma fp_done: under the H2C queue's lock, inside a submit (xmit), the
 * NAPI poll's service call or queue stop. Completions come in order.
 */
static int snic_tx_done(struct qdma_request *req, unsigned int bytes_done, int err)
{
    struct snic_tx_slot *s = container_of(req, struct snic_tx_slot, req);
    struct snic_q *q = s->q;

    if (unlikely(err))
        atomic64_inc(&q->tx_errors);
    WRITE_ONCE(q->tx_done_bytes, q->tx_done_bytes + s->bql_bytes);
    smp_store_release(&q->tx_done, q->tx_done + 1);
    return 0;
}

/* Submit the frames built since the last flush: one PIDX doorbell. xmit context. */
static void snic_tx_flush(struct snic_q *q)
{
    ssize_t rv;

    if (!q->npend)
        return;
    rv = qdma_batch_request_submit(q->pt->card->qdma_handle, q->qh_tx, q->npend, q->pend);
    if (unlikely(rv < 0)) {
        /* none queued (queue not online): no fp_done for them; give the slots back */
        WRITE_ONCE(q->tx_head, q->tx_head - q->npend);
        atomic64_add(q->npend, &q->tx_errors);
        net_err_ratelimited("%s: H2C queue %u submit failed: %zd\n", q->pt->ndev->name,
                            q->qid, rv);
    }
    q->npend = 0;
}

/* The next free slot (the caller checked there is one). */
static struct snic_tx_slot *snic_tx_slot(struct snic_q *q)
{
    return &q->tx[q->tx_head & (SNIC_TX_SLOTS - 1)];
}

/* Queue the next slot holding a frame of @len bytes (padded to 60 B here). */
static void snic_tx_post(struct snic_q *q, struct snic_tx_slot *s, unsigned int len)
{
    if (len < SNIC_FRAME_MIN) {
        memset(page_address(s->page) + len, 0, SNIC_FRAME_MIN - len);
        len = SNIC_FRAME_MIN;
    }
    dma_sync_single_for_device(snic_dma_dev(q->pt), s->dma, len, DMA_TO_DEVICE);

    s->sg.next = NULL;
    s->sg.pg = s->page;
    s->sg.offset = 0;
    s->sg.len = len;
    s->sg.dma_addr = s->dma;
    memset(&s->req, 0, sizeof(s->req));
    s->req.sgl = &s->sg;
    s->req.sgcnt = 1;
    s->req.count = len;
    s->req.ep_addr = len;               /* ST H2C: the descriptor size (one descriptor) */
    s->req.write = 1;
    s->req.dma_mapped = 1;
    s->req.h2c_eot = 1;
    s->req.fp_done = snic_tx_done;
    s->bql_bytes = 0;

    q->pend[q->npend++] = &s->req;
    /* before the submit: fp_done may run inside it */
    WRITE_ONCE(q->tx_head, q->tx_head + 1);
}

/* One frame (not GSO), its L4 checksum filled in if the stack asked. Returns the slot. */
static struct snic_tx_slot *snic_tx_frame(struct snic_q *q, struct sk_buff *skb)
{
    struct snic_tx_slot *s = snic_tx_slot(q);
    unsigned int len = skb->len;
    u8 *va = page_address(s->page);

    if (unlikely(!len || len > (PAGE_SIZE << q->tx_order)))
        return NULL;
    if (skb->ip_summed == CHECKSUM_PARTIAL) {
        unsigned int start = skb_checksum_start_offset(skb);
        unsigned int off = start + skb->csum_offset;
        __wsum csum;

        if (unlikely(start >= len || off + sizeof(__sum16) > len))
            return NULL;
        if (unlikely(skb_copy_bits(skb, 0, va, start)))
            return NULL;
        csum = snic_copy_and_csum(skb, start, va + start, len - start);
        *(__sum16 *)(va + off) = csum_fold(csum) ?: CSUM_MANGLED_0;
        u64_stats_update_begin(&q->tx_syncp);
        q->tx_csum++;
        u64_stats_update_end(&q->tx_syncp);
    } else if (unlikely(skb_copy_bits(skb, 0, va, len))) {
        return NULL;
    }
    snic_tx_post(q, s, len);
    return s;
}

/*
 * TSO: cut a TCP super-frame into @nseg segments of gso_size payload, one slot
 * each, as tcp_gso_segment() would: IPv4 total length, id (unless fixed id)
 * and header checksum, IPv6 payload length, TCP sequence, CWR only on the
 * first segment, FIN/PSH/RST only on the last, the TCP checksum over the
 * header, the payload (fused with its copy) and the pseudo header.
 * Returns the last slot, or NULL with nothing queued.
 */
static struct snic_tx_slot *snic_tx_tso(struct snic_q *q, struct sk_buff *skb, unsigned int hlen,
                                        unsigned int nseg)
{
    unsigned int nh = skb_network_offset(skb), th_off = skb_transport_offset(skb);
    unsigned int thlen = hlen - th_off, mss = skb_shinfo(skb)->gso_size;
    unsigned int payload = skb->len - hlen, off = 0, i, head0 = q->tx_head, npend0 = q->npend;
    bool v4 = skb_shinfo(skb)->gso_type & SKB_GSO_TCPV4;
    bool fixedid = skb_shinfo(skb)->gso_type & SKB_GSO_TCP_FIXEDID;
    struct snic_tx_slot *s = NULL;
    u16 id0 = 0;
    u32 seq0 = 0;

    for (i = 0; i < nseg; i++, off += mss) {
        unsigned int seglen = min(mss, payload - off), flen = hlen + seglen;
        struct tcphdr *th;
        __wsum csum;
        u8 *va;

        s = snic_tx_slot(q);
        va = page_address(s->page);
        if (unlikely(skb_copy_bits(skb, 0, va, hlen)))
            goto undo;
        th = (struct tcphdr *)(va + th_off);
        if (i == 0) {
            seq0 = ntohl(th->seq);
            if (v4)
                id0 = ntohs(((struct iphdr *)(va + nh))->id);
        }
        th->seq = htonl(seq0 + off);
        if (i)
            th->cwr = 0;
        if (i < nseg - 1) {
            th->fin = 0;
            th->psh = 0;
            th->rst = 0;
        }
        th->check = 0;
        csum = snic_copy_and_csum(skb, hlen + off, va + hlen, seglen);
        csum = csum_partial(th, thlen, csum);
        if (v4) {
            struct iphdr *iph = (struct iphdr *)(va + nh);

            iph->tot_len = htons(flen - nh);
            if (!fixedid)
                iph->id = htons((u16)(id0 + i));
            ip_send_check(iph);
            th->check = csum_tcpudp_magic(iph->saddr, iph->daddr, thlen + seglen, IPPROTO_TCP,
                                          csum);
        } else {
            struct ipv6hdr *ip6h = (struct ipv6hdr *)(va + nh);

            ip6h->payload_len = htons(flen - nh - sizeof(*ip6h));
            th->check = csum_ipv6_magic(&ip6h->saddr, &ip6h->daddr, thlen + seglen,
                                        IPPROTO_TCP, csum);
        }
        snic_tx_post(q, s, flen);
    }
    u64_stats_update_begin(&q->tx_syncp);
    q->tso_skbs++;
    q->tso_segs += nseg;
    u64_stats_update_end(&q->tx_syncp);
    return s;
undo:
    /* the slots of this skb were built, not submitted */
    WRITE_ONCE(q->tx_head, head0);
    q->npend = npend0;
    return NULL;
}

static netdev_tx_t snic_start_xmit(struct sk_buff *skb, struct net_device *ndev)
{
    struct slash_nic_port *pt = snic_port(ndev);
    unsigned int qi = skb_get_queue_mapping(skb), need = 1, hlen = 0, bytes = skb->len;
    struct snic_tx_slot *s;
    struct netdev_queue *txq;
    struct snic_q *q;
    bool kick;

    if (unlikely(qi >= pt->nq))
        qi = 0;
    q = &pt->q[qi];
    txq = netdev_get_tx_queue(ndev, qi);
    if (unlikely(!READ_ONCE(pt->dp_up)))
        goto drop;

    if (skb_is_gso(skb)) {
        unsigned int t = skb_shinfo(skb)->gso_type, mss = skb_shinfo(skb)->gso_size;

        if (unlikely(!(t & (SKB_GSO_TCPV4 | SKB_GSO_TCPV6)) ||
                     (t & ~(SKB_GSO_TCPV4 | SKB_GSO_TCPV6 | SKB_GSO_TCP_ECN |
                            SKB_GSO_TCP_FIXEDID | SKB_GSO_DODGY)) ||
                     skb_headlen(skb) < skb_transport_offset(skb) + sizeof(struct tcphdr)))
            goto drop;
        hlen = skb_transport_offset(skb) + tcp_hdrlen(skb);
        if (unlikely(!mss || skb->len <= hlen || hlen + mss > (PAGE_SIZE << q->tx_order)))
            goto drop;
        need = DIV_ROUND_UP(skb->len - hlen, mss);
        if (unlikely(need > SNIC_TX_MAX_SEGS))
            goto drop;
    }

    if (unlikely(snic_tx_free(q) < need)) {
        netif_tx_stop_queue(txq);
        smp_mb();
        if (snic_tx_free(q) < need) {
            snic_tx_flush(q);           /* what is built must go, or nothing completes */
            return NETDEV_TX_BUSY;
        }
        netif_tx_start_queue(txq);
    }

    s = hlen ? snic_tx_tso(q, skb, hlen, need) : snic_tx_frame(q, skb);
    if (unlikely(!s))
        goto drop;
    s->bql_bytes = bytes;               /* BQL: the skb completes with its last slot */

    u64_stats_update_begin(&q->tx_syncp);
    q->tx_packets += need;
    q->tx_bytes += hlen ? (u64)bytes + (u64)(need - 1) * hlen : bytes;
    u64_stats_update_end(&q->tx_syncp);
    kick = __netdev_tx_sent_queue(txq, bytes, netdev_xmit_more());
    dev_consume_skb_any(skb);

    if (unlikely(snic_tx_free(q) < SNIC_TX_STOP)) {
        netif_tx_stop_queue(txq);
        smp_mb();
        if (snic_tx_free(q) >= SNIC_TX_STOP)
            netif_tx_start_queue(txq);
        kick = true;
    }
    if (kick)
        snic_tx_flush(q);
    return NETDEV_TX_OK;

drop:
    u64_stats_update_begin(&q->tx_syncp);
    q->tx_dropped++;
    u64_stats_update_end(&q->tx_syncp);
    dev_kfree_skb_any(skb);
    if (q->npend && !netdev_xmit_more())
        snic_tx_flush(q);
    return NETDEV_TX_OK;
}

/*
 * NAPI: reap the H2C completions (fp_done runs inside the service call),
 * report them to BQL, wake the queue.
 */
static void snic_tx_reap(struct snic_q *q)
{
    struct slash_nic_port *pt = q->pt;
    struct netdev_queue *txq = netdev_get_tx_queue(pt->ndev, q->idx);
    unsigned int done;
    unsigned long bytes;

    if (READ_ONCE(q->tx_head) != smp_load_acquire(&q->tx_done))
        qdma_queue_service(pt->card->qdma_handle, q->qh_tx, 0, false);
    done = smp_load_acquire(&q->tx_done);
    if (done == q->bql_pkts)
        return;
    bytes = READ_ONCE(q->tx_done_bytes);
    netdev_tx_completed_queue(txq, done - q->bql_pkts, bytes - q->bql_bytes);
    q->bql_pkts = done;
    q->bql_bytes = bytes;
    smp_mb();
    if (unlikely(netif_tx_queue_stopped(txq)) && READ_ONCE(pt->dp_up) &&
        snic_tx_free(q) >= SNIC_TX_WAKE)
        netif_tx_wake_queue(txq);
}

/*
 * Give back the frame's buffers. libqdma takes one page reference per C2H
 * buffer it posts; with fp_descq_c2h_packet it does not drop it when the buffer
 * is consumed (flq_refill_pages), the callback owns it: without this put every
 * received frame leaked its page.
 */
static void snic_rx_put(struct qdma_sw_sg *sgl, unsigned int sgcnt)
{
    unsigned int i;

    for (i = 0; i < sgcnt && sgl; i++, sgl = sgl->next)
        put_page(sgl->pg);
}

static void snic_rx_count_err(struct snic_q *q, bool length)
{
    u64_stats_update_begin(&q->rx_syncp);
    if (length)
        q->rx_length_errors++;
    else
        q->rx_dropped++;
    u64_stats_update_end(&q->rx_syncp);
}

/* Frame of @len bytes in the buffers @sgl: copied whole, every page put. */
static struct sk_buff *snic_rx_copy(struct snic_q *q, unsigned int len, unsigned int sgcnt,
                                    struct qdma_sw_sg *sgl)
{
    struct device *dev = snic_dma_dev(q->pt);
    struct qdma_sw_sg *sg;
    struct sk_buff *skb;
    unsigned int left = len, i;

    skb = napi_alloc_skb(&q->napi, len);
    if (unlikely(!skb)) {
        snic_rx_count_err(q, false);
        goto put;
    }
    /* stop at sgcnt: the last entry's next is not NULL */
    for (i = 0, sg = sgl; i < sgcnt && left; i++, sg = sg->next) {
        unsigned int n = min(left, sg->len);

        dma_sync_single_for_cpu(dev, sg->dma_addr, n, DMA_FROM_DEVICE);
        skb_put_data(skb, page_address(sg->pg) + sg->offset, n);
        left -= n;
    }
    if (unlikely(left)) {
        dev_kfree_skb_any(skb);
        skb = NULL;
        snic_rx_count_err(q, true);
    }
put:
    snic_rx_put(sgl, sgcnt);
    return skb;
}

/*
 * Frame of @len bytes in the buffers @sgl, longer than the copybreak: the
 * headers are copied into the skb, the buffers' pages become its frags (their
 * references go to the skb), unused buffers are put.
 */
static struct sk_buff *snic_rx_frags(struct snic_q *q, unsigned int len, unsigned int sgcnt,
                                     struct qdma_sw_sg *sgl)
{
    struct net_device *ndev = q->pt->ndev;
    struct device *dev = snic_dma_dev(q->pt);
    struct qdma_sw_sg *sg = sgl;
    struct sk_buff *skb;
    unsigned int left = len, n, hlen, i, nfrag = 0;
    u8 *va;

    skb = napi_alloc_skb(&q->napi, SNIC_RX_HDR);
    if (unlikely(!skb)) {
        snic_rx_count_err(q, false);
        snic_rx_put(sgl, sgcnt);
        return NULL;
    }
    n = min(left, sg->len);
    dma_sync_single_for_cpu(dev, sg->dma_addr, n, DMA_FROM_DEVICE);
    va = page_address(sg->pg) + sg->offset;
    hlen = eth_get_headlen(ndev, va, min_t(unsigned int, n, SNIC_RX_HDR));
    hlen = clamp_t(unsigned int, hlen, ETH_HLEN, min_t(unsigned int, n, SNIC_RX_HDR));
    skb_put_data(skb, va, hlen);
    if (n > hlen)
        skb_add_rx_frag(skb, nfrag++, sg->pg, sg->offset + hlen, n - hlen, SNIC_BUF_LEN);
    else
        put_page(sg->pg);
    left -= n;
    for (i = 1, sg = sg->next; i < sgcnt; i++, sg = sg->next) {
        if (!left || nfrag == MAX_SKB_FRAGS) {
            put_page(sg->pg);           /* not part of the frame (or no room): ours to put */
            continue;
        }
        n = min(left, sg->len);
        dma_sync_single_for_cpu(dev, sg->dma_addr, n, DMA_FROM_DEVICE);
        skb_add_rx_frag(skb, nfrag++, sg->pg, sg->offset, n, SNIC_BUF_LEN);
        left -= n;
    }
    if (unlikely(left)) {
        dev_kfree_skb_any(skb);         /* puts the pages it holds */
        snic_rx_count_err(q, true);
        return NULL;
    }
    u64_stats_update_begin(&q->rx_syncp);
    q->rx_frag++;
    u64_stats_update_end(&q->rx_syncp);
    return skb;
}

/*
 * libqdma fp_descq_c2h_packet: one completion of a C2H queue, called by
 * qdma_queue_service() with the queue's lock held (NAPI poll or ndo_stop).
 * Builds an skb queued on q->rxq and returns 0: the buffers are consumed (their
 * page references put here or handed to the skb) and libqdma refills them.
 * @udd: the completion entry (cmpl_udd_en).
 */
static int snic_rx_packet(unsigned long qhndl, unsigned long quld, unsigned int len,
                          unsigned int sgcnt, struct qdma_sw_sg *sgl, void *udd)
{
    struct snic_q *q = (struct snic_q *)quld;
    struct slash_nic_port *pt = q->pt;
    struct net_device *ndev = pt->ndev;
    u32 feat = pt->card->features;
    struct sk_buff *skb;

    q->rx_seen++;
    if (READ_ONCE(pt->rx_drain)) {
        snic_rx_put(sgl, sgcnt);
        return 0;
    }
    if (unlikely(!sgcnt || !sgl || len < ETH_HLEN || len > SNIC_RX_MAX)) {
        snic_rx_count_err(q, true);
        snic_rx_put(sgl, sgcnt);
        return 0;
    }
    if (len <= SNIC_RX_COPYBREAK)
        skb = snic_rx_copy(q, len, sgcnt, sgl);
    else
        skb = snic_rx_frags(q, len, sgcnt, sgl);
    if (unlikely(!skb))
        return 0;

    skb->protocol = eth_type_trans(skb, ndev);
    if (udd && feat) {
        u64 w0 = le64_to_cpu(((__le64 *)udd)[0]);
        u32 hash = (u32)le64_to_cpu(((__le64 *)udd)[1]);
        unsigned int ht = (w0 >> SNIC_CMPT_HTYPE_SHIFT) & 3;

        /* the sum of the frame's bytes after the Ethernet header: skb->data on */
        if ((feat & SNIC_FEAT_RXCSUM) && (w0 & SNIC_CMPT_CSUM_OK) &&
            (ndev->features & NETIF_F_RXCSUM)) {
            skb->ip_summed = CHECKSUM_COMPLETE;
            skb->csum = csum_unfold((__force __sum16)htons((u16)(w0 >> SNIC_CMPT_CSUM_SHIFT)));
            u64_stats_update_begin(&q->rx_syncp);
            q->rx_csum++;
            u64_stats_update_end(&q->rx_syncp);
        }
        if ((feat & SNIC_FEAT_RSS) && ht && (ndev->features & NETIF_F_RXHASH))
            skb_set_hash(skb, hash, ht == 2 ? PKT_HASH_TYPE_L4 : PKT_HASH_TYPE_L3);
    }
    skb_record_rx_queue(skb, q->idx);
    __skb_queue_tail(&q->rxq, skb);
    u64_stats_update_begin(&q->rx_syncp);
    q->rx_packets++;
    q->rx_bytes += len;
    u64_stats_update_end(&q->rx_syncp);
    return 0;
}

/* Service a C2H queue once (up to @budget completions, 0 = all) and ring its doorbells. */
static void snic_rx_service(struct snic_q *q, int budget)
{
    struct slash_nic_card *c = q->pt->card;
    int rv;

    q->rx_seen = 0;
    if (unlikely(q->rx_fault))
        return;
    rv = qdma_queue_service(c->qdma_handle, q->qh_rx, budget, true);
    if (q->rx_seen)
        qdma_queue_update_pointers(c->qdma_handle, q->qh_rx);
    if (unlikely(rv < 0 && rv != -ENODATA)) {
        /* libqdma halts the queue on a completion error and logs on every call: stop here */
        q->rx_fault = true;
        netdev_err(q->pt->ndev, "C2H queue %u error %d: no more receive until ifdown/ifup\n",
                   q->qid, rv);
    }
}

static int snic_poll(struct napi_struct *napi, int budget)
{
    struct snic_q *q = container_of(napi, struct snic_q, napi);
    struct sk_buff *skb;
    int work = 0;

    snic_tx_reap(q);
    if (budget && q->has_rx) {          /* budget 0: netpoll, TX only */
        snic_rx_service(q, budget);
        work = min_t(int, q->rx_seen, budget);
        while ((skb = __skb_dequeue(&q->rxq)))
            napi_gro_receive(napi, skb);
    }
    if (work < budget && napi_complete_done(napi, work) && READ_ONCE(q->irq_on) && !q->rx_seen &&
        !READ_ONCE(q->rx_fault))
        /* no completion consumed, so no CIDX written: write it to re-arm the interrupt */
        qdma_queue_update_pointers(q->pt->card->qdma_handle, q->qh_rx);
    return work;
}

/* Schedule the NAPI context of every queue with work: H2C in flight or a C2H completion. */
static enum hrtimer_restart snic_timer_fn(struct hrtimer *t)
{
    struct slash_nic_port *pt = container_of(t, struct slash_nic_port, timer);
    unsigned long h = pt->card->qdma_handle;
    bool fb = ++pt->tick >= pt->fb_ticks;
    unsigned int i;

    if (fb)
        pt->tick = 0;
    for (i = 0; i < pt->nq; i++) {
        struct snic_q *q = &pt->q[i];

        if (READ_ONCE(q->tx_head) != READ_ONCE(q->tx_done) ||
            (q->has_rx && (fb || !q->irq_on) && !READ_ONCE(q->rx_fault) &&
             qdma_queue_c2h_pending(h, q->qh_rx)))
            napi_schedule(&q->napi);
    }
    hrtimer_forward_now(t, pt->period);
    return HRTIMER_RESTART;
}

/* Add, configure and start one ST queue of @q kept off libqdma's threads. */
static int snic_q_add(struct snic_q *q, enum queue_type_t type, unsigned long *qh)
{
    struct slash_nic_card *c = q->pt->card;
    struct qdma_queue_conf conf;
    unsigned long h = QDMA_QUEUE_IDX_INVALID;
    unsigned int ring = min_t(unsigned int, READ_ONCE(nic_rx_ring_idx), 15u);
    char errbuf[128] = "";
    const char *step;
    int err;

    /* the settings of slash_qdma_ioctl_qpair_add_q() for ST, as qnoc_lb.py / nic_raw.py */
    memset(&conf, 0, sizeof(conf));
    conf.qidx = q->qid;
    conf.q_type = type;
    conf.st = 1;
    conf.irq_en = 0;
    conf.cmpl_en_intr = 0;
    conf.cmpl_trig_mode = TRIG_MODE_DISABLE;
    conf.wb_status_en = 1;
    conf.cmpl_status_acc_en = 1;
    conf.cmpl_status_pend_chk = 1;
    conf.cmpl_stat_en = 1;
    conf.mm_channel = 0;
    conf.desc_rng_sz_idx = 0;
    conf.uld_service = 1;               /* patch 0005: serviced by snic_poll() only */
    if (type == Q_C2H) {
        conf.desc_rng_sz_idx = ring;
        conf.cmpl_rng_sz_idx = ring;
        conf.cmpl_desc_sz = CMPT_DESC_SZ_16B;
        conf.cmpl_trig_mode = TRIG_MODE_ANY;
        conf.cmpl_udd_en = 1;           /* the completion entry reaches snic_rx_packet() */
        conf.pfetch_en = 1;
        conf.fetch_credit = 1;
        conf.fp_descq_c2h_packet = snic_rx_packet;
        conf.quld = (unsigned long)q;
        if (c->nvec) {
            unsigned int trig = READ_ONCE(nic_irq_trig);

            /* patch 0010: completion interrupt on PF1 vector q->vec, re-armed by the CIDX */
            conf.uld_irq = 1;
            conf.uld_vec = q->vec;
            if (trig != TRIG_MODE_COUNTER && trig != TRIG_MODE_TIMER && trig != TRIG_MODE_COMBO)
                trig = TRIG_MODE_ANY;
            conf.cmpl_trig_mode = trig;
            conf.cmpl_cnt_th_idx = min_t(unsigned int, READ_ONCE(nic_irq_cnt_idx), 15u);
            conf.cmpl_timer_idx = min_t(unsigned int, READ_ONCE(nic_irq_timer_idx), 15u);
        }
    }

    step = "add";
    err = qdma_queue_add(c->qdma_handle, &conf, &h, errbuf, sizeof(errbuf));
    if (!err) {
        /* replays qconf through the reconfig path (mm_channel), as slash_qdma does */
        step = "config";
        err = qdma_queue_config(c->qdma_handle, h, &conf, errbuf, sizeof(errbuf));
    }
    if (!err) {
        step = "start";
        err = qdma_queue_start(c->qdma_handle, h, errbuf, sizeof(errbuf));
    }
    if (err) {
        netdev_err(q->pt->ndev, "%s queue %u %s failed: %d (%s)\n",
                   type == Q_C2H ? "C2H" : "H2C", q->qid, step, err, errbuf);
        if (h != QDMA_QUEUE_IDX_INVALID)
            qdma_queue_remove(c->qdma_handle, h, errbuf, sizeof(errbuf));
        return err;
    }
    *qh = h;
    return 0;
}

static void snic_q_del(struct snic_q *q, unsigned long *qh)
{
    struct slash_nic_card *c = q->pt->card;
    char errbuf[128];

    if (*qh == QDMA_QUEUE_IDX_INVALID)
        return;
    qdma_queue_stop(c->qdma_handle, *qh, errbuf, sizeof(errbuf));
    qdma_queue_remove(c->qdma_handle, *qh, errbuf, sizeof(errbuf));
    *qh = QDMA_QUEUE_IDX_INVALID;
}

/* Queues, rings and buffers of @pt's first @n queue pairs go. */
static void snic_queues_free(struct slash_nic_port *pt, unsigned int n)
{
    unsigned int i;

    for (i = 0; i < n; i++) {
        struct snic_q *q = &pt->q[i];

        /* a stop completes what is left with -ENXIO through fp_done */
        snic_q_del(q, &q->qh_tx);
        snic_q_del(q, &q->qh_rx);
        __skb_queue_purge(&q->rxq);
        snic_tx_ring_free(q);
    }
}

static u32 snic_pctrl(struct slash_nic_port *pt)
{
    return SNIC_PCTRL_RX_EN | SNIC_PCTRL_TX_EN | (pt->promisc ? SNIC_PCTRL_PROMISC : 0);
}

static void snic_write_mac(struct slash_nic_port *pt, const u8 *a)
{
    snic_port_wr(pt, SNIC_P_MAC_LO, (u32)a[2] << 24 | (u32)a[3] << 16 | (u32)a[4] << 8 | a[5]);
    snic_port_wr(pt, SNIC_P_MAC_HI, (u32)a[0] << 8 | a[1]);
}

/* PAUSE_CTRL from the ethtool settings and the XOFF / XON levels */
static u32 snic_pause_ctrl(struct slash_nic_port *pt)
{
    u32 hi = clamp_val(READ_ONCE(nic_pause_hi), 2u, 511u);
    u32 lo = min_t(u32, READ_ONCE(nic_pause_lo), hi - 1);

    return lo << 16 | hi << 4 | (READ_ONCE(pt->pause_rx) ? SNIC_PAUSE_RX : 0) |
           (READ_ONCE(pt->pause_tx) ? SNIC_PAUSE_TX : 0);
}

/*
 * 802.3x global pause (nic_core 0x00010005): the DCMAC's pause frame fields,
 * quanta and refresh timer, and its RX pause processing (global pause frames
 * to 01-80-C2-00-00-01, ethertype 0x8808, opcode 1, terminated and reported to
 * the RM, which holds TX; no ack handshake, control frames not forwarded),
 * then the RM side (PAUSE_CTRL). The DCMAC keeps these registers over resets.
 * The DCMAC takes a frame as a pause only once it is a global control frame
 * (enable gcp, ethertype 0x8808, opcode in the gcp range): with the gpp
 * settings alone it counts pause frames as plain multicast and forwards them
 * (fpga1608, RM build 9, 2026-12-01). Port 0 of the DCMAC (channel C0) holds
 * these settings for the whole 200G port.
 */
static void snic_pause_setup(struct slash_nic_port *pt, const u8 *sa)
{
    void __iomem *d = pt->dcmac;
    u64 sa48 = (u64)sa[0] << 40 | (u64)sa[1] << 32 | (u64)sa[2] << 24 | (u64)sa[3] << 16 |
               (u64)sa[4] << 8 | sa[5];
    u32 quanta = clamp_val(READ_ONCE(nic_pause_quanta), 1u, 0xFFFFu);

    if (!(pt->card->features & SNIC_FEAT_PAUSE))
        return;
    iowrite32(clamp_val(READ_ONCE(nic_pause_refresh), 1u, quanta), d + SNIC_D_TX_FC_TIMER);
    iowrite32(quanta, d + SNIC_D_TX_FC_QUANTA8);
    iowrite32(lower_32_bits(SNIC_PAUSE_DA), d + SNIC_D_TX_FC_DA_LSB);
    iowrite32(upper_32_bits(SNIC_PAUSE_DA), d + SNIC_D_TX_FC_DA_MSB);
    iowrite32(lower_32_bits(sa48), d + SNIC_D_TX_FC_SA_LSB);
    iowrite32(upper_32_bits(sa48), d + SNIC_D_TX_FC_SA_MSB);
    iowrite32(SNIC_PAUSE_ETYPE_OP, d + SNIC_D_TX_FC_ETYPE);
    iowrite32(SNIC_PAUSE_ETYPE_OP, d + SNIC_D_RX_FC_ETYPE);
    iowrite32(lower_32_bits(SNIC_PAUSE_DA), d + SNIC_D_RX_FC_MDA_LSB);
    iowrite32(upper_32_bits(SNIC_PAUSE_DA), d + SNIC_D_RX_FC_MDA_MSB);
    iowrite32(0x8808u << 16 | 0x8808u, d + SNIC_D_RX_FC_GCP_TYPE);
    iowrite32(0xFFFFu << 16, d + SNIC_D_RX_FC_GCP_OP);
    iowrite32(SNIC_D_RX_FC_ON, d + SNIC_D_RX_FC_REG1);
    snic_port_wr(pt, SNIC_P_PAUSE_CTRL, snic_pause_ctrl(pt));
}

/* MAX_LEN is one register for both ports: the larger MTU, at least 4096 (as before jumbo). */
static void snic_write_max_len(struct slash_nic_card *c)
{
    unsigned int p, len = SNIC_BUF_LEN;

    if (!(c->features & SNIC_FEAT_JUMBO))
        return;                         /* nic_core < 0x00010004: MAX_LEN stays 4096 */
    for (p = 0; p < SNIC_PORTS; p++)
        len = max(len, READ_ONCE(c->port[p].mtu) + ETH_HLEN + VLAN_HLEN);
    snic_wr(c, SNIC_MAX_LEN, min(len, SNIC_RX_MAX));
}

/*
 * Bind the port's NAPI threads to the card's NUMA node (nic_napi_affinity):
 * 1 = any CPU of the node, 2 = one CPU per queue, the node's CPUs from
 * SNIC_NAPI_CPU0 on (port p, queue i: local CPU SNIC_NAPI_CPU0 + p * SNIC_MAXQ + i).
 * The threads exist once NAPI is threaded; a later ifup binds them again.
 */
static void snic_napi_affinity(struct slash_nic_port *pt)
{
#if defined(SLASH_HAVE_NAPI_THREADED_ENUM) || defined(SLASH_HAVE_DEV_SET_THREADED)
    unsigned int mode = READ_ONCE(nic_napi_affinity);
    int node = dev_to_node(snic_dma_dev(pt));
    unsigned int i, bound = 0;
    int err = 0;

    if (!mode || node == NUMA_NO_NODE)
        return;
    for (i = 0; i < pt->nq; i++) {
        struct task_struct *t = pt->q[i].napi.thread;
        unsigned int cpu;

        if (!t)
            continue;
        if (mode == 1) {
            err = set_cpus_allowed_ptr(t, cpumask_of_node(node));
        } else {
            cpu = cpumask_local_spread(SNIC_NAPI_CPU0 + pt->idx * SNIC_MAXQ + i, node);
            err = set_cpus_allowed_ptr(t, cpumask_of(cpu));
        }
        if (err)
            break;
        bound++;
    }
    if (err)
        netdev_warn(pt->ndev, "NAPI thread affinity (node %d): %d\n", node, err);
    else if (bound)
        netdev_info(pt->ndev, "%u NAPI threads on node %d%s\n", bound, node,
                    mode == 1 ? "" : ", one CPU each");
#endif
}

static int snic_open(struct net_device *ndev)
{
    struct slash_nic_port *pt = snic_port(ndev);
    struct slash_nic_card *c = pt->card;
    unsigned int us = clamp_val(READ_ONCE(nic_poll_us), 5u, 10000u);
    unsigned int frame = ndev->mtu + ETH_HLEN + VLAN_HLEN;
    unsigned int order = frame > PAGE_SIZE ? get_order(frame) : 0;
    unsigned int i, n = 0;
    int err;

    if (!READ_ONCE(c->healthy))
        return -ENODEV;
    WRITE_ONCE(pt->mtu, ndev->mtu);

    for (i = 0; i < pt->nq; i++, n++) {
        struct snic_q *q = &pt->q[i];

        q->tx_head = q->tx_done = 0;
        q->tx_done_bytes = 0;
        q->bql_pkts = 0;
        q->bql_bytes = 0;
        q->rx_seen = 0;
        q->rx_fault = false;
        WRITE_ONCE(q->irq_on, false);
        err = snic_tx_ring_alloc(q, order);
        if (!err && q->has_rx)
            err = snic_q_add(q, Q_C2H, &q->qh_rx);
        if (!err)
            err = snic_q_add(q, Q_H2C, &q->qh_tx);
        if (err) {
            n++;
            goto err_queues;
        }
    }

    WRITE_ONCE(pt->rx_drain, false);
    pt->period = ns_to_ktime((u64)us * NSEC_PER_USEC);
    pt->tick = 0;
    pt->fb_ticks = 1;
    if (c->nvec)
        pt->fb_ticks = max(1u, clamp_val(READ_ONCE(nic_irq_fallback_us), us, 100000u) / us);
    for (i = 0; i < pt->nq; i++) {
        netdev_tx_reset_queue(netdev_get_tx_queue(ndev, i));
        napi_enable(&pt->q[i].napi);
        /* the C2H queue was added with uld_irq when the card has vectors */
        if (c->nvec && pt->q[i].has_rx)
            WRITE_ONCE(pt->q[i].irq_on, true);
    }
    snic_napi_affinity(pt);

    /* RM port: queues, MAC and frame length first, then the gates */
    snic_port_wr(pt, SNIC_P_PCTRL, 0);
    snic_port_wr(pt, SNIC_P_TX_QBASE, SNIC_QID_PORT(pt->idx));
    snic_port_wr(pt, SNIC_P_TX_QCNT, pt->nq);
    snic_port_wr(pt, SNIC_P_RX_QID, SNIC_QID_PORT(pt->idx));
    if (c->features & SNIC_FEAT_RSS)
        snic_port_wr(pt, SNIC_P_RX_QCNT, pt->nrx);
    snic_write_max_len(c);
    snic_write_mac(pt, ndev->dev_addr);
    snic_pause_setup(pt, ndev->dev_addr);
    WRITE_ONCE(pt->dp_up, true);
    snic_port_wr(pt, SNIC_P_PCTRL, snic_pctrl(pt));

    hrtimer_start(&pt->timer, pt->period, HRTIMER_MODE_REL);
    netif_tx_start_all_queues(ndev);
    netdev_info(ndev, "up: queues %u..%u (%u RX), poll %u us, C2H ring %u, TX buffers %lu B, %s\n",
                SNIC_QID_PORT(pt->idx), SNIC_QID_PORT(pt->idx) + pt->nq - 1, pt->nrx, us,
                snic_ring_sz[min_t(unsigned int, READ_ONCE(nic_rx_ring_idx), 15u)] - 1,
                PAGE_SIZE << order, c->nvec ? "C2H interrupts" : "polling only");
    return 0;

err_queues:
    snic_queues_free(pt, n);
    return err;
}

static int snic_stop(struct net_device *ndev)
{
    struct slash_nic_port *pt = snic_port(ndev);
    struct slash_nic_card *c = pt->card;
    unsigned int i;
    int k;

    WRITE_ONCE(pt->dp_up, false);
    netif_tx_disable(ndev);
    for (i = 0; i < pt->nq; i++)
        WRITE_ONCE(pt->q[i].irq_on, false);
    hrtimer_cancel(&pt->timer);
    for (i = 0; i < pt->nq; i++)
        napi_disable(&pt->q[i].napi);
    /* frames built under xmit_more and not yet submitted */
    for (i = 0; i < pt->nq; i++)
        snic_tx_flush(&pt->q[i]);

    /* no more frames from the RM to the queues; then drain what is in flight */
    if (READ_ONCE(c->healthy))
        snic_port_wr(pt, SNIC_P_PCTRL, 0);
    WRITE_ONCE(pt->rx_drain, true);
    for (k = 0; k < 50; k++) {
        bool busy = false;

        for (i = 0; i < pt->nq; i++) {
            struct snic_q *q = &pt->q[i];

            if (q->has_rx) {
                snic_rx_service(q, 0);
                busy |= q->rx_seen != 0;
            }
            if (q->tx_head != smp_load_acquire(&q->tx_done)) {
                qdma_queue_service(c->qdma_handle, q->qh_tx, 0, false);
                busy |= q->tx_head != smp_load_acquire(&q->tx_done);
            }
        }
        if (k >= 2 && !busy)
            break;
        usleep_range(500, 1000);
    }
    for (i = 0; i < pt->nq; i++) {
        struct snic_q *q = &pt->q[i];

        if (q->tx_head != smp_load_acquire(&q->tx_done))
            netdev_warn(ndev, "queue %u: %u frames still queued at ifdown\n", q->qid,
                        snic_tx_inflight(q));
        netdev_tx_reset_queue(netdev_get_tx_queue(ndev, i));
    }
    snic_queues_free(pt, pt->nq);
    return 0;
}

static int snic_change_mtu(struct net_device *ndev, int new_mtu)
{
    unsigned int old = ndev->mtu;
    int err;

    if (!netif_running(ndev)) {
        WRITE_ONCE(ndev->mtu, new_mtu);
        WRITE_ONCE(snic_port(ndev)->mtu, new_mtu);
        return 0;
    }
    /* the TX buffers are sized for the MTU: reopen */
    snic_stop(ndev);
    WRITE_ONCE(ndev->mtu, new_mtu);
    err = snic_open(ndev);
    if (err) {
        WRITE_ONCE(ndev->mtu, old);
        if (snic_open(ndev))
            netdev_err(ndev, "cannot reopen after the MTU change failed; set it down and up\n");
    }
    return err;
}

static void snic_set_rx_mode(struct net_device *ndev)
{
    struct slash_nic_port *pt = snic_port(ndev);

    /* the RM passes every multicast / broadcast frame already: only promiscuous */
    pt->promisc = !!(ndev->flags & IFF_PROMISC);
    if (READ_ONCE(pt->dp_up) && READ_ONCE(pt->card->healthy))
        snic_port_wr(pt, SNIC_P_PCTRL, snic_pctrl(pt));
}

static int snic_set_mac_address(struct net_device *ndev, void *addr)
{
    struct slash_nic_port *pt = snic_port(ndev);
    int err = eth_mac_addr(ndev, addr);

    if (err)
        return err;
    if (READ_ONCE(pt->dp_up) && READ_ONCE(pt->card->healthy))
        snic_write_mac(pt, ndev->dev_addr);
    return 0;
}

struct snic_qsum {
    u64 tx_packets, tx_bytes, tx_dropped, tso_skbs, tso_segs, tx_csum, tx_errors;
    u64 rx_packets, rx_bytes, rx_dropped, rx_length_errors, rx_csum, rx_frag, rx_fault;
};

static void snic_q_read(struct snic_q *q, struct snic_qsum *s, bool add)
{
    struct snic_qsum v;
    unsigned int start;

    do {
        start = u64_stats_fetch_begin(&q->tx_syncp);
        v.tx_packets = q->tx_packets;
        v.tx_bytes = q->tx_bytes;
        v.tx_dropped = q->tx_dropped;
        v.tso_skbs = q->tso_skbs;
        v.tso_segs = q->tso_segs;
        v.tx_csum = q->tx_csum;
    } while (u64_stats_fetch_retry(&q->tx_syncp, start));
    do {
        start = u64_stats_fetch_begin(&q->rx_syncp);
        v.rx_packets = q->rx_packets;
        v.rx_bytes = q->rx_bytes;
        v.rx_dropped = q->rx_dropped;
        v.rx_length_errors = q->rx_length_errors;
        v.rx_csum = q->rx_csum;
        v.rx_frag = q->rx_frag;
    } while (u64_stats_fetch_retry(&q->rx_syncp, start));
    v.tx_errors = atomic64_read(&q->tx_errors);
    v.rx_fault = READ_ONCE(q->rx_fault);
    if (!add) {
        *s = v;
        return;
    }
    s->tx_packets += v.tx_packets;
    s->tx_bytes += v.tx_bytes;
    s->tx_dropped += v.tx_dropped;
    s->tso_skbs += v.tso_skbs;
    s->tso_segs += v.tso_segs;
    s->tx_csum += v.tx_csum;
    s->tx_errors += v.tx_errors;
    s->rx_packets += v.rx_packets;
    s->rx_bytes += v.rx_bytes;
    s->rx_dropped += v.rx_dropped;
    s->rx_length_errors += v.rx_length_errors;
    s->rx_csum += v.rx_csum;
    s->rx_frag += v.rx_frag;
    s->rx_fault += v.rx_fault;
}

static void snic_q_sum(struct slash_nic_port *pt, struct snic_qsum *s)
{
    unsigned int i;

    memset(s, 0, sizeof(*s));
    for (i = 0; i < pt->nq; i++)
        snic_q_read(&pt->q[i], s, true);
}

static void snic_get_stats64(struct net_device *ndev, struct rtnl_link_stats64 *s)
{
    struct slash_nic_port *pt = snic_port(ndev);
    struct snic_qsum q;

    snic_q_sum(pt, &q);
    s->tx_packets = q.tx_packets;
    s->tx_bytes = q.tx_bytes;
    s->tx_dropped = q.tx_dropped;
    s->tx_errors = q.tx_errors;
    s->rx_packets = q.rx_packets;
    s->rx_bytes = q.rx_bytes;
    s->rx_dropped = q.rx_dropped;
    s->rx_length_errors = q.rx_length_errors;

    spin_lock_bh(&pt->stats_lock);
    s->rx_length_errors += pt->hw[HW_RX_TOOLONG] + pt->hw[HW_RX_MALFORMED];
    s->rx_crc_errors = pt->rx_drops & 0xFFF;
    s->rx_fifo_errors = pt->rx_ovf;
    s->rx_missed_errors = pt->hw[HW_C2H_DROP];    /* no C2H descriptor: host too slow */
    spin_unlock_bh(&pt->stats_lock);
    s->rx_errors = s->rx_length_errors + s->rx_crc_errors + s->rx_fifo_errors;
}

static int snic_get_phys_port_name(struct net_device *ndev, char *name, size_t len)
{
    if (snprintf(name, len, "p%u", snic_port(ndev)->idx) >= len)
        return -EINVAL;
    return 0;
}

static const struct net_device_ops snic_netdev_ops = {
    .ndo_open               = snic_open,
    .ndo_stop               = snic_stop,
    .ndo_start_xmit         = snic_start_xmit,
    .ndo_set_rx_mode        = snic_set_rx_mode,
    .ndo_get_stats64        = snic_get_stats64,
    .ndo_set_mac_address    = snic_set_mac_address,
    .ndo_validate_addr      = eth_validate_addr,
    .ndo_change_mtu         = snic_change_mtu,
    .ndo_get_phys_port_name = snic_get_phys_port_name,
};

/* ─── ethtool ─────────────────────────────────────────────────────────── */

static void snic_get_drvinfo(struct net_device *ndev, struct ethtool_drvinfo *info)
{
    struct slash_nic_card *c = snic_port(ndev)->card;

    strscpy(info->driver, SLASH_NAME, sizeof(info->driver));
    strscpy(info->version, SLASH_VERSION_STR, sizeof(info->version));
    snprintf(info->fw_version, sizeof(info->fw_version), "nic_core 0x%08x build %u", c->version,
             c->build);
    strscpy(info->bus_info, pci_name(c->pf1), sizeof(info->bus_info));
}

static int snic_get_link_ksettings(struct net_device *ndev, struct ethtool_link_ksettings *ks)
{
    struct slash_nic_port *pt = snic_port(ndev);
    bool r100;

    spin_lock_bh(&pt->stats_lock);
    r100 = pt->rate_100g;
    spin_unlock_bh(&pt->stats_lock);

    ethtool_link_ksettings_zero_link_mode(ks, supported);
    ethtool_link_ksettings_add_link_mode(ks, supported, 100000baseCR4_Full);
    ethtool_link_ksettings_add_link_mode(ks, supported, 200000baseCR4_Full);
    ethtool_link_ksettings_add_link_mode(ks, supported, FIBRE);
    ethtool_link_ksettings_zero_link_mode(ks, advertising);
    ks->base.speed = netif_carrier_ok(ndev) ? (r100 ? SPEED_100000 : SPEED_200000) : SPEED_UNKNOWN;
    ks->base.duplex = netif_carrier_ok(ndev) ? DUPLEX_FULL : DUPLEX_UNKNOWN;
    ks->base.port = PORT_FIBRE;
    ks->base.autoneg = AUTONEG_DISABLE;
    return 0;
}

static int snic_get_sset_count(struct net_device *ndev, int sset)
{
    return sset == ETH_SS_STATS ?
           SNIC_HW_STATS + SNIC_SW_STATS + SNIC_Q_STATS * snic_port(ndev)->nq : -EOPNOTSUPP;
}

static void snic_get_strings(struct net_device *ndev, u32 sset, u8 *data)
{
    struct slash_nic_port *pt = snic_port(ndev);
    unsigned int i, k;

    if (sset != ETH_SS_STATS)
        return;
    for (i = 0; i < SNIC_HW_STATS; i++, data += ETH_GSTRING_LEN)
        strscpy(data, snic_hw_stats[i].name, ETH_GSTRING_LEN);
    for (i = 0; i < SNIC_SW_STATS; i++, data += ETH_GSTRING_LEN)
        strscpy(data, snic_sw_stats[i], ETH_GSTRING_LEN);
    for (i = 0; i < pt->nq; i++)
        for (k = 0; k < SNIC_Q_STATS; k++, data += ETH_GSTRING_LEN)
            snprintf(data, ETH_GSTRING_LEN, "q%u_%s", i, snic_q_stats[k]);
}

static void snic_get_ethtool_stats(struct net_device *ndev, struct ethtool_stats *st, u64 *data)
{
    struct slash_nic_port *pt = snic_port(ndev);
    struct snic_qsum q;
    unsigned int i;

    snic_q_sum(pt, &q);
    spin_lock_bh(&pt->stats_lock);
    for (i = 0; i < SNIC_HW_STATS; i++)
        *data++ = pt->hw[i];
    *data++ = pt->rx_drops & 0xFFF;
    *data++ = pt->rx_ovf;
    spin_unlock_bh(&pt->stats_lock);
    *data++ = q.tx_dropped;
    *data++ = q.tx_errors;
    *data++ = q.rx_dropped;
    *data++ = q.rx_length_errors;
    *data++ = q.rx_fault;
    *data++ = q.tso_skbs;
    *data++ = q.tso_segs;
    *data++ = q.tx_csum;
    *data++ = q.rx_csum;
    *data++ = q.rx_frag;
    for (i = 0; i < pt->nq; i++) {
        struct snic_qsum v;

        snic_q_read(&pt->q[i], &v, false);
        *data++ = v.tx_packets;
        *data++ = v.tx_bytes;
        *data++ = v.rx_packets;
        *data++ = v.rx_bytes;
        *data++ = READ_ONCE(pt->q[i].irqs);
    }
}

static void snic_get_channels(struct net_device *ndev, struct ethtool_channels *ch)
{
    struct slash_nic_port *pt = snic_port(ndev);

    ch->max_combined = SNIC_MAXQ;
    ch->max_tx = SNIC_MAXQ;
    ch->combined_count = min(pt->nq, pt->nrx);
    ch->tx_count = pt->nq - ch->combined_count;
}

#ifdef SLASH_HAVE_ETHTOOL_KRINGPARAM
static void snic_get_ringparam(struct net_device *ndev, struct ethtool_ringparam *r,
                               struct kernel_ethtool_ringparam *kr,
                               struct netlink_ext_ack *extack)
#else
static void snic_get_ringparam(struct net_device *ndev, struct ethtool_ringparam *r)
#endif
{
    r->rx_max_pending = snic_ring_sz[15] - 1;
    r->rx_pending = snic_ring_sz[min_t(unsigned int, READ_ONCE(nic_rx_ring_idx), 15u)] - 1;
    r->tx_max_pending = SNIC_TX_SLOTS;
    r->tx_pending = SNIC_TX_SLOTS;
}

static bool snic_rss(struct net_device *ndev)
{
    return snic_port(ndev)->card->features & SNIC_FEAT_RSS;
}

static u32 snic_get_rxfh_key_size(struct net_device *ndev)
{
    return snic_rss(ndev) ? SNIC_RSS_KEY_LEN : 0;
}

static u32 snic_get_rxfh_indir_size(struct net_device *ndev)
{
    return snic_rss(ndev) ? SNIC_RSS_INDIR : 0;
}

/* the RM: queue = RX_QID | (hash & (RX_QCNT - 1)), i.e. indirection entry i -> i % RX_QCNT */
static void snic_fill_rxfh(struct net_device *ndev, u32 *indir, u8 *key)
{
    unsigned int i, n = snic_port(ndev)->nrx;

    if (indir)
        for (i = 0; i < SNIC_RSS_INDIR; i++)
            indir[i] = i & (n - 1);
    if (key)
        memcpy(key, snic_rss_key, SNIC_RSS_KEY_LEN);
}

#ifdef SLASH_HAVE_ETHTOOL_RXFH_PARAM
static int snic_get_rxfh(struct net_device *ndev, struct ethtool_rxfh_param *p)
{
    if (!snic_rss(ndev))
        return -EOPNOTSUPP;
    p->hfunc = ETH_RSS_HASH_TOP;
    snic_fill_rxfh(ndev, p->indir, p->key);
    return 0;
}
#else
static int snic_get_rxfh(struct net_device *ndev, u32 *indir, u8 *key, u8 *hfunc)
{
    if (!snic_rss(ndev))
        return -EOPNOTSUPP;
    if (hfunc)
        *hfunc = ETH_RSS_HASH_TOP;
    snic_fill_rxfh(ndev, indir, key);
    return 0;
}
#endif

static void snic_get_pauseparam(struct net_device *ndev, struct ethtool_pauseparam *pp)
{
    struct slash_nic_port *pt = snic_port(ndev);
    bool on = pt->card->features & SNIC_FEAT_PAUSE;

    pp->autoneg = 0;
    pp->rx_pause = on && READ_ONCE(pt->pause_rx);
    pp->tx_pause = on && READ_ONCE(pt->pause_tx);
}

static int snic_set_pauseparam(struct net_device *ndev, struct ethtool_pauseparam *pp)
{
    struct slash_nic_port *pt = snic_port(ndev);

    if (pp->autoneg)
        return -EOPNOTSUPP;
    if (!(pt->card->features & SNIC_FEAT_PAUSE) && (pp->rx_pause || pp->tx_pause))
        return -EOPNOTSUPP;
    WRITE_ONCE(pt->pause_rx, !!pp->rx_pause);
    WRITE_ONCE(pt->pause_tx, !!pp->tx_pause);
    if (netif_running(ndev) && (pt->card->features & SNIC_FEAT_PAUSE))
        snic_port_wr(pt, SNIC_P_PAUSE_CTRL, snic_pause_ctrl(pt));
    return 0;
}

static const struct ethtool_ops snic_ethtool_ops = {
    .get_drvinfo         = snic_get_drvinfo,
    .get_link            = ethtool_op_get_link,
    .get_link_ksettings  = snic_get_link_ksettings,
    .get_sset_count      = snic_get_sset_count,
    .get_strings         = snic_get_strings,
    .get_ethtool_stats   = snic_get_ethtool_stats,
    .get_channels        = snic_get_channels,
    .get_ringparam       = snic_get_ringparam,
    .get_pauseparam      = snic_get_pauseparam,
    .set_pauseparam      = snic_set_pauseparam,
    .get_rxfh_key_size   = snic_get_rxfh_key_size,
    .get_rxfh_indir_size = snic_get_rxfh_indir_size,
    .get_rxfh            = snic_get_rxfh,
};

/* ─── sysfs: /sys/bus/pci/devices/<PF2>/nic ───────────────────────────── */

static struct slash_nic_card *snic_card_of(struct device *dev)
{
    struct slash_nic_card *c;

    mutex_lock(&snic_cards_lock);
    c = snic_card_get(to_pci_dev(dev), false);
    mutex_unlock(&snic_cards_lock);
    return c;
}

static ssize_t nic_show(struct device *dev, struct device_attribute *attr, char *buf)
{
    struct slash_nic_card *c = snic_card_of(dev);
    ssize_t n;

    if (!c)
        return -ENODEV;
    mutex_lock(&c->lock);
    if (c->attached)
        n = sysfs_emit(buf, "attached %s %s nic_core 0x%08x build %u\n", c->port[0].ndev->name,
                       c->port[1].ndev->name, c->version, c->build);
    else
        n = sysfs_emit(buf, "detached%s%s%s\n", c->reason[0] ? " (" : "", c->reason,
                       c->reason[0] ? ")" : "");
    mutex_unlock(&c->lock);
    return n;
}

static ssize_t nic_store(struct device *dev, struct device_attribute *attr, const char *buf,
                         size_t count)
{
    struct slash_nic_card *c = snic_card_of(dev);
    bool on;
    int err;

    if (!c)
        return -ENODEV;
    err = kstrtobool(buf, &on);
    if (err)
        return err;
    mutex_lock(&c->lock);
    if (on)
        err = snic_attach_locked(c);
    else
        snic_detach_locked(c, false, "detached by the user");
    mutex_unlock(&c->lock);
    return err ? err : count;
}
static DEVICE_ATTR_RW(nic);

/* ─── hooks from slash_qdma.c (PF1) and slash_pcie.c (PF2) ────────────── */

void slash_nic_qdma_add(struct pci_dev *pdev, unsigned long qdma_handle, int board)
{
    struct slash_nic_card *c;

    mutex_lock(&snic_cards_lock);
    c = snic_card_get(pdev, true);
    if (c) {
        mutex_lock(&c->lock);
        c->pf1 = pdev;
        c->qdma_handle = qdma_handle;
        if (board >= 0)
            c->board = board;
        mutex_unlock(&c->lock);
    }
    mutex_unlock(&snic_cards_lock);
    if (!c)
        dev_err(&pdev->dev, "slash: nic: out of memory, no NIC on this card\n");
}

void slash_nic_qdma_remove(struct pci_dev *pdev)
{
    struct slash_nic_card *c;

    mutex_lock(&snic_cards_lock);
    c = snic_card_get(pdev, false);
    if (c) {
        mutex_lock(&c->lock);
        snic_detach_locked(c, false, "PF1 removed");
        c->pf1 = NULL;
        c->qdma_handle = 0;
        mutex_unlock(&c->lock);
        snic_card_put(c);
    }
    mutex_unlock(&snic_cards_lock);
}

void slash_nic_ctl_add(struct pci_dev *pdev, int board)
{
    struct slash_nic_card *c;
    int err;

    mutex_lock(&snic_cards_lock);
    c = snic_card_get(pdev, true);
    if (c) {
        mutex_lock(&c->lock);
        c->pf2 = pdev;
        if (board >= 0)
            c->board = board;
        mutex_unlock(&c->lock);
    }
    mutex_unlock(&snic_cards_lock);
    if (!c) {
        dev_err(&pdev->dev, "slash: nic: out of memory, no NIC on this card\n");
        return;
    }
    /* outside the locks: a store on the new file takes them */
    err = device_create_file(&pdev->dev, &dev_attr_nic);
    if (err) {
        dev_err(&pdev->dev, "slash: nic: cannot create the sysfs nic attribute: %d\n", err);
        return;
    }
    mutex_lock(&c->lock);
    c->attr = true;
    mutex_unlock(&c->lock);
}

void slash_nic_ctl_remove(struct pci_dev *pdev)
{
    struct slash_nic_card *c;
    bool attr;

    mutex_lock(&snic_cards_lock);
    c = snic_card_get(pdev, false);
    mutex_unlock(&snic_cards_lock);
    if (!c)
        return;

    mutex_lock(&c->lock);
    attr = c->attr;
    c->attr = false;
    mutex_unlock(&c->lock);
    /* waits for a running show/store, which take the locks */
    if (attr)
        device_remove_file(&pdev->dev, &dev_attr_nic);

    mutex_lock(&snic_cards_lock);
    mutex_lock(&c->lock);
    snic_detach_locked(c, false, "PF2 removed");
    c->pf2 = NULL;
    mutex_unlock(&c->lock);
    snic_card_put(c);
    mutex_unlock(&snic_cards_lock);
}
