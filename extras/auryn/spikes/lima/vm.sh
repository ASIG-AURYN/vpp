#!/usr/bin/env bash
# The spikes' own Lima VM, aspk-vpp (lima/aspk-vpp.yaml). Never auryn-dev:
# that one is AURYN's, and in use.
#
#   lima/vm.sh up       create it if need be, and start it
#   lima/vm.sh stop     stop it
#   lima/vm.sh delete   stop and delete it
set -euo pipefail

VM=aspk-vpp
HERE=$(cd "$(dirname "$0")" && pwd)

case "${1:-up}" in
up)
	if ! limactl list -q | grep -qx "$VM"; then
		limactl create --tty=false --name "$VM" "$HERE/aspk-vpp.yaml"
	fi
	limactl start --tty=false "$VM"
	limactl shell "$VM" -- bash -c 'echo "$(uname -r) SELinux $(getenforce)"'
	;;
stop) limactl stop "$VM" ;;
delete) limactl delete --force "$VM" ;;
*) echo "usage: $0 up | stop | delete" >&2; exit 2 ;;
esac
