/* SPDX-License-Identifier: Apache-2.0 */
/*
 * auryn_spike: the LPM micro-benchmark (PROPOSAL.md's M10).
 *
 * Loads a file of prefixes, one "a.b.c.d/n" or "x:y::/n" a line, and times
 * lookups of random hosts inside the loaded prefixes, so every lookup takes
 * the path a real packet's would. The forms it compares:
 *
 *   IPv4 in an ip4_mtrie_16 (a 64Ki-leaf root ply, then 8-bit plies: three
 *   loads) and in an ip4_mtrie_8 (8-bit plies throughout: four loads, but a
 *   1 KiB root), and what each costs in memory, empty and full;
 *
 *   IPv6 in one bihash keyed by (length, masked address), probed once per
 *   length present, longest first: the proposal's first design;
 *
 *   IPv6 with a first level keyed by the top 32 bits that holds the lengths
 *   present under each /32, so a lookup probes those, and then the lengths
 *   shorter than /32: the proposal's contingency;
 *
 *   IPv4 mapped (::ffff:a.b.c.d/96+n) into that same two-level IPv6 form, as
 *   one table for both families would hold it.
 */

#include <arpa/inet.h>
#include <auryn_spike/auryn_spike.h>
#include <vnet/ip/ip4_mtrie.h>
#include <vppinfra/bihash_24_8.h>
#include <vppinfra/bihash_template.h>
#include <vppinfra/bihash_template.c>
#include <vppinfra/bihash_8_16.h>
#include <vppinfra/bihash_template.h>
#include <vppinfra/bihash_template.c>
#include <vppinfra/random.h>

/* One IPv6 table, both forms: h by (length, masked address); l1 by the top
 * 32 bits, a bitmap of the lengths 32 to 128 under that /32 (bit len - 32). */
typedef struct
{
  clib_bihash_24_8_t h;
  clib_bihash_8_16_t l1;
  u8 lengths[129]; /* every length present, longest first */
  u8 n_lengths;
  u8 shorts[32]; /* the lengths shorter than /32, longest first */
  u8 n_shorts;
  u8 present[129];
  u64 probes;
} auryn_spike_v6_t;

static_always_inline void
auryn_spike_mask6 (const ip6_address_t *a, u32 len, u64 *hi, u64 *lo)
{
  u64 h = clib_net_to_host_u64 (a->as_u64[0]), l = clib_net_to_host_u64 (a->as_u64[1]);

  if (len < 64)
    {
      h = len ? h & (~0ULL << (64 - len)) : 0;
      l = 0;
    }
  else if (len < 128)
    l = len > 64 ? l & (~0ULL << (128 - len)) : 0;
  *hi = h;
  *lo = l;
}

static void
auryn_spike_v6_init (auryn_spike_v6_t *t, char *name)
{
  clib_memset (t, 0, sizeof (*t));
  clib_bihash_init_24_8 (&t->h, name, 1 << 18, 256 << 20);
  clib_bihash_init_8_16 (&t->l1, name, 1 << 16, 64 << 20);
}

static void
auryn_spike_v6_free (auryn_spike_v6_t *t)
{
  clib_bihash_free_24_8 (&t->h);
  clib_bihash_free_8_16 (&t->l1);
}

static void
auryn_spike_v6_add (auryn_spike_v6_t *t, const ip6_address_t *a, u32 len, u32 value)
{
  clib_bihash_kv_24_8_t kv;

  auryn_spike_mask6 (a, len, &kv.key[0], &kv.key[1]);
  kv.key[2] = len;
  kv.value = value;
  clib_bihash_add_del_24_8 (&t->h, &kv, 1);
  t->present[len] = 1;
  if (len >= 32)
    {
      clib_bihash_kv_8_16_t k1 = { .key = clib_net_to_host_u32 (a->as_u32[0]) };

      if (clib_bihash_search_8_16 (&t->l1, &k1, &k1))
	k1.value[0] = k1.value[1] = 0;
      k1.value[(len - 32) / 64] |= 1ULL << ((len - 32) % 64);
      clib_bihash_add_del_8_16 (&t->l1, &k1, 1);
    }
}

