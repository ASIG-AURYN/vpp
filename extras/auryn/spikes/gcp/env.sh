#!/usr/bin/env bash
# The GCP spikes' settings, sourced by the other gcp/ scripts. Override any
# of them in the environment.
#
# Spikes run in asig-auryn-cmm (Chris, 2026-12-10), on a network of their
# own, torn down after (gcp/down.sh). Every gcloud call names the project;
# nothing changes gcloud's configured one.

PROJECT=${PROJECT:-asig-auryn-cmm}
export CLOUDSDK_BILLING_QUOTA_PROJECT=$PROJECT
REGION=${REGION:-us-east1}
ZONE=${ZONE:-us-east1-b}
NET=${NET:-aspk}
SUBNET_V4=${SUBNET_V4:-10.88.0.0/24}
MTU=${MTU:-8896}

# name:machine-type:csid. The generator's CSID is the sink's.
GEN=${GEN:-aspk-gen:c3-standard-8:4fff}
DUTS=${DUTS:-"aspk-dut-c3:c3-standard-4:4001 aspk-dut-c4:c4-standard-2:4002"}
M6=${M6:-aspk-m6:c3-standard-8}

IMAGE_FAMILY=${IMAGE_FAMILY:-rocky-linux-10-optimized-gcp}
IMAGE_PROJECT=${IMAGE_PROJECT:-rocky-linux-cloud}
BLOCK=${BLOCK:-5f00:5b1e}

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SPIKES_DIR=$(cd "$HERE/.." && pwd)

G() { gcloud --project "$PROJECT" --quiet "$@"; }

vm_name() { echo "${1%%:*}"; }
vm_type() { local r=${1#*:}; echo "${r%%:*}"; }
vm_csid() { echo "${1##*:}"; }

all_vms() {
	local v
	vm_name "$GEN"
	for v in $DUTS; do vm_name "$v"; done
}

vm_ssh() { # vm_ssh <name> <command>
	G compute ssh "$1" --zone "$ZONE" --tunnel-through-iap --command "$2"
}

vm_ipv6() {
	G compute instances describe "$1" --zone "$ZONE" --format='value(networkInterfaces[0].ipv6Address)'
}
