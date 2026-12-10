#!/bin/bash
# The device under test for M1 to M4, on a GCP spike VM's gVNIC (or any NIC).
#
#   dut.sh <variant> [mode] [csid]
#     variant  vpp-zc    VPP, af_xdp zero-copy, auryn_xdp, auryn-spike-hairpin
#              vpp-copy  the same in copy mode
#              tcx       hairpin_tcx: today's mechanism (tcx, redirect_neigh)
#              xdp       hairpin_xdp: XDP_TX, the cheaper step
#              none      nothing attached; the kernel's
#              stop      take everything off
#     mode     l2 | flow (default flow)
#     csid     the DUT's node CSID, slot 1 (default $DUT_CSID or 4001)
#
# The hairpin takes fabric traffic to <block>:<csid>::/48 and sends it to the
# sink locator, which the VPC routes to the generator. RXMODE (polling,
# adaptive, interrupt) and WORKERS (a corelist) change VPP's; IF the NIC.
set -euo pipefail
. "$(dirname "$0")/lib.sh"

VARIANT=${1:?variant}
MODE=${2:-flow}
CSID=${3:-${DUT_CSID:-4001}}
IF=${IF:-eth0}
LOC=$BLOCK:$CSID
OUT=$BLOCK:$SINK_CSID::1
NAME=dut
HP=$PIN/hp

workers() {
	local n
	n=$(nproc)
	if [ "$n" -ge 4 ]; then echo "1-$((n - 2))"; else echo 1; fi
}

stop_all() {
	vpp_stop $NAME 2>/dev/null || true
	sudo bpftool net detach tcx_ingress dev "$IF" 2>/dev/null || true
	sudo ip link set dev "$IF" xdp off 2>/dev/null || true
	sudo rm -rf "$HP"
	xdp_unpin
}

hp_config() {
	local gw ifmac ifindex hex
	gw=$(gateway_mac "$IF")
	ifmac=$(cat /sys/class/net/"$IF"/address)
	ifindex=$(cat /sys/class/net/"$IF"/ifindex)
	hex=$(python3 - "$LOC" "$OUT" "$gw" "$ifmac" "$ifindex" "$MODE" <<-'EOF'
	import ipaddress, struct, sys
	loc, out, gw, me, ifindex, mode = sys.argv[1:]
	b = ipaddress.IPv6Address(loc + "::").packed[:6] + bytes(2)
	b += ipaddress.IPv6Address(out).packed
	b += bytes.fromhex(gw.replace(":", "")) + bytes.fromhex(me.replace(":", ""))
	b += struct.pack("<III", int(ifindex), 1 if mode == "flow" else 0, 0x5eed)
	print(" ".join("%02x" % c for c in b))
	EOF
	)
	sudo bpftool map update pinned "$HP/hp_config" key hex 00 00 00 00 value hex $hex
}

bpf_load() {
	sudo mkdir -p "$HP"
	sudo bpftool prog loadall "$BPF/hairpin.o" "$HP/progs" pinmaps "$HP"
	hp_config
}

case "$VARIANT" in
stop | none)
	stop_all
	;;
vpp-zc | vpp-copy)
	stop_all
	zc=zero-copy
	[ "$VARIANT" = vpp-copy ] && zc=no-zero-copy
	gw=$(gateway_mac "$IF")
	gve_xdp_prep "$IF" "${XDP_MTU:-2000}"
	sudo sysctl -qw vm.nr_hugepages=${HUGEPAGES:-1024}
	VPP_BUFFERS=${VPP_BUFFERS:-65536} VPP_PAGE=2M vpp_start $NAME "main-core 0 corelist-workers ${WORKERS:-$(workers)}"
	# vppctl exits 0 on a command's error: check the interface is there.
	# A VPP just stopped can leave gve's queues busy for a moment, so a few
	# tries. (On gve DQO, zero-copy fails every time: M1.)
	for try in 1 2 3; do
		vctl $NAME create interface af_xdp host-if "$IF" name fab0 num-rx-queues all $zc \
			prog "$BPF/auryn_xdp.o" mac-reuse no-syscall-lock
		vpp_has_if $NAME fab0 && break
		[ "$zc" = zero-copy ] && break
		echo "af_xdp $zc: try $try failed" >&2
		xdp_unpin
		sleep 3
	done
	if ! vpp_has_if $NAME fab0; then
		echo "af_xdp $zc: no interface" >&2
		vpp_stop $NAME
		exit 1
	fi
	vctl $NAME set interface state fab0 up
	vctl $NAME set interface rx-mode fab0 "${RXMODE:-polling}"
	vctl $NAME auryn spike hairpin interface fab0 locator "$LOC::" out "$OUT" nh-mac "$gw" mode "$MODE"
	xdp_config "$LOC"
	vctl $NAME show hardware-interfaces fab0
	vctl $NAME show interface rx-placement
	;;
tcx)
	stop_all
	gve_xdp_prep "$IF" "${XDP_MTU:-2000}" # the same NIC settings as the XDP variants
	bpf_load
	sudo bpftool net attach tcx_ingress pinned "$HP/progs/hairpin_tcx" dev "$IF"
	;;
xdp)
	stop_all
	gve_xdp_prep "$IF" "${XDP_MTU:-2000}"
	bpf_load
	sudo bpftool net attach xdpdrv pinned "$HP/progs/hairpin_xdp" dev "$IF"
	;;
*)
	echo "unknown variant $VARIANT" >&2
	exit 2
	;;
esac
