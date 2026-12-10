#!/bin/bash
# M1: does gve take AF_XDP zero-copy, at which MTUs, with which queue
# layout? On a GCP spike VM. Attaching XDP may reset the NIC, which drops
# an SSH session for a moment, so gcp/run.sh starts this detached
# (setsid) and fetches the results after.
#
# Records:
#   env.txt     kernel, driver and firmware, queue format (GQI or DQO), the
#               channels and rings, the NIC's MTU, the VM's machine type
#   prep.txt    what gve needed before it took XDP (gve_xdp_prep in lib.sh:
#               hardware GRO off, 2048-byte RX buffers, half the queues);
#               found by hand on 2026-12-10, each refusal naming the next
#   mtu.txt     for each MTU: native XDP attach of auryn_xdp (ok or the
#               kernel's message), the channels after
#   vpp.txt     VPP af_xdp at XDP_MTU (2000): zero-copy asked, what was had
#               (from VPP's show hardware), copy mode for comparison
#
# auryn_xdp's config stays empty, so nothing is taken from the kernel: SSH
# and everything else carry on while this runs.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
R=${R:-$(result_dir m1)}
IF=${IF:-eth0}
MTUS=${MTUS:-"1500 1580 1600 1800 2000 2020 2030 2040 2048 4000 8896"}
XDP_MTU=${XDP_MTU:-2000}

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
# What gve refuses with first, as it is: the reason for each step of the prep.
sudo ip link set dev "$IF" xdpdrv obj "$BPF/auryn_xdp_nopin.o" sec xdp >"$R/prep.txt" 2>&1 &&
	echo "native XDP attached before any prep" >>"$R/prep.txt"
sudo ip link set dev "$IF" xdp off 2>/dev/null
gve_xdp_prep "$IF" "$XDP_MTU" >>"$R/prep.txt" 2>&1
xdp_unpin
for mtu in $MTUS; do
	sudo ip link set dev "$IF" mtu "$mtu" 2>"$R/err" || { echo "mtu $mtu: set failed: $(cat "$R/err")" >>"$R/mtu.txt"; continue; }
	sudo ethtool -K "$IF" rx-gro-hw off 2>/dev/null
	if sudo ip link set dev "$IF" xdpdrv obj "$BPF/auryn_xdp_nopin.o" sec xdp 2>"$R/err"; then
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
gve_xdp_prep "$IF" "$XDP_MTU" >/dev/null

for zc in zero-copy no-zero-copy; do
	xdp_unpin
	vpp_start m1 "main-core 0 corelist-workers 1"
	out=$(vctl m1 create interface af_xdp host-if "$IF" name fab0 num-rx-queues all $zc \
		prog "$BPF/auryn_xdp.o" mac-reuse no-syscall-lock 2>&1)
	{
		echo "=== $zc at mtu $XDP_MTU (the NIC's was $orig_mtu): ${out:-created}"
		vctl m1 show hardware-interfaces fab0 2>&1
		vctl m1 show interface rx-placement 2>&1
	} >>"$R/vpp.txt"
	vctl m1 delete interface af_xdp fab0 >/dev/null 2>&1
	vpp_stop m1
	sleep 2
done
grep -i -E 'zero|copy|mode' "$R/vpp.txt" | head -20 >"$R/vpp-mode.txt"
echo done >"$R/DONE"
