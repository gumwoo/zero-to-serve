#!/bin/bash
# How much EPP memory do requests held in the flow-control queue cost, and what happens past maxBytes?
# For each case "<n>:<prompt_bytes>": wait until B is at 0, stop keda-operator so nothing can wake the pool,
# send n requests at once, hold them HOLD_S seconds while sampling the EPP's own /metrics every second,
# then start keda-operator again so the pool wakes and the queue drains.
# keda-operator is scaled 0 -> 1 per case; tenant-a autoscaling is paused meanwhile too.
# Usage: epp_queue_memory.sh <out_dir> "<n:bytes> [<n:bytes> ...]" [hold_seconds]
set -u
K="kubectl --context ${KUBE_CONTEXT:-kind-llmisvc}"
OUT=$1; CASES=$2; HOLD_S=${3:-20}
NS=tenant-b; NAME=sim-fc; DEP=sim-fc-kserve; PORT=28593
HERE="$(cd "$(dirname "$0")" && pwd)"
URL="http://127.0.0.1:$PORT/$NS/$NAME/v1/completions"
mkdir -p "$OUT"
gw=$($K -n envoy-gateway-system get svc -o name | grep kserve-ingress | head -1)
$K -n envoy-gateway-system port-forward "$gw" "$PORT:80" >/dev/null 2>&1 & pf=$!
keda() { $K -n keda scale deploy keda-operator --replicas="$1" >/dev/null; }
trap 'keda 1; kill $pf 2>/dev/null' EXIT
epp=$($K -n $NS get pod -o name | grep "$NAME-kserve-router-scheduler" | head -1); epp=${epp#pod/}
sample() {  # one line per second from the EPP's own metrics
  while true; do
    $K get --raw "/api/v1/namespaces/$NS/pods/$epp:9090/proxy/metrics" 2>/dev/null | awk -v t="$(date -u +%H:%M:%S)" '
      /^llm_d_epp_flow_control_queue_size/ {q+=$NF} /^llm_d_epp_flow_control_queue_bytes/ {b+=$NF}
      /^go_memstats_heap_inuse_bytes/ {h=$NF} /^process_resident_memory_bytes/ {r=$NF} /^go_goroutines/ {g=$NF}
      END {printf "%s queue=%d queue_bytes=%d heap_inuse_mib=%.1f rss_mib=%.1f goroutines=%d\n", t, q, b, h/1048576, r/1048576, g}'
    sleep 1
  done
}
wait_zero() { for _ in $(seq 1 120); do [ "$($K -n $NS get deploy $DEP -o jsonpath='{.spec.replicas}')" = "0" ] && return; sleep 5; done; echo "timeout waiting for 0"; }
sleep 4
for c in $CASES; do
  n=${c%%:*}; size=${c##*:}; tag="n${n}_b${size}"
  wait_zero
  sleep 20  # let the EPP settle after the previous case
  keda 0; $K -n keda rollout status deploy keda-operator --timeout=60s >/dev/null 2>&1
  sample > "$OUT/samples_$tag.txt" & sp=$!
  sleep 5
  echo "== $tag hold start $(date -u +%H:%M:%S)"
  python -I "$HERE/hold_burst.py" "$URL" "$OUT/burst_$tag.json" "$n" "$size" & bp=$!
  sleep "$HOLD_S"
  echo "== $tag release $(date -u +%H:%M:%S)"
  keda 1
  wait $bp
  sleep 5; kill $sp 2>/dev/null
  # heap swings with GC, so compare the lowest heap (closest to live memory) before vs while requests are held
  awk '{split($2,a,"="); split($3,b,"="); split($4,c,"="); split($5,d,"="); split($6,e,"="); q=a[2]+0; hp=c[2]+0
       if (q==0 && !held) { if (hb=="" || hp<hb) hb=hp; if (rb=="" || d[2]+0<rb) rb=d[2]+0; if (gb=="" || e[2]+0<gb) gb=e[2]+0 }
       if (q>0) { held=1; if (q>qm) qm=q; if (b[2]+0>bm) bm=b[2]+0; if (hd=="" || hp<hd) hd=hp; if (hp>hx) hx=hp; if (d[2]+0>rx) rx=d[2]+0; if (e[2]+0>gx) gx=e[2]+0 } }
       END {printf "summary queue_max=%d queue_bytes_max=%d heap_min_before_mib=%.1f heap_min_held_mib=%.1f heap_max_held_mib=%.1f rss_before_mib=%.1f rss_max_held_mib=%.1f goroutines_before=%d goroutines_max_held=%d\n", qm, bm, hb, hd, hx, rb, rx, gb, gx}' \
    "$OUT/samples_$tag.txt"
done
echo ALLDONE
