#!/usr/bin/env bash
# Records the state of every Elasticsearch in the given namespaces, one line each:
# namespace, name, health, licence type, licence uid, each index (uuid, document
# count, health), and each pod's uid and restart count. Take one before a change and
# one after, then diff them: any line that differs is a basic cluster the change
# touched.
# Usage: ./baseline.sh <namespace>... > before.txt
set -euo pipefail
[ $# -gt 0 ] || { echo "usage: $0 <namespace>..." >&2; exit 2; }

for ns in "$@"; do
  for es in $(kubectl -n "$ns" get elasticsearch -o jsonpath='{.items[*].metadata.name}'); do
    health=$(kubectl -n "$ns" get elasticsearch "$es" -o jsonpath='{.status.health}')
    pw=$(kubectl -n "$ns" get secret "$es-es-elastic-user" -o jsonpath='{.data.elastic}' | base64 -d)
    pod=$(kubectl -n "$ns" get pod -l "elasticsearch.k8s.elastic.co/cluster-name=$es" -o name | head -1)
    lic=$(kubectl -n "$ns" exec "${pod#pod/}" -c elasticsearch -- \
      curl -sk -u "elastic:$pw" https://localhost:9200/_license \
      | tr -d ' \n' | sed -n 's/.*"uid":"\([^"]*\)".*"type":"\([^"]*\)".*/\2 \1/p')
    echo "$ns/$es health=$health licence=$lic"
    # Index name, uuid, document count and health. Hidden and system indices are left
    # out: Elasticsearch writes to them on its own, so they differ between any two runs.
    kubectl -n "$ns" exec "${pod#pod/}" -c elasticsearch -- \
      curl -sk -u "elastic:$pw" "https://localhost:9200/_cat/indices?h=index,uuid,docs.count,health&s=index" \
      | sed 's/^/  index /'
    kubectl -n "$ns" get pod -l "elasticsearch.k8s.elastic.co/cluster-name=$es" \
      -o jsonpath='{range .items[*]}  pod {.metadata.name} uid={.metadata.uid} restarts={.status.containerStatuses[0].restartCount}{"\n"}{end}'
  done
done
