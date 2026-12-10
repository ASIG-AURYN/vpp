// SPDX-License-Identifier: (GPL-2.0-only OR BSD-2-Clause)
/*
 * The BPF baselines for M2: the same per-packet work as the VPP plugin's
 * auryn-spike-hairpin node (src/plugins/auryn_spike/node.c), done the way
 * AURYN's programs do it today.
 *
 *   hairpin_tcx  tcx ingress, rewrite the outer destination, then
 *                bpf_redirect_neigh: today's flow_ingress's forward();
 *   hairpin_xdp  XDP, rewrite the outer destination and the Ethernet header,
 *                then XDP_TX: the cheaper step PROPOSAL.md weighs against VPP.
 *
 * Mode "flow" (hp_config.flow = 1) adds what flow_ingress does on a hit: the
 * inner pair's owner hash and ring load, and a 40-byte flow-key lookup,
 * inserted with BPF_NOEXIST on a miss, with atomic counter updates.
 */
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/in.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <linux/pkt_cls.h>
#include <linux/udp.h>
#include <bpf/bpf_endian.h>
#include <bpf/bpf_helpers.h>

#include "flowhash.h" /* from src/plugins/auryn_spike/auryn, AURYN's own */

#ifndef TCX_PASS
#define TCX_PASS 0
#define TCX_DROP 2
#endif

#define AURYN_UDP_PORT 6080
#define OUTER 62

struct hp_config {
	__u8 locator[6];
	__u8 pad[2];
	__u8 out[16];
	__u8 eth[12]; /* destination MAC, source MAC; XDP only */
	__u32 ifindex; /* tcx: bpf_redirect_neigh's */
	__u32 flow;
	__u32 seed;
};

struct hp_key {
	__u8 vip[16];
	__u8 remote[16];
	__u16 vip_port;
	__u16 remote_port;
	__u8 proto;
	__u8 scope;
	__u16 scope_id;
};

struct hp_val {
	__u64 packets;
	__u64 bytes;
	__u64 seen;
};

enum { C_RX, C_TX, C_NOT_FABRIC, C_HIT, C_MISS, C_LOST, C_MAX };

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, struct hp_config);
} hp_config SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 1 << 20);
	__type(key, struct hp_key);
	__type(value, struct hp_val);
} hp_flows SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 4096);
	__type(key, __u32);
	__type(value, __u64);
} hp_ring SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, C_MAX);
	__type(key, __u32);
	__type(value, __u64);
} hp_counters SEC(".maps");

static __always_inline void count(__u32 c)
{
	__u64 *v = bpf_map_lookup_elem(&hp_counters, &c);

	if (v)
		*v += 1;
}

/* 0: not the fabric's; 1: rewritten. Owner goes in slot 3, as the plugin's. */
static __always_inline int hairpin(struct hp_config *cfg, void *data, void *end, __u32 len)
{
	struct ethhdr *eth = data;
	struct ipv6hdr *ip6 = (void *)(eth + 1);
	struct udphdr *udp = (void *)(ip6 + 1);
	__u16 owner = 0;

	if ((void *)(udp + 1) > end || eth->h_proto != bpf_htons(ETH_P_IPV6) ||
	    ip6->nexthdr != IPPROTO_UDP || udp->dest != bpf_htons(AURYN_UDP_PORT) ||
	    udp->check != 0 || __builtin_memcmp(ip6->daddr.s6_addr, cfg->locator, 6))
		return 0;

	if (cfg->flow) {
		struct iphdr *ip4 = (void *)(udp + 1);
		struct udphdr *u4 = (void *)(ip4 + 1);
		struct hp_key k = {};
		struct hp_val *v;
		__u32 h, bucket;
		__u64 *slot, now = bpf_ktime_get_coarse_ns();

		if ((void *)(u4 + 1) > end || ip4->version != 4 || ip4->ihl != 5)
			return 0;
		k.vip[10] = k.vip[11] = 0xff;
		k.remote[10] = k.remote[11] = 0xff;
		__builtin_memcpy(k.vip + 12, &ip4->daddr, 4);
		__builtin_memcpy(k.remote + 12, &ip4->saddr, 4);
		k.proto = ip4->protocol;
		k.vip_port = bpf_ntohs(u4->dest);
		k.remote_port = bpf_ntohs(u4->source);

		h = auryn_pair_hash((const __u32 *)k.vip, (const __u32 *)k.remote, cfg->seed);
		bucket = auryn_bucket(h);
		slot = bpf_map_lookup_elem(&hp_ring, &bucket);
		if (slot)
			owner = *slot & 0xfff;

		v = bpf_map_lookup_elem(&hp_flows, &k);
		if (v) {
			count(C_HIT);
			__sync_fetch_and_add(&v->packets, 1);
			__sync_fetch_and_add(&v->bytes, len - OUTER);
			if (now - v->seen >= 1000000000ULL)
				v->seen = now;
		} else {
			struct hp_val nv = { .packets = 1, .bytes = len - OUTER, .seen = now };

			count(C_MISS);
			if (bpf_map_update_elem(&hp_flows, &k, &nv, BPF_NOEXIST))
				count(C_LOST);
		}
	}

	__builtin_memcpy(ip6->daddr.s6_addr, cfg->out, 16);
	if (cfg->flow)
		ip6->daddr.s6_addr16[4] = bpf_htons(0xd000 | owner);
	return 1;
}

SEC("tcx/ingress")
int hairpin_tcx(struct __sk_buff *skb)
{
	__u32 zero = 0;
	struct hp_config *cfg = bpf_map_lookup_elem(&hp_config, &zero);
	void *data, *end;

	if (!cfg)
		return TCX_PASS;
	count(C_RX);
	if (bpf_skb_pull_data(skb, OUTER + 28))
		return TCX_PASS;
	data = (void *)(long)skb->data;
	end = (void *)(long)skb->data_end;
	if (!hairpin(cfg, data, end, skb->len)) {
		count(C_NOT_FABRIC);
		return TCX_PASS;
	}
	count(C_TX);
	return bpf_redirect_neigh(cfg->ifindex, NULL, 0, 0);
}

SEC("xdp")
int hairpin_xdp(struct xdp_md *ctx)
{
	__u32 zero = 0;
	struct hp_config *cfg = bpf_map_lookup_elem(&hp_config, &zero);
	void *data = (void *)(long)ctx->data, *end = (void *)(long)ctx->data_end;

	if (!cfg)
		return XDP_PASS;
	count(C_RX);
	if (!hairpin(cfg, data, end, (__u32)(end - data))) {
		count(C_NOT_FABRIC);
		return XDP_PASS;
	}
	if (data + 12 > end)
		return XDP_PASS;
	__builtin_memcpy(data, cfg->eth, 12);
	count(C_TX);
	return XDP_TX;
}

char LICENSE[] SEC("license") = "Dual BSD/GPL";
