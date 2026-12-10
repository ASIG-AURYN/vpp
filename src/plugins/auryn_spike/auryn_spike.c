/* SPDX-License-Identifier: Apache-2.0 */
/* auryn_spike: registration, configuration and CLI. See auryn_spike.h. */

#include <auryn_spike/auryn_spike.h>
#include <vnet/plugin/plugin.h>
#include <vnet/ip/ip6_link.h>
#include <vpp/app/version.h>
#include <vppinfra/bihash_template.c>

auryn_spike_main_t auryn_spike_main;

static clib_error_t *
auryn_spike_init (vlib_main_t *vm)
{
  auryn_spike_main_t *sm = &auryn_spike_main;

  sm->vm = vm;
  sm->vnm = vnet_get_main ();
  sm->gen_sw_if_index = sm->sink_sw_if_index = ~0;
  sm->hp_rx_sw_if_index = sm->hp_tx_sw_if_index = ~0;
  sm->ns_per_clock = 1e9 / vm->clib_time.clocks_per_second;
  return 0;
}

VLIB_INIT_FUNCTION (auryn_spike_init);

/* Per-thread state, sized once the workers exist: init functions run before
 * start_workers, when vlib_get_n_threads () is still 1, and a worker's first
 * packet would index past the vector. */
static clib_error_t *
auryn_spike_main_loop_enter (vlib_main_t *vm)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  auryn_spike_thread_t *pt;

  vec_validate_aligned (sm->per_thread, vlib_get_n_threads () - 1, CLIB_CACHE_LINE_BYTES);
  vec_foreach (pt, sm->per_thread)
    vec_validate (pt->hist, AURYN_SPIKE_HIST_N - 1);
  return 0;
}

VLIB_MAIN_LOOP_ENTER_FUNCTION (auryn_spike_main_loop_enter) = {
  .runs_after = VLIB_INITS ("start_workers"),
};

VLIB_PLUGIN_REGISTER () = {
  .version = VPP_BUILD_VER,
  .description = "AURYN data-plane spike (measurement only)",
};

static void
auryn_spike_clear (auryn_spike_main_t *sm)
{
  auryn_spike_thread_t *pt;

  vec_foreach (pt, sm->per_thread)
    {
      u64 *h = pt->hist;

      pt->tx = pt->rx = pt->rx_bytes = pt->rx_bad = 0;
      pt->hp_rx = pt->hp_tx = pt->hp_not_fabric = 0;
      pt->hp_hit = pt->hp_miss = pt->hp_insert_lost = 0;
      vec_zero (h);
    }
}

/* Threads that generate: the workers, or the main thread with none. */
static void
auryn_spike_gen_threads (auryn_spike_main_t *sm, u32 want, vlib_node_state_t state)
{
  u32 n_workers = vlib_num_workers ();
  u32 ti, first = n_workers ? 1 : 0, last = n_workers ? n_workers : 0;

  if (want && want < n_workers)
    last = want;
  sm->gen_threads = last - first + 1;
  for (ti = 0; ti <= n_workers; ti++)
    vlib_node_set_state (vlib_get_main_by_index (ti), auryn_spike_gen_node.index,
			 (ti >= first && ti <= last) ? state : VLIB_NODE_STATE_DISABLED);
}

