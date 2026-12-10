// SPDX-License-Identifier: (GPL-2.0-only OR BSD-2-Clause)
/*
 * auryn_xdp: the classifier PROPOSAL.md's Appendix D designs, for the spikes.
 *
 * Fabric traffic (IPv6, UDP to 6080, to one of the node's locators: the
 * first 6 bytes of the destination, block and slot 1) goes to VPP's AF_XDP
 * socket on this queue. On a circuit NIC, so does what xdp_dst holds, but a
 * health probe (TCP to health_port from xdp_health). Everything else goes to
 * the kernel.
 *
 * If no socket is in xsks_map for the queue, what is VPP's is dropped, not
 * passed: bpf_redirect_map's fallback is XDP_DROP. Counters tell the three
 * outcomes apart, which is what M9 reads.
 *
 * VPP's af_xdp loads this with "prog"; it needs the map named xsks_map
 * (src/plugins/af_xdp/device.c). The other maps are pinned by name under
 * /sys/fs/bpf so the spike scripts can write and read them.
 */
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/in.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <linux/tcp.h>
#include <linux/udp.h>
#include <bpf/bpf_endian.h>
#include <bpf/bpf_helpers.h>

/*
 * Maps are pinned by name under libbpf's default root, /sys/fs/bpf, which
 * is root's alone: a VPP that isn't root can't pin there, and VPP's af_xdp
 * can't set another root. AURYN_XDP_NO_PIN builds the same program with
 * nothing pinned (auryn_xdp_nopin.o), whose maps are reached by ID (M5).
 */
#ifdef AURYN_XDP_NO_PIN
#define PIN __uint(pinning, LIBBPF_PIN_NONE)
#else
#define PIN __uint(pinning, LIBBPF_PIN_BY_NAME)
#endif

#define AURYN_UDP_PORT 6080
#define MAX_LOCATORS 4

#define F_CIRCUIT 1 /* this NIC is an edge's attachment circuit */

struct auryn_xdp_config {
	__u8 locator[MAX_LOCATORS][6];
	__u32 n_locators;
	__u32 flags;
	__u16 health_port;
	__u16 pad;
};

struct auryn_xdp_dst_key {
	__u32 prefixlen;
	__u8 addr[16]; /* IPv6, or IPv4 as ::ffff:a.b.c.d */
};

enum {
	C_TO_VPP,
	C_NO_SOCKET,
	C_TO_KERNEL,
	C_HEALTH,
	C_MAX,
};

struct {
	__uint(type, BPF_MAP_TYPE_XSKMAP);
	__uint(max_entries, 64);
	__type(key, __u32);
	__type(value, __u32);
} xsks_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, struct auryn_xdp_config);
	PIN;
} auryn_xdp_config SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 1 << 13);
	__type(key, struct auryn_xdp_dst_key);
	__type(value, __u8);
	PIN;
} auryn_xdp_dst SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 64);
	__type(key, struct auryn_xdp_dst_key);
	__type(value, __u8);
	PIN;
} auryn_xdp_health SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, C_MAX);
	__type(key, __u32);
	__type(value, __u64);
	PIN;
} auryn_xdp_counters SEC(".maps");

static __always_inline void count(__u32 c)
{
	__u64 *v = bpf_map_lookup_elem(&auryn_xdp_counters, &c);

	if (v)
		*v += 1;
}

static __always_inline int to_vpp(struct xdp_md *ctx)
{
	int rv = bpf_redirect_map(&xsks_map, ctx->rx_queue_index, XDP_DROP);

	count(rv == XDP_REDIRECT ? C_TO_VPP : C_NO_SOCKET);
	return rv;
}

static __always_inline int to_kernel(void)
{
	count(C_TO_KERNEL);
	return XDP_PASS;
}

static __always_inline int is_locator(const struct auryn_xdp_config *cfg, const __u8 *dst)
{
#pragma unroll
	for (int i = 0; i < MAX_LOCATORS; i++) {
		if (i >= cfg->n_locators)
			return 0;
		if (__builtin_memcmp(dst, cfg->locator[i], 6) == 0)
			return 1;
	}
	return 0;
}

/* A circuit NIC's packet: a destination the fabric takes, not a probe. */
static __always_inline int circuit(struct xdp_md *ctx, const struct auryn_xdp_config *cfg,
				   const __u8 *src, const __u8 *dst, __u8 proto, void *l4,
				   void *end)
{
	struct auryn_xdp_dst_key k = { .prefixlen = 128 };

	__builtin_memcpy(k.addr, dst, 16);
	if (!bpf_map_lookup_elem(&auryn_xdp_dst, &k))
		return to_kernel();
	if (proto == IPPROTO_TCP && cfg->health_port) {
		struct tcphdr *t = l4;

		if ((void *)(t + 1) <= end && t->dest == bpf_htons(cfg->health_port)) {
			__builtin_memcpy(k.addr, src, 16);
			if (bpf_map_lookup_elem(&auryn_xdp_health, &k)) {
				count(C_HEALTH);
				return XDP_PASS;
			}
		}
	}
	return to_vpp(ctx);
}

SEC("xdp")
int auryn_xdp(struct xdp_md *ctx)
{
	void *data = (void *)(long)ctx->data, *end = (void *)(long)ctx->data_end;
	struct ethhdr *eth = data;
	__u32 zero = 0;
	struct auryn_xdp_config *cfg = bpf_map_lookup_elem(&auryn_xdp_config, &zero);

	if (!cfg || (void *)(eth + 1) > end)
		return to_kernel();

	if (eth->h_proto == bpf_htons(ETH_P_IPV6)) {
		struct ipv6hdr *ip6 = (void *)(eth + 1);
		struct udphdr *udp = (void *)(ip6 + 1);

		if ((void *)(ip6 + 1) > end)
			return to_kernel();
		if (ip6->nexthdr == IPPROTO_UDP && (void *)(udp + 1) <= end &&
		    udp->dest == bpf_htons(AURYN_UDP_PORT) &&
		    is_locator(cfg, ip6->daddr.s6_addr))
			return to_vpp(ctx);
		if (cfg->flags & F_CIRCUIT)
			return circuit(ctx, cfg, ip6->saddr.s6_addr, ip6->daddr.s6_addr,
				       ip6->nexthdr, ip6 + 1, end);
		return to_kernel();
	}

	if (eth->h_proto == bpf_htons(ETH_P_IP) && (cfg->flags & F_CIRCUIT)) {
		struct iphdr *ip = (void *)(eth + 1);
		__u8 s[16] = { [10] = 0xff, [11] = 0xff }, d[16] = { [10] = 0xff, [11] = 0xff };

		if ((void *)(ip + 1) > end || ip->ihl < 5)
			return to_kernel();
		__builtin_memcpy(s + 12, &ip->saddr, 4);
		__builtin_memcpy(d + 12, &ip->daddr, 4);
		return circuit(ctx, cfg, s, d, ip->protocol, (void *)ip + ip->ihl * 4, end);
	}

	return to_kernel();
}

char LICENSE[] SEC("license") = "Dual BSD/GPL";
