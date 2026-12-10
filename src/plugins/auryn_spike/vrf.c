/* SPDX-License-Identifier: Apache-2.0 */
/*
 * auryn_spike: the per-VRF part of M10 ("auryn spike vrf-bench").
 *
 * AURYN writes the martians and its own infrastructure into every VRF's
 * denylist, beside the operators' own entries (ARCHITECTURE.md, flow
 * layer). With up to 16,383 VRFs, that copy is what the tables' memory
 * turns on. Two layouts, built at a given number of VRFs:
 *
 *   copied  every VRF's table holds the martians, the infrastructure and
 *           its operators' entries: today's layout;
 *   shared  one table holds the martians and the infrastructure, and each
 *           VRF's only its operators' entries; a lookup reads both and the
 *           longer match wins.
 *
 * IPv4 in an ip4_mtrie_8 per table (the small-table form the proposal
 * settles on); IPv6 in one bihash keyed by (table, length, masked address)
 * with a first level by (table, /32), as lpm.c's two-level form. Reports the
 * heap each layout takes, and ns a lookup of a random (VRF, address), one in
 * ten inside a listed prefix, the rest random, as a flow's destinations are.
 * Run each VRF count in a fresh VPP: the mtries' plies aren't given back.
 */

#include <auryn_spike/auryn_spike.h>
#include <vnet/ip/ip4_mtrie.h>
#include <vppinfra/bihash_24_8.h>
#include <vppinfra/bihash_template.h>
#include <vppinfra/bihash_8_16.h>
#include <vppinfra/bihash_template.h>
#include <vppinfra/random.h>

/* The lists: shapes like AURYN's, not its contents. */
static const char *martians4[] = {
  "0.0.0.0/8",	      "10.0.0.0/8",	 "100.64.0.0/10",   "127.0.0.0/8",
  "169.254.0.0/16",   "172.16.0.0/12",	 "192.0.0.0/24",    "192.0.2.0/24",
  "192.88.99.0/24",   "192.168.0.0/16",	 "198.18.0.0/15",   "198.51.100.0/24",
  "203.0.113.0/24",   "224.0.0.0/4",	 "240.0.0.0/4",	    "255.255.255.255/32",
  "35.191.0.0/16",    "130.211.0.0/22",	 "35.235.240.0/20", "209.85.204.0/22",
  "199.36.153.8/30",  "199.36.153.4/30", "34.23.0.0/16",    "34.73.0.0/16",
  "35.185.0.0/16",    "35.196.0.0/16",	 "35.227.0.0/16",   "104.196.0.0/14",
};
static const char *martians6[] = {
  "::/128",	  "::1/128",	     "::ffff:0:0/96",	     "64:ff9b::/96",
  "100::/64",	  "2001::/23",	     "2001:db8::/32",	     "2002::/16",
  "fc00::/7",	  "fe80::/10",	     "ff00::/8",	     "5f00::/16",
  "fd20::/20",	  "2600:1901:8001::/48", "2600:2d00:1:b029::/64", "2600:1900::/28",
  "2600:1901::/32", "2600:1902::/32", "2600:1f00::/24",
};

typedef struct
{
  clib_bihash_24_8_t h;
  clib_bihash_8_16_t l1;
  u32 *shorts; /* per table: a bitmap of the lengths 0 to 31 present */
} auryn_spike_v6t_t;

static void
mask6 (const ip6_address_t *a, u32 len, u64 *hi, u64 *lo)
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
v6_add (auryn_spike_v6t_t *t, u32 table, const ip6_address_t *a, u32 len, u32 value)
{
  clib_bihash_kv_24_8_t kv;

  mask6 (a, len, &kv.key[0], &kv.key[1]);
  kv.key[2] = (u64) table << 8 | len;
  kv.value = value;
  clib_bihash_add_del_24_8 (&t->h, &kv, 1);
  if (len >= 32)
    {
      clib_bihash_kv_8_16_t k1 = { .key = (u64) table << 32 | clib_net_to_host_u32 (a->as_u32[0]) };

      if (clib_bihash_search_8_16 (&t->l1, &k1, &k1))
	k1.value[0] = k1.value[1] = 0;
      k1.value[(len - 32) / 64] |= 1ULL << ((len - 32) % 64);
      clib_bihash_add_del_8_16 (&t->l1, &k1, 1);
    }
  else
    {
      vec_validate (t->shorts, table);
      t->shorts[table] |= 1U << len;
    }
}

