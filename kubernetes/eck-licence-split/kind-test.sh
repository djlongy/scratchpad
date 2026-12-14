#!/usr/bin/env bash
# Rehearses RUNBOOK phases 2 to 5 on a throwaway kind cluster and proves the basic
# cluster is untouched: it seeds two indexes, takes a baseline, and diffs it after
# every phase and 10 minutes after restarting both operators.
# Usage: CHART=<eck-operator 3.5.0 chart, repo/name or .tgz> ./kind-test.sh
# Takes about 20 minutes. Deletes the kind cluster at the end unless KEEP=1.
set -uo pipefail
: "${CHART:?set CHART to the eck-operator chart, e.g. elastic/eck-operator}"
NAME=eck-split
cd "$(dirname "$0")"
work=$(mktemp -d); export KUBECONFIG=$work/kubeconfig
log(){ echo "$(date -u +%T) $*"; }
fail=0
waitfor(){ local t=$1; shift; SECONDS=0; while [ $SECONDS -lt "$t" ]; do "$@" && return 0; sleep 10; done; return 1; }
green(){ [ "$(kubectl -n "$1" get elasticsearch elastic -o jsonpath='{.status.health}' 2>/dev/null)" = green ]; }
check(){ ./baseline.sh elastic-basic > "$work/after.txt"
  if diff "$work/before.txt" "$work/after.txt"; then log "PASS unchanged: $1"; else log "FAIL changed: $1"; fail=1; fi; }
# kind runs on a laptop disk, often past Elasticsearch's 90% watermark, so the test
# turns the disk check off as it applies the examples. The example files are unchanged.
es_apply(){ perl -pe 's/^(      node.store.allow_mmap: false)$/$1\n      cluster.routing.allocation.disk.threshold_enabled: false/' "$1" | kubectl apply -f - >/dev/null; }
helm_op(){ helm upgrade --install "$@" --version 3.5.0 --wait >/dev/null; }

kind create cluster --name $NAME --kubeconfig "$KUBECONFIG" >/dev/null || exit 1
# Starting state: one cluster-wide operator on chart defaults, plus a basic cluster.
helm_op eck-operator "$CHART" -n elastic-system --create-namespace && log "cluster-wide operator"
kubectl apply -f elastic/basic-example/namespace.yaml >/dev/null; es_apply elastic/basic-example/elasticsearch.yaml
waitfor 900 green elastic-basic && log "basic green" || { log "FAIL basic not green"; exit 1; }

# Seed two indexes (1000 and 250 docs, no replicas on one node).
pw=$(kubectl -n elastic-basic get secret elastic-es-elastic-user -o jsonpath='{.data.elastic}' | base64 -d)
es(){ kubectl -n elastic-basic exec -i elastic-es-default-0 -c elasticsearch -- curl -sk -u "elastic:$pw" "$@" >/dev/null; }
for spec in app-logs:1000 orders:250; do i=${spec%:*}; n=${spec#*:}
  es -XPUT "https://localhost:9200/$i" -H 'Content-Type: application/json' -d '{"settings":{"number_of_replicas":0}}'
  for k in $(seq 1 "$n"); do printf '{"index":{}}\n{"n":%d}\n' "$k"; done \
    | es -XPOST "https://localhost:9200/$i/_bulk?refresh=true" -H 'Content-Type: application/x-ndjson' --data-binary @-
done
./baseline.sh elastic-basic > "$work/before.txt"; log "baseline:"; cat "$work/before.txt"

helm_op eck-operator "$CHART" -n elastic-system -f eck/values.yaml; sleep 60; check "phase 2 narrow operator"
kubectl apply -f elastic/licensed-example/namespace.yaml >/dev/null
helm_op eck-operator-licensed "$CHART" -n elastic-licensed-system --create-namespace \
  -f eck/values.yaml -f eck/values-licensed.yaml; sleep 60; check "phase 3 second operator"
kubectl apply -f eck/trial-license.yaml >/dev/null; sleep 60; check "phase 4 trial"
es_apply elastic/licensed-example/elasticsearch.yaml
waitfor 900 green elastic-licensed && log "licensed green" || { log "FAIL licensed not green"; fail=1; }
check "phase 5 licensed cluster"
./verify.sh elastic-basic elastic-licensed || fail=1
kubectl -n elastic-system delete pod elastic-operator-0 >/dev/null
kubectl -n elastic-licensed-system delete pod elastic-operator-0 >/dev/null
log "both operators restarted, waiting 10 minutes"; sleep 600
check "10 minutes after operator restarts"
./verify.sh elastic-basic elastic-licensed || fail=1

[ "${KEEP:-0}" = 1 ] || kind delete cluster --name $NAME >/dev/null
[ $fail = 0 ] && log "ALL PASS" || log "FAILED"
exit $fail