static clib_error_t *
auryn_spike_gen_command_fn (vlib_main_t *vm, unformat_input_t *input, vlib_cli_command_t *cmd)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  vnet_main_t *vnm = sm->vnm;
  u32 sw_if_index = ~0, size = 128, flows = 1024, workers = 0, fixed_sport = 0;
  f64 rate = 0;
  ip6_address_t src = {}, dst = {};
  u8 mac[6] = {}, have_src = 0, have_dst = 0, have_mac = 0;
  vnet_hw_interface_t *hi;
  ethernet_header_t *e;
  ip6_header_t *ip6;
  udp_header_t *udp, *u4;
  ip4_header_t *ip4;

  if (unformat (input, "start"))
    {
      if (sm->gen_sw_if_index == ~0)
	return clib_error_return (0, "configure the generator first");
      auryn_spike_gen_threads (sm, sm->gen_threads, VLIB_NODE_STATE_POLLING);
      sm->gen_running = 1;
      return 0;
    }
  if (unformat (input, "stop"))
    {
      sm->gen_running = 0;
      auryn_spike_gen_threads (sm, 0, VLIB_NODE_STATE_DISABLED);
      return 0;
    }

  while (unformat_check_input (input) != UNFORMAT_END_OF_INPUT)
    {
      if (unformat (input, "interface %U", unformat_vnet_sw_interface, vnm, &sw_if_index))
	;
      else if (unformat (input, "src %U", unformat_ip6_address, &src))
	have_src = 1;
      else if (unformat (input, "dst %U", unformat_ip6_address, &dst))
	have_dst = 1;
      else if (unformat (input, "nh-mac %U", unformat_ethernet_address, mac))
	have_mac = 1;
      else if (unformat (input, "size %u", &size))
	;
      else if (unformat (input, "flows %u", &flows))
	;
      else if (unformat (input, "rate %f", &rate))
	;
      else if (unformat (input, "workers %u", &workers))
	;
      else if (unformat (input, "fixed-sport"))
	fixed_sport = 1;
      else
	return clib_error_return (0, "unknown input `%U'", format_unformat_error, input);
    }
  if (sw_if_index == ~0 || !have_src || !have_dst || !have_mac)
    return clib_error_return (0, "interface, src, dst and nh-mac are required");
  if (size < AURYN_SPIKE_MIN_FRAME || size > 2048)
    return clib_error_return (0, "size is the frame's, %u to 2048 bytes", AURYN_SPIKE_MIN_FRAME);
  if (flows == 0 || flows > AURYN_SPIKE_MAX_FLOWS)
    return clib_error_return (0, "flows is 1 to %u", AURYN_SPIKE_MAX_FLOWS);

  hi = vnet_get_sup_hw_interface (vnm, sw_if_index);
  sm->gen_running = 0;
  sm->gen_sw_if_index = sw_if_index;
  sm->gen_next = vlib_node_add_next (vm, auryn_spike_gen_node.index, hi->output_node_index);
  sm->gen_frame_len = size;
  sm->gen_flows = flows;
  sm->gen_fixed_sport = fixed_sport;

  /* The template: what every packet shares, written once. */
  clib_memset (sm->gen_template, 0, sizeof (sm->gen_template));
  e = (ethernet_header_t *) sm->gen_template;
  clib_memcpy (e->dst_address, mac, 6);
  clib_memcpy (e->src_address, hi->hw_address, 6);
  e->type = clib_host_to_net_u16 (ETHERNET_TYPE_IP6);

  ip6 = (ip6_header_t *) (e + 1);
  ip6->ip_version_traffic_class_and_flow_label = clib_host_to_net_u32 (0x60000000);
  ip6->payload_length = clib_host_to_net_u16 (size - 14 - 40);
  ip6->protocol = IP_PROTOCOL_UDP;
  ip6->hop_limit = 64;
  ip6->src_address = src;
  ip6->dst_address = dst;

  udp = (udp_header_t *) (ip6 + 1);
  udp->src_port = clib_host_to_net_u16 (0xc000);
  udp->dst_port = clib_host_to_net_u16 (AURYN_SPIKE_PORT);
  udp->length = clib_host_to_net_u16 (size - 14 - 40);
  udp->checksum = 0;

  /* GUE variant 1: the inner IPv4 header follows UDP directly. */
  ip4 = (ip4_header_t *) (udp + 1);
  ip4->ip_version_and_header_length = 0x45;
  ip4->length = clib_host_to_net_u16 (size - AURYN_SPIKE_OUTER);
  ip4->ttl = 64;
  ip4->protocol = IP_PROTOCOL_UDP;
  ip4->src_address.as_u32 = clib_host_to_net_u32 (0xc0000202); /* 192.0.2.2 */
  ip4->dst_address.as_u32 = clib_host_to_net_u32 (0xc6120000); /* 198.18.0.0 */
  u4 = (udp_header_t *) (ip4 + 1);
  u4->src_port = clib_host_to_net_u16 (1024);
  u4->dst_port = clib_host_to_net_u16 (443);
  u4->length = clib_host_to_net_u16 (size - AURYN_SPIKE_OUTER - 20);

  auryn_spike_gen_threads (sm, workers, VLIB_NODE_STATE_DISABLED);
  sm->gen_rate_per_thread = rate > 0 ? rate / sm->gen_threads : 0;
  vlib_cli_output (vm, "generator: %u-byte frames, %u flows, %s, on %u thread(s)", size, flows,
		   rate > 0 ? "rate-limited" : "unlimited", sm->gen_threads);
  return 0;
}