static_always_inline int
v6_probe (auryn_spike_v6t_t *t, u32 table, const ip6_address_t *a, u32 len, u32 *r)
{
  clib_bihash_kv_24_8_t kv;

  mask6 (a, len, &kv.key[0], &kv.key[1]);
  kv.key[2] = (u64) table << 8 | len;
  if (clib_bihash_search_24_8 (&t->h, &kv, &kv))
    return 0;
  *r = (u32) kv.value;
  return 1;
}

/* The longest match in one table: (len << 24 | id) + 1, or 0. */
static_always_inline u32
v6_lookup (auryn_spike_v6t_t *t, u32 table, const ip6_address_t *a)
{
  clib_bihash_kv_8_16_t kv = { .key = (u64) table << 32 | clib_net_to_host_u32 (a->as_u32[0]) };
  u32 r, m;
  int w;

  if (clib_bihash_search_8_16 (&t->l1, &kv, &kv) == 0)
    for (w = 1; w >= 0; w--)
      {
	u64 b = kv.value[w];

	while (b)
	  {
	    u32 bit = 63 - count_leading_zeros (b);

	    b &= ~(1ULL << bit);
	    if (v6_probe (t, table, a, 32 + 64 * w + bit, &r))
	      return r;
	  }
      }
  m = table < vec_len (t->shorts) ? t->shorts[table] : 0;
  while (m)
    {
      /* count_leading_zeros counts in a uword: a u32's top bit is 63 - it. */
      u32 len = 63 - count_leading_zeros (m);

      m &= ~(1U << len);
      if (v6_probe (t, table, a, len, &r))
	return r;
    }
  return 0;
}

static_always_inline u32
v4_lookup (const ip4_mtrie_8_t *m, const ip4_address_t *a)
{
  ip4_mtrie_leaf_t leaf = ip4_mtrie_8_lookup_step_one (m, a);

  leaf = ip4_mtrie_8_lookup_step (leaf, a, 1);
  leaf = ip4_mtrie_8_lookup_step (leaf, a, 2);
  leaf = ip4_mtrie_8_lookup_step (leaf, a, 3);
  return ip4_mtrie_leaf_get_adj_index (leaf);
}

static_always_inline u32
longer (u32 a, u32 b)
{
  return (a >> 24) >= (b >> 24) ? a : b;
}

static uword
heap_used (void)
{
  clib_mem_usage_t u;

  clib_mem_get_heap_usage (clib_mem_get_heap (), &u);
  return u.bytes_used;
}

static void
parse4 (const char *s, ip4_address_t *a, u32 *len)
{
  unformat_input_t in;

  unformat_init_string (&in, (char *) s, strlen (s));
  if (!unformat (&in, "%U/%u", unformat_ip4_address, a, len))
    *len = 0;
  unformat_free (&in);
  a->as_u32 &= *len ? clib_host_to_net_u32 (~0U << (32 - *len)) : 0;
}

static void
parse6 (const char *s, ip6_address_t *a, u32 *len)
{
  unformat_input_t in;
  u64 hi, lo;

  unformat_init_string (&in, (char *) s, strlen (s));
  if (!unformat (&in, "%U/%u", unformat_ip6_address, a, len))
    *len = 0;
  unformat_free (&in);
  mask6 (a, *len, &hi, &lo);
  a->as_u64[0] = clib_host_to_net_u64 (hi);
  a->as_u64[1] = clib_host_to_net_u64 (lo);
}

