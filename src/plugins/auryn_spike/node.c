/* SPDX-License-Identifier: Apache-2.0 */
/* auryn_spike: gen, sink and hairpin nodes. See auryn_spike.h. */

#include <auryn_spike/auryn_spike.h>
#include <vppinfra/bihash_template.h>

/* Flow index for a sequence number: a bijection on [0, n) since the
 * multiplier is prime and larger than any n we take, so consecutive packets
 * land on scattered flows rather than walking the table in order. */
static_always_inline u32
auryn_spike_flow_of (u64 seq, u32 n)
{
  if (n <= 1)
    return 0;
  return (u32) (((seq % n) * 2654435761ULL) % n);
}

VLIB_NODE_FN (auryn_spike_gen_node)
(vlib_main_t *vm, vlib_node_runtime_t *node, vlib_frame_t *frame)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  auryn_spike_thread_t *pt;
  u32 bis[VLIB_FRAME_SIZE];
  vlib_buffer_t *bufs[VLIB_FRAME_SIZE];
  u32 n = VLIB_FRAME_SIZE, i;
  u16 len = sm->gen_frame_len;
  u64 now_ns;

  if (PREDICT_FALSE (!sm->gen_running))
    return 0;
  pt = vec_elt_at_index (sm->per_thread, vm->thread_index);

  if (sm->gen_rate_per_thread > 0)
    {
      f64 now = vlib_time_now (vm);
      f64 avail = pt->credit + (now - pt->last) * sm->gen_rate_per_thread;

      pt->last = now;
      if (avail > VLIB_FRAME_SIZE)
	avail = VLIB_FRAME_SIZE;
      n = (u32) avail;
      pt->credit = avail - n;
      if (n == 0)
	return 0;
    }

  n = vlib_buffer_alloc (vm, bis, n);
  if (PREDICT_FALSE (n == 0))
    return 0;
  vlib_get_buffers (vm, bis, bufs, n);

  /* CLOCK_MONOTONIC, once a frame: on GCP's VMs VPP doubts its own TSC
   * rate (it rejected a 42% change), so the TSC isn't trusted for time. */
  now_ns = unix_time_now_nsec ();
  for (i = 0; i < n; i++)
    {
      vlib_buffer_t *b = bufs[i];
      u8 *p = vlib_buffer_get_current (b);
      u64 seq = pt->seq++;
      u32 f = auryn_spike_flow_of (seq, sm->gen_flows);
      ip4_header_t *ip4 = (ip4_header_t *) (p + AURYN_SPIKE_OUTER);
      udp_header_t *u4 = (udp_header_t *) (ip4 + 1);
      auryn_spike_stamp_t *st = (auryn_spike_stamp_t *) (p + AURYN_SPIKE_PAYLOAD);

      clib_memcpy_fast (p, sm->gen_template, AURYN_SPIKE_TEMPLATE);
      b->current_length = len;
      vnet_buffer (b)->sw_if_index[VLIB_RX] = sm->gen_sw_if_index;
      vnet_buffer (b)->sw_if_index[VLIB_TX] = sm->gen_sw_if_index;

      /* Outer entropy, as auryn_entropy_port: 49152 to 65535. */
      if (!sm->gen_fixed_sport)
	*(u16 *) (p + 54) = clib_host_to_net_u16 (0xc000 | (f & 0x3fff));

      /* Inner flow: 198.18.0.0/15 destinations, then source ports. */
      ip4->dst_address.as_u32 = clib_host_to_net_u32 (0xc6120000 | (f & 0x1ffff));
      ip4->checksum = ip4_header_checksum (ip4);
      u4->src_port = clib_host_to_net_u16 (1024 + ((f >> 17) % 60000));

      st->magic = AURYN_SPIKE_MAGIC;
      st->seq = (u32) seq;
      st->ns = now_ns;
    }

  vlib_buffer_enqueue_to_single_next (vm, node, bis, sm->gen_next, n);
  pt->tx += n;
  return n;
}

