#!/bin/bash
# M7: what a device sees of its gateway, Linux's (as AURYN's workload nodes
# are today) against VPP's (as the proposal would make it).
#
#   aspk-dev (the device)  eth0 --- gateway --- f0  aspk-far (beyond the hop)
#
# The gateway is, in turn:
#   linux  a namespace forwarding between two veths: 00:00:5e:00:02:01,
#          192.0.2.1/29, 2001:db8:1::1/64, fe80::1 its only link-local, no
#          RA, no DAD, as plumb_linux.go sets a port's h<table>. (No VRF or
#          tunnel: a VRF doesn't change what the device sees of the hop.)
#   vpp    VPP with a tap into each namespace, both in FIB table 10, the
#          same addresses and MAC, fe80::1 set as the link-local, RA
#          suppressed, the ping plugin answering echo.
#
# For each, it captures everything the device's eth0 sees from the moment
# the gateway is configured, runs gw_probe.py from the device, then has the
# far side reach the device after the gateway forgets it, so the gateway's
# ARP and ND show. summary-<gw>.txt holds the probes and the counts of what
# the capture saw; diff.txt is the two side by side.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
R=$(result_dir m7)
NAME=m7
DEV=aspk-dev GWL=aspk-gwl FAR=aspk-far
DEV_MAC=02:00:5b:1e:07:02
FAR_MAC=02:00:5b:1e:07:03
GW_MAC=00:00:5e:00:02:01
X() { sudo ip netns exec "$@"; }

teardown() {
	vpp_stop $NAME KILL 2>/dev/null || true
	for ns in $DEV $GWL $FAR; do sudo ip netns del $ns 2>/dev/null || true; done
}

namespaces() {
	teardown
	for ns in $DEV $FAR "$@"; do
		sudo ip netns add $ns
		X $ns ip link set lo up
		X $ns sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0
	done
}

# The device's and the far side's addresses, once their interfaces exist.
ends() {
	X $DEV ip addr add 192.0.2.2/29 dev eth0
	X $DEV ip addr add 2001:db8:1::2/64 dev eth0 nodad
	X $DEV ip link set eth0 up
	X $DEV ip route add default via 192.0.2.1
	X $DEV ip -6 route add default via fe80::1 dev eth0
	X $FAR ip addr add 198.51.100.10/24 dev f0
	X $FAR ip addr add 2001:db8:f::10/64 dev f0 nodad
	X $FAR ip link set f0 up
	X $FAR ip route add default via 198.51.100.1
	X $FAR ip -6 route add default via 2001:db8:f::1
}

# tcpdump won't start on a link that's down, so the device's comes up first.
capture_start() {
	X $DEV ip link set eth0 up
	X $DEV tcpdump -n -e -i eth0 -w "$R/$1.pcap" 2>"$R/$1.tcpdump.err" &
	echo $! >"$R/$1.tcpdump"
	sleep 1
}
capture_stop() { sudo kill "$(cat "$R/$1.tcpdump")" 2>/dev/null || true; sleep 0.5; }