VLIB_CLI_COMMAND (auryn_spike_gen_command, static) = {
  .path = "auryn spike gen",
  .short_help = "auryn spike gen {start | stop | interface <if> src <ip6> dst <ip6> "
		"nh-mac <mac> [size <frame bytes>] [flows <n>] [rate <pps>] "
		"[workers <n>] [fixed-sport]}",
  .function = auryn_spike_gen_command_fn,
};

static clib_error_t *
auryn_spike_sink_command_fn (vlib_main_t *vm, unformat_input_t *input, vlib_cli_command_t *cmd)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  u32 sw_if_index = ~0;
  vnet_hw_interface_t *hi;

  if (!unformat (input, "interface %U", unformat_vnet_sw_interface, sm->vnm, &sw_if_index))
    return clib_error_return (0, "interface is required");
  hi = vnet_get_sup_hw_interface (sm->vnm, sw_if_index);
  if (vnet_hw_interface_rx_redirect_to_node (sm->vnm, hi->hw_if_index,
					     auryn_spike_sink_node.index))
    return clib_error_return (0, "the interface's driver doesn't redirect");
  sm->sink_sw_if_index = sw_if_index;
  return 0;
}

VLIB_CLI_COMMAND (auryn_spike_sink_command, static) = {
  .path = "auryn spike sink",
  .short_help = "auryn spike sink interface <if>",
  .function = auryn_spike_sink_command_fn,
};

