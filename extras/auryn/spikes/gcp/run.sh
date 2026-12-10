#!/usr/bin/env bash
# Runs the GCP spikes from the Mac, over IAP SSH, and brings the results
# back to extras/auryn/spikes/results/ (not committed).
#
#   gcp/run.sh m1            gve: XDP, MTUs, zero-copy, on each DUT
#   gcp/run.sh m2            throughput: VPP (zero-copy, copy) against the
#                            BPF baselines (tcx, XDP), l2 and flow modes,
#                            three frame sizes, on each DUT; and the
#                            generator alone through the VPC
#   gcp/run.sh m3            RSS: per-queue spread, entropy in the source
#                            port against a fixed one
#   gcp/run.sh m4            latency and idle CPU by rx-mode, with the BPF
#                            baselines for comparison
#   gcp/run.sh m6            vhost-user on the nested VM (APPLIANCES=... to
#                            boot C8000v and ASAv images too)
#   gcp/run.sh m10 [vm]      the LPM benchmark on an amd64 VM
#
# gcp/up.sh and gcp/push.sh first. SECS, FLOWS and SIZES change M2's runs.
set -euo pipefail
. "$(dirname "$0")/env.sh"

S=/opt/auryn-spike/spikes/vm
RES=/var/tmp/auryn-spike-results
OUT=$SPIKES_DIR/results
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
SECS=${SECS:-20}
FLOWS=${FLOWS:-65536}
SIZES=${SIZES:-"126 190 574"} # frames for 64-, 128- and 512-byte inner packets
mkdir -p "$OUT"

GEN_VM=$(vm_name "$GEN")
SINK=$(vm_csid "$GEN")

on() { local vm=$1; shift; vm_ssh "$vm" "RESULTS=$RES $*"; }

fetch() { # fetch <vm> <result-dir-glob>
	local vm=$1 glob=$2 d
	d=$(vm_ssh "$vm" "sudo chmod -R a+rX $RES 2>/dev/null; ls -td $RES/$glob 2>/dev/null | head -1")
	[ -n "$d" ] || { echo "no results on $vm for $glob" >&2; return 1; }
	G compute scp --recurse "$vm:$d" "$OUT/" --zone "$ZONE" --tunnel-through-iap >/dev/null
	echo "$OUT/$(basename "$d")"
}

detached() { # detached <vm> <spike> <script> [env...]: run as a unit, wait for DONE
	local vm=$1 spike=$2 script=$3
	shift 3
	local envs="" e
	for e in RESULTS=$RES "$@"; do envs+=" --setenv=$e"; done
	vm_ssh "$vm" "sudo systemctl reset-failed aspk-$spike 2>/dev/null; sudo systemd-run --unit aspk-$spike $envs bash $S/$script"
	for _ in $(seq 1 240); do
		vm_ssh "$vm" "ls $RES/$spike-*/DONE >/dev/null 2>&1" 2>/dev/null && break
		sleep 15
	done
	fetch "$vm" "$spike-*"
}

cpu_busy() { # cpu_busy <vm> <seconds>: the VM's CPU busy %, all CPUs
	vm_ssh "$1" "a=\$(head -1 /proc/stat); sleep $2; b=\$(head -1 /proc/stat); echo \$a; echo \$b" |
		python3 -c '
import sys
a, b = [list(map(int, l.split()[1:])) for l in sys.stdin.read().strip().splitlines()[-2:]]
d = [y - x for x, y in zip(a, b)]
idle = d[3] + d[4]
print(f"{100 * (1 - idle / sum(d)):.1f}")'
}

gen_run() { # gen_run <csid> <size> <flows> <rate> <secs> [fixed-sport]
	on "$GEN_VM" bash $S/gen.sh run "$@"
}

kv() { awk -v k="$1" '$1 == k { print $2 }'; }

m1() {
	local v
	for v in $DUTS; do detached "$(vm_name "$v")" m1 m1-gve.sh; done
}

m2() {
	local csv=$OUT/m2-$STAMP.csv v vm csid type variant mode size r busy
	echo "dut,machine,variant,mode,frame,tx_pps,rx_pps,rx_gbps,loss,lat_p50_us,lat_p99_us,dut_cpu_busy" >"$csv"
	on "$GEN_VM" bash $S/gen.sh setup >"$OUT/m2-$STAMP-gen-setup.txt"
	for size in $SIZES; do
		r=$(gen_run "$SINK" "$size" "$FLOWS" 0 "$SECS")
		echo "gen,$(vm_type "$GEN"),loopback,-,$size,$(kv tx_pps <<<"$r"),$(kv rx_pps <<<"$r"),$(kv rx_gbps <<<"$r"),$(kv loss <<<"$r"),$(kv lat_p50_us <<<"$r"),$(kv lat_p99_us <<<"$r")," | tee -a "$csv"
	done
	for v in $DUTS; do
		vm=$(vm_name "$v") csid=$(vm_csid "$v") type=$(vm_type "$v")
		for variant in vpp-zc vpp-copy xdp tcx; do
			for mode in l2 flow; do
				on "$vm" DUT_CSID="$csid" bash $S/dut.sh "$variant" "$mode" "$csid" >"$OUT/m2-$STAMP-$vm-$variant-$mode.txt" 2>&1 ||
					{ echo "$vm,$type,$variant,$mode,,setup failed" | tee -a "$csv"; continue; }
				for size in $SIZES; do
					cpu_busy "$vm" "$SECS" >"$OUT/.busy" &
					r=$(gen_run "$csid" "$size" "$FLOWS" 0 "$SECS")
					wait
					busy=$(cat "$OUT/.busy")
					echo "$vm,$type,$variant,$mode,$size,$(kv tx_pps <<<"$r"),$(kv rx_pps <<<"$r"),$(kv rx_gbps <<<"$r"),$(kv loss <<<"$r"),$(kv lat_p50_us <<<"$r"),$(kv lat_p99_us <<<"$r"),$busy" | tee -a "$csv"
				done
			done
		done
		on "$vm" bash $S/dut.sh stop >/dev/null 2>&1 || true
	done
	rm -f "$OUT/.busy"
	echo "m2: $csv"
}

