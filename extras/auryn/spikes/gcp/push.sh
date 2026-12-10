#!/usr/bin/env bash
# Copies this VPP tree (working directory, uncommitted changes included) to
# the spike VMs and builds it on each, in parallel: amd64 on amd64, never on
# Rosetta. Logs to results/push-<vm>.log.
#
#   gcp/push.sh [vm ...]     every spike VM by default
set -euo pipefail
. "$(dirname "$0")/env.sh"

ROOT=$(cd "$SPIKES_DIR/../../.." && pwd)
mkdir -p "$SPIKES_DIR/results"
tarball=$(mktemp -t aspk-XXXXXX).tgz
version=$(git -C "$ROOT" describe --long --match 'v*')
COPYFILE_DISABLE=1 tar --no-xattrs --exclude=./build-root --exclude=./.git \
	--exclude=./extras/auryn/spikes/results -C "$ROOT" -czf "$tarball" .

vms=("$@")
[ ${#vms[@]} -gt 0 ] || mapfile -t vms < <(all_vms; G compute instances describe "$(vm_name "$M6")" --zone "$ZONE" --format='value(name)' 2>/dev/null || true)

pids=()
for vm in "${vms[@]}"; do
	[ -n "$vm" ] || continue
	(
		G compute scp "$tarball" "$vm:/tmp/vpp-spike.tgz" --zone "$ZONE" --tunnel-through-iap
		vm_ssh "$vm" "sudo pkill -f 'ninja -[C]'; sudo rm -rf ~/vpp-spike && mkdir -p ~/vpp-spike && tar -xzf /tmp/vpp-spike.tgz -C ~/vpp-spike && echo '$version' > ~/vpp-spike/src/scripts/.version && bash ~/vpp-spike/extras/auryn/spikes/vm/build-vpp.sh"
	) >"$SPIKES_DIR/results/push-$vm.log" 2>&1 &
	pids+=($!)
	echo "building on $vm (results/push-$vm.log)"
done
rc=0
for p in "${pids[@]}"; do wait "$p" || rc=1; done
rm -f "$tarball"
[ $rc = 0 ] && echo "built on every VM" || echo "a build failed: see results/push-*.log"
exit $rc
