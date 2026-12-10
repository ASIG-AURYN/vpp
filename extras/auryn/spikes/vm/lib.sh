#!/bin/bash
# Shared by the spikes' on-node scripts (Lima VM and GCP VMs, Rocky 10).
# Source it; don't run it. Everything runs as root through sudo.

SPIKE_ROOT=/opt/auryn-spike
PREFIX=$SPIKE_ROOT/vpp
BPF=$SPIKE_ROOT/bpf
SPIKES=$SPIKE_ROOT/spikes
RUN=/run/auryn-spike
RESULTS=${RESULTS:-$HOME/auryn-spike-results}
PIN=/sys/fs/bpf

BLOCK=${BLOCK:-5f00:5b1e}  # the spikes' own SID block, routed nowhere else
SINK_CSID=${SINK_CSID:-4fff}

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "error: $*"; exit 1; }

plugin_dir() {
	local d
	for d in "$PREFIX"/lib64/vpp_plugins "$PREFIX"/lib/vpp_plugins "$PREFIX"/lib/*/vpp_plugins; do
		[ -d "$d" ] && { echo "$d"; return; }
	done
	die "no vpp_plugins under $PREFIX"
}

lib_dir() { dirname "$(plugin_dir)"; }

# result_dir <spike>: a fresh directory for one run's raw output.
result_dir() {
	local d=$RESULTS/$1-$(hostname -s)-$(date -u +%Y%m%dT%H%M%SZ)
	mkdir -p "$d"
	echo "$d"
}

# vpp_start <name> [cpu-stanza] [extra plugins...]
#   Starts a VPP whose sockets are under $RUN/<name>. The cpu stanza is the
#   inside of "cpu { }", "workers 0" by default. VPP_BUFFERS and VPP_PAGE
#   change the buffer pool (default 16384 at 4K pages, enough for the lab).
vpp_start() {
	local name=$1 cpu=${2:-workers 0} dir=$RUN/$1 p plugins=""
	shift 2 || shift $#
	for p in af_xdp auryn_spike "$@"; do
		plugins+="  plugin ${p//-/_}_plugin.so { enable }"$'\n'
	done
	sudo install -d "$dir"
	sudo chown "$(id -u)" "$dir"
	sudo tee "$dir/startup.conf" >/dev/null <<-EOF
	unix {
	  nodaemon
	  cli-listen $dir/cli.sock
	  log $dir/vpp.log
	  full-coredump
	}
	socksvr { socket-name $dir/api.sock }
	statseg { socket-name $dir/stats.sock }
	api-segment { prefix $name }
	cpu { $cpu }
	buffers { buffers-per-numa ${VPP_BUFFERS:-16384} page-size ${VPP_PAGE:-4K} }
	memory { main-heap-size ${VPP_HEAP:-1G} main-heap-page-size 4K }
	plugins {
	  path $(plugin_dir)
	  plugin default { disable }
	$plugins}
	EOF
	sudo rm -f "$dir/cli.sock"
	# A session of its own, forked off sudo (which would pass on the SSH
	# session's SIGHUP): on GCP the scripts that start VPP and those that
	# drive it come in over separate SSH sessions, and VPP must outlive each.
	sudo setsid -f env LD_LIBRARY_PATH="$(lib_dir)" "$PREFIX/bin/vpp" -c "$dir/startup.conf" \
		>"$dir/stdout" 2>&1 </dev/null &
	echo $! | sudo tee "$dir/pid.sudo" >/dev/null
	local i
	for i in $(seq 1 200); do
		if [ -S "$dir/cli.sock" ] && vctl "$name" show version >/dev/null 2>&1; then
			vpp_pid "$name" | sudo tee "$dir/pid" >/dev/null
			return 0
		fi
		sleep 0.05
	done
	sudo cat "$dir/stdout" >&2
	die "vpp $name didn't start"
}

vpp_pid() { pgrep -f -- "-c $RUN/$1/startup.conf" | grep -v "^$$\$" | tail -1; }

# vpp_stop <name> [signal]: TERM by default; KILL to crash it.
vpp_stop() {
	local name=$1 sig=${2:-TERM} pid
	pid=$(vpp_pid "$name") || true
	[ -n "$pid" ] && sudo kill -s "$sig" "$pid" 2>/dev/null || true
	for _ in $(seq 1 100); do
		pid=$(vpp_pid "$name") || true
		[ -z "$pid" ] && return 0
		sleep 0.05
	done
	sudo kill -9 "$pid" 2>/dev/null || true
}

vctl() {
	local name=$1
	shift
	sudo env LD_LIBRARY_PATH="$(lib_dir)" "$PREFIX/bin/vppctl" -s "$RUN/$name/cli.sock" "$@"
}

# vpp_has_if <name> <interface>: whether VPP has it. Not "| grep -q": grep
# exits at its first match, vppctl may die of SIGPIPE writing the rest, and
# with pipefail the check then fails though the interface is there.
vpp_has_if() { vctl "$1" show interface | grep -w "$2" >/dev/null; }

# spike_get <name> <key>: one value from "show auryn spike".
spike_get() { vctl "$1" show auryn spike | awk -v k="$2" '$1 == k { print $2 }'; }

# xdp_config <locator...>: auryn_xdp's config, written into its pinned map.
#   XDP_FLAGS (1 = circuit NIC) and XDP_HEALTH_PORT change the rest. A
#   locator is the first 48 bits of a SID: "5f00:5b1e:4001".
xdp_config() {
	local hex
	hex=$(python3 - "$@" <<-'EOF'
	import ipaddress, os, struct, sys
	locs = sys.argv[1:]
	b = b""
	for i in range(4):
	    if i < len(locs):
	        b += ipaddress.IPv6Address(locs[i] + "::").packed[:6]
	    else:
	        b += bytes(6)
	b += struct.pack("<IIHH", len(locs), int(os.environ.get("XDP_FLAGS", "0")),
	                 int(os.environ.get("XDP_HEALTH_PORT", "0")), 0)
	print(" ".join("%02x" % c for c in b))
	EOF
	)
	sudo bpftool map update pinned "$PIN/auryn_xdp_config" key hex 00 00 00 00 value hex $hex
}

# xdp_counters: auryn_xdp's counters, summed over CPUs, one "name value" a line.
xdp_counters() {
	sudo bpftool -j map dump pinned "$PIN/auryn_xdp_counters" | python3 -c '
import json, sys
names = ["to_vpp", "no_socket", "to_kernel", "health"]
for e in json.load(sys.stdin):
    k = e["key"] if isinstance(e["key"], int) else int.from_bytes(bytes(int(x, 16) for x in e["key"]), "little")
    total = 0
    for v in e["values"]:
        val = v["value"]
        total += val if isinstance(val, int) else int.from_bytes(bytes(int(x, 16) for x in val), "little")
    print(names[k] if k < len(names) else k, total)
'
}

xdp_unpin() { sudo rm -f "$PIN"/auryn_xdp_config "$PIN"/auryn_xdp_dst "$PIN"/auryn_xdp_health "$PIN"/auryn_xdp_counters; }

# The default router's MAC on <dev>, resolving it first if need be.
gateway_mac() {
	local dev=$1 gw
	gw=$(ip -6 route show default dev "$dev" | awk '/via/ { print $3; exit }')
	[ -n "$gw" ] || die "no IPv6 default route on $dev"
	ping -6 -c 1 -W 1 "$gw%$dev" >/dev/null 2>&1 || true
	ip -6 neigh show "$gw" dev "$dev" | awk '/lladdr/ { print $3; exit }'
}

# The first global IPv6 address on <dev>.
global6() { ip -6 -o addr show dev "$1" scope global | awk '{ split($4, a, "/"); print a[1]; exit }'; }

# gve_xdp_prep <dev> [mtu]: what gve (DQO RDA, as on C3 and C4) needs before
# it takes native XDP, found by M1: hardware GRO off, 2048-byte RX buffers,
# at most half the queues with as many RX as TX, and an MTU under 2048
# (2020 works, 2040 doesn't). GRO is checked last: changing the rings, the
# channels or the MTU can turn it back on. Prints what it set.
gve_xdp_prep() {
	local dev=$1 mtu=${2:-2000} max half
	[ "$(ethtool -i "$dev" 2>/dev/null | awk '/^driver:/ { print $2 }')" = gve ] || return 0
	max=$(ethtool -l "$dev" | awk '/maximums/ { m = 1 } m && /^RX:/ { print $2; exit }')
	half=$(( max / 2 ))
	[ "$half" -ge 1 ] || half=1
	sudo ethtool -G "$dev" rx-buf-len 2048 2>/dev/null || true
	sudo ethtool -L "$dev" rx "$half" tx "$half" 2>/dev/null || true
	sudo ip link set dev "$dev" mtu "$mtu"
	sudo ethtool -K "$dev" rx-gro-hw off 2>/dev/null || true
	# Each change resets gve's link: af_xdp made before it's back fails.
	local i
	for i in $(seq 1 50); do
		[ "$(cat /sys/class/net/"$dev"/operstate)" = up ] && break
		sleep 0.2
	done
	sleep 1
	echo "gve: rx-buf-len $(ethtool -g "$dev" | awk '/RX Buf Len/ { v = $4 } END { print v }'), queues $half of $max, mtu $(cat /sys/class/net/"$dev"/mtu), $(ethtool -k "$dev" | grep rx-gro-hw)"
}
