# AURYN's data plane on VPP

*Proposal, 2026-12-09; revised 2026-12-10 from the spikes' measurements ([extras/auryn/spikes](spikes/README.md)). Nothing in it is built or decided.* It answers Chris's brief of 2026-12-09:
- every layer runs on VPP: edge, flow and workload nodes;
- NICs are taken with af_xdp;
- maximum performance is the aim;
- BPF stays only where it accelerates something.

The spikes measured that brief on GCP and found it doesn't hold there today. [The recommendation, after the spikes](#the-recommendation-after-the-spikes) says what Claude proposes instead, and [Where this departs from the brief](#where-this-departs-from-the-brief) says where and why. The design sections after it are the design for where VPP is still proposed, corrected where the spikes contradicted them.

The document has two sources:
- this VPP tree, v27.02-rc0, `abcb43861`; paths here are relative to its root;
- AURYN at `auryn-ng` `45dbbad`, whose paths are written `auryn-ng/…`.

AURYN's [ARCHITECTURE.md](../../../auryn-ng/docs/ARCHITECTURE.md) is not changed by this proposal. It changes in the same commit as whatever part of this is decided.

**Contents**
0. [The recommendation, after the spikes](#the-recommendation-after-the-spikes)
1. [What does not change](#what-does-not-change)
2. [The shape of it](#the-shape-of-it)
3. [Common machinery](#common-machinery)
4. [Edge](#edge)
5. [Flow node](#flow-node)
6. [Workload node](#workload-node)
7. [Stealth invariants](#stealth-invariants)
8. [Security and confinement](#security-and-confinement)
9. [Restarts, upgrades and failure](#restarts-upgrades-and-failure)
10. [Testing and parity](#testing-and-parity)
11. [Deployment](#deployment)
12. [Phases](#phases)
13. [Measurements: results and what's next](#measurements-results-and-whats-next)
14. [Open questions](#open-questions)
15. [Where this departs from the brief](#where-this-departs-from-the-brief)
- Appendices: [A. Every table](#appendix-a-every-table), [B. API sketch](#appendix-b-api-sketch), [C. Startup configuration](#appendix-c-startup-configuration), [D. The XDP classifier](#appendix-d-the-xdp-classifier)

---

## The recommendation, after the spikes

The spikes ran in a Lima VM and on GCP (`asig-auryn-cmm`, `c3-standard-4` and `c4-standard-2` DUTs, a `c3-standard-8` generator and a nested `c3-standard-8`), on 2026-12-09 and 10. [The spikes' README](spikes/README.md) has every number; what decides the recommendation:

| | What was measured | What it means |
|---|---|---|
| **M1** | gve (DQO RDA on C3 and C4) takes native XDP only with hardware GRO off, 2048-byte RX buffers, half its queues and an MTU of 2030 or less. AF_XDP **zero-copy fails**; only copy mode works. | VPP on gVNIC pays a copy each way, and an XDP NIC's MTU is about 2 KB. |
| **M2** | At 190-byte frames: **native XDP** delivers the most (2.15 Mpps on C3, 2.35 on C4) at 11–19% of the VM's CPU. **tcx**, today's mechanism, is lossless to 0.8–1.6 Mpps at 24–44%. **VPP over af_xdp** is no faster to 1.6 Mpps, polls two cores flat out, loses half its capacity in flow mode on C3, and past what the NIC takes, **its transmit wedges for good** (the kernel's copy-mode TX on gve answers EAGAIN with an empty completion ring). | On GCP today, VPP is the slowest and the least robust of the three. |
| **M3** | gve's RSS hashes the outer UDP source port. | The fabric's entropy port spreads load, as designed, on any data plane. |
| **M4** | Idle CPU: VPP polling 51%; adaptive and interrupt 1–2%; XDP and tcx about 0. At 800 kpps VPP varies run to run from lossless to 31% loss; XDP was lossless every run. | VPP either holds cores or gives up its throughput; BPF does neither. |
| **M5** | Non-root VPP works under SELinux with `CAP_NET_ADMIN`, `CAP_NET_RAW`, `CAP_BPF`, `CAP_PERFMON`, given a runtime directory, an `nnp_transition` rule and unpinned XDP maps. | Confinement is solvable. |
| **M6** | vhost-user: sVirt isolates sockets once each is labelled for its guest; RTT equals vhost-net's; a VPP restart is a **1.07 s gap** a guest sees; and a guest can **tell vhost-user from vhost-net** by its missing offloads. | The workload node on VPP adds a tell and a visible upgrade. |
| **M7** | VPP as a device's gateway differs from Linux in ways a device sees: ICMP errors at TTL 255, five to ten times Linux's error rate, no protocol unreachable, TCP to the gateway dropped instead of reset, no error for a packet that waits for ARP. | A persona to fix, or to choose. |
| **M8** | A VPP restart stops fabric traffic for about 340 ms. | The floor, without a state segment. |
| **M9** | The XDP classifier fails closed when VPP dies; when VPP deletes its interface, only AURYN's locator blackhole stops a leak. | The design's fallback holds, with the blackhole kept. |
| **M10** | IPv4 in an mtrie: 3–5 ns; IPv4 mapped into an IPv6 structure: 360 ns; IPv6 per-length: 600 ns; IPv6 with a /32 first level: 80 ns. A shared denylist at 16,383 VRFs takes a third of the memory and is faster. | The LPM section below, revised. |

They also found five bugs in VPP, fixed on this branch and worth sending upstream whatever is decided (the spikes' README, findings 1 to 6):
- its clock runs 42% fast on GCP's C3 VMs, from a CPUID leaf it trusts unchecked;
- af_xdp's TX kick loops forever on EAGAIN, and aborts VPP;
- af_xdp's and vhost-user's CLIs pass strings unterminated;
- the mtrie and RX-redirect functions a plugin needs aren't exported.

**What Claude proposes, on that evidence:**

1. **GCP regions, now: native XDP for the flow nodes and edges, not VPP.** Port `flow_ingress`, `edge_ingress` and `edge_emit` from tcx to XDP.
   - **Why.** M2 measured XDP as the fastest of the three at the least CPU, and lossless at 800 kpps in every run.
   - **The port is small.** The programs are already XDP-shaped: they parse, look up, rewrite and send. `bpf_fib_lookup` works in XDP and returns the next hop's MACs; `bpf_redirect_neigh`, which XDP lacks, is replaced by that lookup and `bpf_redirect` (or `XDP_TX`, out of the NIC it came in on).
   - **Two things change.** The NIC needs M1's four gve settings, and its MTU is at most 2030, which the 1580-byte underlay fits. And XDP gets no GSO packets, which gve's GRO, off, already ensures. `TECHNICAL-DEBT.md:112` already names XDP as the edges' next step.
   - **The parity harness, the maps and the agents stay as they are,** and `BPF_PROG_TEST_RUN` runs XDP programs too.
2. **VPP where it gets a real NIC: M9's colo edge, built on stock VPP.**
   - **The NIC.** DPDK or VPP's native drivers on metal, not AF_XDP on a virtual NIC.
   - **Stock VPP where it fits:** its FIB and VRFs for the emit's routes; `linux-cp` with GoBGP or FRR for BGP; policers for the bps and pps caps AURYN hasn't built.
   - **GUE, written as a generic VPP tunnel feature and offered upstream:** variants 0 and 1, both directions, usable by SRv6's behaviors. So AURYN's wire format rides on code FD.io tests and maintains, not ours alone.
   - **A small AURYN plugin** for what VPP has no equivalent of: the edge's owner lookup and ingress SID, and later the flow layer's table if the flow nodes move too.
   - The design sections below are that plugin's, and still hold where they don't depend on gve.
3. **Workload nodes: stay on the kernel and the tcx gate.**
   - M6: on vhost-user a device can tell its NIC isn't vhost-net, a VPP upgrade is a 1 s link flap every device sees, and every socket needs a per-guest label.
   - M4: polling holds cores the nested guests need.
   - Nothing measured shows the gate limiting a device.
4. **Carry the LPM findings into today's BPF where they apply.**
   - The shared denylist works the same in BPF: one LPM for the martians and infrastructure, plus one per VRF for the operators' entries, longest match wins. It saves the per-VRF copies there too.
5. **Revisit VPP on GCP when its NIC path changes:**
   - gve gains AF_XDP zero-copy for DQO in Rocky's kernel, and the copy-mode TX wedge is fixed;
   - or DPDK's `net_gve` driver becomes acceptable. On GCP that needs vfio's no-IOMMU mode, a `TODO security:` relaxation, and it's unmeasured.

The next measurements for this direction are in [Measurements: results and what's next](#measurements-results-and-whats-next): M11 to M14.

## What does not change

The fabric's contract is its wire format and its control plane. Neither changes, so BPF nodes and VPP nodes can share a fabric while it rolls, one node at a time.

- **On the wire** ([ARCHITECTURE.md, SRv6 in GUE](../../../auryn-ng/docs/ARCHITECTURE.md)):
  - IPv6, then UDP to 6080 with a zero checksum.
  - GUE variant 1 is direct IP, told apart by its first nibble. Variant 0 is `00 8f 00 00`, then the frame.
  - Overheads are 48 and 52 bytes. The underlay MTU is at least 1580, frames are 60 to 1528 bytes, and the outer hop limit is 64.
  - The micro-SID layout is unchanged (`auryn-ng/bpf/include/sid.h`, [SID-BLOCK.md](../../../auryn-ng/docs/SID-BLOCK.md)).
- **The hashes** (`auryn-ng/bpf/include/jhash.h`, `flowhash.h`):
  - `jhash2` (lookup3) over the sorted pair, loaded as little-endian words;
  - bucket `& 4095`;
  - entropy port `0xc000 | (h & 0x3fff)`;
  - flow label `h & 0xfffff`.
  - `bpf/tools/hashvec.c` already compiles these headers as user-space C, so the plugin includes the same files rather than a copy ([Testing and parity](#testing-and-parity)).
- **The control plane:**
  - the controller's `fabric.Config` per epoch;
  - FlowPeer (`Install`, `Expire`, the epoch fence);
  - the ring of 4096 buckets with rendezvous owner and backup;
  - chain replication through the install SID;
  - expiry by the owner;
  - the S-BFD reflector and path probes;
  - events in `auryn.events.v1` JSON lines to Vector.
- **The behaviors.** Every counter, drop reason and verdict the BPF programs have today keeps its name and its meaning. A packet's fate on a VPP node must equal its fate on a BPF node, which `internal/model` and the parity harness check ([Testing and parity](#testing-and-parity)).

## The shape of it

On every node, VPP owns the fast path. The kernel keeps the NIC's driver, its management traffic, and everything that isn't the fabric's.

```mermaid
flowchart LR
  nic["gVNIC (gve)"] --> xdp{"auryn_xdp<br/>(our XDP program)"}
  xdp -->|"fabric: UDP 6080 to the node's /48<br/>edge: VIPs, links, circuit prefixes"| xsk["AF_XDP socket<br/>(zero-copy, one per rx queue)"]
  xdp -->|"everything else"| kern["Linux stack:<br/>sshd, guest agent, metadata,<br/>controller gRPC, FlowPeer,<br/>health checks, ND/RA"]
  xsk --> vpp["VPP: af_xdp-input →<br/>auryn-*-input (rx redirect)"]
  vpp --> tx["af_xdp TX<br/>(same or other NIC)"]
  vpp <-->|"vhost-user (VMs)<br/>tap v2 (netns, containers)"| inst["instances"]
  agent["auryn-* agent (Go)"] -->|"binary API (GoVPP)"| vpp
  vpp -->|"shared-memory rings:<br/>events, holds, capture"| agent
```

**One plugin, three roles.**
- Name and location: `auryn_plugin.so`, built out of tree from `auryn-ng/vpp/` against a pinned VPP release ([Deployment](#deployment)).
- The agent sets the role at start (`auryn_node_config`), and a node has one role.
- The roles share the fabric parser, the SID codec, the hashes, the tables and the rings. Each role registers its own input node.

**The fabric doesn't go through VPP's IP stack.**
- An `auryn-*-input` node takes each af_xdp interface's packets straight from `af_xdp-input` (`vnet_hw_interface_rx_redirect_to_node`, `src/vnet/interface_funcs.h:383`), so `ethernet-input`, `ip6-input`, `ip6-lookup` and the SRv6 localsid DPO are never run.
- Each packet leaves by writing its own Ethernet header and going straight to the interface's TX.
- IPv4 and IPv6 are never enabled, in VPP's sense, on the af_xdp interfaces. So VPP originates nothing on the NICs: no ND, no MLD, no ARP, no ICMP.

Only the workload node's instance ports use VPP's IP stack, because there it is the device's gateway, the one hop a device sees ([Workload node](#workload-node)).

**Why not VPP's SRv6 code.**
- `src/vnet/srv6` reads the outer Next Header to choose (41, 4 or 143, `sr_localsid.c:1129-1162`). AURYN's is always 17, so every fabric packet would be dropped there as not a localsid.
- Its encapsulations have no UDP and no GUE. They set 16 bits of VPP's own hash as the flow label (`sr_policy_rewrite.c:1367-1373`), where AURYN's is 20 bits of the pair hash, and they put no entropy in a source port.
- AURYN's functions aren't End behaviors anyway. A flow node rewrites the destination from a table, and an edge computes its SID per packet.
- So the plugin implements AURYN's own behaviors in its input nodes and borrows nothing from `vnet/srv6`, except perhaps its `show` output.
  - `sr_localsid_register_function` (`sr.h:335`) could register the locators for `show sr localsids`.
  - But the localsid API passes no plugin memory (`sr_api.c:60`), so it buys nothing operational.

## Common machinery

### NICs: af_xdp, with our own XDP program

Each NIC VPP uses is an af_xdp interface (`src/plugins/af_xdp`), created with:

| Option | Value | Why |
|---|---|---|
| `mode` | ZERO_COPY where the driver takes it | the UMEM is VPP's buffer memory (`device.c:463-467`). **gve (DQO, Rocky's 6.12) doesn't: zero-copy fails `xsk_socket__create` with EINVAL, so on GCP it's copy mode (M1)** |
| `rxq_num` | all (65535) | one AF_XDP socket per queue, spread over the workers (`device.c:751-764`) |
| `rxq_size`, `txq_size` | 4096 | powers of two (`device.c:808-834`); measured, not settled |
| `prog` | `/usr/lib/auryn/auryn_xdp.o` | ours, not `xsk_def_xdp_prog`; it must hold a map named `xsks_map` (`device.c:530-539`) |
| `flags` | `MAC_REUSE`, `NO_SYSCALL_LOCK` | the kernel NIC's MAC, which the VPC and the kernel's neighbours know; and interrupt/adaptive mode, which the syscall lock refuses (`device.c:716-717`) |
| `busy_poll_usecs` | 0, or measured | see [CPU and polling](#cpu-and-polling) |
| `MULTI_BUFFER` | off | no frame exceeds one 2 KiB buffer: the underlay carries at most 1580 bytes |
| gve itself | hardware GRO off, `rx-buf-len 2048`, half its queues (as many RX as TX), MTU ≤ 2030 | what gve DQO needs before it takes XDP at all (M1); GRO is set last, as the other changes can turn it back on |

**The XDP program**, `auryn_xdp` ([Appendix D](#appendix-d-the-xdp-classifier)):
- **To VPP:** IPv6, UDP to 6080, to one of the node's own /48 locators. On an edge's attachment-circuit NIC, also what goes to a VIP, a link, or a circuit's prefixes, except a health probe.
- **To the kernel:** everything else (`XDP_PASS`).
- **When VPP is gone:** what is VPP's is dropped. The program redirects with `bpf_redirect_map(&xsks_map, rxq, XDP_DROP)`; a socket's entry leaves the map when its process dies, so with no VPP the fabric and the VIPs fail closed, as an edge with no programs drops VIP traffic today. The kernel's locator blackholes and the edge's boot-time nftables stay as a second line.
- **It is the only BPF left on any node,** and it holds the brief's one use of BPF: acceleration. It keeps the kernel's packets out of VPP and VPP's out of the kernel, in the driver, before any `sk_buff` exists.

**What af_xdp lacks, and why it doesn't matter here:**
- **No checksum or GSO offload** (`device.c:967` sets only `VNET_HW_IF_CAP_INT_MODE`). The fabric's UDP checksum is always 0. A port rewrite or a flag clear is an incremental checksum update (`ip_csum_update`, `src/vnet/ip/ip_packet.h:171`). Nothing in the fabric is GSO: gve's hardware GRO is off and fixed, and `rx-udp-gro-forwarding` stays off (ARCHITECTURE.md, edge layer).
- **No MTU setting through VPP** (`device.c:97-104`). The agent sets the netdev's MTU. On gve, XDP takes 2030 at most (M1).
- **Experimental** (`FEATURE.yaml`). The design leans on a small part of af_xdp: zero-copy RX and TX on one or two NICs with a custom program. That part gets its own soak test ([Phases](#phases)).
- **On gve, measured (M1, M2):** no zero-copy, and copy mode's transmit wedges for good once offered more than the NIC takes, and once in M4 at a moderate rate. It is the kernel's AF_XDP copy-mode TX on gve, returning EAGAIN with an empty completion ring; VPP reaps completions every call. Only recreating the interface clears it. That alone keeps VPP over af_xdp off GCP for now ([the recommendation](#the-recommendation-after-the-spikes)).

**gve's next hop is the VPC.**
- On GCP every packet leaving a VM goes to the VPC's gateway MAC, whatever its destination. The kernel owns ND on the NIC; ND and RA pass to it.
- The agent reads the gateway's neighbour entry over netlink (`RTM_NEWNEIGH`) and programs it into VPP as a next hop ([next hops](#next-hops-without-a-fib)).
- In the lab, each locator has its own next hop on a shared bridge. The same table holds one entry per node CSID.

### The graph

```mermaid
flowchart LR
  axi["af_xdp-input"] -->|"rx redirect"| fin["auryn-fabric-input<br/>parse · block · slot 1 · dispatch on slot 2"]
  fin --> fl["auryn-flow<br/>(flow role)"]
  fin --> em["auryn-edge-emit<br/>(edge role)"]
  fin --> wi["auryn-inst-rx / auryn-wire-rx /<br/>auryn-shift / auryn-reflector<br/>(workload role)"]
  ci["af_xdp-input (circuit NIC)"] -->|"rx redirect"| ei["auryn-edge-ingress"]
  fl --> tx["auryn-fabric-tx<br/>L2 rewrite · MTU check"]
  ei --> tx
  wi -->|"to an instance"| l3["ip4/ip6-input in the port's FIB"]
  tx --> out["af_xdp tx"]
  em --> etx["auryn-circuit-tx<br/>L2 rewrite · MTU check"] --> out2["af_xdp tx (circuit NIC)"]
```

**`auryn-fabric-input`**, shared by every role. Per packet:
1. Read 62 bytes: Ethernet, outer IPv6, UDP.
2. Check:
   - the EtherType is IPv6 and Next Header is 17;
   - the UDP destination port is 6080 and the checksum is 0;
   - the first 4 bytes of the destination are the region's block;
   - slot 1 is one of the node's own CSIDs.
3. Read GUE's first two bits.
4. Go on by slot 2's function, as the role's dispatch table says.

What fails a check is dropped and counted. The XDP program sent it here, so it is the fabric's or nobody's: there is no `TCX_NEXT`, and no second reader.

This parse replaces `parse_outer` (`auryn-ng/bpf/flow.bpf.c:302-316`), the first steps of `edge_emit` (`auryn-ng/bpf/edge.bpf.c:387-415`), and those of `gate_from_fabric` (`auryn-ng/bpf/gate.bpf.c:2928-2960`).

**Why it's fast.**
- **Quad loop.** Every node is written as VPP's usual quad loop: four packets at a time, the next four's headers prefetched, then a single-packet tail.
- **Two cache lines.** A fabric packet's headers are 62 bytes, plus an inner IP and L4 header: 110 bytes for IPv6 and TCP, so two cache lines. The nodes prefetch both with the buffer header.
- **Hash lookups in stages.** Stage 1 computes the hash and prefetches the bucket (`clib_bihash_prefetch_bucket`). Stage 2 prefetches the matched value's record. Stage 3 decides. So one group of four packets' memory waits overlap the next group's work, which BPF, one packet at a time, can't do.
- **Prepending in place.** The 48 or 52 bytes of an encapsulation go into the buffer's `pre_data` (128 bytes, `VLIB_BUFFER_PRE_DATA_SIZE`), which af_xdp's UMEM frames include. Nothing is copied.
- **Static outer fields.** An encapsulation writes a fixed 62-byte template: Ethernet, IPv6 and UDP, with source, hop limit, Next Header, port and checksum already filled in. Per packet it then writes only the traffic class, flow label, payload length, destination, source port and UDP length.

### Next hops without a FIB

The fabric's next hop depends only on the outer destination's locator, which is the block and slot 1. Slot 1 is 16 bits.

- **The table.** `auryn_nh[65536]` holds 4-byte next-hop indices, 256 KiB, of which only the nodes in the region are ever touched.
- **Each next hop:** the TX `sw_if_index`, the 14-byte Ethernet header, and an MTU.
- **Per packet:** one array load gives the rewrite.
  - On GCP every entry points at one next hop, the VPC gateway on the fabric NIC.
  - In the lab, each node's locator has the neighbour the agent found for it.
  - A CSID with no next hop drops the packet (`drop_no_route`), as `bpf_redirect_neigh` with no neighbour would.

**Where it replaces the kernel's lookups.** This takes the place of `bpf_redirect_neigh` (flow, edge ingress, gate to fabric) and of `gate_from_wire`'s `bpf_fib_lookup` (`gate.bpf.c:2610-2705`).

**The edge's emit is different.**
- It routes the inner packet in the attachment circuit's VRF ([Edge](#edge)). For that the plugin has its own route table: `auryn_route`, an LPM per VRF whose value is a next-hop index ([LPM](#lpm-tables)).
- It isn't VPP's FIB. Using VPP's FIB would mean enabling VPP's IP stack on the NIC, which would then send ND and MLD and answer ARP there, against the kernel that owns ND on that NIC.

### Tables

Every BPF map becomes one of six kinds of table. [Appendix A](#appendix-a-every-table) lists each map and where it goes.

| BPF map type | VPP structure | Notes |
|---|---|---|
| `ARRAY` of 1 (config) | a struct in the plugin's main, replaced whole under `vlib_worker_wait_one_loop` | the agent writes it through `auryn_*_config` |
| `ARRAY` of 4096 (`ring`) | `u64 ring[4096]`, owner and backup in one word, each slot stored atomically | a 32 KiB message sets all 4096 slots ([Appendix B](#appendix-b-api-sketch)) |
| `HASH` written by the agent | bihash of the key's size (`clib_bihash_8_8`, `_16_8`, `_24_8`, `_48_8`), value an index into a vector of records | records replaced by writing a new record and storing its index, the old freed after `vlib_worker_wait_one_loop` (`src/vlib/threads.h:132`) |
| `HASH` / `LRU_HASH` written by the data path (`flows`, `nat_rev`, `gate_flows`, …) | the **state segment**: fixed-size open-addressed tables in an agent-held memfd ([below](#the-state-segment)) | sized as today's `max_entries`; LRU's eviction becomes eviction of the oldest idle entry in the probe window |
| `LPM_TRIE` | `auryn_lpm` ([below](#lpm-tables)) | |
| `PERCPU_ARRAY` (counters) | `vlib_simple_counter_main_t`, per thread, in the stats segment | [Counters](#counters) |
| `RINGBUF` | the plugin's shared-memory rings ([Rings](#rings-events-holds-and-capture)) | |

**Dense IDs need no hash.**
- These are small integers that AURYN's compiler bounds:
  - instances, 1 to 65535;
  - deployments, up to 0xffff;
  - circuits, 1 to 12287;
  - VRFs, up to 16383;
  - sites and node indices, up to 4095.
- So `instances`, the rates and the circuits are flat vectors indexed by ID: one load, no hash. For example, an instance's 72-byte `auryn_instance` is at `instances[inst]`, a 4.6 MiB vector.

### LPM tables

AURYN's LPM keys are a scope that is matched whole (a VRF, a site and circuit, an environment and VRF, a policy, VRF, protocol and port), then an address that is a real prefix (`auryn-ng/bpf/include/abi.h:308-384`). `auryn_lpm` keeps that shape. *(Revised 2026-12-10 from M10's measurements, `extras/auryn/spikes/README.md`.)*

**The scope** is hashed into a `u32` table ID. `scope → table` is a bihash.

**One table per family, chosen by the packet's IP version, never by the address's bits.** IPv4 isn't stored mapped into the IPv6 structure.
- **Speed.** Mapped, every IPv4 prefix sits under the one /32 `::`, so the IPv6 form's first level can't narrow it. M10 measured 10.7 probes and about 360 ns a lookup over RIS's 1.25 million IPv4 prefixes, against 4 to 5 ns in an mtrie.
- **Correctness.** An IPv6 packet carrying `::ffff:a.b.c.d` can't reach an IPv4 entry by construction. Today the flow layer relies on `drop_martian` for that.

**Everything outside `auryn_lpm` keeps the mapped form.**
- The pair hash and the bucket are over 16-byte mapped addresses (`flowhash.h`, pinned by the parity vectors), and so are the 40-byte flow key, `nat_rev`, the events and FlowPeer's messages. Changing them would move every flow's owner, and break parity with BPF nodes during a roll.
- The agent sends prefixes as today: `prefixlen = 96 + n` over a mapped address for IPv4. The plugin unmaps them as it stores them, so neither the controller nor the agents change.

**IPv4: VPP's mtrie, sized by the table.**
- `ip4_mtrie_16`: a root of 64 Ki leaves, then 8-bit plies, so three dependent loads. Leaves are written with release stores (`ip4_mtrie.c:202`), so readers never lock. It costs 320 KiB before its first route.
- `ip4_mtrie_8`: 8-bit plies throughout, four loads, about 1 KiB empty.
- Measured over a full table, 3.8 to 4.2 ns against 5.1 to 5.4, and 49.6 MB each.
- **Which to use: by contents, not by kind.**
  - The scopes multiply: up to 16,383 VRFs, each (site, circuit) pair, each (environment, VRF) pair, and `ingress_lpm`'s (policy, VRF, protocol, port).
  - Choosing by kind (the 16-bit form for `class_lpm`, `deny_lpm` and `auryn_route`) would still give every VRF a 320 KiB denylist: 5 GiB at 16,383 VRFs, before a route of their own.
  - So every table starts as an `ip4_mtrie_8`, and is promoted to an `ip4_mtrie_16` when it passes 10,000 IPv4 prefixes. The threshold is a setting; M10 suggests it, M2 will check it.
  - **Promotion** builds the new mtrie on the main thread from the table's own prefix list, which the plugin keeps for dumps anyway. A full table takes well under a second. It then stores the table's pointer and frees the old mtrie after `vlib_worker_wait_one_loop`, as other table swaps do.
  - A lookup finds the old form or the new, both complete.
  - There's no demotion: a table that shrinks keeps its 320 KiB.
  - So only the VRFs that carry big tables pay for the fast root.
- **The exports.** Neither mtrie's `init`, `route_add`, `route_del`, `free` or `memory_usage` is exported from libvnet. The spike's branch adds `__clib_export` to them, a change to upstream or carry.

**IPv6: a bihash, with a first level by /32.**
- **The main table** is one `clib_bihash_24_8` keyed by (table, prefix length, masked address).
- **The first level** is a `clib_bihash_8_16` keyed by (table, the address's top 32 bits). Its value is a bitmap of the prefix lengths, 32 to 128, present under that /32.
- **A lookup:**
  1. one first-level probe;
  2. then the main table at each length in the bitmap, longest first;
  3. then the few lengths shorter than /32 that the table holds (17 in RIS's table).
- **Measured over RIS's 312,000 IPv6 prefixes:** 2.67 probes and 80 to 85 ns a lookup.
  - The first design probed every length present, longest first, as VPP's own IPv6 forwarding does. With RIS's 62 distinct lengths that was 33.3 probes and about 600 ns.
  - Small tables (a VRF's few prefixes, the martians) behave the same in either form. The first level costs one probe and saves the rest.
- **Updates** keep the first level in step. A put sets its length's bit under the prefix's /32. A delete clears it when the last prefix of that length under that /32 goes, which needs a count per bit, or a probe of the main table, on delete only.

**The denylist's common entries are one table, not a copy in every VRF.**
- **Today.** AURYN writes the martians and its own infrastructure into every VRF's `deny_lpm`, beside the operators' own entries (ARCHITECTURE.md, flow layer). That's because a BPF LPM's key includes the VRF, so there's no other way to reach them from a VRF's lookup.
- **In the plugin,** they go in one shared table, per family, and each VRF's `deny_lpm` holds only its operators' entries. A lookup reads both and the longer match wins. On a tie the shared entry wins, as the stricter reason (martian or infrastructure before the operators' list).
- **The same holds on every role:** the flow node's `deny_lpm`, the edge's, and the gate's on the workload node.
- **The agent splits what it writes,** by the reason each entry already carries (1 martian, 2 infrastructure, 3 the operators' list). Nothing changes in the controller or the fabric's messages.
- **Measured at 16,383 VRFs** (M10's `vrf-bench`; 28 IPv4 and 19 IPv6 common prefixes, 5 operator entries per VRF):

  | | Copied, as today | Shared |
  |---|---|---|
  | Memory | 60.6 KB a VRF, 992 MB in all | 18.1 KB a VRF, 297 MB |
  | IPv4 lookup | 14.0 ns | 8.5 ns |
  | IPv6 lookup | 205 ns | 118 ns |

  The shared table's second lookup costs about 0.5 ns (IPv4) and 6 ns (IPv6) while everything fits in cache, at 1 and 100 VRFs. At scale the shared layout wins on both counts: one hot table, rather than 16,383 copies competing for cache.

**Updates.**
- `auryn_lpm_update` carries puts and deletes together. The plugin applies the puts longest prefix first, then the deletes shortest first: the order `syncLPM` keeps today (`auryn-ng/internal/dataplane/dataplane.go:619-695`, ARCHITECTURE.md:271). So a lookup always finds the old answer or the new one.
- It is marked `is_mp_safe`, so a class table's 170,000 entries go in without a barrier.
- The first level's bit is set before the main table's entry is put, and cleared after it is deleted. So a lookup never misses a length that holds an entry.

### The state segment

Today the tables the data path writes live in pinned BPF maps. They outlive the agent, and an agent's restart changes nothing (ARCHITECTURE.md, HA and ISSU). VPP has no hitless restart (`src/plugins/ospf/ospf.rst:27` says so of VPP itself), and its heap dies with it.

So the tables that only the data path can rebuild live in a **state segment**:
- **What it is:** a memfd the agent creates, sizes and keeps, and hands to VPP at start over the plugin's socket (`SCM_RIGHTS`).
- **Which tables:**
  - the flow node's `flows`, `nat_rev` and `rates`;
  - the workload node's `gate_flows`, `gate_neighbour_flows`, `gate_dns`, `gate_learn_seen` and `gate_rates`;
  - every node's probe peers.
- **Layout:**
  - A header holds a magic number, a layout hash over the structs' definitions, the node's identity (role, node CSID, SID block, pair seed), and a generation number.
  - Then fixed-size tables, open-addressed with 8 slots to a 64-byte bucket line, addressed by offset, not pointer.
  - Readers are lock-free with a sequence count per bucket. Writers take a per-bucket lock bit, as bihash's do (`src/vppinfra/bihash_template.h:270-290`).
- **A new VPP re-attaches** if the header matches. A layout hash that differs is refused, as `ErrMapIncompatible` refuses changed pins today (`dataplane.go:279-280`): drain, then `--fresh`.

Why not bihash for these: bihash allocates from a heap by pointer, and only `bihash_16_8_32` has a 32-bit-offset mode (`src/vppinfra/bihash_16_8_32.h:16-20`). The flow key is 40 bytes and the gate's 44.

The agent's own tables don't need this: `instances`, `vip_lpm`, the class tables and verdicts are all re-pushed from what the agent holds. They live on VPP's heap, in bihash and `auryn_lpm`. `gate_verdicts` is written only by the agent, so it is one of these too.

The **insert race** in `do_from_inst` (`flow.bpf.c:1001-1056`) is kept as written:
- an add that refuses to overwrite (the segment's insert, like bihash's `is_add == 2` returning -2, `bihash_template_inlines.h:511-514`) stands in for `BPF_NOEXIST`;
- a second pass finds the other worker's flow and is NATed, or finds it made this very flow and follows it.

The **flow record** in a bucket slot is the key (40 bytes) plus an index to a 64-byte `auryn_flow_val` in a parallel array. That keeps the bucket's search to key compares on one or two lines, and the counters off them:
- `packets`, `bytes`, `rx_packets` and `rx_bytes` are relaxed atomic adds, as `__sync_fetch_and_add` today;
- `flags |=` stays a plain write that may lose a flag, as the BPF's comment accepts (`flow.bpf.c:362-366`).

### The clock

- **What the BPF uses:** `bpf_ktime_get_coarse_ns` (CLOCK_MONOTONIC_COARSE). The agent reads the same clock and writes stamps itself when it restamps a ring change and when it installs synced flows (`dataplane.go:96-101`, `436-439`).
- **What the plugin uses:** `clib_cpu_time_now()` turned into nanoseconds against a base CLOCK_MONOTONIC read at start, and refreshed per frame, not per packet. It is coarse the same way: AURYN's stamps move at most once a second (`AURYN_SEEN_EVERY`).
- **The agent never writes a time again.** Restamping becomes `auryn_flow_restamp{buckets}`, and FlowPeer installs are stamped by the plugin. The clock domain is the plugin's alone, and survives a VPP restart through the base read at start.
- **`auryn_since(now, then)`** returns 0 when `then` is after `now` (`auryn-ng/bpf/include/clock.h:20-23`). Workers' clocks can differ by microseconds, so it is kept as written.

### Threading

- **Workers poll the NICs' queues,** spread by the NIC's RSS. The fabric's entropy, in the outer UDP source port and flow label, is what spreads the flow node's and edge's traffic. gve does hash IPv6 UDP on its ports (M3: a fixed source port put every packet on one queue, a varying one spread them evenly), so `soft-rss` (`src/plugins/soft-rss`), handing off by our pair hash, is needed only for a NIC that doesn't.
- **No handoff on the hot path.** A flow's two directions may land on two workers, as they land on two CPUs today. The state segment's tables are shared, and readers never lock.
  - Considered: handing off by bucket, so each bucket belongs to one worker and its tables need no atomics. That costs a handoff for (N−1)/N of packets, which loses at 2 to 6 workers, the sizes AURYN's machine types allow. Kept as a measured fallback.
- **Config changes run on the main thread** through the binary API. Bulk messages are `is_mp_safe` (`src/vlib/api/memory_api.c:752-815`) and publish by pointer or index swap, freeing the old after `vlib_worker_wait_one_loop`. Nothing takes the worker barrier per epoch.
- **Class tables.** `classes`, the per-(environment, class) tables of 4096 deployments each, are replaced whole as today. The new 16 KiB table is written, then its pointer is stored in the `{env, class} → table` bihash.

### Rings: events, holds and capture

The BPF ring buffers, NFQUEUE and AF_PACKET become one mechanism, borrowed from the Snort plugin's DAQ (`src/plugins/snort/daq_vpp_shared.h`):
- a Unix socket, `/run/auryn/vpp/rings.sock`;
- memfd-backed rings, one producer per worker, handed over with `SCM_RIGHTS`;
- an eventfd for each consumer, signalled only on empty to non-empty.

| Ring | From → to | Record | Replaces |
|---|---|---|---|
| `flow_events` | flow workers → `auryn-flow` | `struct auryn_flow_event`, 64 B, the layout of `abi.h:222-231` | `flow_events` RINGBUF, 1 MiB |
| `flow_expired` | the expiry process → `auryn-flow` | flow key and flags | the agent's sweep ([Flow node](#flow-node)) |
| `gate_events` | workload workers → `auryn-workload` | `auryn_gate_event` (64 B) or `auryn_gate_end` (120 B), as `gate.h:369-385` | `gate_events` RINGBUF, 1 MiB |
| `gate_learn` | workload workers → `auryn-workload` | `auryn_gate_learn`, 40 B | `gate_learn` RINGBUF, 256 KiB |
| `hold` | workload workers → `auryn-workload` | a cookie, kind (miss or DNS), port, lengths, and the packet's bytes (up to 2 KiB) | NFQUEUE 6080 and 6081 |
| `verdict` | `auryn-workload` → workload workers | a cookie, verdict, mark, and optionally the flow and verdict to install | NFQUEUE's verdicts, and the agent's map writes on a miss |
| `capture/<instance>` | workload workers → `auryn-pcap` | TPACKET_V3-style blocks of whole frames, with direction and time | AF_PACKET on `h<table>` |

Records keep their C layouts, so the Go readers change their transport and nothing else. A full ring counts `event_lost`, `end_lost` or `learn_lost`, as today.

### Counters

- **Where they live.** Every counter enum (`auryn_counter`, `auryn_edge_counter`, `auryn_gate_counter`, `abi.h:403-472`, `gate.h:387-485`) becomes a per-thread `vlib_simple_counter_main_t` in the stats segment, named `/auryn/<role>/<name>` with today's lower-case names.
- **How they're read.** The agent reads them through GoVPP's stats client.
- **What that gains.** Today the counters leave a node only through `bpftool` over SSH (`lab/region/region.sh`). Here they can go into the agent's report, or to Vector, with no further data-path work.

### The control API

- **Generation.** `auryn.api` is compiled by `vppapigen`. The Go bindings come from GoVPP's `binapi-generator` (`make go-api-files`, `src/tools/vppapigen/generate_go.py`). GoVPP is Apache-2.0 and maintained by FD.io.
- **Transport.** The agent speaks the socket API on `/run/vpp/api.sock`. It is a Unix socket, so the MPTCP rule doesn't arise, though the module keeps its `godebug multipathtcp=0`.
- **The model is today's.** The controller pushes a whole `fabric.Config` per epoch. The agent diffs against what it last applied and sends puts and deletes in today's order:
  - the flow node's ten steps (`auryn-ng/cmd/auryn-flow/main.go:323-423`);
  - the edge's five (`auryn-ng/cmd/auryn-edge/main.go:283-439`);
  - the gate's eleven (`auryn-ng/internal/gate/gate_linux.go:792-926`).
  - In each, `map.Put` becomes an API call, and a batch becomes one message with a variable-length array ([Appendix B](#appendix-b-api-sketch)).
- **Adopting state.**
  - The agent stores an opaque digest in the plugin: the applied epoch, and the hash of the inputs `gate_agent` records today. `auryn_state_get` returns it with the plugin's identity (role, node, block, seed).
  - A restarted agent refuses another node's state, as it refuses another node's pins (`dataplane.go:183-228`). It reads back what it needs with dumps (`auryn_lpm_dump`, `auryn_instance_dump`, `auryn_gate_verdict_dump`, …).
  - It changes nothing until its first fabric, then reconciles: "a restart is a stop", unchanged (ARCHITECTURE.md, Egress gate).
- **Agent restarts are free.** VPP is a separate process, and its state stays put while the agent restarts. BPF's in-place program swap has no counterpart, and needs none: the plugin's code changes only with VPP ([Restarts](#restarts-upgrades-and-failure)).

### CPU and polling

- **Workers.** Each node gives VPP its main thread and N workers on separate physical cores.
  - Edges and flow nodes are `c3-standard-4` by default (`deploy/tofu/region/variables.tf`), and `c4-standard-2` in `cmm-gcp-sandbox`. On a 4-vCPU node that is the main thread plus 2 workers, leaving the agent and the kernel one physical core. On a 2-vCPU node it is the main thread and one worker.
- **Interrupt or adaptive.** Workers run in adaptive rx-mode by default: polling under load, interrupts when idle (`VNET_HW_IF_CAP_INT_MODE`, which needs `no-syscall-lock`). Busy polling (`busy_poll_usecs`) and pure polling are kept for nodes that measure better with them.
  - Today's flow and edge nodes spend no CPU when idle. A region of 3 edges, 3 flow nodes and 2 workload nodes polling flat out would hold 16 vCPUs busy with nothing to do.
  - **Measured (M4):** polling holds 51% of a `c3-standard-4` and 52% of a `c4-standard-2` at idle; adaptive and interrupt modes 1–2%; XDP and tcx about 0. Latency at 100 kpps is within a few µs for polling, XDP and tcx; adaptive and interrupt add about 10 µs at p50.
- **Workload nodes** give VPP 2 workers and leave the rest to guests. Polling there competes with nested KVM guests for the same cores, so adaptive mode is the default and isn't optional.

### S-BFD and path probes

One node, `auryn-reflector`, does today's `auryn_reflect` and `auryn_record` (`auryn-ng/bpf/include/probe.h:79-218`) for every role. `auryn-fabric-input` dispatches it on slot 2's `c0bf`; on an edge, also for its own `src` address.

**It answers a probe in place, after the same checks:**
- **Outer:** UDP checksum 0, at least 120 bytes.
- **Inner:** IPv6 to UDP 7784, payload length and UDP length both 32, a non-zero UDP checksum.
- **Addresses:** the outer source within the region's /32, and the inner addresses equal to the outer ones.
- **BFD:** version 1, length 24, a non-zero detect multiplier, M and A clear, D set, a non-zero `my_disc`. A wrong `your_disc` is `drop_reflector_discriminator`.

**The answer:**
- the outer and inner addresses swapped, the inner ports swapped, inner hop limit 255;
- state Up, diag 0, F set if P was;
- the discriminators swapped, `required_min_rx` 100,000, echo 0;
- sent out the way it came, with the next hop's Ethernet header.

**Its own probes' replies.** A reply (source port 7784) to this node's own probe updates the probe peers in the state segment (`auryn_probe_peers`'s fields), and is dropped. The agent reads them through the API, as it reads the pinned map today. A reply matching no peer counts `reflector_stray`.

**Sending is unchanged:** the agents send probes from a UDP socket bound to the node's reflector SID, through the kernel, which still owns the NIC's transmit for its own traffic.

**Path probes** use the reserved circuit 12287 (`ffff`) and need nothing of the edge beyond its emit (ARCHITECTURE.md, path probes).

## Edge

**NICs.**
- `eth0` is the attachment circuit on the external network, and `eth1` the fabric. Both are af_xdp with `auryn_xdp`.
- `cmm-gcp-sandbox`'s edges have one NIC for both. The XDP program takes both classes on it.
- The XDP program on `eth0` passes to the kernel:
  - what isn't the fabric's: anything to no VIP, link or circuit prefix;
  - GCP's health probes, sources in `health_lpm` to TCP `health_port`.

  So `auryn-edge`'s health server, the guest agent, sshd through IAP, DHCP and RA stay the kernel's, as they are now.
- The XDP maps come from the agent:
  - `xdp_dst`: an LPM of VIPs, links and circuit prefixes, by ifindex;
  - `xdp_health`: the probe ranges and the health port.

  They are pinned by name in the object, so the agent opens them with cilium/ebpf after VPP loads the program. This is the edge's `pass()` and health punt (`edge.bpf.c:195-226`), moved into the driver.

**`auryn-edge-ingress`**, on `eth0`'s packets. Everything `edge_ingress` does (`edge.bpf.c:228-332`), in this order:
1. **Circuit.** The circuit and its VRF come from `ingress_circuits[sw_if_index]`, a flat vector.
2. **Parse.** IPv4 maps to `::ffff:a.b.c.d`, with the traffic class from the whole TOS byte, and `l4proto` 0 on a later fragment. IPv6 is parsed with no extension-header walk, as today.
3. **Is it the fabric's?** `vip_lpm{vrf, dst}`, else `links`, else `circuit_prefixes`. If all three miss, drop and count `pass`: XDP shouldn't have sent it, so it can't go to the kernel now.
4. **Not a VIP:** the address is only in `links` or `circuit_prefixes`, so `drop_not_vip`.
5. **Hash key.** An ICMP error is keyed by its quoted pair, not swapped (`auryn-ng/bpf/include/pkt.h:107-130`).
6. **Owner.** Compute `auryn_pair_hash` and the bucket, then read `ring[bucket]`. A missing slot, owner 0 or `0xffffffff` is `drop_no_owner`.
   - Owner 0 is treated as no owner here, as the edge does today. The flow node doesn't treat it so ([Open questions](#open-questions)).
7. **Encapsulate.** Prepend 62 bytes from the template:
   - the Ethernet header from `auryn_nh[0x4000 | owner]`;
   - outer IPv6 with the inner traffic class, a flow label of `hash & 0xfffff`, payload length, Next Header 17, hop limit 64, the edge's `src`, and the ingress SID `B:4OOO:<8000+vrf>:<d000+circuit>:0`;
   - UDP from `0xc000 | (hash & 0x3fff)` to 6080, with its length and checksum 0.
8. **Send.** Check the length against the next hop's MTU. One that doesn't fit is `drop_too_big`: no ICMP, no fragment. Today the BPF relies on the fabric's MTU, so this check is new; it costs a compare and stops a silent loss in the VPC. Otherwise TX on `eth1`.

**`auryn-edge-emit`**, on `eth1`'s packets, from `auryn-fabric-input`. Everything `edge_emit` does (`edge.bpf.c:371-490`):
1. **Reflector.** If the destination is the edge's own `src` and the inner packet is IPv6, run the reflector ([S-BFD](#s-bfd-and-path-probes)).
2. **Site.** Slot 1 must be `0x3000 | site`.
3. **Slot 2:**
   - a global CSID is `drop_emit_next`, since edges don't shift;
   - `8000` to `bfff` is `drop_vrf_emit`;
   - `d001` and up is a circuit;
   - anything else is dropped and counted as `pass`, where the stack's blackhole drops it today.
4. **Circuit.** `attachment_circuits[circuit]` from a flat vector; a miss is `drop_no_attachment_circuit`.
5. **Decapsulate.** Advance 62 bytes, to the inner IPv4 or IPv6 header. Anything but variant 1 is `drop_decap`.
6. **Source check.** If the circuit is `checked`, `emit_sources{site, circuit, src}` must hit, else `drop_foreign_source`.
7. **Denylist.** A hit in `deny_lpm{vrf, dst}` is `drop_denied`.
8. **Route.** `auryn_route{vrf, dst}` gives a next hop; a miss is `drop_no_route`.
   - The table holds what the circuit's Linux VRF `vac1` holds today: its defaults, which follow the NIC's gateways every 5 s (`auryn-ng/cmd/auryn-edge/attachment_circuit.go`). The agent writes them through the API instead of netlink.
   - At M9's colo edge, the same table takes BGP's routes, from GoBGP through the agent.
9. **MTU.** A packet over the next hop's MTU is `drop_too_big`, as `BPF_FIB_LKUP_RET_FRAG_NEEDED` is today.
10. **Send.** Write the next hop's Ethernet header and TX on `eth0`. There is no TTL or hop-limit decrement and no ICMP, as today.

**What goes away:**
- Linux VRF `vac1` as a data-path table: its defaults move into `auryn_route`. `vac1` stays only if the health server keeps using it.
- `accept_local`.
- The kernel's blackhole of the site's locator, as a data-path matter: XDP sends the whole /48 to VPP, which drops what no emit takes. The blackhole stays for when VPP is gone.

**The path-probe TAP `aprobe`** (`auryn-ng/cmd/auryn-edge/paths.go`) becomes a VPP tap v2 (`src/plugins/tap`) whose host side the agent opens as today. `auryn-edge-ingress` treats it as circuit 12287's.

## Flow node

**NIC.** `eth0` on the internal network, af_xdp with `auryn_xdp`:
- what goes to the node's /48 to VPP;
- everything else to the kernel: controller gRPC on 7700, FlowPeer on 7701, sshd, metadata.

**`auryn-flow`**, from `auryn-fabric-input`. This is `flow_ingress` (`flow.bpf.c:1220-1261`) and everything it calls. The order of checks is kept exactly, because the parity tests compare drop reasons, not only drops.

| Slot 2 | Function | VPP |
|---|---|---|
| `0001`–`7fff`, `fn & 0xfff ≠ 0` | shift (WS7 part 2) | `auryn-shift`: hop limit ≤ 1 is `drop_hop_limit`; else decrement it, move bytes 6–15 to 4–13, zero 14–15, and send. It runs before the inner parse, as now (`flow.bpf.c:1198-1218`) |
| `c0bf` | S-BFD reflector | `auryn-reflector` ([below](#s-bfd-and-path-probes)) |
| `8000`–`bfff` | ingress in VRF `fn − 0x8000` | `do_ingress` |
| `c010` | from instance | `do_from_inst` |
| `c002` | install | `do_install` |
| anything else | | `drop_unknown_fn` |

**The inner parse** is `parse_l3` and `parse_quoted` (`auryn-ng/bpf/include/pkt.h:145-353`), ported line for line:
- IPv4 needs `ihl ≥ 5`. A later fragment has no ports.
- IPv6's extension headers are walked up to 8 deep: Hop-by-Hop, Routing, Fragment, AH, Destination Options, 135, 139, 140, 253 and 254.
- ICMP errors are turned around through their quote.
- A v4-mapped address is `drop_martian`.

The BPF version is bounded by the verifier. In C it is bounded by the same constants and nothing else, so the 512-byte stack that split `do_from_inst` into `__noinline` pieces stops mattering (`docs/m7/ws7-options.md:95`).

**`do_ingress`** (`flow.bpf.c:745-814`):
1. `foreign()`: the outer source must be in `edge_sites`, and `site_circuits{site, circuit} == vrf`.
2. The owner from the pair hash. If it isn't this node and the packet isn't marked redirected: write the owner into slot 1, OR `0x0001` into bytes 10–11, and send. This happens once.
3. Look up `flows` by `{vip, remote, ports, proto, scope 0, vrf}`.
   - **Hit:** touch the flow, and un-NAT the destination port with an incremental checksum update.
   - **Miss:** `vip_lpm` gives the VIP and environment. Then `steer()`, `placements`, `instances`. Then isolation, then `ingress_denied`, the three-step LPM: port, then port 0, then protocol 0.
4. Write the instance's SID and send.

**`steer()`** (`flow.bpf.c:618-657`):
1. Mask the source to the v4 or v6 aggregate.
2. A hit in `affinity{env, vrf, masked}` is the deployment.
3. Else hash the masked source with `src_seed` into a bucket, look up `class_lpm{vrf, masked}`, and take `classes{env, class}[bucket]`.
4. Else take the general class's table.

Each lookup is one `auryn_lpm` probe set or one load from a 16 KiB table.

**`do_from_inst`** (`flow.bpf.c:934-1085`). The same checks in the same order:
1. `instances[inst]`, a flat vector.
2. The outer source must be the instance's SID, else `drop_spoof`.
3. Isolation.
4. `behind()`, then the gateway check for ICMP errors.
5. `denied()`: martian, infra or denylist.
6. `east_west_to`: rewrite the outer source to the node's own SID, flag the peer's SID, and send.
7. The east-west flag check, then the owner and redirect.

Then the device-side key and `nat_ext`, and the two-pass insert:
- `refuse()`: SMTP, quarantine and the new-flow caps;
- `leave_by()`;
- `pick_port`: `jhash2` over remote, port and protocol with seed 0, then at most 32 candidates in the instance's port block;
- the insert that refuses to overwrite.

`created` then writes `nat_rev`, rewrites the source port, and sends the packet to the backup's install SID, or emits it if there is no backup.

The **new-flow caps** (`rates`) are per instance and per deployment. With dense IDs they become two flat vectors of `{start, count}` in the state segment, updated with an atomic add. The non-atomic reset at a new second is kept, as written.

**`do_install`** (`flow.bpf.c:1095-1151`):
- `leave_by()`, the record, the stale-reverse-entry cleanup, and an insert that overwrites (`BPF_ANY`), then emit;
- no source check, as today.

**Expiry moves into VPP.**
- **Today.** The agent iterates the whole `flows` map every 5 s, expires the owned buckets' idle flows, and streams keys and flag changes to backups (`auryn-ng/cmd/auryn-flow/expiry.go`, `internal/flowexpiry`). The table it walks is a hash map read through syscalls.
- **In the plugin.** An `auryn-flow-expiry` process walks the state segment's flow records linearly every 5 s, in slices per main-loop pass so no pass takes long.
  - It applies `Timeouts.Expired` (`flowexpiry.go:66-73`) with the fabric's overrides, which the agent sets with `auryn_flow_timeouts`.
  - It deletes the flow and its `nat_rev` entry.
  - It writes the key and the flow's counts to `flow_expired`. The agent turns each record into `FlowPeer.Expire` for the bucket's backup and a `flow.end` event.
  - It writes flag changes the owner picked up into the same ring, for `FlowPeer.Install`.
  - Backups never expire, and only owned buckets are walked, by the ring in force.
- **What stays in Go:** the decisions that use the controller's view. The two quiet sweeps (`settle`) before a node drops buckets it no longer holds become `auryn_flow_drop_buckets{bitmap}`, sent by the agent.

**Flow sync** (`internal/flowsync`):
- **Receiving.** `auryn_flow_install{n, flows[]}` takes 1000 flows a message, the sender's batch (`flowsync.go:279`), and is `is_mp_safe`. Each flow is an insert that overwrites, plus `nat_rev` if NATed, stamped now.
- **Sending.** `auryn_flow_dump{buckets bitmap}` streams only the buckets wanted, where today's sender iterates the whole map in Go and filters (`cmd/auryn-flow/sync.go:131-201`).
- **Removing.** `auryn_flow_expire{keys[]}` deletes the keys an owner expired.
- FlowPeer's TLS server, epoch fence and identity check stay in the agent, unchanged.

**Events.** Each new flow writes an `auryn_flow_event` to `flow_events`, which the agent reports as `flow.start` (`auryn-ng/cmd/auryn-flow/events.go`).

## Workload node

The workload node changes most:
- the kernel's VRFs, ip6tnl tunnels with FOU, the GUE port, the owner-link dummy, the redirector's TUN, bridges, veths, the nftables table with its two queues, and AF_PACKET capture all go;
- so do the eleven gate programs (`auryn-ng/bpf/gate.bpf.c`).

VPP takes all of it.

```mermaid
flowchart LR
  vm["VM (QEMU)"] <-->|"vhost-user<br/>(VPP server)"| port["instance port<br/>MAC 00:00:5e:00:02:01<br/>in FIB table T"]
  port --> pin["auryn-port-input<br/>(sort · capture rx · tags)"]
  pin --> gi["ip4/ip6-input → auryn-gate-out<br/>(gate_from_inst)"]
  gi --> lk["ip4/ip6-lookup (table T)<br/>default via instance tunnel"]
  lk --> mc["ip4/ip6-midchain<br/>(the one hop: TTL, ICMP from gateway)"]
  mc --> enc["auryn-inst-encap<br/>owner · east-west · redirect"]
  enc --> ftx["auryn-fabric-tx → af_xdp"]
  enc -->|"redirect"| red["memif (ip) → auryn-redirector"]
  frx["auryn-fabric-input"] --> irx["auryn-inst-rx<br/>(gate_from_fabric · decap)"]
  irx --> l3["ip4/ip6-input on the tunnel<br/>(unnumbered to the port) → lookup T → rewrite"]
  l3 --> go["auryn-gate-in<br/>(gate_to_inst · DNS hold · pad · capture tx)"]
  go --> port
```

### Attachments

- **VMs: vhost-user, VPP as server.**
  - One interface per NIC, from `create vhost-user socket /run/auryn/vhost/<clone>-<nic>.sock server` (`src/plugins/vhost-user`).
  - libvirt's `<interface type='vhostuser'>` with `<source type='unix' mode='client' path=…><reconnect enabled='yes' timeout='1'/></source>`, model virtio.
  - **Shared memory is already in place.** vhost-user needs the guest's memory shared, and AURYN's VMs already have it: their RAM is one shared memfd, for keyhound and forks (`auryn-ng/internal/workload/vm.go:170`).
  - **Queues.** One queue, as today (`vm.go:207-213`). More only where a device's image takes them.
  - **Split rings, not packed.** They survive a VPP restart without the guest's (`vhost-user.rst`, "Server and client").
  - **Feature bits** are masked to vhost-net's set as libvirt offers it today (`feature-mask`, `vhost_user.c:622`), so a device reads the same virtio features it reads now. Offloads (`gso`) stay off, as they are on today's taps, where nothing sets them.
- **Network namespaces (the lab's devices) and containers: tap v2.**
  - The tap is persistent, made by the agent, moved into `i<ID>` under `eth<NIC>`, and attached by VPP (`attach`, `persist`, `src/plugins/tap/tap.h:15-24`).
  - So VPP never enters a namespace and needs no `CAP_SYS_ADMIN`.
  - It is the same path for any runtime, as the design constraints require: nothing here works only for a VM.
- **Dead ends:** an interface in no table and no bridge domain, admin up, and every frame dropped and counted.

### The port's VRF and the one hop

Today `v<table>` is a Linux VRF per port. Its forwarding between `h<table>` and the tunnels is the only router hop a device sees: TTL counts down there, and ICMP errors come from the gateway's address (`auryn-ng/internal/workload/workload.go:26-33`). VPP keeps that hop and makes it its own.

**Tables.** Each port gets VPP FIB tables `ip table T` and `ip6 table T`, with `T` the port's table number as today. The port's interface is bound to them.

**The gateway.**
- Each instance's gateway prefix goes on the port's interface. `fe80::1` is its link-local (`ip6_link_set_local_address`, `src/vnet/ip/ip6_link.h:18`), and it has no other.
- RA is suppressed (`ip6 nd <if> ra-suppress`). DAD stays off.
- The interface's MAC is `00:00:5e:00:02:01`, the same on every port, as today.
- VPP's `arp-reply` and ND answer for the gateway and `fe80::1`, as the kernel does today. The ping plugin answers echo to the gateway.

**Per instance.**
- A **tunnel interface** `auryn-t<id>`, a point-to-point interface of the plugin's device class. It is unnumbered to the port (`set interface unnumbered auryn-t<id> use <port>`), so an ICMP error the hop raises has the gateway's address as its source, as the kernel's do now.
- Its **adjacency is a midchain** (`adj_nbr_midchain_update_rewrite`, `src/vnet/adj/adj_midchain.h:38`). `ip4-midchain` and `ip6-midchain` count the TTL down and raise time-exceeded. The fixup runs `auryn-inst-encap`.
- **The table's default route** in each family is via `auryn-t<id>`. Each VIP route in the fabric is a route via the VIP on the port.
- **MTU.** The tunnel's MTU is 1532, the underlay's 1580 less 48. A device's 1500-byte packet fits, and nothing larger arrives while devices keep 1500. PMTU signalling waits for M10, as today.

This is how VPP's own `ipip` and `gre` tunnels work. It mirrors today's `t<id>` with `encap fou` and `r<id>`, except that one interface does both directions.

**`auryn-inst-encap`**, which replaces `t<id>`'s FOU encapsulation and `gate_to_fabric` (`gate.bpf.c:2481-2532`) in one place:
- **Source:** the instance's own SID, as today (WS4 part 6).
- **Destination, by `vnet_buffer` metadata:**
  - **Allow:** `B:4OOO:c010:<inst32>:<flags16>`, the owner computed here: `auryn_pair_hash` of the inner pair (the quoted pair for an ICMP error) gives the bucket, and `ring` the owner.
    - So the `4000` placeholder, the `flowowner` dummy and its route go.
    - No owner, or no fabric yet, is `drop_no_owner`.
    - If the gate marked the flow east-west, `0x0002` goes at byte 12.
  - **Redirect:** `B:1HHH:c1RR:<inst>:<flags>`, and the packet goes to the redirector's memif instead of the fabric ([Redirector](#redirector)).
- **Outer fields:**
  - traffic class copied from the inner header;
  - flow label: an inner IPv6 packet's own, as `USE_ORIG_FLOWINFO` gives today; for IPv4, 20 bits of the inner 5-tuple's hash;
  - UDP source port `0xc000 | (5-tuple hash & 0x3fff)`;
  - hop limit 64, checksum 0.

  The source port's range changes: today it is the kernel's per-flow choice in the ephemeral range. It still carries per-flow entropy, which is all the internal load balancer and ECMP need. *(Claude's lean.)*
- **A miss** the gate queued and nobody released is `drop_unqueued`, as now.

**Inbound** (`auryn-inst-rx`, from `auryn-fabric-input` on `c000`). This replaces `gate_from_fabric`'s instance branch, the kernel's GUE port and `r<id>`:
1. Slot 6 non-zero is `drop_gue`. So are flags other than 0 or exactly `0x0002`, and a UDP checksum.
2. Clear the east-west flag, and carry it, with slot 6's rule index, into `vnet_buffer2` (`unused[6]`, `src/vnet/buffer.h:511-512`). This replaces the `AURYN_GATE_MARK_*` marks, repacked as today: an 8-bit magic, an 8-bit kind, a 16-bit argument.
3. The instance comes from `instances[inst]`. An instance this node doesn't hold is dropped and counted, where today it meets the locator's blackhole.
4. Decapsulate. Set the RX interface to `auryn-t<id>` and go to `ip4-input` or `ip6-input` in table `T`.
5. The lookup finds the VIP on the port. `ip4-rewrite` counts the TTL down (the one hop, inbound), and the packet reaches the port's output arc.

### The gate

The gate's logic is ported as written, in nodes on VPP's feature arcs. Positions match today's tcx order.

| Today | VPP node | Arc and place |
|---|---|---|
| AF_PACKET capture, ingress | `auryn-capture-rx` | `device-input`, first, so the capture sees what the device sends, including what the gate drops |
| `gate_to_copy` (block port sorting) | `auryn-port-input` | `device-input`, after capture ([L2](#l2-wires-segments-and-blocks)) |
| `gate_from_inst` | `auryn-gate-out` | `ip4-unicast`, `ip6-unicast`, before lookup |
| `gate_to_inst` | `auryn-gate-in` | `interface-output`, before capture |
| AF_PACKET capture, egress | `auryn-capture-tx` | `interface-output`, last, so the capture sees answers and padding |
| `gate_to_fabric` | `auryn-inst-encap` | midchain fixup ([above](#the-ports-vrf-and-the-one-hop)) |
| `gate_from_redirector` | `auryn-redirector-rx` | the memif's input |
| `gate_from_fabric` | `auryn-inst-rx`, `auryn-wire-rx`, `auryn-shift`, `auryn-reflector` | `auryn-fabric-input`'s dispatch |
| `gate_from_wire`, `gate_from_block`, `gate_from_segment`, `gate_to_segment`, `gate_from_copy` | the wire and block-end device classes, `auryn-copy-in`, `auryn-copy-out` | [L2](#l2-wires-segments-and-blocks) |

**`auryn-gate-out`** (`gate.bpf.c:2158-2289`), in today's order:
1. Port, tags, parse, mapped addresses, isolation, the instance by family.
2. An NS for `fe80::` is dropped.
3. `local()` and `resolver()` pass.
4. Look up `gate_flows`; idle flows are stale per protocol.
5. Stray ICMP errors are dropped.
6. `deny_lpm`.
7. On a new flow: the per-instance cap; the hard denies (martian, infra, denylist); the upstream port's rules; then `gate_verdicts` (exact port, then protocol, then any), unexpired.
8. A miss is held ([below](#the-slow-path-and-dns-held-not-copied)).
9. An allow not `RuleEnvironment`'s is overridden for quarantine and SMTP.
10. `decide()` writes the flow and a `gate.flow` event. `act()` sets the buffer's action, east-west flag or redirector, read later by `auryn-inst-encap`.

**`auryn-gate-in`** (`gate.bpf.c:2291-2411`):
- pad to 60 bytes;
- marks, parse, isolation;
- what passes without a flow;
- flow lookup and the reversed key;
- `drop_upstream`;
- a new inbound flow, east-west if marked or if the source has a `RuleEnvironment` verdict.

`gate_verdicts` is an `auryn_lpm` keyed by instance, protocol and port, written only by the agent. `gate_flows` and its neighbour twin are in the state segment.

### The slow path and DNS: held, not copied

**Why not the punt socket.** NFQUEUE holds a packet in the kernel while the agent decides, and so a device's first SYN meets a verdict rather than a drop (ARCHITECTURE.md, Egress gate). VPP's punt socket copies a packet out and frees it (`src/vnet/ip/punt_node.c:389-391`). Its re-injection reads one buffer and marks it locally originated (`punt_node.c:528-586`). That is a new packet, not the held one, so it can't do this.

**The hold ring.** It follows the Snort plugin's DAQ, which keeps buffers in VPP and resumes the feature arc by verdict (`src/plugins/snort/dequeue.c:133-162`):
1. **Holding.** A miss in `auryn-gate-out` parks the buffer in a per-worker hold table, with the next feature index and a cookie. It writes a `hold` record with the cookie, the kind, the port, and the packet's bytes:
   - 128 bytes for a miss, as NFQUEUE's `MaxPacketLen` today;
   - all of it for a DNS answer.
2. **Deciding.** The agent decides as now (`auryn-ng/internal/gate/slowpath_linux.go:76-247`) and answers in the `verdict` ring with the cookie, accept or drop, the action and redirector, and the flow and verdict to install.
3. **Releasing.** An input node, `auryn-hold-dequeue`, woken by eventfd:
   - applies the install: the verdict into `gate_verdicts` (or the environment's restored), the flow into `gate_flows` with no overwrite;
   - then sends the buffer on with `vnet_feature_next`, or drops it.

   Today a miss costs a `map.Put` or two through syscalls before `SetVerdictWithMark`. Here those writes travel with the verdict, in one shared-memory message.
4. **Bounds**, as today's:
   - at most 1024 held per worker; a full table drops and counts the newcomer;
   - held up to 1 s before the first fabric, then `drop_no_fabric`;
   - with no agent reading, nothing is released.
   - New: a held packet with no verdict in 1 s is dropped and counted, `drop_hold_timeout`, where NFQUEUE would keep it.

**DNS answers.** `auryn-gate-in` holds UDP and TCP from source port 53, forwarded to a snooping port, before the device has them. The resolver's own answers come from `169.254.169.254` or `fd20:ce::254` and aren't held. This replaces the `dns` chain (`auryn-ng/internal/gate/nft_linux.go:96-125`). The snooper is unchanged (`snoop.go`, `snoop_linux.go`).

**What goes with nftables.**
- The `inet auryn` table, its two queues, and the redirector fence.
- The fence's invariant, "nothing reaches the redirector but the gate's hand-off", now holds by construction: no route and no feature leads to the memif but `auryn-inst-encap`'s redirect branch.

### Redirector

- **The link.** `auryn-redirector` takes a memif in IP mode (`src/plugins/memif`, role master in VPP) in place of its TUN, through GoVPP's pure-Go memif. It reads and writes the same bytes as now: the outer IPv6 packet to or from a redirect SID (`auryn-ng/cmd/auryn-redirector/main.go:155-172`).
- **Its answers** come in on the memif to `auryn-redirector-rx`, `gate_from_redirector`'s checks (`gate.bpf.c:2552-2577`):
  - from the node's `c1RR`;
  - to an instance SID of this node, with no flags and slot 6 zero;
  - the redirect SID's instance equal to the destination's.

  It then goes straight to `auryn-inst-rx`.
- **What goes.** The /56 route to the TUN existed only for the kernel's reverse-path check (ARCHITECTURE.md, SRv6 and SIDs), and goes. So does `firewalld`'s part in it.
- **The redirector's confinement doesn't change.** It is still a user of its own with no capabilities, handed its link by the agent.

### Boundary resolvers

- **Today:** veth `d<table>`/`p<table>` into `dns<node>.<dep>`, and for each circuit `u<upTable>`/`up<circuit>` with its own VRF and tunnels (`auryn-ng/internal/workload/resolver_linux.go`).
- **With VPP:** each becomes a tap v2 whose host side is in the resolver's namespace, made by the agent and attached by VPP as above.
  - `d<table>`'s VPP side is in table `T`, with a route to the resolver addresses and a static neighbour for `02:00:00:00:00:53`.
  - `u<upTable>` is a port of its own, of kind Upstream, gated by `auryn-gate-out` and `auryn-gate-in` with the Upstream flag. It has its own table and tunnel, as now.
- **Unchanged:** CoreDNS, Unbound and the namespace.

### L2: wires, segments and blocks

**Bridge domains.**
- A copy's bridge `b<copy>` becomes a VPP bridge domain with learning off, flooding and unknown-unicast flooding on, and ARP termination off: AURYN answers ARP and ND itself, by its own rules.
- Its static FDB comes from the bindings, as today's static entries do (`auryn-ng/internal/workload/bindings_linux.go:198-260`), through `l2fib` static entries.

**Wires** (End.DX2 and H.Encaps.L2.Red).
- A wire `w<copy>n<node>`/`s<copy>n<node>` is today a veth pair with a bridge port, split horizon and offloads off. In VPP it is one interface of the plugin's `auryn-wire` device class, in the bridge domain with split-horizon group 1, so wires don't flood to wires.
- **Sending: its TX function is `gate_from_wire`** (`gate.bpf.c:2610-2705`).
  - VPP doesn't lift VLAN tags into metadata, so the frame arrives whole. More than two tags is `drop_wire_size`.
  - Pad to 60 bytes. Over 1528 is `drop_wire_size`.
  - Prepend 66 bytes: Ethernet from `auryn_nh` for the far node, IPv6, UDP from the frame's hash, and GUE `00 8f 00 00`. Then TX on the fabric.
  - The managed neighbours the agent keeps for each far end (`segment_linux.go:350-405`) become `auryn_nh` entries.
- **Receiving: `auryn-wire-rx`**, from `auryn-fabric-input` on `c001`, does `gate_from_fabric`'s variant-0 checks:
  - GUE exactly `00 8f 00 00`, checksum 0;
  - frame 60 to 1528 bytes;
  - `gate_wire_ends{copy, from}`, and the outer source the peer's (`drop_wire_peer`).

  It then strips 66 bytes and enters `l2-input` as the wire interface's frame.

**Segment ports.** An instance NIC on a segment is a vhost-user or tap interface that is a member of the bridge domain.
- `gate_from_segment`, `gate_to_copy`'s segment branch, `gate_to_segment` and `gate_from_copy` run as `auryn-copy-in` and `auryn-copy-out`.
- They sit on the L2 feature arcs `l2-input-ip4`, `l2-input-ip6`, `l2-input-nonip` and `l2-output-ip4`, `l2-output-ip6`, `l2-output-nonip`, as the ACL plugin's L2 nodes do (`src/plugins/acl/dataplane_node.c:824-870`, `dataplane_node_nonip.c:245`).
- An answer goes back out the same port by `l2-output` with the RX interface as TX, where today it hairpins with `bpf_redirect(skb->ifindex)`.

**Block ports.** An instance port that is L3 to its gateway and L2 to its copy's neighbours.
- Today that is `gate_to_copy` at the head of `h<table>`, which sends what isn't for the gateway's MAC to veth `k<table>`, whose peer `l<table>` is in the bridge.
- In VPP, `auryn-port-input` on `device-input` does the sorting:
  - frames to the gateway MAC go on to `ethernet-input`;
  - the rest go to the port's **block end**, an interface of the plugin's `auryn-block-end` class, a member of the bridge domain, by entering `l2-input` with it as the RX interface;
  - `go_both` copies the buffer (`vlib_buffer_copy`) to both.
- What the bridge domain sends to the block end reaches its TX function. That is `gate_from_block` (`gate.bpf.c:2714-2733`): `neighbour_in`, then the port's output arc with the block mark, so `auryn-gate-in` counts it `from_block` and doesn't make it a flow.
- This replaces the `k`/`l` veth pair, its offload settings and `vnowhere`.

**The responder and the learner** (`gate_to_copy`'s `arp_port`, `ip6_port`, `glean`, `neighbour_out`, `nd.h`):
- The C moves as it is: it already builds Linux's answer bytes and validates by RFC 4861 §7.1.1.
- `bpf_skb_load_bytes` and `bpf_skb_store_bytes` become direct buffer access.
- `nd_checksum_partial` goes. vhost-user hands VPP whole frames with their checksums, unless offloads are negotiated, which they aren't. So ND is always verifiable, and every NS is answered or not by the rules alone.
- `gate_bindings`, `gate_copy_macs`, `gate_copy_ports` and `gate_pairs` are agent-written bihash and `auryn_lpm` tables. `gate_learn` is a ring, rate-limited per port as today: 16 a second, refreshes once a minute, moves once a second.

### Capture, IDS and keyhound

- **Capture.** `auryn-capture-rx` and `auryn-capture-tx` copy each frame of a captured port into `capture/<instance>`: a memfd per instance, holding one block ring per worker, with TPACKET_V3's shape (4 × 1 MiB blocks, retired after 100 ms).
  - Captured ports are as today: instance ports and segment ports (`auryn-ng/internal/workload/plumb_linux.go:485-504`).
  - IPv6 frames go to the IPv6 instance's file and the rest to the IPv4 instance's (`auryn-ng/internal/pcap/pcap.go:14-24`).
  - The positions are as AF_PACKET's are today: before the gate on the way in, after it on the way out.
- **auryn-pcap** gets the memfd and eventfd for its instance from the agent, over its socketpair, in place of the AF_PACKET socket. It still runs unprivileged in an empty namespace. It merges the workers' block rings by time and writes the same files and pipes.
  - Handing over one instance's memfd grants that instance's frames and no others, as handing over a socket filtered to one ifindex does today.
- **Snort and keyhound** read auryn-pcap's pipes and are unchanged.
- **Inline Snort** (ARCHITECTURE.md lists it under "not built") becomes possible without new mechanism: the Snort plugin attaches inline to the port's arcs (`snort attach instance … interface … inout`, `src/plugins/snort/cli.c`). Snort stays an IDS until decided otherwise.

### Other workload functions

- **The shift** (`gate_shift`, `gate.bpf.c:2861-2884`) is `auryn-shift`, the flow node's code: GSO can't arrive, so `drop_shift_gso` stays as a counter at zero.
- **The S-BFD reflector:** [below](#s-bfd-and-path-probes).
- **Clone readiness**, today the kernel's neighbour for the device's MAC (`ready_linux.go`), becomes VPP's neighbour table on the port. The agent subscribes with `want_ip_neighbor_events_v2`.

### What the workload node stops doing

| Gone | Why |
|---|---|
| `ip_forward`, `forwarding`, `rp_filter`, `*_l3mdev_accept`, `fb_tunnels_only_for_init_net` sysctls; the local rule's move to 32765 | the kernel forwards nothing of AURYN's |
| The FOU/GUE port on 6080; `fou6`, `vrf` and `dummy` modules | `auryn-inst-rx` and `auryn-inst-encap` |
| `v<table>`, `r<id>`, `t<id>`, `flowowner`, `vnowhere`, `b<copy>`, `k`/`l`/`w`/`s` veths | VPP tables, tunnel interfaces, bridge domains and the plugin's device classes |
| Instance SIDs on `lo`, the `B:4000::/48` route, the redirectors' /56 route | SIDs are table entries in the plugin |
| `inet auryn`, NFQUEUE 6080 and 6081, the fence | the hold ring; the memif |
| Firewalld's loose IPv6 reverse-path check | nothing passes the kernel's check |
| The locator blackhole, as a data-path matter | kept for when VPP is gone |

## Stealth invariants

Each invariant AURYN holds today, and what holds it on VPP:

| Invariant | Today | On VPP |
|---|---|---|
| Edges and flow nodes never decrement TTL or send ICMP | BPF never forwards through the stack | the fabric's nodes never reach `ip*-rewrite` or `ip*-icmp-error`; they write their own L2 header and go to TX. VPP's IP is never enabled on the NICs, so it sends nothing there at all |
| Drops look like path loss | `TC_ACT_SHOT` | `error-drop` with a counter; no reply of any kind |
| The device sees one hop, its gateway | the Linux VRF's forwarding | `ip*-midchain` outbound and `ip*-rewrite` inbound, in the port's table; ICMP from the gateway by the tunnel's unnumbered address |
| The gateway answers ARP/ND and echo as a Linux router would | it is a Linux router | it is VPP. **Its behavior differs, and is a decision** ([below](#the-gateways-persona)) |
| No host link-locals toward workloads, only `fe80::1` | addresses removed, `addr_gen_mode=1` | `fe80::1` set as the only link-local; MLD for its solicited-node group is what VPP sends ([below](#the-gateways-persona)) |
| Frames to devices are at least 60 bytes | `gate_to_inst`, `gate_from_copy` | `auryn-gate-in`, `auryn-copy-out` |
| The virtio device a guest sees is ordinary | vhost-net, libvirt's defaults | **not yet**: on vhost-user a guest sees no TX checksumming, scatter-gather or TSO, and no EVENT_IDX or RING_RESET (M6). A feature mask only removes what VPP has; `gso` and `event-idx` close part of the gap |
| Nothing reaches a SID from a device | `5f00::/16` a martian at the gate and the flow layer | unchanged: `deny_lpm` |

### The gateway's persona

Today the gateway is a Linux 6.12 router. A device that probes it sees Linux's:
- ICMP rate limits (`icmp_ratelimit`, a token bucket per destination);
- how much of the original packet an error quotes (as much as fits in 576 bytes for IPv4, 1280 for IPv6);
- its neighbour behavior: NS from the gateway's address, NUD probes, retransmit timers, reachable time;
- its MLD reports.

VPP differs in each:
- its ICMP errors are throttled globally, not per destination (`src/vnet/ip/icmp4.c:557`, and `icmp6.c`);
- its neighbour table ages entries without NUD's states (`ip_neighbor.c`, `neighbor-config`);
- it sends MLD when IPv6 is enabled on an interface (`src/vnet/ip6-nd/ip6_mld.c:249`).

No single answer is "right": a real device's gateway is some router or other. But what a device sees must be the same across deployments, plausible, and not change when a region rolls to VPP. Three ways:
1. **Accept VPP's behavior** as the new persona, tested once and pinned by `TestOneHop` and the responder tests.
2. **Match Linux's** where a device can tell: ICMP rate limiting per destination and quote length, done in a feature on `ip4-icmp-error` and `ip6-icmp-error`; NUD timing, by the plugin answering for the gateway itself, as it already answers for bindings.
3. **Choose a router to look like**, a Cisco one perhaps, as M10's personas propose, and make the plugin answer as that router does.

Claude leans to 2 for the roll, so nothing a device can see changes with it, and to 3 with M10's personas. *(For Chris to decide.)*

**Measured (M7, in Lima, VPP against a Linux gateway set up as `plumb_linux.go` sets a port):**
- ICMP errors from VPP carry TTL 255, where Linux's carry 64.
- Echo replies to fragmented pings come back at TTL 63, not 64.
- VPP answered 57 to 90 of 1,000 TTL-expiring probes to one destination in a second, where Linux answered 6.
- VPP sends no protocol unreachable, and drops TCP to the gateway's ports silently where Linux resets it.
- A TTL-expiring packet that has to wait for ARP is dropped with no error, because VPP checks TTL after the next hop resolves.
- What matched: quote lengths, the IPv6 rate limits, and no RA, DAD or MLD from the gateway.

Each is a line in this decision. The last is structural, the rest configuration or a small feature.

## Security and confinement

**The new process.** `auryn-vpp` runs as user `auryn-vpp` in a new SELinux domain, `auryn_vpp_t`. It has only what its parts need:

| Need | For | Capability or permission |
|---|---|---|
| Load and attach `auryn_xdp`, set queues | af_xdp | `CAP_NET_ADMIN`, `CAP_BPF` and `CAP_PERFMON`: M5 found all three needed (without `CAP_PERFMON` the attach is refused), and neither `CAP_SYS_ADMIN` nor `CAP_IPC_LOCK` |
| AF_XDP sockets | af_xdp | `CAP_NET_RAW` |
| Pin the UMEM | af_xdp, buffers | `CAP_IPC_LOCK`, or `LimitMEMLOCK=infinity` |
| Taps the agent made | tap v2 `attach` | `/dev/net/tun`, `/dev/vhost-net`; no namespace entry, so no `CAP_SYS_ADMIN` |
| Sockets | API, stats, rings, vhost-user, memif | files under `/run/vpp` and `/run/auryn`, group `auryn` for the agents only |
| Hugepages, if used | buffers | `hugetlbfs` access; VPP falls back to normal pages without them (`src/vlib/buffer.c:743-757`) |

- **What M5 found the unit needs besides:** `unix { runtime-dir … }` (a system user has no `/run/user/<uid>`); a policy rule letting `init_t` enter the domain with `nnp_transition`, since `NoNewPrivileges=yes` blocks the transition otherwise; and XDP maps that aren't pinned under `/sys/fs/bpf`, which is root's alone and which VPP's af_xdp can't redirect libbpf from (or an af_xdp option to set libbpf's pin root, a small VPP change). audit2allow lists 25 rules for the domain (`spikes/README.md`, M5).
- **Plugins.** Every VPP plugin is disabled but those the role needs (`plugins { plugin default { disable } }`): af_xdp, the auryn plugin, and on workload nodes vhost-user, tap, memif and ping. So nothing parses what it needn't.
- **CLI.** VPP's CLI socket is root's alone.

**What it costs.** Today, attacker-controlled bytes are parsed by BPF that a verifier bounds, and by the kernel's stack. On VPP, they are parsed by C that nothing bounds but its tests:
- packets from the Internet on edges;
- devices' packets on workload nodes.

**The workload node is where this matters.**
- **vhost-user maps each guest's RAM into VPP.** VPP's virtqueue handling becomes part of the guest-to-host boundary, where today that is vhost-net in the kernel.
- **The blast radius grows.** A device that compromises VPP holds every guest's memory on the node and the fabric's link, where today a guest that escapes is held in its own QEMU by sVirt.
- **Mitigations:**
  - masking every virtio feature a device doesn't need (indirect descriptors among them, if the images work without them);
  - fuzzing the plugin's parsers and VPP's virtqueue code with the corpora `make fuzz` already has, through a harness that calls the nodes' per-packet functions ([Testing](#testing-and-parity));
  - keeping `auryn_vpp_t` unable to reach anything but its sockets, the NIC and hugepages.
- **sVirt and the sockets.** Each vhost-user socket is labelled `svirt_image_t` with its VM's MCS pair by the agent. **Measured (M6):** QEMU connects only then. As VPP makes it (`var_run_t`), or with another guest's pair, the connection is refused (`denied { write } … tclass=sock_file`), so one guest's QEMU can't reach another's socket. A refused guest also leaves `virsh start` waiting: QEMU waits for its first vhost-user connection before the guest runs.

This is one of the arguments in [Where this departs from the brief](#where-this-departs-from-the-brief).

**The agents get simpler.**
- `auryn-flow` and `auryn-edge` lose `CAP_BPF` and `CAP_PERFMON`, and keep `CAP_NET_ADMIN` only for the edge's VRF and health sockets. They hold no capabilities to talk to VPP, only the API socket's group.
- `auryn-workload` loses nftables and NFQUEUE. It keeps namespaces, taps, libvirt and the keepers, so it stays root, as ARCHITECTURE.md explains.
- The XDP maps the edge agent writes need `CAP_BPF`, so on edges the agent keeps it, or VPP writes those maps from API calls. *(Claude's lean: VPP writes them, so no agent holds BPF.)*

## Restarts, upgrades and failure

| Event | Edge | Flow node | Workload node |
|---|---|---|---|
| Agent restarts | nothing changes: VPP forwards on; the agent re-adopts by `auryn_state_get` and dumps | the same; FlowPeer sync resumes | the same; held packets wait up to 1 s, then fail closed, as today |
| VPP restarts, planned | drain (503), the load balancers take the edge out (4 s internal, 10 s external), restart, serve | drain the node out of the ring, let the backups serve, restart, rejoin: today's kernel-upgrade path | clones lose their network for VPP's restart time; vhost-user reconnects (split rings); the state segment keeps flows and the gate's state; the agent re-pushes config |
| VPP dies | `auryn_xdp` drops VIP traffic (fallback `XDP_DROP`); health turns 503 when the agent sees the API socket close | the agent sees the socket close and stops reporting, so the node is down in 350 ms and its backups take over; nothing is lost but packets in flight | as a planned restart, unplanned |
| Kernel or VPP upgrade | as a planned restart | as a planned restart | a planned outage of the node's clones' network, seconds long; no live migration, as today |

**The agent must report the data plane's liveness.** Today a dead agent on a live node is a down node (ARCHITECTURE.md, flow layer: "Agent liveness is not dataplane liveness"). On VPP the converse matters too: a live agent with a dead VPP must stop heartbeating at once. The agent holds the API socket and treats its loss as the node going down.

**Warm restart, measured.** With the state segment, a VPP restart on a workload node loses the network for the time it takes to:
1. start VPP;
2. re-attach the segment;
3. re-create the af_xdp interfaces;
4. re-push the fabric;
5. reconnect vhost-user.

**Measured.**
- On a fabric node, without the segment, traffic stops for about 340 ms per restart, SIGKILL or SIGTERM alike (M8: VPP's CLI in 230–270 ms, the af_xdp interface 50–90 ms more, config 30 ms).
- A vhost-user guest saw a 1.07 s gap across a VPP restart that took 478 ms (M6).
- A device sees that as a link flap, which is a tell. Today the same upgrade of the gate's BPF is invisible. Kernel upgrades take clones down either way.
- **The fallback (M9).** When VPP dies or stops, the classifier stays attached and drops what is VPP's (`no_socket`), while the kernel's own traffic carries on. When VPP deletes its af_xdp interface, the program comes off, and the kernel forwards fabric packets back out (hop limit 63) unless AURYN's locator blackhole is there. It must stay.

## Testing and parity

**One source for hashes and SIDs.**
- `bpf/include/{jhash.h,flowhash.h,sid.h,abi.h,bytes.h,clock.h}` already build as user-space C (`bpf/tools/hashvec.c`, `sidvec.c`). The plugin includes them from `auryn-ng/bpf/include` at build time.
- `make vectors`' outputs (`internal/flowkey/testdata/vectors.txt`, `internal/srv6/testdata/vectors.txt`) get a C test in the plugin, so a header change that breaks either side fails both.

**Per-packet logic as pure functions.**
- Each node's per-packet decision is an `always_inline` function of `(tables, bytes, metadata) → (action, rewritten bytes, counter)`, called by the node's quad loop.
- The same function is behind `auryn_test_run{role, entry, bytes} → {action, bytes, counter}`. That message is the counterpart of `BPF_PROG_TEST_RUN`, and runs on the main thread against the node's live tables.

**The parity harness gets a second backend.**
- `internal/dataplane/sim_test.go` runs the real edge and flow programs under `BPF_PROG_TEST_RUN`, chained by SID, against `internal/model` (`TestSteeringMatchesModel`, `TestCollisionsMatchModel`, `TestFailoverMatchesModel`, `TestRandomWalkMatchesModel`, and the rest).
- A backend interface with two implementations, BPF and VPP, runs every one of those tests against both. VPP's backend starts one VPP per simulated node with no NICs, in Lima, and drives it through `auryn_test_run`.
- The gate's tests in `internal/gate` get the same treatment where they use `PROG_TEST_RUN`, and run against VPP with taps into namespaces where they use veths.

**The lab.**
- `lab/netns/up.sh`'s nodes each run a VPP, with af_xdp in copy mode on their veths, or af_packet where a veth won't take XDP.
- That is about ten VPPs in an 8-CPU Lima VM, so the lab's VPPs run with no workers, adaptive or interrupt mode, and small buffer pools ([Appendix C](#appendix-c-startup-configuration)).
- Every scenario under `lab/e2e` runs unchanged except where it reads counters through pins (`lab_test.go:1273-1315`), which reads the stats segment instead.
  - `TestUpgradeInPlace` and `TestABIRoll` become warm-restart and layout-hash tests.
  - `TestGracefulRestart` becomes agent restart with VPP running.

**Fuzzing.** The per-packet functions build into a libFuzzer harness outside VPP, fed by the corpora `make fuzz` keeps, plus virtqueue descriptor chains for vhost-user.

**Performance.**
- A pair of load-generator VMs on GCP (TRex, Apache-2.0) send GUE as edges and instances would. They measure each role's Mpps, latency and loss at the VM's bandwidth tier, against today's BPF nodes on the same machine types.
- ARCHITECTURE.md records no throughput figure for any BPF program today (none in M0 to M7's logs), so this harness has to measure the baseline first.

## Deployment

**Building.**
- VPP is built for Rocky 10 from a pinned stable release, not this tree's `rc0`: in Cloud Build for amd64 and in Lima for arm64, never on Rosetta. It is packaged as `auryn-vpp` with `vpp-dev` for the plugin's build.
- The plugin builds out of tree from `auryn-ng/vpp/`, so VPP isn't forked. VPP is Apache-2.0; libxdp and libbpf, which af_xdp links, are LGPL-2.1 or BSD-2-Clause.
- `auryn_xdp.o` is built with the other BPF objects, and licensed "Dual BSD/GPL" as they are.

**Units.**
- `auryn-vpp.service`: `User=auryn-vpp`, the capabilities above, `LimitMEMLOCK=infinity`, `Restart=on-failure`, `RestartSec=1`, ordered before the agent's unit.
- The agent's unit `Requires=` and `After=` it, and the agent hands VPP the state segment before VPP creates any interface.

**Startup configuration** per role is in [Appendix C](#appendix-c-startup-configuration). VPP's YAML configuration (`docs/configuration/yaml.rst`) is the other choice. The legacy form is shown because every option used has documentation there.

**Memory.**
- Buffers: 64Ki per NUMA node at 2 KiB, about 160 MiB with headers, as the UMEM.
- A flow node's state segment for 1<<20 flows: about 64 MiB of records and 64 MiB of buckets, plus `nat_rev`'s 1<<18.
- The workload node's `gate_flows` (1<<17) and neighbour flows (1<<16): about 20 MiB.
- `class_lpm` at 170,000 entries: tens of MiB.
- The denylists at 16,383 VRFs: about 300 MB, shared; about a gigabyte, if copied as today.
- Every role fits in 1 GiB of main heap at the scales the regions run now, and 2 GiB with every VRF in use.

## Phases

*(Revised 2026-12-10 for [the recommendation](#the-recommendation-after-the-spikes).)* Each phase ends with its tests passing, and a region rolled onto it in a closed window.

| Phase | What | Exit |
|---|---|---|
| A. XDP on GCP | `flow_ingress`, `edge_ingress` and `edge_emit` as XDP programs: `bpf_fib_lookup` and `bpf_redirect` (or `XDP_TX`) for `bpf_redirect_neigh`; gve's four settings in the agents' NIC setup; the fabric NIC's MTU at 2000 | every `*MatchesModel` test under `BPF_PROG_TEST_RUN` with the XDP programs; M2's harness on the region's machine types against today's tcx; a region rolled one node at a time, since tcx and XDP nodes share a fabric |
| B. The shared denylist | one LPM for the martians and infrastructure, one per VRF for the operators' entries, in the BPF of all three roles | the containment and VRF scenarios; memory at the region's VRF count |
| C. Upstream | the five VPP fixes on this branch; a generic GUE tunnel feature for VPP | merged in FD.io, or carried with a reason |
| D. The colo edge on VPP | the plugin's edge part on stock VPP (FIB, VRFs, `linux-cp`, GoBGP or FRR), DPDK or native drivers on the colo's NICs | M11 to M13 answered; the edge tests against a VPP backend of the parity harness; M9's edge rolled |
| E. Flow nodes on VPP | only if D's numbers say a VPP flow node beats an XDP one where both get a real NIC | M2's harness, the two side by side |

The workload node stays on the kernel and the tcx gate in every phase. Its design below is kept for the decision to revisit, not as a plan.

## Measurements: results and what's next

M1 to M10 have been run; [the recommendation](#the-recommendation-after-the-spikes) sums them up and [the spikes' README](spikes/README.md) has them whole. What the recommended direction needs next:

| # | Question | How |
|---|---|---|
| M11 | VPP's own IPv6 FIB with RIS's full table: its lookup probes each length present, as the proposal's first IPv6 design did, which M10 measured at 600 ns | load RIS's IPv6 table into a VPP FIB table; time lookups through `ip6-lookup` with the packet generator |
| M12 | VPP on a colo NIC (DPDK or a native driver): Mpps and latency for the edge's ingress and emit, against the same programs as XDP on the same NIC | M2's generator and hairpin, on metal |
| M13 | The cost of stock VPP's path against the spike's direct one: `ip6-input`, lookup and `ip6-rewrite` (locally originated, so no hop decrement) against `auryn-spike-hairpin`'s own rewrite | a `stock` mode in the hairpin node, M2's ladder |
| M14 | The XDP port's numbers on the region's machine types, with the real programs rather than the spike's hairpin | phase A's exit |

## Open questions

- **Owner 0.** The edge treats ring owner 0 as no owner (`edge.bpf.c:295-299`); the flow node doesn't (`flow.bpf.c`, `do_ingress`). The port has to pick one meaning for both. This is today's behavior, not something the port adds.
- **The gateway's persona** ([above](#the-gateways-persona)).
- **Events from flow nodes.** On GCP, flow nodes write `flow.events` with no Vector configured to ship them (`deploy/tofu`, only `workload.tf` sets the attributes). That is unchanged by this, but phase 2 is a good time to close it.
- **Inline Snort** becomes cheap ([Capture](#capture-ids-and-keyhound)). Whether to use it is a policy decision, not a data-plane one.
- **The edge's XDP maps**: written by the agent with `CAP_BPF`, or by VPP from API calls ([Security](#security-and-confinement)).
- **The source port of an instance's packets**, which changes range ([above](#the-ports-vrf-and-the-one-hop)).
- **The vhost-user tell**, if the workload node is ever revisited: VPP's `gso` and `event-idx` options close part of M6's gap; whether VPP has RING_RESET at all is unchecked.
- **gve's low-rate tail:** every variant, XDP included, showed p99 past 2 ms at 1,000 pps (M4). Likely gve's interrupt moderation; unmeasured, and the same for any data plane.
- **A Shield or Concentrator on VPP.** DXwire's Concentrators (M8) are Rust over QUIC, and a VPP edge doesn't change them. Whether a Concentrator should hand frames to a co-located VPP edge over memif is for M8.

## Where this departs from the brief

*(Chris's brief, 2026-12-09: VPP at every layer, NICs by af_xdp, maximum performance. Claude recommends otherwise on GCP, from the spikes' measurements; the brief stands until Chris rules.)*

- **On GCP, VPP over af_xdp isn't the maximum-performance option; native XDP is.** On gve today af_xdp gets copy mode only (M1). In it, VPP is no faster than XDP to 1.6 Mpps, holds two cores to poll, and its transmit wedges past what the NIC takes (M2). The brief's aim, maximum performance, points at XDP there.
- **VPP stays in the plan where its strengths apply: a real NIC, a full BGP table, an ecosystem.** That's M9's colo edge, built on stock VPP with GUE offered upstream, so AURYN rides on tested code rather than a large private plugin.
- **The workload node stays where it is.** This was Claude's view before the spikes, for three reasons. The guests, nested, aren't limited by the gate. vhost-user maps every guest's memory into one C process. And a VPP upgrade becomes a link flap. M6 measured the flap at 1.07 s and added a fourth reason, the offload tell; M4 measured what polling costs the guests' cores.
- **The design below is kept whole,** so revisiting any of it, the workload node included, starts from a design and its measurements, not a sketch.

---

## Appendix A. Every table

**Flow node**, from `auryn-ng/bpf/flow.bpf.c:72-258`:

| Map | Today | On VPP | Written by |
|---|---|---|---|
| `config` | ARRAY 1, 44 B | `auryn_flow_config` struct | agent |
| `ring` | ARRAY 4096 | `u64 ring[4096]` | agent |
| `flows` | HASH 1<<20, 40 B → 64 B | state segment, 1<<20 | data path, FlowPeer, expiry |
| `nat_rev` | HASH 1<<18, 48 B → u32 | state segment, 1<<18 | data path, FlowPeer, expiry |
| `instances` | HASH 1<<16 → 72 B | flat vector by instance ID | agent |
| `placements` | HASH 1<<16, 24 B → u32 | `clib_bihash_24_8` | agent |
| `vip_lpm` | LPM 1<<12 | `auryn_lpm`, scope VRF | agent |
| `edge_sites` | HASH 1<<10, 16 B → u16 | `clib_bihash_16_8` | agent |
| `site_circuits` | HASH 1<<12 | `clib_bihash_8_8` on (site, circuit) | agent |
| `reaches` | LPM 1<<12 | `auryn_lpm`, scope (site, circuit) | agent |
| `circuit_prefixes` | LPM 1<<12 | `auryn_lpm`, scope (site, circuit) | agent |
| `deny_lpm` | LPM 1<<14 | `auryn_lpm`: the martians and infrastructure in one shared table, the operators' entries scoped by VRF ([LPM](#lpm-tables)) | agent |
| `rates` | LRU 1<<17 | two flat vectors (instance, deployment) in the state segment | data path |
| `class_lpm` | LPM 1<<20 | `auryn_lpm`, scope VRF | agent |
| `ingress_lpm` | LPM 1<<20 | `auryn_lpm`, scope (policy, VRF, protocol, port) | agent |
| `affinity` | LPM 1<<18 | `auryn_lpm`, scope (environment, VRF) | agent |
| `east_west` | LPM 1<<14 | `auryn_lpm`, scope (environment, VRF) | agent |
| `classes` | HASH 1024 → u32[4096] | `clib_bihash_8_8` → pointer to a 16 KiB table | agent |
| `counters` | PERCPU_ARRAY | stats segment `/auryn/flow/*` | data path |
| `flow_events` | RINGBUF 1 MiB | ring `flow_events` | data path |
| `new_flow` | PERCPU scratch | the node's stack | — |
| `auryn_probe_peers` | HASH 4096 | state segment | agent (peers), data path (replies) |

**Edge**, from `auryn-ng/bpf/edge.bpf.c:55-176`:

| Map | On VPP |
|---|---|
| `config` | `auryn_edge_config` struct |
| `edge_agent` | the agent's digest (`auryn_state_set`) |
| `ring` | `u64 ring[4096]` |
| `vip_lpm`, `links`, `deny_lpm`, `circuit_prefixes` | `auryn_lpm`, and `vip_lpm`, `links` and `circuit_prefixes` also mirrored into `auryn_xdp`'s `xdp_dst` |
| `health_lpm` | `auryn_xdp`'s `xdp_health` only: VPP never sees a probe |
| `attachment_circuits` | flat vector by circuit ID |
| `emit_sources` | `auryn_lpm`, scope (site, circuit) |
| `ingress_circuits` | flat vector by `sw_if_index` |
| `counters` | stats segment `/auryn/edge/*` |
| (new) `auryn_route` | `auryn_lpm`, scope VRF → next hop |

**Workload gate**, from `auryn-ng/bpf/gate.bpf.c:100-327`:

| Map | On VPP |
|---|---|
| `gate_config` | `auryn_gate_config` struct |
| `gate_ports` | per-`sw_if_index` vector of port records |
| `gate_flows`, `gate_neighbour_flows` | state segment (1<<17, 1<<16) |
| `gate_verdicts` | `auryn_lpm`, scope (instance, protocol, port), agent only |
| `gate_redirectors` | flat vector 1–255 |
| `ring` | `u64 ring[4096]` |
| `deny_lpm` | `auryn_lpm`: shared martians and infrastructure, the operators' entries by VRF |
| `gate_rates`, `gate_learn_rates` | flat vectors in the state segment |
| `gate_dns` | state segment, 1<<14 |
| `gate_events`, `gate_learn` | rings |
| `gate_wires`, `gate_wire_ends` | the wire device class's instance data; `clib_bihash_8_8` for `{copy, from}` |
| `gate_blocks`, `gate_block_ends` | the block-end device class's instance data |
| `counters`, `slow_counters` | stats segment `/auryn/gate/*` |
| `gate_names`, `gate_agent`, `gate_lookups` | the agent's own; kept in the agent's memory and, for restart, in the plugin's opaque digest (`auryn_state_set`) or a file under `/run/auryn` |
| `gate_bindings`, `gate_copy_macs` | `clib_bihash_24_8`, `clib_bihash_16_8` |
| `gate_copy_ports` | per-`sw_if_index` vector |
| `gate_learn_seen` | state segment |
| `gate_pairs` | `auryn_lpm` over the 20-byte MAC-pair key (a scope of MAC, MAC, protocol, port), or a bihash on its three exact lengths, 96, 104 and 120 bits |
| `auryn_probe_peers` | state segment |

## Appendix B. API sketch

The messages, grouped by role. Each bulk message is `is_mp_safe`, takes a variable-length array, and is applied in the order its section of `ARCHITECTURE.md` requires. Replies carry a count and the first error.

```
/* all roles */
autoreply define auryn_node_config { u32 client_index; u32 context;
  vl_api_auryn_role_t role; u16 node_csid; u8 block[4]; u32 pair_seed;
  vl_api_ip6_address_t underlay; vl_api_interface_index_t fabric_sw_if_index; };
autoreply define auryn_ring_set { ...; u64 epoch; vl_api_auryn_slot_t slots[4096]; };
autoreply define auryn_nexthop_set { ...; u32 nh; vl_api_interface_index_t sw_if_index;
  vl_api_mac_address_t dst; vl_api_mac_address_t src; u16 mtu; };
autoreply define auryn_nexthop_bind { ...; u32 n; vl_api_auryn_csid_nh_t map[n]; };
autoreply define auryn_lpm_update { ...; vl_api_auryn_lpm_table_t table;
  u32 n_put; u32 n_del; vl_api_auryn_lpm_entry_t entries[n_put + n_del]; };
define auryn_lpm_dump { ...; vl_api_auryn_lpm_table_t table; };
autoreply define auryn_state_set { ...; u64 epoch; u8 digest[32]; u32 len; u8 opaque[len]; };
define auryn_state_get { ... };          /* identity, epoch, digest, layout hash */
define auryn_test_run { ...; vl_api_auryn_entry_t entry; u32 len; u8 bytes[len]; };
define auryn_test_run_reply { ...; vl_api_auryn_action_t action; u32 counter;
  vl_api_interface_index_t tx; u32 len; u8 bytes[len]; };
autoreply define auryn_probe_peer_add_del { ... };
define auryn_probe_peer_dump { ... };

/* flow */
autoreply define auryn_flow_config { ...; u32 src_seed; u8 v4_bits; u8 v6_bits;
  u16 general_class; u32 inst_new_flows; u32 dep_new_flows; };
autoreply define auryn_instance_update { ...; u32 n_put; u32 n_del; vl_api_auryn_instance_t i[]; };
autoreply define auryn_placement_update { ... };
autoreply define auryn_edge_site_update { ... };
autoreply define auryn_site_circuit_update { ... };
autoreply define auryn_class_table_set { ...; u16 env; u16 class; u32 deployment[4096]; };
autoreply define auryn_class_table_del { ...; u16 env; u16 class; };
autoreply define auryn_flow_install { ...; u32 n; vl_api_auryn_flow_t flows[n]; };
autoreply define auryn_flow_expire { ...; u32 n; vl_api_auryn_flow_key_t keys[n]; };
define auryn_flow_dump { ...; u8 buckets[512]; };   /* bitmap of 4096 */
autoreply define auryn_flow_restamp { ...; u8 buckets[512]; };
autoreply define auryn_flow_drop_buckets { ...; u8 buckets[512]; };
autoreply define auryn_flow_timeouts { ...; u32 unreplied; u32 rst; u32 fin;
  u32 tcp; u32 udp; u32 other; };

/* edge */
autoreply define auryn_edge_config { ...; vl_api_ip6_address_t src; u16 site;
  u16 health_port; u32 discriminator; };
autoreply define auryn_circuit_update { ...; u32 n_put; u32 n_del; vl_api_auryn_circuit_t c[]; };
autoreply define auryn_xdp_update { ... };    /* xdp_dst, xdp_health, if VPP writes them */

/* workload */
autoreply define auryn_gate_config { ...; u32 inst_new_flows; u64 idle_tcp; u64 idle_udp;
  u64 idle_other; vl_api_ip_address_t resolver[2]; };
autoreply define auryn_port_add_del { ...; vl_api_interface_index_t sw_if_index;
  vl_api_auryn_port_kind_t kind; u32 inst[2]; u32 deployment; u32 flags;
  vl_api_ip_address_t gw[2]; u32 table; u32 copy; };
autoreply define auryn_inst_tunnel_add_del { ...; u32 inst; vl_api_ip6_address_t sid;
  vl_api_interface_index_t port; };   /* creates auryn-t<id> and its midchain */
autoreply define auryn_gate_verdict_update { ... };
autoreply define auryn_gate_flow_update { ... };      /* environment pass, ends */
define auryn_gate_flow_dump { ... };
autoreply define auryn_redirector_add_del { ...; u8 id; vl_api_interface_index_t memif; };
autoreply define auryn_wire_add_del { ...; u32 copy; u16 from; vl_api_ip6_address_t peer;
  vl_api_ip6_address_t sid; u32 bd; };
autoreply define auryn_block_add_del { ...; vl_api_interface_index_t port; u32 bd;
  vl_api_mac_address_t gateway; };
autoreply define auryn_bindings_update { ... };
autoreply define auryn_pairs_update { ... };
autoreply define auryn_capture_enable_disable { ...; vl_api_interface_index_t port; u32 inst[2]; };
```

The rings aren't API messages. The agent connects to `/run/auryn/vpp/rings.sock`, names a ring, and receives its memfd and eventfd with `SCM_RIGHTS`, as the Snort DAQ does (`src/plugins/snort/daq_vpp_shared.h:42-49`).

## Appendix C. Startup configuration

**A flow node** on `c3-standard-4` (4 vCPU, 2 physical cores). The core numbers are illustrative; read the siblings from `lscpu`:

```
unix {
  nodaemon
  cli-listen /run/vpp/cli.sock
  log /var/log/auryn/vpp.log
  coredump-size unlimited
}
socksvr { socket-name /run/vpp/api.sock }
statseg { socket-name /run/vpp/stats.sock size 64M per-node-counters off }
cpu { main-core 0 corelist-workers 1,3 }
memory { main-heap-size 1G main-heap-page-size 2M }
buffers { buffers-per-numa 65536 default data-size 2048 page-size 2M }
plugins {
  plugin default { disable }
  plugin af_xdp_plugin.so { enable }
  plugin auryn_plugin.so { enable }
}
auryn {
  role flow
  state-segment-fd 3        # handed by the agent; or a path under /run/auryn
  rings-socket /run/auryn/vpp/rings.sock
}
```

The interfaces are made by the agent through the API once its first fabric gives the node's identity: `af_xdp_create_v4{host_if eth0, rxq_num 65535, mode ZERO_COPY, flags MAC_REUSE|NO_SYSCALL_LOCK, prog /usr/lib/auryn/auryn_xdp.o}`, then `sw_interface_set_rx_mode` adaptive, then the plugin's RX redirect.

**An edge** is the same, with:
- `auryn { role edge }`;
- two af_xdp interfaces, `eth0` and `eth1`, each with the classifier;
- the af_xdp plugin's queues for both NICs on the same two workers.

**A workload node** on `c3-standard-8`: `corelist-workers` two cores, the rest left to guests, plus

```
plugins { ... plugin vhost_user_plugin.so { enable } plugin tap_plugin.so { enable }
          plugin memif_plugin.so { enable } plugin ping_plugin.so { enable } }
vhost-user { coalesce-frames 32 coalesce-time 0.001 dont-dump-memory }
auryn { role workload }
```

`dont-dump-memory` keeps guests' RAM out of VPP's core dumps. Those would otherwise hold every device's memory, outside the evidence path that seals it.

**The lab**, one per netns node, in Lima:

```
cpu { workers 0 }
unix { poll-sleep-usec 100 }
buffers { buffers-per-numa 8192 page-size 4K }
memory { main-heap-size 256M main-heap-page-size 4K }
```

af_xdp runs in copy mode on veths there, or af_packet where a veth refuses XDP.

## Appendix D. The XDP classifier

`auryn_xdp.bpf.c`, about 150 lines. It is the only BPF that stays:

```c
struct { __uint(type, BPF_MAP_TYPE_XSKMAP); __uint(max_entries, 64);
         __type(key, __u32); __type(value, __u32); } xsks_map SEC(".maps");
struct { __uint(type, BPF_MAP_TYPE_ARRAY); __uint(max_entries, 1);
         __type(key, __u32); __type(value, struct auryn_xdp_config); } xdp_config SEC(".maps");
/* edge only */
struct { __uint(type, BPF_MAP_TYPE_LPM_TRIE); __uint(map_flags, BPF_F_NO_PREALLOC);
         __uint(max_entries, 1 << 13); __type(key, struct auryn_xdp_dst_key);
         __type(value, __u8); __uint(pinning, LIBBPF_PIN_BY_NAME); } xdp_dst SEC(".maps");
struct { /* LPM of health-probe sources */ } xdp_health SEC(".maps");

SEC("xdp") int auryn_xdp(struct xdp_md *ctx)
{
  /* 1. Ethernet, then IPv6 or (edge circuit NICs only) IPv4.
   * 2. Fabric: IPv6, nexthdr 17, dport 6080, daddr's first 6 bytes one of
   *    the node's locators (block + slot 1; up to 4 in the config: a
   *    workload node's, a flow node's, an edge site's).
   *      -> bpf_redirect_map(&xsks_map, ctx->rx_queue_index, XDP_DROP)
   * 3. Edge circuit NIC: daddr in xdp_dst (VIPs, links, circuit prefixes)
   *      -> if TCP to health_port from xdp_health: XDP_PASS (the kernel's
   *         health server answers, as edge_ingress's punt does today)
   *      -> else bpf_redirect_map(..., XDP_DROP)
   * 4. Anything else: XDP_PASS. */
}
```

- **The fallback.** `XDP_DROP` as `bpf_redirect_map`'s fallback is what makes VPP's absence fail closed for what is VPP's, and leaves everything else to the kernel.
- **Pinned maps.** `xdp_dst` and `xdp_health` are pinned by name, so the edge agent, or VPP, writes them after VPP loads the object.
- **Fragments and extension headers.** The fabric's packets have no extension headers: an IPv6 fragment to a locator doesn't match step 2, goes to the kernel, and meets its blackhole. That is today's handling, since the fabric never fragments.
