# Runbook: add a licensed Elasticsearch next to existing basic clusters

Starting point: one ECK operator, release `eck-operator` in `elastic-system`, managing
every namespace, with basic clusters already running. End point: that operator
manages only the basic namespaces; a second operator in `elastic-licensed-system`
holds the trial (later the paid licence) and manages only the licensed namespace.

Nothing here restarts or changes a basic Elasticsearch pod. The only pod that
restarts on the basic side is the operator itself (phase 2). Each phase ends on a
check; do not start the next phase until it passes.

Names used below. Replace them everywhere if yours differ:

| Name | Meaning |
|---|---|
| `elastic-system` | namespace of the existing (basic) operator |
| `eck-operator` | its Helm release name |
| `BASIC_NAMESPACES` | every namespace that holds an Elastic resource today |
| `elastic-licensed-system` | namespace of the new (licensed) operator |
| `elastic-licensed` | namespace of the new licensed cluster |

## Phase 0: pre-flight (changes nothing)

1. Record the release and chart version. Both operators must run this version.
   ```bash
   helm list -n elastic-system
   ```
   Note the CHART column, e.g. `eck-operator-3.5.0`, and use that version below.

2. Find every namespace with an Elastic resource. All of them go in the basic list.
   A namespace you miss stops being managed in phase 2 (its pods keep running, but
   nothing reconciles them).
   ```bash
   for k in elasticsearch kibana agent beat apmserver logstash elasticmapsserver \
            enterprisesearch stackconfigpolicy elasticsearchautoscaler; do
     kubectl get $k -A --no-headers 2>/dev/null | awk '{print $1}'
   done | sort -u
   ```
   Write the result down as `BASIC_NAMESPACES`.

3. Confirm there is no licence in `elastic-system` today. Expected: no output.
   ```bash
   kubectl get secret -A -l license.k8s.elastic.co/type
   kubectl -n elastic-system get configmap elastic-licensing -o jsonpath='{.data.eck_license_level}'; echo
   ```
   The second command should print `basic`. If either shows a licence or a trial,
   stop: the basic clusters are not basic.

4. Confirm the values in git match what is deployed. Expected: no differences
   other than key order.
   ```bash
   helm get values eck-operator -n elastic-system -o yaml > /tmp/eck-live-values.yaml
   diff <(yq -P 'sort_keys(..)' /tmp/eck-live-values.yaml) <(yq -P 'sort_keys(..)' eck/values.yaml)
   ```
   `helm upgrade` without `--reuse-values` drops any live value that is not in the
   files you pass. A live value missing from git would be lost in phase 2. Add it
   to `eck/values.yaml` first.

5. Take the baseline of the basic clusters.
   ```bash
   ./baseline.sh $BASIC_NAMESPACES > baseline-0.txt
   cat baseline-0.txt
   ```
   Every cluster should show `health=green licence=basic ...`.

## Phase 1: edit config as code (changes nothing live)

1. In `eck/values.yaml` (your existing file), add both lists with exactly the
   namespaces from phase 0 step 2:
   ```yaml
   managedNamespaces: [ns-a, ns-b]
   webhook:
     namespaceSelector:
       matchExpressions:
       - key: kubernetes.io/metadata.name
         operator: In
         values: [ns-a, ns-b]
   ```
2. Create `eck/values-licensed.yaml` from this folder, with
   `managedNamespaces: [elastic-licensed]`. Check it does not share a namespace with
   step 1.
3. Copy `eck/trial-license.yaml` and `elastic/licensed-example/` (renamed to your
   cluster) into your repo. Leave the `es-observer-interval: "0s"` annotation in.
4. Render both releases and check what each would create:
   ```bash
   helm template eck-operator elastic/eck-operator --version <ver> -n elastic-system \
     -f eck/values.yaml | grep -E 'namespaces:|^kind: ValidatingWebhook' 
   helm template eck-operator-licensed elastic/eck-operator --version <ver> -n elastic-licensed-system \
     -f eck/values.yaml -f eck/values-licensed.yaml | grep -E '^kind:' | sort | uniq -c
   ```
   Expected: the first shows `namespaces: [ns-a,ns-b]` and one webhook. The second
   shows only ConfigMap, Role, RoleBinding, ServiceAccount, StatefulSet: no CRD,
   no ClusterRole, no webhook.
5. Review and merge the change in your repo.

## Phase 2: narrow the basic operator

The operator pod restarts. Basic Elasticsearch pods do not.

1. Apply:
   ```bash
   helm upgrade eck-operator elastic/eck-operator --version <ver> -n elastic-system \
     -f eck/values.yaml --wait
   kubectl -n elastic-system rollout status statefulset/elastic-operator
   ```
2. Check the scope it now runs with:
   ```bash
   kubectl -n elastic-system get configmap elastic-operator -o jsonpath='{.data.eck\.yaml}' | grep namespaces
   ```
3. Wait 5 minutes, then compare with the baseline. Expected: no output.
   ```bash
   ./baseline.sh $BASIC_NAMESPACES > baseline-2.txt
   diff baseline-0.txt baseline-2.txt
   ```