static clib_error_t *
auryn_spike_vrf_command_fn (vlib_main_t *vm, unformat_input_t *input, vlib_cli_command_t *cmd)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  u32 n_vrfs = 100, operators = 5, lookups = 10000000, seed = 0x5eed, i, v, k, len;
  int shared = 0;
  ip4_mtrie_8_t *m4 = 0, global4;
  auryn_spike_v6t_t *t6;
  ip4_address_t *q4 = 0;
  ip6_address_t *q6 = 0;
  u32 *qv = 0;
  const u32 n_queries = 1 << 20;
  uword h0, h1, h2;
  u64 t0, t1, sink = 0;
  f64 build_s;

  while (unformat_check_input (input) != UNFORMAT_END_OF_INPUT)
    {
      if (unformat (input, "vrfs %u", &n_vrfs))
	;
      else if (unformat (input, "operators %u", &operators))
	;
      else if (unformat (input, "lookups %u", &lookups))
	;
      else if (unformat (input, "shared"))
	shared = 1;
      else if (unformat (input, "copied"))
	shared = 0;
      else
	return clib_error_return (0, "unknown input `%U'", format_unformat_error, input);
    }
  if (n_vrfs == 0 || n_vrfs > 16383)
    return clib_error_return (0, "vrfs is 1 to 16383");

  t6 = clib_mem_alloc_aligned (sizeof (*t6), CLIB_CACHE_LINE_BYTES);
  clib_memset (t6, 0, sizeof (*t6));
  clib_bihash_init_24_8 (&t6->h, "auryn-spike-vrf6", 1 << 20, 1ULL << 30);
  clib_bihash_init_8_16 (&t6->l1, "auryn-spike-vrf6-l1", 1 << 18, 1ULL << 28);

  /* IPv4. Table 0 is the shared one; VRFs are 1 to n. */
  t0 = clib_cpu_time_now ();
  h0 = heap_used ();
  vec_validate (m4, n_vrfs);
  if (shared)
    ip4_mtrie_8_init (&global4);
  for (v = 1; v <= n_vrfs; v++)
    {
      ip4_mtrie_8_t *m = m4 + v;

      ip4_mtrie_8_init (m);
      for (i = 0; i < ARRAY_LEN (martians4); i++)
	{
	  ip4_address_t a;

	  parse4 (martians4[i], &a, &len);
	  if (!shared)
	    ip4_mtrie_8_route_add (m, &a, len, ((len << 24) | i) + 1);
	  else if (v == 1)
	    ip4_mtrie_8_route_add (&global4, &a, len, ((len << 24) | i) + 1);
	}
      for (k = 0; k < operators; k++)
	{
	  ip4_address_t a = { .as_u32 = clib_host_to_net_u32 (random_u32 (&seed) & 0xffffff00) };

	  ip4_mtrie_8_route_add (m, &a, 24, ((24 << 24) | (1000 + k)) + 1);
	}
    }
  h1 = heap_used ();

  /* IPv6, in one bihash for every table. */
  for (v = 1; v <= n_vrfs; v++)
    {
      for (i = 0; i < ARRAY_LEN (martians6); i++)
	{
	  ip6_address_t a;

	  parse6 (martians6[i], &a, &len);
	  if (!shared)
	    v6_add (t6, v, &a, len, ((len << 24) | i) + 1);
	  else if (v == 1)
	    v6_add (t6, 0, &a, len, ((len << 24) | i) + 1);
	}
      for (k = 0; k < operators; k++)
	{
	  ip6_address_t a = {};

	  a.as_u32[0] = clib_host_to_net_u32 (0x20000000 | (random_u32 (&seed) & 0x0fffffff));
	  a.as_u16[2] = random_u32 (&seed);
	  v6_add (t6, v, &a, 48, ((48 << 24) | (1000 + k)) + 1);
	}
    }
  h2 = heap_used ();
  t1 = clib_cpu_time_now ();
  build_s = (f64) (t1 - t0) * sm->ns_per_clock / 1e9;

  vlib_cli_output (vm, "layout %s", shared ? "shared" : "copied");
  vlib_cli_output (vm, "vrfs %u", n_vrfs);
  vlib_cli_output (vm, "entries_per_vrf_v4 %u", (shared ? 0 : ARRAY_LEN (martians4)) + operators);
  vlib_cli_output (vm, "entries_per_vrf_v6 %u", (shared ? 0 : ARRAY_LEN (martians6)) + operators);
  vlib_cli_output (vm, "v4_bytes %llu", (u64) (h1 - h0));
  vlib_cli_output (vm, "v6_bytes %llu", (u64) (h2 - h1));
  vlib_cli_output (vm, "bytes_per_vrf %.0f", (f64) (h2 - h0) / n_vrfs);
  vlib_cli_output (vm, "build_s %.3f", build_s);

  /* Queries: a random VRF; one address in ten inside a listed prefix. */
  vec_validate (q4, n_queries - 1);
  vec_validate (q6, n_queries - 1);
  vec_validate (qv, n_queries - 1);
  for (i = 0; i < n_queries; i++)
    {
      qv[i] = 1 + random_u32 (&seed) % n_vrfs;
      q4[i].as_u32 = random_u32 (&seed);
      q6[i].as_u32[0] = clib_host_to_net_u32 (0x20000000 | (random_u32 (&seed) & 0x1fffffff));
      q6[i].as_u32[1] = random_u32 (&seed);
      q6[i].as_u32[2] = random_u32 (&seed);
      q6[i].as_u32[3] = random_u32 (&seed);
      if (random_u32 (&seed) % 10 == 0)
	{
	  ip4_address_t a;
	  ip6_address_t b;

	  parse4 (martians4[random_u32 (&seed) % ARRAY_LEN (martians4)], &a, &len);
	  q4[i].as_u32 = a.as_u32 | (q4[i].as_u32 & (len ? clib_host_to_net_u32 (~0U >> len) : ~0U));
	  parse6 (martians6[random_u32 (&seed) % ARRAY_LEN (martians6)], &b, &len);
	  if (len >= 32)
	    q6[i].as_u32[0] = b.as_u32[0];
	  if (len >= 64)
	    q6[i].as_u32[1] = b.as_u32[1];
	}
    }

  t0 = clib_cpu_time_now ();
  for (i = 0; i < lookups; i++)
    {
      u32 j = i & (n_queries - 1), r = v4_lookup (m4 + qv[j], &q4[j]);

      if (shared)
	r = longer (r, v4_lookup (&global4, &q4[j]));
      sink += r;
    }
  t1 = clib_cpu_time_now ();
  vlib_cli_output (vm, "v4_ns_per_lookup %.1f", (f64) (t1 - t0) * sm->ns_per_clock / lookups);

  t0 = clib_cpu_time_now ();
  for (i = 0; i < lookups; i++)
    {
      u32 j = i & (n_queries - 1), r = v6_lookup (t6, qv[j], &q6[j]);

      if (shared)
	r = longer (r, v6_lookup (t6, 0, &q6[j]));
      sink += r;
    }
  t1 = clib_cpu_time_now ();
  vlib_cli_output (vm, "v6_ns_per_lookup %.1f", (f64) (t1 - t0) * sm->ns_per_clock / lookups);
  vlib_cli_output (vm, "checksum %llu", sink);

  /* Like lpm.c, leave the mtries' plies to the process. */
  clib_bihash_free_24_8 (&t6->h);
  clib_bihash_free_8_16 (&t6->l1);
  vec_free (t6->shorts);
  clib_mem_free (t6);
  vec_free (m4);
  vec_free (q4);
  vec_free (q6);
  vec_free (qv);
  return 0;
}

VLIB_CLI_COMMAND (auryn_spike_vrf_command, static) = {
  .path = "auryn spike vrf-bench",
  .short_help = "auryn spike vrf-bench [vrfs <n>] [operators <n>] [copied | shared] [lookups <n>]",
  .function = auryn_spike_vrf_command_fn,
};
