#!/bin/bash
# M6: libvirt guests on VPP's vhost-user, against today's tap with vhost-net,
# on a GCP spike VM with nested virtualization (gcp/up.sh m6).
#
#   g1  vhost-user: VPP is the server, QEMU the client; RAM one shared memfd,
#       as AURYN's VMs' already is (internal/workload/vm.go); a static sVirt
#       label, so the socket can be labelled to match before QEMU starts.
#   g2  type=ethernet on a persistent tap, virtio with vhost, one queue:
#       exactly AURYN's today (vm.go, vm_linux.go).
#
# Both are Rocky GenericCloud with a cloud-init seed (an SSH key made for
# the run, never a password). VPP bridges g1 with a tap to the host, so the
# host reaches both guests: g1 at 192.0.2.2 by VPP, g2 at 192.0.2.10 by the
# kernel.
#
# Records:
#   features-g1.txt, features-g2.txt  what each guest's virtio NIC reads and
#       negotiated (sysfs feature bits, ethtool -k/-i/-l; QEMU's view; VPP's)
#   selinux.txt  the labels, and each socket labelling tried (none; the
#       guest's svirt_image_t with its MCS pair; another MCS pair), with
#       whether the guest's NIC came up and the AVC denials
#   rtt.txt      host to guest pings, through VPP and through the kernel
#   reconnect.txt  VPP restarted under g1's 100-a-second ping: the gap
#   appliances.txt  for each image in APPLIANCES ("name=/path/on/vm.qcow2,
#       ...", which gcp/run.sh m6 copies in), a boot on vhost-user and VPP's
#       negotiated features
set -uo pipefail
. "$(dirname "$0")/lib.sh"
R=${R:-$(result_dir m6)}
NAME=m6
W=$RUN/m6
IMG=/var/lib/libvirt/images
BASE_URL=${BASE_URL:-https://dl.rockylinux.org/pub/rocky/10/images/x86_64/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2}
SSHO="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o LogLevel=ERROR"

setup_host() {
	sudo dnf -y -q install libvirt-daemon-kvm libvirt-client qemu-kvm xorriso openssh-clients >/dev/null
	# virsh is given qemu:///system, and the daemons' sockets are started
	# here: run outside a systemd unit, virsh found no socket to connect to.
	for s in virtqemud virtqemud-ro virtqemud-admin virtnetworkd virtstoraged virtlogd virtlockd; do
		sudo systemctl enable --now "$s.socket" >/dev/null 2>&1 || true
	done
	# Not libvirtd as well: on EL10 the monolithic daemon conflicts with the
	# modular ones' sockets, and starting it stops virtqemud.socket.
	sudo mkdir -p $W/vhost
	[ -f $W/key ] || sudo ssh-keygen -q -t ed25519 -N '' -f $W/key
	sudo chmod 0644 $W/key.pub
	[ -f $IMG/aspk-base.qcow2 ] || sudo curl -fsSL -o $IMG/aspk-base.qcow2 "$BASE_URL"
}

seed() { # seed <guest> <mac> <ip>
	local g=$1 mac=$2 ip=$3 d=$W/seed-$1
	sudo mkdir -p "$d"
	sudo tee "$d/meta-data" >/dev/null <<-EOF
	instance-id: $g-$(date +%s)
	local-hostname: $g
	EOF
	sudo tee "$d/user-data" >/dev/null <<-EOF
	#cloud-config
	ssh_pwauth: false
	users:
	  - name: spike
	    sudo: ALL=(ALL) NOPASSWD:ALL
	    ssh_authorized_keys: ["$(cat $W/key.pub)"]
	EOF
	sudo tee "$d/network-config" >/dev/null <<-EOF
	version: 2
	ethernets:
	  nic0:
	    match: { macaddress: "$mac" }
	    addresses: [$ip/29]
	EOF
	sudo xorriso -as mkisofs -quiet -o $IMG/aspk-$g-seed.iso -V cidata -J -r "$d" >/dev/null 2>&1
	sudo rm -f $IMG/aspk-$g.qcow2
	sudo qemu-img create -q -f qcow2 -F qcow2 -b $IMG/aspk-base.qcow2 $IMG/aspk-$g.qcow2 20G
}

domain() { # domain <guest> <interface xml> [seclabel xml]
	local g=$1 nic=$2 sec=${3:-}
	sudo tee $W/$g.xml >/dev/null <<-EOF
	<domain type='kvm'>
	  <name>aspk-$g</name>
	  <memory unit='MiB'>2048</memory>
	  <vcpu>2</vcpu>
	  <memoryBacking><source type='memfd'/><access mode='shared'/></memoryBacking>
	  <os><type arch='x86_64' machine='q35'>hvm</type></os>
	  <features><acpi/></features>
	  <cpu mode='host-passthrough'/>
	  <devices>
	    <disk type='file' device='disk'><driver name='qemu' type='qcow2'/>
	      <source file='$IMG/aspk-$g.qcow2'/><target dev='vda' bus='virtio'/></disk>
	    <disk type='file' device='cdrom'><driver name='qemu' type='raw'/>
	      <source file='$IMG/aspk-$g-seed.iso'/><target dev='sda' bus='sata'/><readonly/></disk>
	    $nic
	    <serial type='pty'/><console type='pty'/>
	  </devices>
	  $sec
	</domain>
	EOF
	sudo virsh -c qemu:///system -q destroy aspk-$g >/dev/null 2>&1 || true
	sudo virsh -c qemu:///system -q undefine aspk-$g >/dev/null 2>&1 || true
	sudo virsh -c qemu:///system -q define $W/$g.xml >/dev/null
}

wait_ssh() { # wait_ssh <ip> [seconds]
	local i
	for i in $(seq 1 "${2:-240}"); do
		sudo ssh $SSHO -i $W/key spike@"$1" true 2>/dev/null && return 0
		sleep 1
	done
	return 1
}

gssh() { local ip=$1; shift; sudo ssh $SSHO -i $W/key spike@"$ip" "$@"; }

vpp_up() {
	vpp_start $NAME "workers 0" vhost-user tap
	vctl $NAME create vhost-user socket $W/vhost/g1.sock server >/dev/null
	vctl $NAME create tap id 0 host-ip4-addr 192.0.2.3/29 host-if-name aspk-vpp >/dev/null
	vctl $NAME set interface l2 bridge vhost-user0 1
	vctl $NAME set interface l2 bridge tap0 1
	vctl $NAME set interface state vhost-user0 up
	vctl $NAME set interface state tap0 up
}

features() { # features <guest> <ip>
	local g=$1 ip=$2
	{
		echo "=== in the guest"
		gssh "$ip" 'n=$(ls /sys/class/net | grep -v lo | head -1); echo nic $n;
			echo features $(cat /sys/class/net/$n/device/features); ethtool -i $n; ethtool -l $n; ethtool -k $n'
		echo "=== QEMU"
		sudo virsh -c qemu:///system qemu-monitor-command --hmp aspk-$g 'info virtio' 2>&1
		path=$(sudo virsh -c qemu:///system qemu-monitor-command --hmp aspk-$g 'info virtio' 2>/dev/null | awk '/virtio-net/ { print $1; exit }')
		[ -n "$path" ] && sudo virsh -c qemu:///system qemu-monitor-command --hmp aspk-$g "info virtio-status $path" 2>&1
		if [ "$g" = g1 ]; then
			echo "=== VPP"
			vctl $NAME show vhost-user vhost-user0
		fi
	} >"$R/features-$g.txt" 2>&1
}

# g1 with the socket labelled <label> ("" leaves it as VPP made it).
boot_g1() {
	local label=$1 t0
	vpp_stop $NAME 2>/dev/null || true
	vpp_up
	# VPP makes the socket as root, 0755: QEMU runs as qemu and must write
	# it. (AURYN's would be VPP's user's, group qemu, 0660.)
	sudo chmod 0777 $W/vhost
	sudo chmod 0666 $W/vhost/g1.sock
	[ -n "$label" ] && sudo chcon "$label" $W/vhost/g1.sock
	t0=$(date '+%H:%M:%S')
	domain g1 "<interface type='vhostuser'><mac address='52:54:00:5b:1e:01'/>
	      <source type='unix' path='$W/vhost/g1.sock' mode='client'><reconnect enabled='yes' timeout='1'/></source>
	      <model type='virtio'/></interface>" \
		"<seclabel type='static' model='selinux' relabel='yes'><label>system_u:system_r:svirt_t:s0:c100,c200</label></seclabel>"
	local started=no up=no
	# QEMU waits for its first vhost-user connection before the guest runs,
	# so a socket it may not write (the wrong MCS pair) leaves virsh start
	# waiting for good: give it a minute, then take the guest down.
	if sudo timeout 60 virsh -c qemu:///system -q start aspk-g1 >>"$R/virsh.log" 2>&1; then
		started=yes
	else
		sudo virsh -c qemu:///system -q destroy aspk-g1 >/dev/null 2>&1
	fi
	[ $started = yes ] && wait_ssh 192.0.2.2 240 && up=yes
	{
		echo "--- socket label: ${label:-as VPP made it}"
		ls -Z $W/vhost/g1.sock
		sudo ps -eZ | grep -E 'qemu.*aspk-g1' | awk '{print $1}'
		echo "started $started; guest reachable through VPP $up"
		vctl $NAME show vhost-user vhost-user0 | grep -i -E 'connected|features|socket' | head -5
		echo "avc:"
		sudo ausearch --input-logs -m AVC -ts today "$t0" 2>/dev/null | grep -E 'svirt|vhost|g1.sock' | tail -5
	} >>"$R/selinux.txt" 2>&1
	[ $up = yes ]
}

setup_host
seed g1 52:54:00:5b:1e:01 192.0.2.2
seed g2 52:54:00:5b:1e:02 192.0.2.10

# g2: today's tap with vhost-net.
sudo ip link del aspk-g2 2>/dev/null || true
sudo ip tuntap add aspk-g2 mode tap
sudo ip addr add 192.0.2.9/29 dev aspk-g2
sudo ip link set aspk-g2 up
domain g2 "<interface type='ethernet'><mac address='52:54:00:5b:1e:02'/>
      <target dev='aspk-g2' managed='no'/><model type='virtio'/><driver name='vhost' queues='1'/></interface>"
sudo virsh -c qemu:///system -q start aspk-g2 >>"$R/virsh.log" 2>&1
wait_ssh 192.0.2.10 240 && features g2 192.0.2.10

# g1, three ways of labelling the socket; the last that works stays up.
echo "getenforce $(getenforce)" >"$R/selinux.txt"
boot_g1 "system_u:object_r:svirt_image_t:s0:c300,c400" || true # another guest's pair
boot_g1 "" || true
boot_g1 "system_u:object_r:svirt_image_t:s0:c100,c200" || boot_g1 ""
features g1 192.0.2.2

{
	echo "through VPP (g1): $(ping -c 200 -i 0.01 -q 192.0.2.2 | tail -1)"
	echo "through the kernel (g2): $(ping -c 200 -i 0.01 -q 192.0.2.10 | tail -1)"
} >"$R/rtt.txt"

# The reconnect: g1 pings the host 100 a second while VPP restarts.
gssh 192.0.2.2 'nohup ping -D -i 0.01 192.0.2.3 >/tmp/ping.log 2>&1 &'
sleep 3
t0=$(date +%s.%N)
vpp_stop $NAME TERM
vpp_up
sudo chmod 0666 $W/vhost/g1.sock
sudo chcon system_u:object_r:svirt_image_t:s0:c100,c200 $W/vhost/g1.sock 2>/dev/null || true
t1=$(date +%s.%N)
sleep 10
gssh 192.0.2.2 'pkill ping; cat /tmp/ping.log' >"$R/reconnect-ping.log"
python3 - "$t0" "$t1" "$R/reconnect-ping.log" <<-'EOF' | tee "$R/reconnect.txt"
import re, sys
t0, t1 = float(sys.argv[1]), float(sys.argv[2])
ts = [float(m.group(1)) for l in open(sys.argv[3]) if (m := re.match(r"\[(\d+\.\d+)\].*bytes from", l))]
gaps = sorted(((b - a, a) for a, b in zip(ts, ts[1:])), reverse=True)
print(f"vpp_restart_ms {(t1 - t0) * 1e3:.0f}")
print(f"replies {len(ts)}")
if gaps:
    print(f"max_gap_ms {gaps[0][0] * 1e3:.0f} (guest clock)")
EOF

# Appliances, if given: a boot on vhost-user, and what they negotiated.
IFS=, read -ra apps <<<"${APPLIANCES:-}"
for a in "${apps[@]}"; do
	n=${a%%=*} uri=${a#*=}
	sudo mv "$uri" $IMG/aspk-$n.qcow2 2>/dev/null || { echo "$n: no image at $uri" >>"$R/appliances.txt"; continue; }
	vctl $NAME create vhost-user socket $W/vhost/$n.sock server >/dev/null
	sudo chcon system_u:object_r:svirt_image_t:s0:c500,c600 $W/vhost/$n.sock 2>/dev/null || true
	sudo tee $W/$n.xml >/dev/null <<-EOF
	<domain type='kvm'><name>aspk-$n</name><memory unit='MiB'>4096</memory><vcpu>2</vcpu>
	  <memoryBacking><source type='memfd'/><access mode='shared'/></memoryBacking>
	  <os><type arch='x86_64' machine='q35'>hvm</type></os><features><acpi/></features>
	  <cpu mode='host-passthrough'/>
	  <devices>
	    <disk type='file' device='disk'><driver name='qemu' type='qcow2'/>
	      <source file='$IMG/aspk-$n.qcow2'/><target dev='vda' bus='virtio'/></disk>
	    <interface type='vhostuser'><source type='unix' path='$W/vhost/$n.sock' mode='client'/>
	      <model type='virtio'/></interface>
	    <serial type='pty'/><console type='pty'/>
	  </devices>
	  <seclabel type='static' model='selinux' relabel='yes'><label>system_u:system_r:svirt_t:s0:c500,c600</label></seclabel>
	</domain>
	EOF
	sudo virsh -c qemu:///system -q define $W/$n.xml >/dev/null && sudo virsh -c qemu:///system -q start aspk-$n >>"$R/virsh.log" 2>&1
	sleep "${APPLIANCE_BOOT:-420}"
	{
		echo "=== $n"
		vctl $NAME show vhost-user | sed -n "/$n.sock/,/^Interface/p" | head -40
	} >>"$R/appliances.txt"
	sudo virsh -c qemu:///system -q destroy aspk-$n >/dev/null 2>&1
	sudo virsh -c qemu:///system -q undefine aspk-$n >/dev/null 2>&1
	[ "${KEEP:-0}" = 1 ] || sudo rm -f $IMG/aspk-$n.qcow2
done

if [ "${KEEP:-0}" != 1 ]; then
	for g in g1 g2; do sudo virsh -c qemu:///system -q destroy aspk-$g >/dev/null 2>&1; sudo virsh -c qemu:///system -q undefine aspk-$g >/dev/null 2>&1; done
	sudo ip link del aspk-g2 2>/dev/null
	vpp_stop $NAME
fi
echo done >"$R/DONE"
