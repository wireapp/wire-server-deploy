#!/usr/bin/env bash
# Samples memory usage on every node of an offline deployment, to size a
# self-hosted VM host from real usage instead of the Hetzner server sizes.
#
#   memory-stats.sh start   INVENTORY_JSON ADMINHOST  # start a sampler on each node
#   memory-stats.sh collect INVENTORY_JSON ADMINHOST OUTDIR  # fetch samples, print summary
#
# The sampler records every 10s: MemTotal-MemAvailable ("used", without
# reclaimable cache) and MemTotal-MemFree ("touched", including page cache).
# "touched" is what a VM costs its host before ballooning/free page reporting
# can hand anything back; "used" is the floor.
#
# Needs an ssh-agent holding the nodes' key (as in cd.sh). SSH_OPTS is honored.
set -euo pipefail

cmd=${1:?usage: $0 start|collect INVENTORY_JSON ADMINHOST [OUTDIR]}
inventory=${2:?inventory.json missing}
adminhost=${3:?adminhost missing}
SSH_OPTS=${SSH_OPTS:-"-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15"}

# name<TAB>ip for every host; adminhost_local is the adminhost's private address.
nodes() {
  jq -r '. as $r
    | [paths(type == "object" and has("ansible_host"))]
    | map(. as $p | [$p[-1], ($r | getpath($p) | .ansible_host)])
    | unique_by(.[0]) | .[]
    | select(.[0] != "adminhost_local") | @tsv' "$inventory"
}

node_ssh() {
  local ip=$1; shift
  if [[ "$ip" == "$adminhost" ]]; then
    # shellcheck disable=SC2086,SC2029 # word-split options; command runs remotely
    ssh $SSH_OPTS "root@$ip" "$@"
  else
    # shellcheck disable=SC2086
    ssh $SSH_OPTS -o "ProxyCommand=ssh $SSH_OPTS -W %h:%p root@$adminhost" "root@$ip" "$@"
  fi
}

# shellcheck disable=SC2016 # expanded on the node
SAMPLER='nohup sh -c '\''while :; do
  awk -v t="$(date +%s)" "/^MemTotal:/{tot=\$2} /^MemFree:/{f=\$2} /^MemAvailable:/{a=\$2} END{print t, tot, tot-a, tot-f}" /proc/meminfo
  sleep 10
done'\'' >/var/tmp/memstats.log 2>/dev/null </dev/null & echo $! >/var/tmp/memstats.pid'

case "$cmd" in
  start)
    while IFS=$'\t' read -r name ip; do
      node_ssh "$ip" "[ -f /var/tmp/memstats.pid ] && kill \$(cat /var/tmp/memstats.pid) 2>/dev/null; $SAMPLER" </dev/null \
        && echo "memory sampler started on $name" \
        || echo "WARNING: could not start memory sampler on $name"
    done < <(nodes)
    ;;
  collect)
    outdir=${4:?OUTDIR missing}
    mkdir -p "$outdir"
    while IFS=$'\t' read -r name ip; do
      node_ssh "$ip" "cat /var/tmp/memstats.log" </dev/null >"$outdir/$name.samples" 2>/dev/null \
        || echo "WARNING: no samples from $name"
      node_ssh "$ip" "free -m; echo; ps -eo rss,comm --sort=-rss | head -15" </dev/null \
        >"$outdir/$name.final" 2>/dev/null || true
    done < <(nodes)
    echo ""
    echo "=== Memory usage per node (MiB) ==="
    printf '%-16s %8s %10s %10s %12s %12s %8s\n' node total used_peak used_end touched_peak touched_end samples
    for f in "$outdir"/*.samples; do
      [[ -s "$f" ]] || continue
      awk -v n="$(basename "$f" .samples)" '
        { tot=$2; if ($3>up) up=$3; if ($4>tp) tp=$4; ue=$3; te=$4; c++ }
        END { printf "%-16s %8d %10d %10d %12d %12d %8d\n", n, tot/1024, up/1024, ue/1024, tp/1024, te/1024, c }' "$f"
    done | tee "$outdir/summary.txt"
    awk '{t+=$2; up+=$3; tp+=$5} END {printf "%-16s %8d %10d %10s %12d\n", "SUM", t, up, "", tp}' "$outdir/summary.txt" \
      | tee -a "$outdir/summary.txt"
    echo "(sum of per-node peaks; peaks need not coincide, so this is an upper bound)"
    ;;
  *)
    echo "unknown command: $cmd" >&2
    exit 1
    ;;
esac
