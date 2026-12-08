#!/bin/bash
# A(KServe default: KEDA on EPP request rate) vs B(EPP flow control holds requests, KEDA on queue size).
# Usage: compare.sh <out_dir> [tag] [local_port] [runs]
# Needs: kubectl context kind-llmisvc, both LLMInferenceServices from manifests/10-* and 20-* applied.
set -u
K="kubectl --context ${KUBE_CONTEXT:-kind-llmisvc}"
OUT="$1"; TAG="${2:-}"; PORT="${3:-28590}"; RUNS="${4:-3}"
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$OUT"
pf() { ($K -n envoy-gateway-system port-forward "$($K -n envoy-gateway-system get svc -o name | grep kserve-ingress | head -1)" "$PORT:80" > "$OUT/pf.log" 2>&1 &); sleep 4; }
wait_zero() {  # wait until the workload is at 0 replicas with no pods, then let metrics settle
  local ns=$1 d=$2
  for _ in $(seq 1 120); do
    r=$($K -n "$ns" get deploy "$d" -o jsonpath='{.spec.replicas}')
    p=$($K -n "$ns" get pods -l app.kubernetes.io/component=llminferenceservice-workload --no-headers 2>/dev/null | wc -l)
    [ "$r" = "0" ] && [ "$p" = "0" ] && break; sleep 5
  done
  sleep 40
}
pf
for run in $(seq 1 "$RUNS"); do
  for v in A B; do
    if [ $v = A ]; then ns=tenant-a; n=sim-opt; else ns=tenant-b; n=sim-fc; fi
    wait_zero $ns $n-kserve
    curl -s -m 3 -o /dev/null "http://127.0.0.1:$PORT/" || pf
    echo "== run$run $v $(date -u +%H:%M:%S)"
    python -I "$HERE/wake_test.py" "http://127.0.0.1:$PORT/$ns/$n/v1/completions" "$OUT/wake_${v}${TAG}_run$run.json" 150
    $K -n $ns get pods -l app.kubernetes.io/component=llminferenceservice-workload \
      -o jsonpath='{range .items[*]}pod_created={.metadata.creationTimestamp} ready={.status.conditions[?(@.type=="Ready")].lastTransitionTime}{"\n"}{end}'
  done
done
echo ALLDONE
