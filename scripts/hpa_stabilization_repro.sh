#!/bin/bash
# Does the HPA bring back a pre-zero replica count when KEDA wakes the workload again inside the
# HPA downscale stabilization window (kube-controller-manager default 5m, HPA has no spec.behavior)?
# 1. load: RPS req/s for LOAD_S seconds, so the request-rate trigger scales B to maxReplicas for real
# 2. wait until KEDA scales to 0, wait 30s, wake with wake_test.py  -> inside the window
# 3. wait until 0 again and until 510s after the load ended, wake again -> outside the window (control)
# A timeline (every 2s: replicas, HPA desired, AbleToScale reason) and the HPA events are written to <out_dir>.
# Usage: hpa_stabilization_repro.sh <out_dir> [rps] [load_seconds]
set -u
K="kubectl --context ${KUBE_CONTEXT:-kind-llmisvc}"
OUT=$1; RPS=${2:-8}; LOAD_S=${3:-60}
NS=tenant-b; NAME=sim-fc; DEP=sim-fc-kserve; PORT=28592
HERE="$(cd "$(dirname "$0")" && pwd)"
URL="http://127.0.0.1:$PORT/$NS/$NAME/v1/completions"
mkdir -p "$OUT"
gw=$($K -n envoy-gateway-system get svc -o name | grep kserve-ingress | head -1)
$K -n envoy-gateway-system port-forward "$gw" "$PORT:80" >/dev/null 2>&1 & pf=$!
timeline() {
  while true; do
    r=$($K -n $NS get deploy $DEP -o jsonpath='{.spec.replicas}')
    h=$($K -n $NS get hpa -o jsonpath='{.items[0].status.desiredReplicas} {range .items[0].status.conditions[?(@.type=="AbleToScale")]}{.reason}{end} {range .items[0].status.conditions[?(@.type=="ScalingActive")]}{.reason}{end}')
    echo "$(date -u +%H:%M:%S) replicas=$r hpa_desired_able_active=$h"
    sleep 2
  done
}
timeline > "$OUT/timeline.txt" 2>&1 & tl=$!
trap 'kill $pf $tl 2>/dev/null' EXIT
wait_zero() { for _ in $(seq 1 180); do [ "$($K -n $NS get deploy $DEP -o jsonpath='{.spec.replicas}')" = "0" ] && return; sleep 5; done; echo "timeout waiting for 0"; }
mark() { echo "== $1 $(date -u +%H:%M:%S)"; }
sleep 4
wait_zero
mark "load start (rps=$RPS seconds=$LOAD_S)"
python -I "$HERE/load.py" "$URL" "$OUT/load.json" "$RPS" "$LOAD_S"
load_end=$SECONDS
mark "load end"
wait_zero; mark "at zero after load"
sleep 30
mark "wake1 (inside window)"
python -I "$HERE/wake_test.py" "$URL" "$OUT/wake1.json" 150
sleep 45; mark "wake1 +45s replicas=$($K -n $NS get deploy $DEP -o jsonpath='{.spec.replicas}')"
wait_zero; mark "at zero after wake1"
while [ $((SECONDS - load_end)) -lt 510 ]; do sleep 5; done
wait_zero
mark "wake2 (outside window, $((SECONDS - load_end))s after load end)"
python -I "$HERE/wake_test.py" "$URL" "$OUT/wake2.json" 150
sleep 45; mark "wake2 +45s replicas=$($K -n $NS get deploy $DEP -o jsonpath='{.spec.replicas}')"
echo "== HPA rescale events $NS"
$K -n $NS get events --field-selector reason=SuccessfulRescale \
  -o jsonpath='{range .items[*]}first={.firstTimestamp} last={.lastTimestamp} {.count}x {.message}{"\n"}{end}'
mark done