/* After the last add: the length lists, longest first. */
static void
auryn_spike_v6_done (auryn_spike_v6_t *t)
{
  u32 i;

  t->n_lengths = t->n_shorts = 0;
  for (i = 129; i-- > 0;)
    if (t->present[i])
      {
	t->lengths[t->n_lengths++] = i;
	if (i < 32)
	  t->shorts[t->n_shorts++] = i;
      }
}

static_always_inline int
auryn_spike_probe6 (auryn_spike_v6_t *t, const ip6_address_t *a, u32 len, u32 *result)
{
  clib_bihash_kv_24_8_t kv;

  auryn_spike_mask6 (a, len, &kv.key[0], &kv.key[1]);
  kv.key[2] = len;
  t->probes++;
  if (clib_bihash_search_24_8 (&t->h, &kv, &kv))
    return 0;
  *result = (u32) kv.value;
  return 1;
}

static_always_inline u32
auryn_spike_lookup6 (auryn_spike_v6_t *t, const ip6_address_t *a)
{
  u32 i, r;

  for (i = 0; i < t->n_lengths; i++)
    if (auryn_spike_probe6 (t, a, t->lengths[i], &r))
      return r;
  return ~0;
}

static_always_inline u32
auryn_spike_lookup6_2l (auryn_spike_v6_t *t, const ip6_address_t *a)
{
  clib_bihash_kv_8_16_t kv;
  u32 i, r;
  int w;

  kv.key = clib_net_to_host_u32 (a->as_u32[0]);
  t->probes++;
  if (clib_bihash_search_8_16 (&t->l1, &kv, &kv) == 0)
    for (w = 1; w >= 0; w--)
      {
	u64 m = kv.value[w];

	while (m)
	  {
	    u32 bit = 63 - count_leading_zeros (m);

	    m &= ~(1ULL << bit);
	    if (auryn_spike_probe6 (t, a, 32 + 64 * w + bit, &r))
	      return r;
	  }
      }
  for (i = 0; i < t->n_shorts; i++)
    if (auryn_spike_probe6 (t, a, t->shorts[i], &r))
      return r;
  return ~0;
}

static_always_inline u32
auryn_spike_lookup4_16 (const ip4_mtrie_16_t *m, const ip4_address_t *a)
{
  ip4_mtrie_leaf_t leaf = ip4_mtrie_16_lookup_step_one (m, a);

  leaf = ip4_mtrie_16_lookup_step (leaf, a, 2);
  leaf = ip4_mtrie_16_lookup_step (leaf, a, 3);
  return ip4_mtrie_leaf_get_adj_index (leaf);
}

static_always_inline u32
auryn_spike_lookup4_8 (const ip4_mtrie_8_t *m, const ip4_address_t *a)
{
  ip4_mtrie_leaf_t leaf = ip4_mtrie_8_lookup_step_one (m, a);

  leaf = ip4_mtrie_8_lookup_step (leaf, a, 1);
  leaf = ip4_mtrie_8_lookup_step (leaf, a, 2);
  leaf = ip4_mtrie_8_lookup_step (leaf, a, 3);
  return ip4_mtrie_leaf_get_adj_index (leaf);
}

static void
auryn_spike_map4 (const ip4_address_t *a4, ip6_address_t *a6)
{
  clib_memset (a6, 0, sizeof (*a6));
  a6->as_u16[5] = 0xffff;
  a6->as_u32[3] = a4->as_u32;
}

/* The state, on the heap: an ip4_mtrie_16_t's root ply alone is 256 KiB,
 * far more than a VPP process's stack. */
typedef struct
{
  ip4_mtrie_16_t m16;
  ip4_mtrie_8_t m8;
  auryn_spike_v6_t v6;
  auryn_spike_v6_t mapped4;
} auryn_spike_lpm_t;

