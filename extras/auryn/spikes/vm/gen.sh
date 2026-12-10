#!/bin/bash
# The generator and sink for M2 to M4, on a GCP spike VM: one VPP whose
# workers send AURYN-shaped fabric traffic out of the gVNIC and count what
# the VPC brings back to the sink locator, with latency from the TSC.
#
#   gen.sh setup
#   gen.sh run <dst-csid> <frame-bytes> <flows> <rate-pps|0> <seconds> [fixed-sport]
#       prints one "key value" a line: tx, rx, tx_pps, rx_pps, loss, the
#       latency quantiles. <dst-csid> is the DUT's, or the sink's own
#       ($SINK_CSID) to measure the generator and the VPC alone.
#   gen.sh stop
set -euo pipefail
. "$(dirname "$0")/lib.sh"
IF=${IF:-eth0}
NAME=gen

case "${1:-}" in
setup)
	vpp_stop $NAME 2>/dev/null || true
	xdp_unpin
	n=$(nproc)
	workers=1
	[ "$n" -ge 4 ] && workers="1-$((n - 2))"
	gve_xdp_prep "$IF" "${XDP_MTU:-2000}"
	sudo sysctl -qw vm.nr_hugepages=${HUGEPAGES:-2048}
	VPP_BUFFERS=${VPP_BUFFERS:-131072} VPP_PAGE=2M vpp_start $NAME "main-core 0 corelist-workers ${WORKERS:-$workers}"
	# Zero-copy where the NIC takes it, copy where it doesn't (gve DQO: M1).
	vctl $NAME create interface af_xdp host-if "$IF" name fab0 num-rx-queues all zero-copy \
		prog "$BPF/auryn_xdp.o" mac-reuse no-syscall-lock
	# Copy mode, with a few tries: a VPP just stopped can leave gve's
	# queues busy for a moment.
	for try in 1 2 3; do
		vpp_has_if $NAME fab0 && break
		xdp_unpin
		sleep 3
		vctl $NAME create interface af_xdp host-if "$IF" name fab0 num-rx-queues all no-zero-copy \
			prog "$BPF/auryn_xdp.o" mac-reuse no-syscall-lock
	done
	vpp_has_if $NAME fab0 || die "the generator's af_xdp interface wasn't created"
	vctl $NAME set interface state fab0 up
	vctl $NAME auryn spike sink interface fab0
	xdp_config "$BLOCK:$SINK_CSID"
	vctl $NAME show hardware-interfaces fab0
	;;
run)
	csid=$2 size=$3 flows=$4 rate=$5 secs=$6 fixed=${7:-}
	src=$(global6 "$IF")
	gw=$(gateway_mac "$IF")
	vctl $NAME auryn spike gen stop
	vctl $NAME auryn spike gen interface fab0 src "$src" dst "$BLOCK:$csid:c010::1" \
		nh-mac "$gw" size "$size" flows "$flows" rate "$rate" $fixed >/dev/null
	vctl $NAME clear auryn spike
	vctl $NAME auryn spike gen start
	sleep "$secs"
	vctl $NAME auryn spike gen stop
	sleep 0.5
	vctl $NAME show auryn spike | awk -v s="$secs" '
		{ v[$1] = $2 }
		END {
			printf "tx %d\nrx %d\ntx_pps %.0f\nrx_pps %.0f\n", v["gen_tx"], v["sink_rx"], v["gen_tx"] / s, v["sink_rx"] / s
			printf "rx_gbps %.3f\n", v["sink_rx_bytes"] * 8 / s / 1e9
			printf "loss %.6f\n", v["gen_tx"] ? 1 - v["sink_rx"] / v["gen_tx"] : 0
			for (k in v) if (k ~ /^lat_/) printf "%s %s\n", k, v[k]
		}'
	;;
stop)
	vpp_stop $NAME
	xdp_unpin
	;;
*)
	echo "usage: $0 setup | run ... | stop" >&2
	exit 2
	;;
esac
