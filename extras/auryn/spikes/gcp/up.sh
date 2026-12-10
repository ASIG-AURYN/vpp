#!/usr/bin/env bash
# Makes the GCP spikes' network and VMs in $PROJECT (cmm-gcp-sandbox2).
#
#   gcp/up.sh        the generator and the DUTs (M1 to M4)
#   gcp/up.sh m6     the nested-virtualization VM (M6) as well
#
# One custom network with an internal-IPv6 dual-stack subnet at a jumbo MTU,
# as the region's fabric network is; Cloud NAT so the VMs reach dnf and RIPE;
# SSH by IAP only, with OS Login. The VMs have no service account and no
# scopes, as AURYN's other spikes' (lab/spikes): nothing on them reaches GCP.
# Each VM is a Rocky 10 GCP-optimized image on gVNIC with IP forwarding, as
# AURYN's are. Each DUT's /48 and the generator's sink /48 are
# VPC static routes to the VM's internal IPv6, by next-hop address as the
# region's locators are.
set -euo pipefail
. "$(dirname "$0")/env.sh"

with_m6=${1:-}

if ! G compute networks describe "$NET" >/dev/null 2>&1; then
	G compute networks create "$NET" --subnet-mode=custom --mtu="$MTU" --enable-ula-internal-ipv6
fi
if ! G compute networks subnets describe "$NET" --region "$REGION" >/dev/null 2>&1; then
	G compute networks subnets create "$NET" --network "$NET" --region "$REGION" \
		--range "$SUBNET_V4" --stack-type=IPV4_IPV6 --ipv6-access-type=INTERNAL
fi
V6=$(G compute networks subnets describe "$NET" --region "$REGION" --format='value(internalIpv6Prefix)')
echo "subnet IPv6 $V6"

fw() { # fw <name> <args...>
	G compute firewall-rules describe "$1" >/dev/null 2>&1 || G compute firewall-rules create "$@"
}
fw "$NET-iap" --network "$NET" --direction INGRESS --allow tcp:22 --source-ranges 35.235.240.0/20
fw "$NET-int4" --network "$NET" --direction INGRESS --allow udp:6080,icmp --source-ranges "$SUBNET_V4"
fw "$NET-int6" --network "$NET" --direction INGRESS --allow udp:6080,58 --source-ranges "$V6"

if ! G compute routers describe "$NET" --region "$REGION" >/dev/null 2>&1; then
	G compute routers create "$NET" --network "$NET" --region "$REGION"
	G compute routers nats create "$NET" --router "$NET" --region "$REGION" \
		--auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges
fi

make_vm() { # make_vm <name> <type> [extra args...]
	local name=$1 type=$2
	shift 2
	G compute instances describe "$name" --zone "$ZONE" >/dev/null 2>&1 && return
	G compute instances create "$name" --zone "$ZONE" --machine-type "$type" \
		--network-interface "subnet=$NET,nic-type=GVNIC,stack-type=IPV4_IPV6,no-address" \
		--can-ip-forward \
		--image-family "$IMAGE_FAMILY" --image-project "$IMAGE_PROJECT" \
		--boot-disk-size 50GB --boot-disk-type hyperdisk-balanced \
		--no-scopes --no-service-account --metadata enable-oslogin=TRUE \
		--labels purpose=auryn-vpp-spike "$@"
}

route() { # route <vm> <csid>
	local name=$1 csid=$2 ip
	G compute routes describe "$NET-$csid" >/dev/null 2>&1 && return
	ip=$(vm_ipv6 "$name")
	G compute routes create "$NET-$csid" --network "$NET" \
		--destination-range "$BLOCK:$csid::/48" --next-hop-address "$ip" --priority 100
}

make_vm "$(vm_name "$GEN")" "$(vm_type "$GEN")"
for v in $DUTS; do make_vm "$(vm_name "$v")" "$(vm_type "$v")"; done
if [ "$with_m6" = m6 ]; then
	make_vm "$(vm_name "$M6")" "$(vm_type "$M6")" --enable-nested-virtualization --boot-disk-size 100GB
fi

route "$(vm_name "$GEN")" "$(vm_csid "$GEN")"
for v in $DUTS; do route "$(vm_name "$v")" "$(vm_csid "$v")"; done

G compute instances list --filter "labels.purpose=auryn-vpp-spike" \
	--format 'table(name,machineType.basename(),networkInterfaces[0].ipv6Address,status)'
echo "next: gcp/push.sh, then gcp/run.sh"