m3() {
	local v vm csid f out=$OUT/m3-$STAMP.txt
	on "$GEN_VM" bash $S/gen.sh setup >/dev/null
	for v in $DUTS; do
		vm=$(vm_name "$v") csid=$(vm_csid "$v")
		on "$vm" bash $S/dut.sh vpp-zc l2 "$csid" >/dev/null
		for f in "" fixed-sport; do
			vm_ssh "$vm" "ethtool -S eth0" >"$OUT/.before"
			gen_run "$csid" 190 16384 1000000 10 $f >/dev/null
			vm_ssh "$vm" "ethtool -S eth0" >"$OUT/.after"
			echo "== $vm ${f:-varying-sport}" >>"$out"
			python3 - "$OUT/.before" "$OUT/.after" >>"$out" <<-'EOF'
			import re, sys
			def read(p):
			    d = {}
			    for l in open(p):
			        m = re.match(r"\s*(\S+):\s*(\d+)$", l)
			        if m:
			            d[m.group(1)] = int(m.group(2))
			    return d
			b, a = read(sys.argv[1]), read(sys.argv[2])
			rows = [(k, a[k] - b.get(k, 0)) for k in a if re.search(r"rx.*(\d+|\[\d+\]).*pkt|rx_?\d+.*packets|rx_packets\[", k)]
			rows = [r for r in rows if r[1] > 0] or [(k, a[k] - b.get(k, 0)) for k in a if "rx" in k and a[k] != b.get(k, 0)]
			for k, d in sorted(rows):
			    print(f"  {k} {d}")
			EOF
		done
		on "$vm" bash $S/dut.sh stop >/dev/null 2>&1 || true
	done
	rm -f "$OUT/.before" "$OUT/.after"
	cat "$out"
}

m4() {
	local v vm csid csv=$OUT/m4-$STAMP.csv variant rx rate r idle pid
	echo "dut,variant,rx_mode,rate,rx_pps,lat_p50_us,lat_p99_us,lat_p999_us,idle_cpu_pct" >"$csv"
	on "$GEN_VM" bash $S/gen.sh setup >/dev/null
	for v in $DUTS; do
		vm=$(vm_name "$v") csid=$(vm_csid "$v")
		for variant in vpp-zc:polling vpp-zc:adaptive vpp-zc:interrupt xdp:- tcx:-; do
			rx=${variant#*:} variant=${variant%%:*}
			on "$vm" RXMODE="$rx" bash $S/dut.sh "$variant" flow "$csid" >/dev/null 2>&1 ||
				{ echo "$vm,$variant,$rx,,setup failed" | tee -a "$csv"; continue; }
			sleep 3
			# Idle: the VM's CPU with no traffic, the poller's share included.
			idle=$(cpu_busy "$vm" 10)
			for rate in 1000 100000 0; do
				r=$(gen_run "$csid" 190 1024 "$rate" "$SECS")
				echo "$vm,$variant,$rx,$rate,$(kv rx_pps <<<"$r"),$(kv lat_p50_us <<<"$r"),$(kv lat_p99_us <<<"$r"),$(kv lat_p999_us <<<"$r"),$idle" | tee -a "$csv"
			done
		done
		on "$vm" bash $S/dut.sh stop >/dev/null 2>&1 || true
	done
	echo "m4: $csv"
}

# APPLIANCES="c8000v=gs://…/c8000v.qcow2,asav=gs://…/asav.qcow2": fetched
# here, with the Mac's credentials, and copied to the VM, which has no
# service account to read them itself.
m6() {
	local vm a n uri on_vm="" tmp
	vm=$(vm_name "$M6")
	IFS=, read -ra apps <<<"${APPLIANCES:-}"
	for a in "${apps[@]}"; do
		n=${a%%=*} uri=${a#*=}
		tmp=$(mktemp -d)
		gcloud storage cp "$uri" "$tmp/$n.qcow2"
		G compute scp "$tmp/$n.qcow2" "$vm:/var/tmp/aspk-$n.qcow2" --zone "$ZONE" --tunnel-through-iap
		rm -rf "$tmp"
		on_vm+="${on_vm:+,}$n=/var/tmp/aspk-$n.qcow2"
	done
	detached "$vm" m6 m6-vhost.sh ${on_vm:+APPLIANCES=$on_vm}
}

m10() {
	local vm=${1:-$GEN_VM}
	on "$vm" bash $S/m10-lpm.sh
	fetch "$vm" "m10-*"
}

case "${1:-}" in
m1 | m2 | m3 | m4 | m6) "$1" ;;
m10) m10 "${2:-}" ;;
*) sed -n '2,20p' "$0"; exit 2 ;;
esac