VLIB_NODE_FN (auryn_spike_sink_node)
(vlib_main_t *vm, vlib_node_runtime_t *node, vlib_frame_t *frame)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  auryn_spike_thread_t *pt = vec_elt_at_index (sm->per_thread, vm->thread_index);
  vlib_buffer_t *bufs[VLIB_FRAME_SIZE], **b = bufs;
  u32 *from = vlib_frame_vector_args (frame);
  u32 n = frame->n_vectors, i;
  u64 now = unix_time_now_nsec ();

  vlib_get_buffers (vm, from, bufs, n);
  for (i = 0; i < n; i++)
    {
      u8 *p = vlib_buffer_get_current (b[i]);
      auryn_spike_stamp_t *st = (auryn_spike_stamp_t *) (p + AURYN_SPIKE_PAYLOAD);
      u64 ns, k;

      if (PREDICT_FALSE (b[i]->current_length < AURYN_SPIKE_MIN_FRAME ||
			 st->magic != AURYN_SPIKE_MAGIC))
	{
	  pt->rx_bad++;
	  continue;
	}
      ns = now > st->ns ? now - st->ns : 0;
      k = ns / AURYN_SPIKE_HIST_NS;
      if (k >= AURYN_SPIKE_HIST_N)
	k = AURYN_SPIKE_HIST_N - 1;
      pt->hist[k]++;
      pt->rx++;
      pt->rx_bytes += b[i]->current_length;
    }
  vlib_buffer_free (vm, from, n);
  return n;
}

typedef enum
{
  AURYN_SPIKE_HP_NEXT_DROP,
  AURYN_SPIKE_HP_N_NEXT,
} auryn_spike_hp_next_t;

/* The fabric's checks, as auryn-fabric-input would make them. */
static_always_inline int
auryn_spike_is_fabric (const auryn_spike_main_t *sm, const u8 *p, u32 len)
{
  const ethernet_header_t *e = (const ethernet_header_t *) p;
  const ip6_header_t *ip6 = (const ip6_header_t *) (p + 14);
  const udp_header_t *u = (const udp_header_t *) (p + 54);

  if (PREDICT_FALSE (len < AURYN_SPIKE_OUTER + 20))
    return 0;
  if (PREDICT_FALSE (e->type != clib_host_to_net_u16 (ETHERNET_TYPE_IP6)))
    return 0;
  if (PREDICT_FALSE (ip6->protocol != IP_PROTOCOL_UDP))
    return 0;
  if (PREDICT_FALSE (u->dst_port != clib_host_to_net_u16 (AURYN_SPIKE_PORT) || u->checksum != 0))
    return 0;
  return clib_memcmp (ip6->dst_address.as_u8, sm->hp_locator, 6) == 0;
}

/* flow_ingress's ingress key: vip = inner dst, remote = inner src, both
 * mapped ::ffff:a.b.c.d, then ports, protocol and scope. 40 bytes. */
typedef struct
{
  u8 vip[16];
  u8 remote[16];
  u16 vip_port;
  u16 remote_port;
  u8 proto;
  u8 scope;
  u16 scope_id;
} __clib_packed auryn_spike_key_t;

STATIC_ASSERT_SIZEOF (auryn_spike_key_t, 40);

static_always_inline int
auryn_spike_key (const u8 *p, u32 len, auryn_spike_key_t *k)
{
  const ip4_header_t *ip4 = (const ip4_header_t *) (p + AURYN_SPIKE_OUTER);
  const udp_header_t *u = (const udp_header_t *) (ip4 + 1);

  if (PREDICT_FALSE (len < AURYN_SPIKE_OUTER + AURYN_SPIKE_INNER_HDRS))
    return 0;
  if (PREDICT_FALSE (ip4->ip_version_and_header_length != 0x45))
    return 0;
  clib_memset_u8 (k, 0, sizeof (*k));
  k->vip[10] = k->vip[11] = 0xff;
  k->remote[10] = k->remote[11] = 0xff;
  clib_memcpy_fast (k->vip + 12, &ip4->dst_address, 4);
  clib_memcpy_fast (k->remote + 12, &ip4->src_address, 4);
  k->proto = ip4->protocol;
  if (ip4->protocol == IP_PROTOCOL_UDP || ip4->protocol == IP_PROTOCOL_TCP)
    {
      k->vip_port = clib_net_to_host_u16 (u->dst_port);
      k->remote_port = clib_net_to_host_u16 (u->src_port);
    }
  return 1;
}

