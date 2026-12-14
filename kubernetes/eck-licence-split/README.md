# eck-licence-split

Two ECK operators on one Kubernetes cluster, so an Enterprise trial (and later a paid
licence) applies only to the licensed Elasticsearch and never to the basic ones.

An ECK operator reads licence Secrets only from its own namespace, and applies them to
every cluster in its `managedNamespaces`. So: one operator per licence, and namespace
lists that never overlap.

| Release | Namespace | Values | Manages | Licence |
|---|---|---|---|---|
| `eck-operator` (existing) | `elastic-system` | `eck/values.yaml` | `elastic-basic` | none, so basic |
| `eck-operator-licensed` (new) | `elastic-licensed-system` | `eck/values.yaml` then `eck/values-licensed.yaml` | `elastic-licensed` | `eck/trial-license.yaml`, later the paid one |

```text
eck/
  values.yaml              keys to add to the existing release: namespace list + webhook scope
  values-licensed.yaml     second release, layered on values.yaml
  trial-license.yaml       trial Secret, in elastic-licensed-system only
elastic/
  basic-example/           a basic cluster (namespace.yaml, elasticsearch.yaml)
  licensed-example/        the licensed cluster, observer "0s" while on trial
verify.sh                  prints each licence, exits 1 unless segregated
baseline.sh                records basic clusters (health, licence, indexes, pods) to diff
kind-test.sh               rehearses phases 2 to 5 on kind, proves the basic cluster is untouched
RUNBOOK.md                 full rollout onto existing basic clusters, phase by phase
```

## Roll out

For a rollout onto existing basic clusters follow [RUNBOOK.md](RUNBOOK.md): it adds
the pre-flight checks, a baseline diff after every phase, rollbacks and the paid
licence switch. The short version:

Order matters: narrow the existing operator **before** the second one exists, or both
manage the new namespace. Both releases must use the same chart version: they share
the CRDs.

1. Put every basic namespace in both lists in `eck/values.yaml`, and the licensed
   namespace in `eck/values-licensed.yaml`. Rename the examples to match.
2. Narrow the existing operator:
   `helm upgrade eck-operator elastic/eck-operator --version 3.5.0 -n elastic-system -f eck/values.yaml`
3. Create the licensed namespace: `kubectl apply -f elastic/licensed-example/namespace.yaml`
   (the second release puts a Role in it, and fails while it is missing).
4. Install the second operator:
   `helm upgrade --install eck-operator-licensed elastic/eck-operator --version 3.5.0 -n elastic-licensed-system --create-namespace -f eck/values.yaml -f eck/values-licensed.yaml`
5. Start the trial: `kubectl apply -f eck/trial-license.yaml`
6. Create the licensed cluster: `kubectl apply -f elastic/licensed-example/elasticsearch.yaml`
7. Check: `./verify.sh elastic-basic elastic-licensed`

You know it works when `verify.sh` prints `PASS`, and again after
`kubectl -n elastic-system delete pod elastic-operator-0` and the same in
`elastic-licensed-system`.

If it fails:
- `verify.sh` shows the basic cluster on `trial`: its namespace is in the licensed
  list, or the trial Secret is in `elastic-system`. Fix the list, then check with
  `kubectl get secret -A -l license.k8s.elastic.co/type`.
- Step 4 fails on `ClusterRole "elastic-operator" exists`: `values-licensed.yaml` was
  not passed last, so `createClusterScopedResources` stayed true.

## Paid licence

Apply the licence Secret from Elastic in `elastic-licensed-system`, then
`kubectl delete -f eck/trial-license.yaml`. Then remove the `es-observer-interval`
annotation from the licensed cluster: it guards the trial only. The basic operator
and its clusters do not change.

## How values combine

Each release has its own values; neither sees the other's. Within one release the
`-f` files merge left to right and the later file wins. Maps merge key by key, but a
list is replaced whole, so `managedNamespaces` is exactly the last list given.
`helm upgrade` does not keep earlier values unless you pass `--reuse-values`. A key
added to `values.yaml` later also reaches the licensed release: override it in
`values-licensed.yaml` if it must differ.

If ECK came from OLM (OperatorHub) and not Helm, the same rule holds with
OperatorGroups: the two installs must target namespaces that do not overlap, so an
install in AllNamespaces mode has to move to MultiNamespace first.
