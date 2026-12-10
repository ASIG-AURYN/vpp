/* SPDX-License-Identifier: Apache-2.0 */
/*
 * auryn_spike: measurement nodes for extras/auryn/PROPOSAL.md.
 *
 * Three roles, one per VPP instance:
 *   gen      generates AURYN-shaped fabric traffic (IPv6, UDP to 6080 with a
 *            zero checksum, GUE variant 1, an inner IPv4/UDP packet whose
 *            payload carries a magic, a sequence number and the send time);
 *   sink     counts what comes back and builds a latency histogram from the
 *            send time (CLOCK_MONOTONIC), valid since gen and sink share a host;
 *   hairpin  the device under test: a flow node's per-packet work, in two
 *            modes: "l2" rewrites the outer destination and the Ethernet
 *            header only; "flow" also hashes the inner pair (auryn_pair_hash,
 *            the fabric's own), reads the ring and looks the 40-byte flow key
 *            up in a bihash, inserting it on a miss, as flow_ingress does.
 *
 * Plus "auryn spike lpm-bench", the LPM micro-benchmark (M10), and
 * "auryn spike link-local", which VPP's CLI lacks (M7).
 *
 * Not AURYN's data plane: a spike. Nothing here is kept as is.
 */
#ifndef included_auryn_spike_h
#define included_auryn_spike_h

#include <vnet/vnet.h>
#include <vnet/ethernet/ethernet.h>
#include <vnet/ip/ip.h>
#include <vnet/udp/udp_packet.h>
#include <vppinfra/bihash_40_8.h>

/* The fabric's hashes, copied from auryn-ng/bpf/include (813f84a). */
typedef u32 __u32;
#define bpf_ntohl clib_net_to_host_u32
#include <auryn_spike/auryn/flowhash.h>

#define AURYN_SPIKE_PORT       6080
#define AURYN_SPIKE_MAGIC      0x41555259 /* "AURY" */
#define AURYN_SPIKE_OUTER      62	  /* Ethernet + IPv6 + UDP */
#define AURYN_SPIKE_INNER_HDRS 28	  /* IPv4 + UDP */
#define AURYN_SPIKE_PAYLOAD    (AURYN_SPIKE_OUTER + AURYN_SPIKE_INNER_HDRS)
#define AURYN_SPIKE_MIN_FRAME  (AURYN_SPIKE_PAYLOAD + 16)
#define AURYN_SPIKE_TEMPLATE   AURYN_SPIKE_MIN_FRAME

/* Latency histogram: 100 ns buckets to 2 ms, then one overflow bucket. */
#define AURYN_SPIKE_HIST_NS 100
#define AURYN_SPIKE_HIST_N  20001

#define AURYN_SPIKE_MAX_FLOWS (1 << 22)

typedef struct
{
  u32 magic;
  u32 seq;
  u64 ns; /* CLOCK_MONOTONIC at send */
} __clib_packed auryn_spike_stamp_t;

typedef enum
{
  AURYN_SPIKE_HP_L2 = 0,
  AURYN_SPIKE_HP_FLOW = 1,
} auryn_spike_hp_mode_t;

/* One flow's counters, as flow_val's that flow_ingress touches. */
typedef struct
{
  u64 packets;
  u64 bytes;
  u64 seen;
} auryn_spike_flow_t;

typedef struct
{
  CLIB_CACHE_LINE_ALIGN_MARK (cacheline0);
  /* gen */
  u64 tx;
  u64 seq;
  f64 last;
  f64 credit;
  /* sink */
  u64 rx;
  u64 rx_bytes;
  u64 rx_bad;
  u64 *hist;
  /* hairpin */
  u64 hp_rx;
  u64 hp_tx;
  u64 hp_not_fabric;
  u64 hp_hit;
  u64 hp_miss;
  u64 hp_insert_lost;
} auryn_spike_thread_t;

typedef struct
{
  /* gen */
  u32 gen_sw_if_index;
  u32 gen_next;
  u8 gen_template[AURYN_SPIKE_TEMPLATE];
  u16 gen_frame_len;
  u32 gen_flows;
  u8 gen_fixed_sport;
  f64 gen_rate_per_thread;
  u8 gen_running;
  u32 gen_threads; /* workers that generate */

  /* sink */
  u32 sink_sw_if_index;

  /* hairpin */
  u32 hp_rx_sw_if_index;
  u32 hp_tx_sw_if_index;
  u32 hp_next;
  u8 hp_locator[6]; /* block + slot 1 of the SIDs we take */
  ip6_address_t hp_out;
  u8 hp_eth[14];
  auryn_spike_hp_mode_t hp_mode;
  u32 hp_seed;
  u64 ring[4096];
  clib_bihash_40_8_t flows;
  auryn_spike_flow_t *flow_vals;
  u32 n_flow_vals;
  u32 flow_vals_max;

  auryn_spike_thread_t *per_thread;
  f64 ns_per_clock;

  vlib_main_t *vm;
  vnet_main_t *vnm;
  u16 msg_id_base;
} auryn_spike_main_t;

extern auryn_spike_main_t auryn_spike_main;
extern vlib_node_registration_t auryn_spike_gen_node;
extern vlib_node_registration_t auryn_spike_sink_node;
extern vlib_node_registration_t auryn_spike_hairpin_node;

#endif /* included_auryn_spike_h */