static_always_inline u32
auryn_spike_lookup (auryn_spike_main_t *sm, auryn_spike_thread_t *pt,
		    clib_bihash_kv_40_8_t *kv, u64 hash)
{
  clib_bihash_kv_40_8_t q = *kv;
  u32 idx;
  int rv;

  if (clib_bihash_search_inline_with_hash_40_8 (&sm->flows, hash, &q) == 0)
    {
      pt->hp_hit++;
      return (u32) q.value;
    }

  /* A miss inserts, as an instance's first packet would, without
   * overwriting: the BPF_NOEXIST of do_from_inst's insert loop. */
  pt->hp_miss++;
  idx = clib_atomic_fetch_add (&sm->n_flow_vals, 1);
  if (PREDICT_FALSE (idx >= sm->flow_vals_max))
    {
      pt->hp_insert_lost++;
      return ~0;
    }
  kv->value = idx;
  rv = clib_bihash_add_del_40_8 (&sm->flows, kv, 2 /* add, don't overwrite */);
  if (rv == -2)
    {
      /* Another worker made it first: follow its flow. */
      q = *kv;
      if (clib_bihash_search_inline_with_hash_40_8 (&sm->flows, hash, &q) == 0)
	return (u32) q.value;
      pt->hp_insert_lost++;
      return ~0;
    }
  return rv == 0 ? idx : ~0;
}