static clib_error_t *
auryn_spike_hairpin_command_fn (vlib_main_t *vm, unformat_input_t *input,
				vlib_cli_command_t *cmd)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  vnet_main_t *vnm = sm->vnm;
  u32 rx = ~0, tx = ~0, flows_max = 1 << 20, seed = 0x5eed, i;
  ip6_address_t locator = {}, out = {};
  u8 mac[6] = {}, have_loc = 0, have_out = 0, have_mac = 0;
  auryn_spike_hp_mode_t mode = AURYN_SPIKE_HP_L2;
  vnet_hw_interface_t *rhi, *thi;

  while (unformat_check_input (input) != UNFORMAT_END_OF_INPUT)
    {
      if (unformat (input, "interface %U", unformat_vnet_sw_interface, vnm, &rx))
	;
      else if (unformat (input, "tx %U", unformat_vnet_sw_interface, vnm, &tx))
	;
      else if (unformat (input, "locator %U", unformat_ip6_address, &locator))
	have_loc = 1;
      else if (unformat (input, "out %U", unformat_ip6_address, &out))
	have_out = 1;
      else if (unformat (input, "nh-mac %U", unformat_ethernet_address, mac))
	have_mac = 1;
      else if (unformat (input, "mode l2"))
	mode = AURYN_SPIKE_HP_L2;
      else if (unformat (input, "mode flow"))
	mode = AURYN_SPIKE_HP_FLOW;
      else if (unformat (input, "flows-max %u", &flows_max))
	;
      else if (unformat (input, "seed %u", &seed))
	;
      else
	return clib_error_return (0, "unknown input `%U'", format_unformat_error, input);
    }
  if (rx == ~0 || !have_loc || !have_out || !have_mac)
    return clib_error_return (0, "interface, locator, out and nh-mac are required");
  if (tx == ~0)
    tx = rx;
  if (flows_max == 0 || flows_max > AURYN_SPIKE_MAX_FLOWS)
    return clib_error_return (0, "flows-max is 1 to %u", AURYN_SPIKE_MAX_FLOWS);

  rhi = vnet_get_sup_hw_interface (vnm, rx);
  thi = vnet_get_sup_hw_interface (vnm, tx);
  sm->hp_rx_sw_if_index = rx;
  sm->hp_tx_sw_if_index = tx;
  sm->hp_next = vlib_node_add_next (vm, auryn_spike_hairpin_node.index, thi->output_node_index);
  clib_memcpy (sm->hp_locator, locator.as_u8, 6);
  sm->hp_out = out;
  clib_memcpy (sm->hp_eth, mac, 6);
  clib_memcpy (sm->hp_eth + 6, thi->hw_address, 6);
  sm->hp_mode = mode;
  sm->hp_seed = seed;

  /* A ring of three owners, as a region's. */
  for (i = 0; i < ARRAY_LEN (sm->ring); i++)
    sm->ring[i] = (u64) (1 + i % 3) << 32 | (1 + (i + 1) % 3);

  if (mode == AURYN_SPIKE_HP_FLOW)
    {
      if (sm->flow_vals)
	{
	  clib_bihash_free_40_8 (&sm->flows);
	  vec_free (sm->flow_vals);
	}
      clib_bihash_init_40_8 (&sm->flows, "auryn-spike-flows", max_pow2 (flows_max / 2),
			     (uword) flows_max * 96);
      vec_validate_aligned (sm->flow_vals, flows_max - 1, CLIB_CACHE_LINE_BYTES);
      sm->flow_vals_max = flows_max;
      sm->n_flow_vals = 0;
    }

  if (vnet_hw_interface_rx_redirect_to_node (vnm, rhi->hw_if_index,
					     auryn_spike_hairpin_node.index))
    return clib_error_return (0, "the interface's driver doesn't redirect");
  vlib_cli_output (vm, "hairpin: mode %s, %U to %U", mode == AURYN_SPIKE_HP_FLOW ? "flow" : "l2",
		   format_vnet_sw_if_index_name, vnm, rx, format_vnet_sw_if_index_name, vnm, tx);
  return 0;
}

VLIB_CLI_COMMAND (auryn_spike_hairpin_command, static) = {
  .path = "auryn spike hairpin",
  .short_help = "auryn spike hairpin interface <if> [tx <if>] locator <ip6> out <ip6> "
		"nh-mac <mac> [mode l2|flow] [flows-max <n>] [seed <n>]",
  .function = auryn_spike_hairpin_command_fn,
};

/* The value at or below which a fraction q of the histogram's samples lie. */
static f64
auryn_spike_quantile (u64 *h, u64 total, f64 q)
{
  u64 want = (u64) (q * total), sum = 0;
  u32 i;

  if (total == 0)
    return 0;
  for (i = 0; i < vec_len (h); i++)
    {
      sum += h[i];
      if (sum > want)
	return (f64) (i + 1) * AURYN_SPIKE_HIST_NS / 1e3;
    }
  return (f64) vec_len (h) * AURYN_SPIKE_HIST_NS / 1e3;
}

