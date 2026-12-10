#!/usr/bin/env bash
# Runs one of the spikes that the Lima VM can answer, and brings its raw
# results back to extras/auryn/spikes/results/ (not committed).
#
#   lima/run.sh m5|m7|m8|m9|m10 [VAR=value ...]
#
# Copies the spikes' scripts in first, so a script edited on the Mac runs
# without rebuilding VPP (lima/sync.sh rebuilds; run it after a C change).
set -euo pipefail

VM=aspk-vpp # never auryn-dev, which is AURYN's and in use
HERE=$(cd "$(dirname "$0")/.." && pwd)
spike=${1:?usage: $0 m5|m7|m8|m9|m10 [VAR=value ...]}
shift
case "$spike" in
m5) script=m5-selinux.sh ;;
m7) script=m7-gateway.sh ;;
m8) script=m8-restart.sh ;;
m9) script=m9-fallback.sh ;;
m10) script=m10-lpm.sh ;;
*) echo "$spike isn't a Lima spike; see README.md" >&2; exit 2 ;;
esac

COPYFILE_DISABLE=1 tar --no-xattrs --exclude=./results -C "$HERE" -czf - . |
	limactl shell "$VM" -- sudo bash -c 'rm -rf /opt/auryn-spike/spikes && mkdir -p /opt/auryn-spike/spikes && tar -xzf - -C /opt/auryn-spike/spikes'

limactl shell "$VM" -- env "$@" bash /opt/auryn-spike/spikes/vm/$script

mkdir -p "$HERE/results"
latest=$(limactl shell "$VM" -- bash -c "ls -td ~/auryn-spike-results/$spike-* | head -1")
limactl shell "$VM" -- sudo chown -R "$(limactl shell "$VM" -- id -un)" "$latest"
limactl copy -r "$VM:$latest" "$HERE/results/"
echo "results: $HERE/results/$(basename "$latest")"
