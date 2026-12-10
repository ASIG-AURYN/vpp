#!/bin/bash
# M5: VPP as a user of its own, in an SELinux domain of its own, with
# SELinux enforcing, doing what an AURYN node's VPP does: af_xdp on a NIC
# with our XDP program, its API, CLI and stats sockets, the plugin.
#
# The domain, auryn_vpp_spike_t, is permissive: nothing is refused, every
# denial is logged, and audit2allow turns the log into the rules a real
# policy needs. Then each capability is taken away in turn, to find the ones
# af_xdp can't do without.
#
# Leaves the policy module installed (semodule -r auryn_vpp_spike removes
# it) and the user auryn-vpp in place.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
R=$(result_dir m5)
CAPS="CAP_NET_ADMIN CAP_NET_RAW CAP_BPF CAP_PERFMON CAP_IPC_LOCK CAP_SYS_ADMIN"
DIR=$RUN/m5

[ "$(getenforce)" = Enforcing ] || log "warning: SELinux is $(getenforce), not Enforcing"
sudo dnf -y -q install selinux-policy-devel policycoreutils-python-utils audit setools-console >/dev/null

# The module: a domain for VPP, entered from systemd, permissive.
mkdir -p "$R/policy"
cat >"$R/policy/auryn_vpp_spike.te" <<-'EOF'
policy_module(auryn_vpp_spike, 0.1)
type auryn_vpp_spike_t;
type auryn_vpp_spike_exec_t;
init_daemon_domain(auryn_vpp_spike_t, auryn_vpp_spike_exec_t)
permissive auryn_vpp_spike_t;
# The units run with NoNewPrivileges=yes, which blocks a domain transition
# unless the policy allows it: without this VPP stays in init_t.
require {
	type init_t;
	class process2 { nnp_transition nosuid_transition };
}
allow init_t auryn_vpp_spike_t:process2 { nnp_transition nosuid_transition };
EOF
cat >"$R/policy/auryn_vpp_spike.fc" <<-EOF
$PREFIX/bin/vpp -- gen_context(system_u:object_r:auryn_vpp_spike_exec_t,s0)
EOF
(cd "$R/policy" && make -s -f /usr/share/selinux/devel/Makefile auryn_vpp_spike.pp)
sudo semodule -i "$R/policy/auryn_vpp_spike.pp"
sudo restorecon -v "$PREFIX/bin/vpp" >/dev/null
ls -Z "$PREFIX/bin/vpp" | tee "$R/exec-label.txt"

id auryn-vpp >/dev/null 2>&1 || sudo useradd --system --no-create-home --shell /sbin/nologin auryn-vpp

# A veth in the root namespace: entering another needs CAP_SYS_ADMIN, which
# is one of the things this measures.
sudo ip link del aspk5a 2>/dev/null || true
sudo ip link add aspk5a type veth peer aspk5b
sudo ip link set aspk5a up
sudo ip link set aspk5b up
trap 'sudo systemctl stop aspk-vpp 2>/dev/null || true; sudo ip link del aspk5a 2>/dev/null || true' EXIT

conf() {
	sudo mkdir -p $DIR
	sudo tee $DIR/startup.conf >/dev/null <<-EOF
	unix { nodaemon runtime-dir $DIR cli-listen $DIR/cli.sock log $DIR/vpp.log }
	socksvr { socket-name $DIR/api.sock }
	statseg { socket-name $DIR/stats.sock }
	api-segment { prefix m5 }
	cpu { workers 0 }
	buffers { buffers-per-numa 8192 page-size 4K }
	memory { main-heap-size 512M main-heap-page-size 4K }
	plugins { path $(plugin_dir) plugin default { disable }
	  plugin af_xdp_plugin.so { enable } plugin auryn_spike_plugin.so { enable } }
	EOF
	sudo chown -R auryn-vpp:auryn-vpp $DIR
}

