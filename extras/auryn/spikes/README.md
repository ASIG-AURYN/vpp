# Spikes for the VPP data-plane proposal

These answer the ten questions in [PROPOSAL.md's "Measurements before building"](../PROPOSAL.md#measurements-before-building).
- Everything is tested in the Lima VM first.
- The GCP runs use the same on-VM scripts, on Rocky 10 VMs in `asig-auryn-cmm`, on a network of their own that is torn down after.
- None of this is AURYN's data plane. The plugin and programs do the measured work and nothing else.

## What's here

| Path | What |
|---|---|
| `src/plugins/auryn_spike/` | VPP plugin with three nodes and two CLI tools. Nodes: `auryn-spike-gen` sends AURYN-shaped fabric traffic, `auryn-spike-sink` counts it and keeps a TSC latency histogram, `auryn-spike-hairpin` does a flow node's per-packet work. Tools: `lpm-bench`, and `link-local`, which VPP's own CLI lacks. It includes AURYN's `jhash.h` and `flowhash.h`, copied exactly from `auryn-ng` `813f84a`. |
| `src/vnet/ip/ip4_mtrie.h`, `src/vnet/interface_funcs.h` | Two `__clib_export`s the plugin needs, found by building it (see [Findings](#findings-so-far)) |
| `bpf/auryn_xdp.bpf.c` | The classifier from the proposal's Appendix D. It counts what goes to VPP, what is dropped for lack of a socket, and what goes to the kernel. |
| `bpf/hairpin.bpf.c` | The BPF baselines: the hairpin's work as tcx with `bpf_redirect_neigh` (today's mechanism), and as XDP with `XDP_TX` |
| `vm/` | Scripts that run on a node, Lima or GCP: the build, the topology, one script per spike, and the traffic tools |
| `lima/` | Run from the Mac: `sync.sh` copies this tree in and builds; `run.sh <spike>` runs one spike and brings its results back |
| `gcp/` | Run from the Mac: `up.sh`, `push.sh`, `run.sh <spike>`, `down.sh` |
| `results/` | Raw results, not committed |

## The measurements

| # | Question | Where | Run |
|---|---|---|---|
| M1 | Does gve take AF_XDP zero-copy, at what MTU, with what queue limits? | GCP, each DUT | `gcp/run.sh m1` |
| M2 | Mpps per VM: VPP zero-copy and copy against tcx and XDP, in L2 and flow modes, at 64-, 128- and 512-byte inner packets | GCP | `gcp/run.sh m2` |
| M3 | Does gve's RSS spread by the outer UDP source port? | GCP | `gcp/run.sh m3` |
| M4 | Latency and idle CPU by rx-mode (polling, adaptive, interrupt), against tcx and XDP | GCP | `gcp/run.sh m4` |
| M5 | VPP as a non-root user in its own SELinux domain, enforcing: which denials, which capabilities | Lima | `lima/run.sh m5` |
| M6 | vhost-user under libvirt with sVirt and the shared memfd: features seen against vhost-net, socket labels, RTT, reconnect; C8000v and ASAv | GCP, nested VM | `gcp/up.sh m6`, then `APPLIANCES=c8000v=gs://…,asav=gs://… gcp/run.sh m6` |
| M7 | What a device sees of VPP as its gateway, against Linux | Lima | `lima/run.sh m7` |
| M8 | How long fabric traffic stops when VPP restarts (SIGKILL and SIGTERM) | Lima; GCP for vhost-user, in M6 | `lima/run.sh m8` |
| M9 | Does `auryn_xdp` fail closed when VPP is killed, stops or deletes its interface, while the kernel's traffic carries on? | Lima | `lima/run.sh m9` |
| M10 | The proposal's LPM over RIPE RIS's full tables: ns per lookup, IPv6 probes per lookup | Lima (arm64), GCP (amd64) | `lima/run.sh m10`, `gcp/run.sh m10` |

## Running

**Lima.** The spikes have a VM of their own, `aspk-vpp` (`lima/aspk-vpp.yaml`). It uses the same Rocky 10.3 image as `auryn-dev`, so the same kernel and SELinux, but mounts nothing. Never `auryn-dev`: that VM is AURYN's, and in use.

```
extras/auryn/spikes/lima/vm.sh up     # create and start aspk-vpp
extras/auryn/spikes/lima/sync.sh      # copy the tree in and build (about 10 min the first time)
extras/auryn/spikes/lima/run.sh m9    # or m5, m7, m8, m10
```

The first run of `vm/build-vpp.sh` installs the build's dependencies with `dnf`, from appstream and crb. That may upgrade packages already on the VM, which is one reason the spikes have a VM of their own.

**GCP.** Everything is in `asig-auryn-cmm` (its Compute and IAP APIs enabled for the spikes, 2026-12-10), and every call names the project. Nothing changes gcloud's configured project.

```
extras/auryn/spikes/gcp/up.sh [m6]    # network, NAT, firewall, VMs, the locators' routes
extras/auryn/spikes/gcp/push.sh       # copy the tree to each VM and build there (amd64 on amd64)
extras/auryn/spikes/gcp/run.sh m1     # then m2, m3, m4, m6, m10
extras/auryn/spikes/gcp/down.sh       # tear it all down
```

- **The VMs:**
  - `aspk-gen` (`c3-standard-8`): the generator and sink;
  - `aspk-dut-c3` (`c3-standard-4`) and `aspk-dut-c4` (`c4-standard-2`): the DUTs, the region's flow-node machine types;
  - `aspk-m6` (`c3-standard-8`, nested): M6.
- **Region and zone** default to us-east1-b. `ZONE`, `REGION`, `GEN`, `DUTS` and `M6` in `gcp/env.sh` change them.
- **The spikes' SID block** is `5f00:5b1e::/32`, routed only on the spike network:
  - each DUT's /48 (`…:4001`, `…:4002`) goes to the DUT;
  - the sink's /48 (`…:4fff`) goes to the generator.

**Costs and care.**
- `m2` runs for about 4 variants × 2 modes × 3 sizes × 20 s per DUT, plus setup: roughly 20 minutes. `m6` takes 15 to 40 minutes with appliances.
- Tear down after: `gcp/down.sh`.
- `m1` attaches XDP to the VM's only NIC at several MTUs, which can reset the link under the SSH session. It runs detached as a systemd unit, and `run.sh` collects its results after.
- With an empty config, `auryn_xdp` takes nothing from the kernel, so a mistake there doesn't cut the VM off.

## How the traffic is made

**Packets.** Every packet is AURYN's shape:
- outer IPv6 to a SID in `5f00:5b1e::/32`;
- UDP from `0xc000 | (flow & 0x3fff)` to 6080, checksum 0;
- GUE variant 1 (the inner IPv4 header follows UDP directly);
- an inner IPv4/UDP packet to `198.18.0.0/15`, whose payload is a magic number, a sequence number and the send time.

**The generator and sink** are one VPP, so its TSC times the round trip through the VPC and the DUT. `gen.sh run` with the sink's own CSID measures the generator and the VPC alone, so M2's DUT figures can be read against that baseline.

**The hairpin** (`auryn-spike-hairpin`, `hairpin_tcx`, `hairpin_xdp`) checks the fabric's fields, then forwards:

| Mode | Work |
|---|---|
| `l2` | Rewrites the outer destination to the sink and the Ethernet header to the next hop. That is a flow node's `forward()`. |
| `flow` | First does what `flow_ingress` does on a hit: the inner pair's `auryn_pair_hash`, the ring load, and a 40-byte flow-key lookup inserted without overwrite on a miss, with atomic counter updates. Then the `l2` rewrite. |

The VPP node:
- prefetches packet data four packets ahead;
- computes hashes in a first pass;
- prefetches each bihash bucket eight packets ahead and its data four ahead.

That is the pipelining the proposal counts on. With 65536 flows, the flow table is warm after the first pass over the flows, so `flow` measures hits.

## Findings so far

These come from building and running in Lima (`aspk-vpp`). GCP's are still to run.

**What building it found**
1. **Symbols a plugin needs aren't exported from libvnet.** The mtries' (`ip4_mtrie_16_*` and `ip4_mtrie_8_*`: `init`, `route_add`, `route_del`, `free`, `memory_usage`) aren't, so the proposal's `auryn_lpm` can't use VPP's mtrie from a plugin. Neither is `vnet_hw_interface_rx_redirect_to_node`, the RX redirect the proposal's `auryn-*-input` nodes rely on.
   - VPP's build has a check that catches the second: `check_vnet_exports.sh` fails the build.
   - Both are one-word changes (`__clib_export`), and are on this branch. Upstreaming them, or carrying them, is a cost the proposal didn't list.
2. **af_xdp needs static `libxdp` and `libbpf`** (`libxdp-static` and `libbpf-static`, from crb on Rocky 10). Without them it silently disables itself at configure time. An RPM build for AURYN needs them in its build requirements.
3. **A bug in this VPP tree: af_xdp's CLI passes strings that aren't NUL-terminated.**
   - `af_xdp_cli_string` (`src/plugins/af_xdp/cli.c`, since `9c65c40b9 af_xdp: convert cli commands`) copies the CLI's string vectors and hands them to libxdp and the kernel as C strings.
   - So `prog /path/auryn_xdp.o` tried to load `/path/auryn_xdp.o3`. `host-if`, `name` and `netns` read past their ends the same way.
   - Fixed on this branch the way tap's helper does it (`vec_add1 (s, 0)`). Worth sending upstream. The API path isn't affected.

4. **A bug in VPP's clock on GCP's C3 VMs: every VPP timer runs 42% fast.**
   - VPP takes the TSC's rate from CPUID leaf 0x15, else 0x16, unchecked (`src/vppinfra/time.c`). On C3 (Xeon 8481C), GCP's hypervisor reports a 25 MHz crystal at 152/2, so 1.9 GHz, for a TSC the kernel measures at 2.7 GHz.
   - `clib_time_verify_frequency` sees the gap, and rejects a correction that large ("Rejecting large frequency change of 42.11%").
   - Every VPP timer and rate runs 1.42 times fast there: neighbour ageing, retries, policers. The generator sent 143 kpps when asked for 100.
   - C4 (Xeon 8581C) reports 2.3 GHz in both leaves, matching its TSC.
   - Fixed on this branch: with an invariant TSC, the leaves' figure is kept only if a measurement agrees within 2%. After it, VPP reads 2.700 GHz on C3 and the generator sends 100.8 kpps. Worth sending upstream.
5. **Rocky 10's `libxdp.a` isn't built `-fPIC` on x86_64,** so af_xdp, which links it statically, fails to link there (aarch64 links regardless). The build presets the shared `libxdp.so` and `libbpf.so` instead (`vm/build-vpp.sh`). AURYN's RPM would do the same, or build libxdp itself.

**What running it found**
- **M5: as a user of its own, VPP needs three things the proposal didn't say.**
  - `unix { runtime-dir … }`. Otherwise it wants `/run/user/<uid>`, which a system user hasn't got.
  - A policy that allows `init_t` → its domain with `nnp_transition`. Under `NoNewPrivileges=yes`, as AURYN's units have, VPP otherwise stays in `init_t`.
  - Classifier maps that aren't pinned under `/sys/fs/bpf`, which is mode 0700 and root's. libbpf pins there by default, VPP's af_xdp gives no way to set another root, and a non-root VPP gets EACCES. So either the maps are reached by ID (`auryn_xdp_nopin.o`), or af_xdp learns a `pin-root` option (a small VPP change), or AURYN's bpffs (`/run/auryn/bpf`) is mounted where libbpf looks.
- **M7: VPP as a device's gateway differs from Linux in ways a device can see** (table below). Most can be fixed in the plugin or VPP's ICMP code; each is a line in the gateway-persona decision.
  - One is structural: VPP checks TTL in `ip4-rewrite`, after the next hop resolves, so a TTL-expiring packet that has to wait for ARP is dropped with no error. Linux answers it.
- **M9: the classifier fails closed when VPP dies, and only then.**
  - When VPP is killed or stopped, the XDP program stays on the NIC. With no socket in `xsks_map`, fabric traffic is dropped (`no_socket`) while the kernel's own carries on.
  - When VPP *deletes* its af_xdp interface, the program comes off, and the kernel takes the fabric's packets. With forwarding on and a default route, as AURYN's nodes have, it sends them back out with hop limit 63. AURYN's locator blackhole stops that, so it must stay.
- **M10: the proposal's IPv6 LPM is too slow with a full table, its contingency works, and IPv4 must stay out of it.**
  - RIS's table has 62 distinct IPv6 lengths: 33.3 probes and about 600 ns a lookup.
  - With a first level by /32 that holds the lengths present under each /32: 2.66 probes and about 80 ns.
  - IPv4 mapped into that same IPv6 form sits under one /32 and gets no help from it: 10.7 probes and 360 ns, against 4 to 5 ns in an mtrie.
  - `ip4_mtrie_8` costs about 1.2 ns more than `_16` and 1 KiB empty instead of 320, which decides it for the many small per-scope tables.
  - PROPOSAL.md's LPM section now says all of this.

## Results

Lima: `aspk-vpp`, vz on Apple silicon, 8 vCPUs, Rocky 10.3, kernel 6.12.0-264.16, SELinux enforcing. The M7 to M10 runs were repeated on `auryn-dev` before it was found to be in use, with the same results.

| # | Result | Where |
|---|---|---|
| M1 | **Native XDP: yes, after four changes to gve; AF_XDP zero-copy: no.** Both C3 and C4 run gve in its DQO RDA queue format. It takes native XDP only with hardware GRO off, 2048-byte RX buffers (`ethtool -G rx-buf-len 2048`), at most half its queues with as many RX as TX (2 of 4 on `c3-standard-4`, 1 of 2 on `c4-standard-2`), and an MTU of 2030 or less (2040 is refused). Changing rings, channels or MTU can turn hardware GRO back on, so it's set last (`gve_xdp_prep`, `vm/lib.sh`). With all that, VPP's af_xdp works in copy mode only: zero-copy fails `xsk_socket__create` with EINVAL, kernel 6.12.0-264.20.1 (CIQ). So the fabric's MTU on an XDP NIC is about 2 KB, not the VPC's 8896, and VPP pays a copy each way. | GCP |
| M2 | to run | GCP |
| M3 | to run | GCP |
| M4 | to run | GCP |
| M5 | VPP runs as `auryn-vpp` in `auryn_vpp_spike_t` and makes an af_xdp interface with our program with exactly `CAP_NET_ADMIN`, `CAP_NET_RAW`, `CAP_BPF` and `CAP_PERFMON`. Without `CAP_PERFMON` the attach is refused, as for AURYN's agents. `CAP_SYS_ADMIN` and `CAP_IPC_LOCK` aren't needed, given `LimitMEMLOCK=infinity`. audit2allow gives 25 rules for the domain (`needed.te`): netlink route and generic, `xdp_socket`, `bpf`, `capability2 { bpf perfmon }`, the sockets under `/run`, and sysfs and proc reads. | Lima |
| M6 | to run | GCP |
| M7 | the table below | Lima |
| M8 | Fabric traffic stops for **332 to 340 ms** per restart, SIGKILL or SIGTERM alike: VPP answers its CLI in 226 to 268 ms, the af_xdp interface adds 50 to 90, the hairpin's config 30. That is the floor without the proposal's state segment. | Lima |
| M9 | the table below | Lima |
| M10 | the table below | Lima |

**M10, the LPM** (`m10-lpm.sh`, RIPE RIS's riswhois dumps: 1,250,401 IPv4 and 312,275 IPv6 prefixes; 2^20 queries, random hosts inside random loaded prefixes, so the tables aren't cache-resident):

| Form | ns a lookup | probes | memory |
|---|---|---|---|
| IPv4 in `ip4_mtrie_16` | 3.8 to 4.2 | | 320 KiB empty, 49.6 MB full |
| IPv4 in `ip4_mtrie_8` | 5.1 to 5.4 | | about 1 KiB empty, 49.6 MB full |
| IPv4 mapped into the IPv6 two-level form | 362 to 365 | 10.7 | |
| IPv6, probed per length present (62 lengths) | 585 to 653 | 33.3 | |
| IPv6, with a /32 first level | 78 to 85 | 2.66 | |

**M10, per VRF** (`vrf-bench`, the denylist's 28 IPv4 and 19 IPv6 martian and infrastructure prefixes, plus 5 operator entries per VRF; one lookup in ten inside a listed prefix):

| VRFs | Layout | Memory a VRF | IPv4 ns | IPv6 ns |
|---|---|---|---|---|
| 1 | copied / shared | (IPv6: the bihash's fixed 8.5 MB) | 3.2 / 3.7 | 72 / 77 |
| 100 | copied / shared | 136 / 107 KB | 3.5 / 3.7 | 71 / 79 |
| 16,383 | copied (today's) | 60.6 KB, 992 MB in all | 14.0 | 205 |
| 16,383 | shared | 18.1 KB, 297 MB in all | 8.5 | 118 |

A shared table for the common entries costs a second lookup, which is cheap while everything fits in cache and wins at scale. PROPOSAL.md now has the shared denylist, and mtries sized by their contents.

The IPv4 mtrie alone, with nothing else loaded, measured 2.9 ns; the 3.8 to 4.2 above has both mtries sharing the ply pool. `ip4_mtrie_8_memory_usage` reports 4 bytes empty: it leaves out the root ply in the shared pool, 256 leaves of 4 bytes.

**M7, the gateway** (`m7-gateway.sh`, Linux as AURYN's ports are today against VPP):

| Probe | Linux | VPP |
|---|---|---|
| echo, IPv4, IPv6 and `fe80::1` | 3/3, TTL 64 | 3/3, TTL 64; first `fe80::1` echo lost to ND |
| echo of a fragmented (3000-byte) ping | TTL 64 | **TTL 63** |
| time exceeded: source, quote | gateway's address; 548 (v4), 1232 (v6) bytes | the same |
| time exceeded, TTL of the error (v4) | 64 | **255** |
| port unreachable, TTL of the error (v4) | 64 | **255** |
| time exceeded, 1000 probes in a second, one destination (v4) | 6 | **57 to 90** |
| the same over 100 destinations (v4) | 3 | 10 |
| the same, IPv6 | 6 and 6 | 2 to 3 and 3 |
| protocol unreachable (v4) | sent | **none** |
| TCP to the gateway's 22 and 179 | RST | **dropped (timeout)** |
| TTL 1 to a next hop not yet resolved | time exceeded | **dropped, no error** |
| RA, DAD, MLD from the gateway | none | none |
| ARP request to find the device again | 1 | **0** |

**M9, the fallback** (`m9-fallback.sh`, 2000 fabric packets and 5 pings to the DUT's kernel per state):

| VPP | fabric packets | where | pings |
|---|---|---|---|
| running | 2000 | hairpinned by VPP | 5/5 |
| SIGKILL | 2000 | dropped by XDP, no socket | 5/5 |
| restarted | 2000 | hairpinned | 5/5 |
| SIGTERM | 2000 | dropped by XDP, no socket | 5/5 |
| af_xdp interface deleted | 2000 | **forwarded back out by the kernel, hop limit 63** | 5/5 |
| deleted, with AURYN's locator blackhole | 2000 | dropped by the kernel, silently | 5/5 |
