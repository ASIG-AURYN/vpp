#!/usr/bin/env bash
# Tears the GCP spikes down: the VMs, routes, firewall rules, NAT, router,
# subnet and network that gcp/up.sh made, in $PROJECT only. Each delete names
# its object; nothing is deleted by pattern but the spike's own labels.
set -euo pipefail
. "$(dirname "$0")/env.sh"

vms=$(G compute instances list --filter "labels.purpose=auryn-vpp-spike" --format 'value(name,zone.basename())')
while read -r name zone; do
	[ -n "$name" ] && G compute instances delete "$name" --zone "$zone"
done <<<"$vms"

for r in $(G compute routes list --filter "network~/$NET\$ AND name~^$NET-" --format 'value(name)'); do
	G compute routes delete "$r"
done
for f in "$NET-iap" "$NET-int4" "$NET-int6"; do
	G compute firewall-rules describe "$f" >/dev/null 2>&1 && G compute firewall-rules delete "$f"
done
if G compute routers describe "$NET" --region "$REGION" >/dev/null 2>&1; then
	G compute routers nats delete "$NET" --router "$NET" --region "$REGION" || true
	G compute routers delete "$NET" --region "$REGION"
fi
G compute networks subnets describe "$NET" --region "$REGION" >/dev/null 2>&1 &&
	G compute networks subnets delete "$NET" --region "$REGION"
G compute networks describe "$NET" >/dev/null 2>&1 && G compute networks delete "$NET"
echo "torn down"
