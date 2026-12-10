#!/bin/bash
# M8 (the lab's part): how long fabric traffic stops when VPP restarts.
#
# A steady 10,000 packets a second go through the DUT's hairpin while VPP is
# killed and restarted, twice: SIGKILL, then SIGTERM. Each restart is timed
# from the signal to VPP's CLI answering, to the af_xdp interface being up,
# and to the hairpin configured; the receiver gives the gap the traffic saw.
#
# Without the proposal's state segment, so this is the floor of a restart:
# start, interfaces and config. The workload node's vhost-user reconnect is
# gcp/m6.sh's to measure.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
TOPO="$(dirname "$0")/lab-topo.sh"
R=$(result_dir m8)
NAME=m8
SGX="sudo ip netns exec aspk-sg"
RATE=${RATE:-10000}

now() { date +%s.%N; }

restart() {
	local sig=$1 t0 t1 t2 t3
	t0=$(now)
	vpp_stop $NAME "$sig"
	xdp_unpin
	vpp_start $NAME "workers 0"
	t1=$(now)
	vctl $NAME create interface af_xdp host-if dut0 name dut0 num-rx-queues all \
		netns /var/run/netns/aspk-dut prog "$BPF/auryn_xdp.o" mac-reuse no-syscall-lock >/dev/null
	vctl $NAME set interface state dut0 up
	t2=$(now)
	vctl $NAME auryn spike hairpin interface dut0 locator "$BLOCK:4001::" out "$BLOCK:$SINK_CSID::1" \
		nh-mac 02:00:5b:1e:00:01 mode flow >/dev/null
	xdp_config "$BLOCK:4001"
	t3=$(now)
	python3 -c "import sys; t0,t1,t2,t3 = map(float, sys.argv[2:]);
print(f'{sys.argv[1]:5s} signal_at {t0:.6f}  vpp_up_ms {(t1-t0)*1e3:.0f}  iface_ms {(t2-t0)*1e3:.0f}  configured_ms {(t3-t0)*1e3:.0f}')" \
		"$sig" "$t0" "$t1" "$t2" "$t3" | tee -a "$R/restarts.txt"
}

"$TOPO" up
trap '"$TOPO" down; vpp_stop $NAME KILL' EXIT
"$TOPO" vpp-up $NAME flow

$SGX python3 "$SPIKES/vm/fabric_recv.py" --iface sg0 --prefix "$BLOCK:$SINK_CSID" \
	--duration 32 --gap-ms 5 >"$R/recv.txt" &
RECV=$!
sleep 0.5
$SGX python3 "$SPIKES/vm/fabric_send.py" --src fd00:5b1e::1 --dst "$BLOCK:4001:c010::1" \
	--rate "$RATE" --duration 30 --flows 64 >"$R/send.txt" &
SEND=$!

sleep 8
restart KILL
sleep 8
restart TERM
wait $SEND
wait $RECV

log "results in $R"
cat "$R/restarts.txt" "$R/send.txt" "$R/recv.txt"
