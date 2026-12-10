#!/bin/bash
# M9: auryn_xdp's fallback. Does fabric traffic fail closed when VPP is gone,
# while the kernel's own traffic carries on?
#
# For each state of VPP, sends fabric packets (to the DUT's locator) and
# pings the DUT's kernel, then records:
#   hairpinned  fabric packets VPP sent back to the sink locator
#   leaked      fabric packets the DUT's kernel forwarded back (hop limit 63)
#   icmp6_err   ICMPv6 errors the DUT's kernel sent about them
#   xdp_*       auryn_xdp's counters over the step
#   attached    whether an XDP program was on dut0
#   ping        the kernel's management traffic: replies of 5
#
# The states, in order: running; killed (SIGKILL); restarted; stopped
# (SIGTERM); restarted, then the af_xdp interface deleted; then that again
# with AURYN's locator blackhole in the DUT's kernel.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
TOPO="$(dirname "$0")/lab-topo.sh"
R=$(result_dir m9)
NAME=m9
SGX="sudo ip netns exec aspk-sg"
DUTX="sudo ip netns exec aspk-dut"

step() {
	local state=$1 before after
	before=$(xdp_counters 2>/dev/null || true)
	$SGX timeout 6 tcpdump -n -i sg0 -w "$R/$state.pcap" 'ip6' 2>/dev/null &
	local td=$!
	sleep 0.5
	$SGX python3 "$SPIKES/vm/fabric_send.py" --src fd00:5b1e::1 \
		--dst "$BLOCK:4001:c010::1" --rate 1000 --duration 2 --flows 4 >/dev/null
	local ping
	ping=$($SGX ping -6 -c 5 -i 0.2 -W 1 fd00:5b1e::2 2>/dev/null | awk '/received/ { print $4 }')
	wait $td 2>/dev/null || true
	after=$(xdp_counters 2>/dev/null || true)

	local hp leaked err attached
	hp=$(sudo tcpdump -n -r "$R/$state.pcap" "dst net $BLOCK:$SINK_CSID::/48" 2>/dev/null | wc -l)
	leaked=$(sudo tcpdump -n -r "$R/$state.pcap" "dst net $BLOCK:4001::/48 and ip6[7] == 63" 2>/dev/null | wc -l)
	err=$(sudo tcpdump -n -r "$R/$state.pcap" "icmp6 and src fd00:5b1e::2 and ip6[40] < 128" 2>/dev/null | wc -l)
	attached=$($DUTX ip -d link show dut0 | grep 'prog/xdp' >/dev/null && echo yes || echo no)
	{
		printf '%-22s hairpinned %5s  leaked %5s  icmp6_err %4s  attached %-3s  ping %s/5' \
			"$state" "$hp" "$leaked" "$err" "$attached" "${ping:-0}"
		python3 - "$before" "$after" <<-'EOF'
		import sys
		def parse(s):
		    return {l.split()[0]: int(l.split()[1]) for l in s.splitlines() if len(l.split()) == 2}
		b, a = parse(sys.argv[1]), parse(sys.argv[2])
		print("  " + "  ".join(f"xdp_{k} {a.get(k, 0) - b.get(k, 0)}" for k in ("to_vpp", "no_socket", "to_kernel")))
		EOF
	} | tee -a "$R/summary.txt"
}

"$TOPO" up
trap '"$TOPO" down; vpp_stop $NAME KILL' EXIT

"$TOPO" vpp-up $NAME flow
step running

vpp_stop $NAME KILL
step killed

"$TOPO" vpp-up $NAME flow
step restarted

vpp_stop $NAME TERM
step stopped

"$TOPO" vpp-up $NAME flow
vctl $NAME delete interface af_xdp dut0 >/dev/null
step deleted

$DUTX ip -6 route add blackhole $BLOCK:4001::/48
step deleted+blackhole

vctl $NAME show version >"$R/vpp-version.txt" 2>&1 || true
log "results in $R"
cat "$R/summary.txt"
