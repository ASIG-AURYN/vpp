/* SPDX-License-Identifier: (GPL-2.0-only OR BSD-2-Clause) */
/*
 * Owner bucket and source hashes. internal/flowkey is the Go twin; the
 * parity vectors in internal/flowkey/testdata come from bpf/tools/hashvec.c,
 * which compiles this file on the host.
 *
 * Addresses are 16 bytes in network order: IPv6, or IPv4 mapped as
 * ::ffff:a.b.c.d. Words are loaded as host-endian __u32; the fabric runs on
 * little-endian CPUs only.
 *
 * The includer provides __u32 and bpf_ntohl.
 */
#ifndef AURYN_FLOWHASH_H
#define AURYN_FLOWHASH_H

#include "jhash.h"

/* Must match flowkey.Buckets. */
#define AURYN_BUCKETS 4096

/* memcmp order of two 16-byte addresses. */
static inline int auryn_addr_cmp(const __u32 *a, const __u32 *b)
{
	for (int i = 0; i < 4; i++) {
		__u32 x = bpf_ntohl(a[i]), y = bpf_ntohl(b[i]);

		if (x != y)
			return x < y ? -1 : 1;
	}
	return 0;
}

/*
 * Symmetric: both directions of a flow hash the same. Ports are left out so
 * NAT, fragments and ICMP errors never change a flow's owner.
 */
static inline __u32 auryn_pair_hash(const __u32 *a, const __u32 *b, __u32 seed)
{
	const __u32 *lo = a, *hi = b;
	__u32 k[8];

	if (auryn_addr_cmp(a, b) > 0) {
		lo = b;
		hi = a;
	}
	for (int i = 0; i < 4; i++) {
		k[i] = lo[i];
		k[4 + i] = hi[i];
	}
	return auryn_jhash2(k, 8, seed);
}

/* Hash of one (already aggregated) source address, for steering. */
static inline __u32 auryn_addr_hash(const __u32 *a, __u32 seed)
{
	return auryn_jhash2(a, 4, seed);
}

static inline __u32 auryn_bucket(__u32 hash)
{
	return hash & (AURYN_BUCKETS - 1);
}

#endif /* AURYN_FLOWHASH_H */