summarize() {
	local gw=$1 f=$R/$1.pcap
	{
		# Resolve the far side first: VPP checks TTL in ip4-rewrite, after the
		# next hop is resolved, so a packet that has to wait for ARP or ND is
		# dropped with no error, where Linux's forward() answers it. That
		# first-packet difference is a probe of its own, cold_ttl_exceeded.
		printf '%-28s %s\n' cold_ttl_exceeded4 "$(X $DEV python3 -c 'import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.setsockopt(0,2,1);s.sendto(b"c",("198.51.100.10",33434))' && sleep 1 && echo sent)"
		X $DEV ping -c 1 -W 1 198.51.100.10 >/dev/null 2>&1 || true
		X $DEV ping -6 -c 1 -W 1 2001:db8:f::10 >/dev/null 2>&1 || true
		X $DEV python3 "$SPIKES/vm/gw_probe.py" --gw4 192.0.2.1 --gw6 2001:db8:1::1 \
			--far4 198.51.100.10 --far6 2001:db8:f::10 --dev eth0 2>&1
		# The gateway forgets the device, and must find it again.
		if [ "$gw" = linux ]; then
			X $GWL ip neigh flush dev h0
		else
			vctl $NAME set ip neighbor del tap0 192.0.2.2 $DEV_MAC || true
			vctl $NAME set ip neighbor del tap0 2001:db8:1::2 $DEV_MAC || true
			vctl $NAME set ip neighbor del tap0 fe80::5bff:fe1e:702 $DEV_MAC || true
			vctl $NAME show ip neighbors >"$R/vpp-neighbors-after-flush.txt" 2>&1
		fi
		X $FAR ping -c 2 -W 1 192.0.2.2 >/dev/null 2>&1 || true
		X $FAR ping -6 -c 2 -W 1 2001:db8:1::2 >/dev/null 2>&1 || true
		sleep 1
		capture_stop "$gw"
		count() { printf '%-28s %s\n' "$1" "$({ sudo tcpdump -n -e -r "$f" "$2" 2>/dev/null || true; } | wc -l)"; }
		count cap_cold_ttl_exceeded4 "icmp and icmp[0] == 11 and icmp[32:2] == 0x0009"
		count cap_arp_request_from_gw "arp and ether src $GW_MAC and arp[6:2] == 1"
		count cap_arp_reply_from_gw "arp and ether src $GW_MAC and arp[6:2] == 2"
		count cap_ra "icmp6 and ip6[40] == 134"
		count cap_ns_from_gw_ll "icmp6 and ip6[40] == 135 and src fe80::1"
		count cap_ns_from_gw_global "icmp6 and ip6[40] == 135 and src 2001:db8:1::1"
		count cap_ns_dad "icmp6 and ip6[40] == 135 and src ::"
		count cap_na_from_gw "icmp6 and ip6[40] == 136 and ether src $GW_MAC"
		count cap_mld_from_gw "icmp6 and (ip6[48] == 131 or ip6[48] == 143) and ether src $GW_MAC"
		count cap_other_ll_from_gw "ip6 and ether src $GW_MAC and src net fe80::/10 and not src fe80::1"
		count cap_frames_from_gw "ether src $GW_MAC"
		{ sudo tcpdump -n -e -r "$f" "ether src $GW_MAC and (arp or icmp6)" 2>/dev/null || true; } | head -40 >"$R/$gw-l2.txt"
	} | tee "$R/summary-$gw.txt"
}

linux_gw() {
	namespaces $GWL
	sudo ip link add eth0 netns $DEV address $DEV_MAC type veth peer h0 netns $GWL address $GW_MAC
	sudo ip link add f0 netns $FAR address $FAR_MAC type veth peer up0 netns $GWL
	X $GWL sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 \
		net.ipv6.conf.h0.addr_gen_mode=1 net.ipv6.conf.h0.accept_ra=0 net.ipv6.conf.h0.accept_dad=0
	capture_start linux
	X $GWL ip addr add 192.0.2.1/29 dev h0
	X $GWL ip addr add 2001:db8:1::1/64 dev h0 nodad
	X $GWL ip addr add fe80::1/64 dev h0 nodad
	X $GWL ip link set h0 up
	X $GWL ip addr add 198.51.100.1/24 dev up0
	X $GWL ip addr add 2001:db8:f::1/64 dev up0 nodad
	X $GWL ip link set up0 up
	ends
	sleep 2
	summarize linux
}

vpp_gw() {
	namespaces
	vpp_start $NAME "workers 0" tap ping
	vctl $NAME create tap id 0 host-ns $DEV host-if-name eth0 host-mac-addr $DEV_MAC >/dev/null
	vctl $NAME create tap id 1 host-ns $FAR host-if-name f0 host-mac-addr $FAR_MAC >/dev/null
	capture_start vpp
	vctl $NAME set interface mac address tap0 $GW_MAC
	# The device's link MTU, as a port's is; VPP's tap default isn't 1500.
	vctl $NAME set interface mtu 1500 tap0
	vctl $NAME set interface mtu 1500 tap1
	vctl $NAME ip table add 10
	vctl $NAME ip6 table add 10
	for i in tap0 tap1; do
		vctl $NAME set interface ip table $i 10
		vctl $NAME set interface ip6 table $i 10
	done
	vctl $NAME set interface ip address tap0 192.0.2.1/29
	vctl $NAME set interface ip address tap0 2001:db8:1::1/64
	vctl $NAME auryn spike link-local tap0 fe80::1
	vctl $NAME ip6 nd tap0 ra-suppress
	vctl $NAME set interface ip address tap1 198.51.100.1/24
	vctl $NAME set interface ip address tap1 2001:db8:f::1/64
	vctl $NAME set interface state tap0 up
	vctl $NAME set interface state tap1 up
	ends
	sleep 2
	summarize vpp
	vctl $NAME show ip6 interface tap0 >"$R/vpp-ip6-interface.txt" 2>&1 || true
}

trap teardown EXIT
linux_gw
vpp_gw
paste -d'|' <(sed 's/  */ /g' "$R/summary-linux.txt") <(sed 's/  */ /g' "$R/summary-vpp.txt") |
	awk -F'|' 'BEGIN { printf "%-60s | %s\n", "linux", "vpp" } { printf "%-60s | %s\n", $1, $2 }' |
	tee "$R/diff.txt"
log "results in $R"