# run <caps...>: start VPP as auryn-vpp with only those capabilities, then
# make it do an af_xdp interface with our program. Prints ok or the error.
run() {
	local caps="$*"
	sudo systemctl stop aspk-vpp 2>/dev/null || true
	sudo systemctl reset-failed aspk-vpp 2>/dev/null || true
	sudo ip link set dev aspk5a xdp off 2>/dev/null || true
	sudo rm -f $PIN/auryn_xdp_* $DIR/cli.sock
	sudo systemd-run --unit aspk-vpp --quiet \
		-p User=auryn-vpp -p Group=auryn-vpp \
		-p AmbientCapabilities="$caps" -p CapabilityBoundingSet="$caps" \
		-p LimitMEMLOCK=infinity -p NoNewPrivileges=yes \
		-E LD_LIBRARY_PATH="$(lib_dir)" \
		"$PREFIX/bin/vpp" -c $DIR/startup.conf
	for _ in $(seq 1 100); do [ -S $DIR/cli.sock ] && break; sleep 0.1; done
	if [ ! -S $DIR/cli.sock ]; then
		echo "vpp didn't start: $(sudo journalctl -u aspk-vpp -n 3 --no-pager -o cat | tr '\n' ' ')"
		return
	fi
	local out
	out=$(sudo env LD_LIBRARY_PATH="$(lib_dir)" "$PREFIX/bin/vppctl" -s $DIR/cli.sock \
		create interface af_xdp host-if aspk5a name x0 prog "$BPF/${PROG:-auryn_xdp_nopin.o}" no-syscall-lock 2>&1 || true)
	if [ -z "$out" ] || [[ "$out" == x0* ]]; then
		echo ok
	else
		echo "$out $(sudo env LD_LIBRARY_PATH="$(lib_dir)" "$PREFIX/bin/vppctl" -s $DIR/cli.sock show log |
			awk '/af_xdp/ && /error/ { $1 = $2 = ""; print }' | head -2)" | tr '\n' ' '
		echo
	fi
}

conf
sudo chcon -t bpf_t $PIN 2>/dev/null || true
START=$(date '+%m/%d/%Y %H:%M:%S')
# The pinned build first: its maps pin under /sys/fs/bpf, root's alone.
echo "all, maps pinned by name: $(PROG=auryn_xdp.o run $CAPS)" | tee "$R/caps.txt"
echo "all, nothing pinned: $(run $CAPS)" | tee -a "$R/caps.txt"
pid=$(systemctl show -p MainPID --value aspk-vpp)
{ ps -o label=,comm= -p "$pid"; grep -E 'CapEff|CapAmb' /proc/"$pid"/status; } | tee "$R/process-label.txt" || true
ls -Z $DIR | tee "$R/socket-labels.txt"

for c in $CAPS; do
	echo "without $c: $(run ${CAPS//$c/})" | tee -a "$R/caps.txt"
done
# Dropping one at a time hides a capability another covers (CAP_SYS_ADMIN
# covers CAP_BPF): the smallest sets, by themselves.
for set in "CAP_NET_ADMIN CAP_NET_RAW" "CAP_NET_ADMIN CAP_NET_RAW CAP_BPF" \
	"CAP_NET_ADMIN CAP_NET_RAW CAP_BPF CAP_PERFMON"; do
	echo "only $set: $(run $set)" | tee -a "$R/caps.txt"
done
sudo systemctl stop aspk-vpp 2>/dev/null || true

sudo ausearch --input-logs -m AVC,USER_AVC,SELINUX_ERR -ts "${START%% *}" "${START##* }" 2>/dev/null >"$R/avc-all.log" || true
grep auryn_vpp_spike_t "$R/avc-all.log" >"$R/avc.log" || true
audit2allow -i "$R/avc.log" >"$R/needed.te" 2>/dev/null || true
log "results in $R: caps.txt, needed.te ($(grep -c allow "$R/needed.te" 2>/dev/null || echo 0) rules), avc.log"
cat "$R/caps.txt"
