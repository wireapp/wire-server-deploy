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
# Datastores size themselves from the VM's RAM (JVM heaps, RabbitMQ's memory
# watermark, page cache), so node totals mostly reflect the VM size. Hence
# also per-service PSS samples, and at the end each datastore's configured
# heap/buffers and its own reported usage (<node>.final).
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

# Runs on each node. Every 10s, appends to /var/tmp/memstats.log:
#   <epoch> <MemTotal> <used> <touched>                  (KiB, from /proc/meminfo)
# and to /var/tmp/memstats-proc.log, per service:
#   <epoch> <service> <PSS KiB>
# PSS (proportional set size) splits shared pages between processes, so e.g.
# Postgres shared_buffers are not counted once per backend as with RSS.
NODE_SAMPLER=$(cat <<'EOF'
#!/bin/sh
while :; do
  t=$(date +%s)
  awk -v t="$t" '/^MemTotal:/{tot=$2} /^MemFree:/{f=$2} /^MemAvailable:/{a=$2}
    END{print t, tot, tot-a, tot-f}' /proc/meminfo >>/var/tmp/memstats.log
  ps -eo pid=,args= | awk -v t="$t" '
    function pss(pid,   f, l, v) {
      f = "/proc/" pid "/smaps_rollup"; v = 0
      while ((getline l < f) > 0) if (l ~ /^Pss:/) { split(l, a, " "); v = a[2] }
      close(f); return v
    }
    /smaps_rollup/                        { next }  # this awk itself
    { svc = "" }
    /CassandraDaemon/                     { svc = "cassandra" }
    /org\.elasticsearch|opensearch/       { svc = "elasticsearch" }
    $2 ~ /(^|\/)postgres$/ || $2 ~ /^postgres:/ { svc = "postgres" }
    /beam\.smp/                           { svc = "rabbitmq" }
    $2 ~ /(^|\/)minio$/                   { svc = "minio" }
    $2 ~ /(^|\/)kubelet$/                 { svc = "kubelet" }
    $2 ~ /(^|\/)(containerd|dockerd)$/    { svc = "containerd" }
    svc != "" { s[svc] += pss($1) }
    END { for (k in s) print t, k, s[k] }' >>/var/tmp/memstats-proc.log
  sleep 10
done
EOF
)

# Runs on each node at the end: what each datastore itself thinks it uses vs.
# what it is configured to take (heaps, buffers).
NODE_PROBE=$(cat <<'EOF'
free -m; echo
echo "## top processes by RSS (KiB)"; ps -eo rss,comm --sort=-rss | head -15; echo
for pid in $(pgrep java); do
  echo "## java $pid heap flags:"; tr '\0' '\n' </proc/$pid/cmdline | grep -E '^-Xm[sx]|MaxRAMPercentage' | tr '\n' ' '; echo
done
if command -v nodetool >/dev/null; then echo "## nodetool info"; nodetool info 2>/dev/null | grep -iE 'heap'; fi
for h in localhost $(hostname -I | awk '{print $1}'); do
  out=$(curl -s -m 5 "http://$h:9200/_nodes/_local/stats/jvm?filter_path=**.mem.heap_used_in_bytes,**.mem.heap_max_in_bytes" 2>/dev/null) \
    && [ -n "$out" ] && { echo "## elasticsearch jvm: $out"; break; }
done
if command -v rabbitmq-diagnostics >/dev/null; then
  echo "## rabbitmq"; rabbitmq-diagnostics -q memory_breakdown --unit mb 2>/dev/null | head -12
  rabbitmq-diagnostics -q status 2>/dev/null | grep -iA3 'memory'
fi
if command -v psql >/dev/null; then
  echo "## postgres"; su postgres -c "psql -Atc \"select name, setting, unit from pg_settings where name in ('shared_buffers','work_mem','effective_cache_size','max_connections')\"" 2>/dev/null
fi
true
EOF
)

case "$cmd" in
  start)
    while IFS=$'\t' read -r name ip; do
      node_ssh "$ip" "cat >/var/tmp/memstats-sampler.sh && chmod +x /var/tmp/memstats-sampler.sh \
        && { [ -f /var/tmp/memstats.pid ] && kill \$(cat /var/tmp/memstats.pid) 2>/dev/null; rm -f /var/tmp/memstats*.log; true; } \
        && { nohup /var/tmp/memstats-sampler.sh >/dev/null 2>&1 </dev/null & echo \$! >/var/tmp/memstats.pid; }" <<<"$NODE_SAMPLER" \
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
      node_ssh "$ip" "cat /var/tmp/memstats-proc.log" </dev/null >"$outdir/$name.proc" 2>/dev/null || true
      node_ssh "$ip" "sh -s" <<<"$NODE_PROBE" >"$outdir/$name.final" 2>&1 || true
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
    echo ""
    echo "=== Memory per service, PSS (MiB) ==="
    printf '%-16s %-14s %10s %10s\n' node service peak end
    for f in "$outdir"/*.proc; do
      [[ -s "$f" ]] || continue
      awk -v n="$(basename "$f" .proc)" '
        { if ($3 > p[$2]) p[$2] = $3; e[$2] = $3 }
        END { for (k in p) printf "%-16s %-14s %10d %10d\n", n, k, p[k]/1024, e[k]/1024 }' "$f" | sort -k2,2 -k1,1
    done | tee "$outdir/services.txt"
    echo "Datastore heaps/buffers (configured vs. used) are in $outdir/<node>.final."
    ;;
  *)
    echo "unknown command: $cmd" >&2
    exit 1
    ;;
esac
