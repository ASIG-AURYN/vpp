#!/bin/bash
# The Lima spikes' topology (M8, M9): a sender and a DUT, one veth apart.
#
#   aspk-sg: sg0 fd00:5b1e::1   <-->   aspk-dut: dut0 fd00:5b1e::2
#            (sender, receiver)                 (VPP's af_xdp; the kernel's
#                                                management traffic)
#
# The DUT's locator 5f00:5b1e:4001::/48 is routed to dut0; the hairpin sends
# what it takes back to sg0, to the sink locator 5f00:5b1e:4fff::/48, which
# fabric_recv.py reads off sg0. The DUT's kernel forwards (as AURYN's nodes'
# do) and has a default route back to sg, so whatever the kernel is handed
# from the fabric and doesn't drop is visible on sg0 too.
#
#   lab-topo.sh up | down | vpp-up <vpp-name> [mode] | vpp-config <vpp-name>
set -euo pipefail
. "$(dirname "$0")/lib.sh"

SG=aspk-sg
DUT=aspk-dut
SG_MAC=02:00:5b:1e:00:01
DUT_MAC=02:00:5b:1e:00:02
LOCATOR=$BLOCK:4001
SINK=$BLOCK:$SINK_CSID

up() {
	down 2>/dev/null || true
	sudo ip netns add $SG
	sudo ip netns add $DUT
	sudo ip link add sg0 address $SG_MAC netns $SG type veth peer dut0 address $DUT_MAC netns $DUT
	for ns in $SG $DUT; do
		sudo ip netns exec $ns sysctl -qw net.ipv6.conf.all.accept_dad=0
		sudo ip netns exec $ns ip link set lo up
	done
	sudo ip netns exec $SG ip addr add fd00:5b1e::1/64 dev sg0 nodad
	sudo ip netns exec $DUT ip addr add fd00:5b1e::2/64 dev dut0 nodad
	sudo ip netns exec $SG ip link set sg0 up
	sudo ip netns exec $DUT ip link set dut0 up
	sudo ip netns exec $SG ip -6 route add $LOCATOR::/48 via fd00:5b1e::2 dev sg0
	sudo ip netns exec $SG ip -6 neigh replace fd00:5b1e::2 lladdr $DUT_MAC dev sg0 nud permanent
	sudo ip netns exec $DUT ip -6 neigh replace fd00:5b1e::1 lladdr $SG_MAC dev dut0 nud permanent
	sudo ip netns exec $DUT sysctl -qw net.ipv6.conf.all.forwarding=1
	sudo ip netns exec $DUT ip -6 route add default via fd00:5b1e::1 dev dut0
	# Native XDP on a veth needs the peer's NAPI for what is sent back.
	sudo ip netns exec $SG ethtool -K sg0 gro on >/dev/null 2>&1 || true
	sudo ip netns exec $DUT ethtool -K dut0 gro on >/dev/null 2>&1 || true
}

down() {
	sudo ip netns del $SG 2>/dev/null || true
	sudo ip netns del $DUT 2>/dev/null || true
}

# vpp-up <name>: VPP on dut0 with auryn_xdp, hairpinning in <mode> (flow).
vpp_up() {
	local name=$1
	xdp_unpin
	vpp_start "$name" "workers 0"
	vpp_config "$name" "${2:-flow}"
}

vpp_config() {
	local name=$1 mode=${2:-flow}
	vctl "$name" create interface af_xdp host-if dut0 name dut0 num-rx-queues all \
		netns /var/run/netns/$DUT prog $BPF/auryn_xdp.o mac-reuse no-syscall-lock >/dev/null
	vctl "$name" set interface state dut0 up
	vctl "$name" auryn spike hairpin interface dut0 locator $LOCATOR:: out $SINK::1 \
		nh-mac $SG_MAC mode "$mode" >/dev/null
	xdp_config $LOCATOR
}

case "${1:-}" in
up) up ;;
down) down ;;
vpp-up) vpp_up "$2" "${3:-flow}" ;;
vpp-config) vpp_config "$2" "${3:-flow}" ;;
*) echo "usage: $0 up | down | vpp-up <name> [mode] | vpp-config <name> [mode]" >&2; exit 2 ;;
esac