4. Check the operator logs for errors on the basic clusters:
   ```bash
   kubectl -n elastic-system logs statefulset/elastic-operator --since=10m | grep -i '"level":"error"' | head
   ```

Rollback: `helm rollback eck-operator -n elastic-system` (back to cluster-wide).

## Phase 3: install the licensed operator

1. Create the licensed cluster's namespace first: the new release puts a Role in it
   and fails while it is missing.
   ```bash
   kubectl apply -f elastic/licensed-example/namespace.yaml
   ```
2. Install. `values-licensed.yaml` must be the last `-f`.
   ```bash
   helm upgrade --install eck-operator-licensed elastic/eck-operator --version <ver> \
     -n elastic-licensed-system --create-namespace \
     -f eck/values.yaml -f eck/values-licensed.yaml --wait
   kubectl -n elastic-licensed-system rollout status statefulset/elastic-operator
   ```
3. Check: no licence yet anywhere, and the basic side unchanged.
   ```bash
   kubectl get secret -A -l license.k8s.elastic.co/type          # expected: nothing
   ./baseline.sh $BASIC_NAMESPACES > baseline-3.txt && diff baseline-0.txt baseline-3.txt
   ```

Rollback: `helm uninstall eck-operator-licensed -n elastic-licensed-system`. It
installs no CRDs, so this removes nothing shared. Never uninstall `eck-operator` in
`elastic-system`: it owns the CRDs.

## Phase 4: start the trial

1. Apply the trial Secret, in `elastic-licensed-system` only:
   ```bash
   kubectl apply -f eck/trial-license.yaml
   ```
2. Check each operator's licence level (allow a minute):
   ```bash
   kubectl -n elastic-licensed-system get configmap elastic-licensing -o jsonpath='{.data.eck_license_level}'; echo   # enterprise_trial
   kubectl -n elastic-system get configmap elastic-licensing -o jsonpath='{.data.eck_license_level}'; echo            # basic
   ```

A trial runs 30 days and starts once per operator. Deleting and re-adding the Secret
does not restart it.

## Phase 5: create the licensed cluster

1. Apply it:
   ```bash
   kubectl apply -f elastic/licensed-example/elasticsearch.yaml
   kubectl -n elastic-licensed get elasticsearch -w     # until HEALTH green, PHASE Ready
   ```
2. Verify the split:
   ```bash
   ./verify.sh <one-basic-namespace> elastic-licensed   # PASS
   ./baseline.sh $BASIC_NAMESPACES > baseline-5.txt && diff baseline-0.txt baseline-5.txt
   ```
3. Prove it survives operator restarts:
   ```bash
   kubectl -n elastic-licensed-system delete pod elastic-operator-0
   kubectl -n elastic-system delete pod elastic-operator-0
   ```
   Wait 10 minutes, then repeat step 2. Expected: `PASS` and no diff.

Then apply Kibana, Fleet and the rest of the licensed stack in `elastic-licensed`
from your config as code, and test it through the trial.

Rollback: `kubectl delete -f elastic/licensed-example/elasticsearch.yaml`, then
delete its PVCs if you want the data gone.

## Phase 6: switch to the paid licence

Only after the licensed stack works from config as code.

1. Add the licence file from Elastic to the licensed operator's namespace. Keep the
   JSON out of git; it is a credential (use your secret store).
   ```bash
   kubectl -n elastic-licensed-system create secret generic eck-license --from-file=<licence>.json
   kubectl -n elastic-licensed-system label secret eck-license "license.k8s.elastic.co/scope"=operator
   ```
2. Check the operator took it:
   ```bash
   kubectl -n elastic-licensed-system get configmap elastic-licensing -o jsonpath='{.data.eck_license_level} {.data.enterprise_resource_units}'; echo
   ```
   Expected: `enterprise` and an ERU count for the licensed cluster only.
3. Remove the trial: `kubectl delete -f eck/trial-license.yaml`, and delete the file
   from your repo.
4. Remove the `eck.k8s.elastic.co/es-observer-interval: "0s"` annotation from the
   licensed Elasticsearch and apply it. It guards a trial only.
5. Final check: `./verify.sh <one-basic-namespace> elastic-licensed` shows the
   licensed cluster on `enterprise`, and `diff baseline-0.txt` against a fresh
   baseline shows nothing.

## Rules that keep the basic clusters safe

- A namespace is in exactly one `managedNamespaces` list. A new basic namespace goes
  in `eck/values.yaml` (both lists), a new licensed one in `values-licensed.yaml`.
- A licence Secret lives only in `elastic-licensed-system`.
- Both releases run the same chart version. Upgrade `elastic-system` first (it
  owns the CRDs), then `eck-operator-licensed`.
- A list in a values file replaces the one before it, it never adds. Check the
  rendered list after every edit (phase 1 step 4).
- The licensed namespace has no admission webhook (the basic one is scoped away
  from it, the licensed one has none). Bad specs are rejected later, by the
  operator, and show in its logs and the resource's events.