VLIB_NODE_FN (auryn_spike_hairpin_node)
(vlib_main_t *vm, vlib_node_runtime_t *node, vlib_frame_t *frame)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  auryn_spike_thread_t *pt = vec_elt_at_index (sm->per_thread, vm->thread_index);
  vlib_buffer_t *bufs[VLIB_FRAME_SIZE], **b = bufs;
  u16 nexts[VLIB_FRAME_SIZE];
  u8 ok[VLIB_FRAME_SIZE];
  u16 owner[VLIB_FRAME_SIZE];
  u64 hashes[VLIB_FRAME_SIZE];
  clib_bihash_kv_40_8_t kvs[VLIB_FRAME_SIZE];
  u32 *from = vlib_frame_vector_args (frame);
  u32 n = frame->n_vectors, i;
  int flow = sm->hp_mode == AURYN_SPIKE_HP_FLOW;
  u64 now_s = (u64) vlib_time_now (vm);

  vlib_get_buffers (vm, from, bufs, n);
  pt->hp_rx += n;

  /* Pass 1: parse, key, hash, owner. The next packets' data is prefetched
   * four ahead. */
  for (i = 0; i < n; i++)
    {
      u8 *p;

      if (i + 4 < n)
	{
	  vlib_prefetch_buffer_header (b[i + 4], LOAD);
	  clib_prefetch_load (vlib_buffer_get_current (b[i + 4]));
	  clib_prefetch_load ((u8 *) vlib_buffer_get_current (b[i + 4]) + 64);
	}
      p = vlib_buffer_get_current (b[i]);
      ok[i] = auryn_spike_is_fabric (sm, p, b[i]->current_length);
      if (PREDICT_FALSE (!ok[i]))
	{
	  nexts[i] = AURYN_SPIKE_HP_NEXT_DROP;
	  pt->hp_not_fabric++;
	  continue;
	}
      nexts[i] = sm->hp_next;
      owner[i] = 0;
      if (flow)
	{
	  auryn_spike_key_t *k = (auryn_spike_key_t *) kvs[i].key;
	  u32 h;

	  if (!auryn_spike_key (p, b[i]->current_length, k))
	    {
	      ok[i] = 0;
	      nexts[i] = AURYN_SPIKE_HP_NEXT_DROP;
	      pt->hp_not_fabric++;
	      continue;
	    }
	  /* The owner, as the edge and flow node find it. */
	  h = auryn_pair_hash ((const u32 *) k->vip, (const u32 *) k->remote, sm->hp_seed);
	  owner[i] = (u16) (sm->ring[auryn_bucket (h)] & 0xfff);
	  hashes[i] = clib_bihash_hash_40_8 (&kvs[i]);
	}
    }

  /* Pass 2: lookups, staged: bucket eight ahead, its data four ahead. */
  if (flow)
    for (i = 0; i < n; i++)
      {
	u32 idx;

	if (i + 8 < n && ok[i + 8])
	  clib_bihash_prefetch_bucket_40_8 (&sm->flows, hashes[i + 8]);
	if (i + 4 < n && ok[i + 4])
	  clib_bihash_prefetch_data_40_8 (&sm->flows, hashes[i + 4]);
	if (!ok[i])
	  continue;
	idx = auryn_spike_lookup (sm, pt, &kvs[i], hashes[i]);
	if (PREDICT_TRUE (idx != ~0))
	  {
	    auryn_spike_flow_t *fv = sm->flow_vals + idx;

	    clib_atomic_fetch_add_relax (&fv->packets, 1);
	    clib_atomic_fetch_add_relax (&fv->bytes, b[i]->current_length - AURYN_SPIKE_OUTER);
	    if (now_s != fv->seen)
	      fv->seen = now_s;
	  }
      }

  /* Pass 3: the rewrite. The outer destination becomes the next SID, with
   * the owner in slot 3 so the write depends on the lookup; the Ethernet
   * header is the next hop's. Nothing else changes: no hop limit, no
   * checksum, as a flow node's forward(). */
  for (i = 0; i < n; i++)
    {
      u8 *p;
      ip6_header_t *ip6;

      if (!ok[i])
	continue;
      p = vlib_buffer_get_current (b[i]);
      ip6 = (ip6_header_t *) (p + 14);
      clib_memcpy_fast (p, sm->hp_eth, 12);
      ip6->dst_address = sm->hp_out;
      if (flow)
	ip6->dst_address.as_u16[4] = clib_host_to_net_u16 (0xd000 | owner[i]);
      vnet_buffer (b[i])->sw_if_index[VLIB_TX] = sm->hp_tx_sw_if_index;
      pt->hp_tx++;
    }

  vlib_buffer_enqueue_to_next (vm, node, from, nexts, n);
  return n;
}

#ifndef CLIB_MARCH_VARIANT
VLIB_REGISTER_NODE (auryn_spike_gen_node) = {
  .name = "auryn-spike-gen",
  .type = VLIB_NODE_TYPE_INPUT,
  .state = VLIB_NODE_STATE_DISABLED,
  .n_next_nodes = 1,
  .next_nodes = { [0] = "error-drop" },
};

VLIB_REGISTER_NODE (auryn_spike_sink_node) = {
  .name = "auryn-spike-sink",
  .vector_size = sizeof (u32),
  .type = VLIB_NODE_TYPE_INTERNAL,
  .n_next_nodes = 1,
  .next_nodes = { [0] = "error-drop" },
};

VLIB_REGISTER_NODE (auryn_spike_hairpin_node) = {
  .name = "auryn-spike-hairpin",
  .vector_size = sizeof (u32),
  .type = VLIB_NODE_TYPE_INTERNAL,
  .n_next_nodes = AURYN_SPIKE_HP_N_NEXT,
  .next_nodes = { [AURYN_SPIKE_HP_NEXT_DROP] = "error-drop" },
};
#endif