#define TIME(label, expr)                                                     \
  do                                                                          \
    {                                                                         \
      u64 _t0 = clib_cpu_time_now (), _t1;                                    \
      for (i = 0; i < lookups; i++)                                           \
	sink += (expr);                                                       \
      _t1 = clib_cpu_time_now ();                                             \
      vlib_cli_output (vm, label "_ns_per_lookup %.1f",                      \
		       (f64) (_t1 - _t0) * sm->ns_per_clock / lookups);       \
    }                                                                         \
  while (0)

static clib_error_t *
auryn_spike_lpm_command_fn (vlib_main_t *vm, unformat_input_t *input, vlib_cli_command_t *cmd)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  auryn_spike_lpm_t *t = 0;
  u8 *file = 0;
  u32 lookups = 10000000, n4 = 0, n6 = 0, i, seed = 0x5eed;
  ip4_address_t *p4 = 0, *q4 = 0;
  ip6_address_t *p6 = 0, *q6 = 0, *q4m = 0;
  u8 *l4 = 0, *l6 = 0;
  char line[256];
  FILE *f;
  u64 sink = 0;
  const u32 n_queries = 1 << 20;
  clib_error_t *err = 0;

  while (unformat_check_input (input) != UNFORMAT_END_OF_INPUT)
    {
      if (unformat (input, "file %s", &file))
	;
      else if (unformat (input, "lookups %u", &lookups))
	;
      else
	return clib_error_return (0, "unknown input `%U'", format_unformat_error, input);
    }
  if (!file)
    return clib_error_return (0, "file is required");
  vec_add1 (file, 0);
  f = fopen ((char *) file, "r");
  if (!f)
    {
      err = clib_error_return_unix (0, "fopen %s", file);
      goto done;
    }

  t = clib_mem_alloc_aligned (sizeof (*t), CLIB_CACHE_LINE_BYTES);
  clib_memset (t, 0, sizeof (*t));
  ip4_mtrie_16_init (&t->m16);
  ip4_mtrie_8_init (&t->m8);
  vlib_cli_output (vm, "v4_mtrie16_empty_bytes %llu", (u64) ip4_mtrie_16_memory_usage (&t->m16));
  vlib_cli_output (vm, "v4_mtrie8_empty_bytes %llu", (u64) ip4_mtrie_8_memory_usage (&t->m8));
  auryn_spike_v6_init (&t->v6, "auryn-spike-lpm6");
  auryn_spike_v6_init (&t->mapped4, "auryn-spike-lpm4m");

  while (fgets (line, sizeof (line), f))
    {
      char *slash = strchr (line, '/');
      u32 len;

      if (!slash)
	continue;
      *slash = 0;
      len = atoi (slash + 1);
      if (strchr (line, ':'))
	{
	  ip6_address_t a;

	  if (len > 128 || inet_pton (AF_INET6, line, &a) != 1)
	    continue;
	  auryn_spike_v6_add (&t->v6, &a, len, n6);
	  vec_add1 (p6, a);
	  vec_add1 (l6, len);
	  n6++;
	}
      else
	{
	  ip4_address_t a;
	  ip6_address_t m;

	  if (len > 32 || inet_pton (AF_INET, line, &a) != 1)
	    continue;
	  a.as_u32 &= len ? clib_host_to_net_u32 (~0U << (32 - len)) : 0;
	  ip4_mtrie_16_route_add (&t->m16, &a, len, n4);
	  ip4_mtrie_8_route_add (&t->m8, &a, len, n4);
	  auryn_spike_map4 (&a, &m);
	  auryn_spike_v6_add (&t->mapped4, &m, 96 + len, n4);
	  vec_add1 (p4, a);
	  vec_add1 (l4, len);
	  n4++;
	}
    }
  fclose (f);
  auryn_spike_v6_done (&t->v6);
  auryn_spike_v6_done (&t->mapped4);
  vlib_cli_output (vm, "loaded_v4 %u", n4);
  vlib_cli_output (vm, "loaded_v6 %u", n6);
  vlib_cli_output (vm, "v6_lengths %u", t->v6.n_lengths);
  vlib_cli_output (vm, "v6_shorter_than_32 %u", t->v6.n_shorts);
  vlib_cli_output (vm, "v4_lengths %u", t->mapped4.n_lengths);

  /* Queries: a random host inside a random loaded prefix. */
  vec_validate (q4, n_queries - 1);
  vec_validate (q4m, n_queries - 1);
  vec_validate (q6, n_queries - 1);
  for (i = 0; i < n_queries; i++)
    {
      if (n4)
	{
	  u32 k = random_u32 (&seed) % n4, len = l4[k];
	  u32 host = len < 32 ? random_u32 (&seed) & (~0U >> len) : 0;

	  q4[i].as_u32 = p4[k].as_u32 | clib_host_to_net_u32 (host);
	  auryn_spike_map4 (&q4[i], &q4m[i]);
	}
      if (n6)
	{
	  u32 k = random_u32 (&seed) % n6, len = l6[k];
	  u64 hi, lo, rh = ((u64) random_u32 (&seed) << 32) | random_u32 (&seed);
	  u64 rl = ((u64) random_u32 (&seed) << 32) | random_u32 (&seed);

	  auryn_spike_mask6 (&p6[k], len, &hi, &lo);
	  if (len < 64)
	    {
	      hi |= len ? rh & (~0ULL >> len) : rh;
	      lo = rl;
	    }
	  else if (len < 128)
	    lo |= len > 64 ? rl & (~0ULL >> (len - 64)) : rl;
	  q6[i].as_u64[0] = clib_host_to_net_u64 (hi);
	  q6[i].as_u64[1] = clib_host_to_net_u64 (lo);
	}
    }

  if (n4)
    {
      vlib_cli_output (vm, "v4_mtrie16_bytes %llu", (u64) ip4_mtrie_16_memory_usage (&t->m16));
      vlib_cli_output (vm, "v4_mtrie8_bytes %llu", (u64) ip4_mtrie_8_memory_usage (&t->m8));
      TIME ("v4_mtrie16", auryn_spike_lookup4_16 (&t->m16, &q4[i & (n_queries - 1)]));
      TIME ("v4_mtrie8", auryn_spike_lookup4_8 (&t->m8, &q4[i & (n_queries - 1)]));
      t->mapped4.probes = 0;
      TIME ("v4_mapped_2level", auryn_spike_lookup6_2l (&t->mapped4, &q4m[i & (n_queries - 1)]));
      vlib_cli_output (vm, "v4_mapped_2level_probes_per_lookup %.2f",
		       (f64) t->mapped4.probes / lookups);
    }
  if (n6)
    {
      t->v6.probes = 0;
      TIME ("v6_per_length", auryn_spike_lookup6 (&t->v6, &q6[i & (n_queries - 1)]));
      vlib_cli_output (vm, "v6_per_length_probes_per_lookup %.2f", (f64) t->v6.probes / lookups);
      t->v6.probes = 0;
      TIME ("v6_2level", auryn_spike_lookup6_2l (&t->v6, &q6[i & (n_queries - 1)]));
      vlib_cli_output (vm, "v6_2level_probes_per_lookup %.2f", (f64) t->v6.probes / lookups);
    }
  vlib_cli_output (vm, "checksum %llu", sink);

  auryn_spike_v6_free (&t->v6);
  auryn_spike_v6_free (&t->mapped4);
  /* The mtries' plies stay with the process: freeing them needs every route
   * deleted first, and this is a one-shot benchmark. */

done:
  if (t)
    clib_mem_free (t);
  vec_free (file);
  vec_free (p4);
  vec_free (q4);
  vec_free (q4m);
  vec_free (l4);
  vec_free (p6);
  vec_free (q6);
  vec_free (l6);
  return err;
}

VLIB_CLI_COMMAND (auryn_spike_lpm_command, static) = {
  .path = "auryn spike lpm-bench",
  .short_help = "auryn spike lpm-bench file <prefixes> [lookups <n>]",
  .function = auryn_spike_lpm_command_fn,
};