static clib_error_t *
auryn_spike_show_command_fn (vlib_main_t *vm, unformat_input_t *input, vlib_cli_command_t *cmd)
{
  auryn_spike_main_t *sm = &auryn_spike_main;
  auryn_spike_thread_t *pt;
  u64 *hist = 0, tx = 0, rx = 0, rx_bytes = 0, rx_bad = 0;
  u64 hp_rx = 0, hp_tx = 0, hp_nf = 0, hp_hit = 0, hp_miss = 0, hp_lost = 0;
  u32 i;

  vec_validate (hist, AURYN_SPIKE_HIST_N - 1);
  vec_foreach (pt, sm->per_thread)
    {
      tx += pt->tx;
      rx += pt->rx;
      rx_bytes += pt->rx_bytes;
      rx_bad += pt->rx_bad;
      hp_rx += pt->hp_rx;
      hp_tx += pt->hp_tx;
      hp_nf += pt->hp_not_fabric;
      hp_hit += pt->hp_hit;
      hp_miss += pt->hp_miss;
      hp_lost += pt->hp_insert_lost;
      for (i = 0; i < AURYN_SPIKE_HIST_N; i++)
	hist[i] += pt->hist[i];
    }

  /* One "key value" a line, for the scripts. */
  vlib_cli_output (vm, "time %.6f", vlib_time_now (vm));
  vlib_cli_output (vm, "gen_tx %llu", tx);
  vlib_cli_output (vm, "sink_rx %llu", rx);
  vlib_cli_output (vm, "sink_rx_bytes %llu", rx_bytes);
  vlib_cli_output (vm, "sink_rx_bad %llu", rx_bad);
  vlib_cli_output (vm, "lat_p50_us %.1f", auryn_spike_quantile (hist, rx, 0.50));
  vlib_cli_output (vm, "lat_p90_us %.1f", auryn_spike_quantile (hist, rx, 0.90));
  vlib_cli_output (vm, "lat_p99_us %.1f", auryn_spike_quantile (hist, rx, 0.99));
  vlib_cli_output (vm, "lat_p999_us %.1f", auryn_spike_quantile (hist, rx, 0.999));
  vlib_cli_output (vm, "lat_over_2ms %llu", hist[AURYN_SPIKE_HIST_N - 1]);
  vlib_cli_output (vm, "hp_rx %llu", hp_rx);
  vlib_cli_output (vm, "hp_tx %llu", hp_tx);
  vlib_cli_output (vm, "hp_not_fabric %llu", hp_nf);
  vlib_cli_output (vm, "hp_hit %llu", hp_hit);
  vlib_cli_output (vm, "hp_miss %llu", hp_miss);
  vlib_cli_output (vm, "hp_insert_lost %llu", hp_lost);
  vlib_cli_output (vm, "hp_flows %u", sm->n_flow_vals);
  vec_free (hist);

  if (unformat (input, "clear"))
    auryn_spike_clear (sm);
  return 0;
}

VLIB_CLI_COMMAND (auryn_spike_show_command, static) = {
  .path = "show auryn spike",
  .short_help = "show auryn spike [clear]",
  .function = auryn_spike_show_command_fn,
};

static clib_error_t *
auryn_spike_clear_command_fn (vlib_main_t *vm, unformat_input_t *input, vlib_cli_command_t *cmd)
{
  auryn_spike_clear (&auryn_spike_main);
  return 0;
}

VLIB_CLI_COMMAND (auryn_spike_clear_command, static) = {
  .path = "clear auryn spike",
  .short_help = "clear auryn spike",
  .function = auryn_spike_clear_command_fn,
};

/* VPP's CLI can't set an interface's link-local address; the API can. */
static clib_error_t *
auryn_spike_ll_command_fn (vlib_main_t *vm, unformat_input_t *input, vlib_cli_command_t *cmd)
{
  u32 sw_if_index = ~0;
  ip6_address_t a;
  int rv;

  if (!unformat (input, "%U %U", unformat_vnet_sw_interface, vnet_get_main (), &sw_if_index,
		 unformat_ip6_address, &a))
    return clib_error_return (0, "auryn spike link-local <if> <fe80::...>");
  rv = ip6_link_set_local_address (sw_if_index, &a);
  if (rv)
    return clib_error_return (0, "ip6_link_set_local_address: %d", rv);
  return 0;
}

VLIB_CLI_COMMAND (auryn_spike_ll_command, static) = {
  .path = "auryn spike link-local",
  .short_help = "auryn spike link-local <if> <fe80::...>",
  .function = auryn_spike_ll_command_fn,
};
