#!/bin/bash
# Builds VPP with the spike's plugins, and the spike's BPF objects, on a
# Rocky 10 node: the Lima VM or a GCP spike VM. Run as a user with sudo, from
# the unpacked tree (lima/sync.sh or gcp/push.sh put it in ~/vpp-spike).
#
#   build-vpp.sh [--deps-only]
#
# Installs to /opt/auryn-spike/vpp; the BPF objects go to
# /opt/auryn-spike/bpf. Idempotent: a second run rebuilds what changed.
set -euo pipefail

SRC=${SRC:-$HOME/vpp-spike}
BUILD=${BUILD:-$HOME/vpp-spike-build}
PREFIX=/opt/auryn-spike/vpp
PLUGINS="af_xdp,auryn_spike,vhost-user,tap,memif,ping"

deps() {
	local pkgs="gcc gcc-c++ clang llvm cmake ninja-build make git
		python3 python3-ply python3-pip
		libxdp-devel libxdp-static libbpf-devel libbpf-static xdp-tools bpftool
		elfutils-libelf-devel zlib-devel
		numactl-devel libuuid-devel openssl-devel kernel-headers
		iproute ethtool tcpdump jq" missing
	rpm -q dnf-plugins-core >/dev/null 2>&1 || sudo dnf -y -q install dnf-plugins-core
	sudo dnf config-manager --set-enabled crb
	# Only what's missing: asking dnf for packages already installed makes it
	# chase their best candidates, which a mirror mid-update may not hold
	# whole (openssl-devel without its openssl-libs, 2026-12-10).
	missing=$(rpm -q $pkgs | awk '/is not installed/ { print $2 }' || true)
	[ -z "$missing" ] || sudo dnf -y -q install $missing
}

deps
[ "${1:-}" = "--deps-only" ] && exit 0

cd "$SRC"
mkdir -p "$BUILD"
# af_xdp links libxdp and libbpf statically by default, and Rocky 10's
# libxdp.a isn't built -fPIC on x86_64, so it can't go into a shared plugin
# (aarch64 links regardless). Preset the shared ones: find_library keeps a
# path already given. The same on both, so Lima and GCP build alike.
cmake -G Ninja -S src -B "$BUILD" \
	-DCMAKE_BUILD_TYPE=release \
	-DCMAKE_INSTALL_PREFIX="$PREFIX" \
	-DVPP_PLUGINS="$PLUGINS" \
	-DXDP_LIB=/usr/lib64/libxdp.so -DBPF_LIB=/usr/lib64/libbpf.so >/dev/null
ninja -C "$BUILD"
sudo ninja -C "$BUILD" install >/dev/null

sudo mkdir -p /opt/auryn-spike/bpf
make -C extras/auryn/spikes/bpf OUT="$BUILD/bpf"
sudo install -m 0644 "$BUILD"/bpf/*.o /opt/auryn-spike/bpf/

# The spike's own scripts, where every other script expects them.
sudo rm -rf /opt/auryn-spike/spikes
sudo cp -r extras/auryn/spikes /opt/auryn-spike/spikes

echo "vpp: $("$PREFIX/bin/vpp" -v 2>/dev/null || true)"
ls "$PREFIX"/lib*/vpp_plugins/ | grep -E 'af_xdp|auryn_spike|vhost|tap|memif|ping'
