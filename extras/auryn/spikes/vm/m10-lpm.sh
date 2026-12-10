#!/bin/bash
# M10: the proposal's LPM (an ip4 mtrie, and an IPv6 bihash probed once per
# prefix length present) over a full table's prefixes.
#
# Takes RIPE RIS's riswhois dumps, every prefix seen by the collectors,
# unless PREFIXES names a file of "prefix/len" lines already. Runs the
# benchmark three ways: IPv4 alone, IPv6 alone, and both, and reports ns
# a lookup and IPv6 probes a lookup.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
R=$(result_dir m10)
NAME=m10
LOOKUPS=${LOOKUPS:-20000000}

if [ -n "${PREFIXES:-}" ]; then
	cp "$PREFIXES" "$R/all.txt"
else
	for v in 4 6; do
		curl -fsSL "https://www.ris.ripe.net/dumps/riswhoisdump.IPv$v.gz" | gunzip |
			awk '!/^%/ { for (i = 1; i <= NF; i++) if ($i ~ /\//) { print $i; break } }' |
			sort -u >"$R/v$v.txt"
	done
	cat "$R/v4.txt" "$R/v6.txt" >"$R/all.txt"
fi
grep -v : "$R/all.txt" >"$R/v4.txt" || true
grep : "$R/all.txt" >"$R/v6.txt" || true
awk -F/ '{ print $2 }' "$R/v6.txt" | sort -n | uniq -c >"$R/v6-lengths.txt"

VPP_HEAP=4G vpp_start $NAME "workers 0"
trap 'vpp_stop $NAME' EXIT
for f in v4 v6 all; do
	echo "== $f ($(wc -l <"$R/$f.txt") prefixes)" | tee -a "$R/summary.txt"
	vctl $NAME auryn spike lpm-bench file "$R/$f.txt" lookups "$LOOKUPS" | tee -a "$R/summary.txt"
done
log "results in $R"
