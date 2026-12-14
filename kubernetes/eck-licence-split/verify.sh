#!/usr/bin/env bash
# Prints the licence of each cluster and of each operator. Pass means the basic
# cluster is "basic" and the licensed one is "trial" (or "enterprise").
# Usage: ./verify.sh [basic-ns] [licensed-ns]   (defaults: elastic-basic elastic-licensed)
set -euo pipefail
BASIC_NS=${1:-elastic-basic}; LICENSED_NS=${2:-elastic-licensed}; ES=${ES_NAME:-elastic}

license_type() {
  local ns=$1 pw pod
  pw=$(kubectl -n "$ns" get secret "$ES-es-elastic-user" -o jsonpath='{.data.elastic}' | base64 -d)
  pod=$(kubectl -n "$ns" get pod -l "elasticsearch.k8s.elastic.co/cluster-name=$ES" -o name | head -1)
  kubectl -n "$ns" exec "${pod#pod/}" -c elasticsearch -- \
    curl -sk -u "elastic:$pw" https://localhost:9200/_license \
    | sed -n 's/.*"type" *: *"\([a-z_]*\)".*/\1/p' | head -1
}

basic=$(license_type "$BASIC_NS"); licensed=$(license_type "$LICENSED_NS")
echo "cluster $BASIC_NS: $basic"
echo "cluster $LICENSED_NS: $licensed"
for ns in elastic-system elastic-licensed-system; do
  echo "operator $ns: $(kubectl -n "$ns" get configmap elastic-licensing \
    -o jsonpath='{.data.eck_license_level}' 2>/dev/null || echo 'no report yet')"
done

if [[ $basic == basic && ( $licensed == trial || $licensed == enterprise ) ]]; then
  echo "PASS: licences are segregated"
else
  echo "FAIL: expected basic and trial/enterprise" >&2; exit 1
fi
