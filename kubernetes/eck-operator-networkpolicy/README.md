# ECK operator NetworkPolicy

The NetworkPolicies the ECK operator needs to read Elasticsearch health, for clusters
whose namespaces default-deny traffic.

## Symptom this fixes

`kubectl get elasticsearch` shows `HEALTH unknown` and `PHASE ApplyingChanges` while
the cluster itself answers `_cluster/health` green. The conditions stay at:

- `ElasticsearchIsReachable` False
- `ReconciliationComplete` False, "Could not reconcile cluster license, re-queuing"

The cluster is healthy. The operator cannot open a connection to its HTTP port, so
every health read and license call fails.

The `eck.k8s.elastic.co/es-observer-interval: "0s"` annotation is not the cause. With
`0s` the operator reads health synchronously on every reconcile, so the status
refreshes as soon as the operator can connect. After a fresh cluster or a delete and
re-apply with retained volumes, a `0s` cluster showed `unknown` for 15 to 25 seconds,
then `green`, with no manual step.

## Requirements

- ECK 3.x. Tested with 3.5.0 and Elasticsearch 9.5.2.
- A CNI that enforces NetworkPolicy.
- Namespaces carry the default `kubernetes.io/metadata.name` label.

## Usage

1. Set the names in both files: `elastic` is the Elasticsearch namespace,
   `elastic-system` the operator namespace.
2. Check the operator pod label. The Helm chart sets
   `app.kubernetes.io/name: elastic-operator`. The all-in-one YAML install sets
   `control-plane: elastic-operator`:

   ```sh
   kubectl -n elastic-system get pods --show-labels
   ```

3. Apply the Elasticsearch-side policies:

   ```sh
   kubectl apply -f manifests/elasticsearch-namespace.yaml
   ```

4. Only if the operator namespace restricts egress: set the API server endpoint in
   `manifests/operator-namespace.yaml`, then apply it.

   ```sh
   kubectl get endpointslice -n default -l kubernetes.io/service-name=kubernetes
   kubectl apply -f manifests/operator-namespace.yaml
   ```

5. Managing more than one Elasticsearch namespace: repeat step 3 per namespace and
   add one egress rule per namespace in step 4.

## Expected result

Within one reconcile (seconds), without touching the Elasticsearch resource:

```sh
kubectl -n elastic get elasticsearch
# HEALTH green, PHASE Ready
```

Check the conditions:

```sh
kubectl -n elastic get elasticsearch <name> \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}'
```

## Test evidence

Single-node cluster, ECK 3.5.0, `es-observer-interval: "0s"`, k3s with its built-in
NetworkPolicy controller. The operator pod was restarted after each policy change,
because an existing keep-alive connection survives a new policy and hides the block.

| State | Operator view | Real `_cluster/health` |
|---|---|---|
| No policies | green / Ready | green |
| Elasticsearch namespace deny ingress, node-to-node allowed | unknown / ApplyingChanges, reachable False | green |
| Plus `allow-eck-operator` (port 9200) | green / Ready | green |
| Operator namespace egress limited to DNS and API server | unknown / ApplyingChanges, reachable False | green |
| Plus egress to Elasticsearch port 9200 | green / Ready | green |
| Default deny on both sides, plus both files in `manifests/` | green / Ready | green |

## Notes

- Test a policy change by restarting the operator pod. Without a restart the old
  connection keeps working and the status looks fine until the next reconnect.
- A health check that does not depend on the operator, for any licence type:
  `GET _cluster/health` against the cluster's HTTP service, with a user holding the
  `monitor` cluster privilege.
- On a cluster running a stack-level trial licence, do not add, change or remove the
  `es-observer-interval` annotation while the trial is live. Replacing the observer
  can briefly report unknown health, and the operator then reverts the licence to
  basic.
- Not covered by these files: the validating webhook (ingress to the operator on
  9443 from the API server, if the operator namespace denies ingress) and the
  operator's calls to Kibana for Fleet-managed Elastic Agent.
