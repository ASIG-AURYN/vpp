#!/bin/bash
# M1: does gve take AF_XDP zero-copy, at which MTUs, with which queue
# layout? On a GCP spike VM. Attaching XDP may reset the NIC, which drops
# an SSH session for a moment, so gcp/run.sh starts this detached
# (systemd-run) and fetches the results after.
#
# Records:
#   env.txt     kernel, driver and firmware, queue format (GQI or DQO), the
#               channels and rings, the NIC's MTU, the VM's machine type
#   mtu.txt     for each MTU: native XDP attach of auryn_xdp (ok or the
#               kernel's message), the channels after
#   vpp.txt     VPP af_xdp at the NIC's MTU: zero-copy asked, what was had
#               (from VPP's show hardware), copy mode for comparison
#
# auryn_xdp's config stays empty, so nothing is taken from the kernel: SSH
# and everything else carry on while this runs.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
R=${R:-$(result_dir m1)}
IF=${IF:-eth0}
MTUS=${MTUS:-"1500 1580 1600 2048 3000 3498 4000 8896"}

{
	echo "machine_type $(curl -fsS -H 'Metadata-Flavor: Google' \
		http://metadata.google.internal/computeMetadata/v1/instance/machine-type 2>/dev/null | awk -F/ '{print $NF}')"
	echo "kernel $(uname -r)"
	ethtool -i "$IF"
	echo "--- channels"
	ethtool -l "$IF"
	echo "--- rings"
	ethtool -g "$IF"
	echo "--- priv flags"
	ethtool --show-priv-flags "$IF" 2>&1
	echo "--- link"
	ip -d link show "$IF"
	echo "--- gve in dmesg"
	sudo dmesg | grep -i -E 'gve|gvnic' | tail -20
} >"$R/env.txt" 2>&1

orig_mtu=$(cat /sys/class/net/"$IF"/mtu)
xdp_unpin
for mtu in $MTUS; do
	sudo ip link set dev "$IF" mtu "$mtu" 2>"$R/err" || { echo "mtu $mtu: set failed: $(cat "$R/err")" >>"$R/mtu.txt"; continue; }
	if sudo ip link set dev "$IF" xdpdrv obj "$BPF/auryn_xdp.o" sec xdp 2>"$R/err"; then
		res=ok
	else
		res="failed: $(tr '\n' ' ' <"$R/err")"
	fi
	ch=$(ethtool -l "$IF" | awk '/Current/ { c = 1 } c && /Combined|RX|TX/ { printf "%s ", $0 }')
	echo "mtu $mtu: xdp $res; channels: $ch" >>"$R/mtu.txt"
	sudo ip link set dev "$IF" xdp off 2>/dev/null
	sleep 2
	xdp_unpin
done
sudo ip link set dev "$IF" mtu "$orig_mtu"

for zc in zero-copy no-zero-copy; do
	xdp_unpin
	vpp_start m1 "main-core 0 corelist-workers 1"
	out=$(vctl m1 create interface af_xdp host-if "$IF" name fab0 num-rx-queues all $zc \
		prog "$BPF/auryn_xdp.o" mac-reuse no-syscall-lock 2>&1)
	{
		echo "=== $zc at mtu $orig_mtu: ${out:-created}"
		vctl m1 show hardware-interfaces fab0 2>&1
		vctl m1 show interface rx-placement 2>&1
	} >>"$R/vpp.txt"
	vctl m1 delete interface af_xdp fab0 >/dev/null 2>&1
	vpp_stop m1
	sleep 2
done
grep -i -E 'zero|copy|mode' "$R/vpp.txt" | head -20 >"$R/vpp-mode.txt"
echo done >"$R/DONE"
