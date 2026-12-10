#!/usr/bin/env bash
# Copies this VPP tree, as it is in the working directory (uncommitted
# changes included), into the Lima VM's ~/vpp-spike, then builds it there.
#
#   lima/sync.sh [--no-build]
#
# Only auryn-ng is mounted in the VM, so the tree goes over as a tar stream,
# without build-root and .git; src/scripts/.version stands in for git describe.
set -euo pipefail

VM=aspk-vpp # never auryn-dev, which is AURYN's and in use
ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
cd "$ROOT"

version=$(git describe --long --match 'v*')
COPYFILE_DISABLE=1 tar --no-xattrs --exclude=./build-root --exclude=./.git \
	-C "$ROOT" -czf - . |
	limactl shell "$VM" -- bash -c "sudo rm -rf ~/vpp-spike && mkdir -p ~/vpp-spike && tar -xzf - -C ~/vpp-spike && echo '$version' > ~/vpp-spike/src/scripts/.version"

[ "${1:-}" = "--no-build" ] && exit 0
limactl shell "$VM" -- bash -c 'bash ~/vpp-spike/extras/auryn/spikes/vm/build-vpp.sh'
