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

Every command is plain `kubectl` or `helm`. No script is needed.

## Snapshot (taken in phase 0, repeated after phases 2, 3, 5 and 6)

A snapshot records the basic side in text files. Comparing a later snapshot with
snapshot 0 shows anything a phase touched. Set `N` to the phase number, run the
commands from a working folder, and repeat the last block once per basic cluster.

```bash
N=0
kubectl get elasticsearch -A --field-selector metadata.namespace!=elastic-licensed \
  -o 'custom-columns=NS:.metadata.namespace,NAME:.metadata.name,HEALTH:.status.health,PHASE:.status.phase,VERSION:.status.version' > es-$N.txt
kubectl get pods -A -l common.k8s.elastic.co/type --field-selector metadata.namespace!=elastic-licensed \
  -o 'custom-columns=NS:.metadata.namespace,POD:.metadata.name,UID:.metadata.uid,RESTARTS:.status.containerStatuses[0].restartCount' > pods-$N.txt
```

Per basic cluster (set `NS` and `ES` from `es-0.txt`):

```bash
NS=<namespace>; ES=<elasticsearch name>
POD=$(kubectl -n $NS get pod -l elasticsearch.k8s.elastic.co/cluster-name=$ES -o name | head -1)
PW=$(kubectl -n $NS get secret $ES-es-elastic-user -o jsonpath='{.data.elastic}' | base64 -d)
kubectl -n $NS exec $POD -c elasticsearch -- curl -sk -u "elastic:$PW" \
  https://localhost:9200/_license "https://localhost:9200/_cat/indices?h=index,uuid,health&s=index" > $NS-$ES-$N.txt
unset PW
```

The file holds the licence (`"type" : "basic"` and its `uid`), then one line per
index: name, uuid, health. The password stays in a shell variable and is never
printed.

Compare snapshot `N` with snapshot 0:

```bash
diff es-0.txt es-$N.txt
diff pods-0.txt pods-$N.txt
diff $NS-$ES-0.txt $NS-$ES-$N.txt      # once per basic cluster
```

Expected: no output, with one exception. A live cluster creates indexes as it
rolls over, so lines starting `>` in the last diff are new indexes and are fine. A
line starting `<` means a licence, index, pod or health changed: stop and roll back
the phase.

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
   kubectl get elasticsearch,kibana,agent,beat,apmserver,logstash,elasticmapsserver,enterprisesearch,stackconfigpolicy,elasticsearchautoscaler -A
   ```
   Write down every namespace in the first column as `BASIC_NAMESPACES`.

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
   helm get values eck-operator -n elastic-system -o yaml > eck-live-values.yaml
   diff eck-live-values.yaml eck/values.yaml
   ```
   `helm upgrade` without `--reuse-values` drops any live value that is not in the
   files you pass. A live value missing from git would be lost in phase 2. Add it
   to `eck/values.yaml` first.

5. Take snapshot 0 (section above, `N=0`). Check `es-0.txt` shows every cluster
   `green` and each `$NS-$ES-0.txt` shows `"type" : "basic"`. Keep these files until
   phase 6 is done.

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
3. Wait 5 minutes, then take snapshot 2 (`N=2`) and compare it with snapshot 0.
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
   ```
   Then take snapshot 3 (`N=3`) and compare it with snapshot 0.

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
2. Check the licensed cluster's licence. Expected: `"type" : "trial"`.
   ```bash
   PW=$(kubectl -n elastic-licensed get secret elastic-es-elastic-user -o jsonpath='{.data.elastic}' | base64 -d)
   kubectl -n elastic-licensed exec elastic-es-default-0 -c elasticsearch -- curl -sk -u "elastic:$PW" https://localhost:9200/_license
   unset PW
   ```
   (Use your cluster and node set names in place of `elastic` and `default`.)
3. Take snapshot 5 (`N=5`) and compare it with snapshot 0. The basic clusters must
   still be `basic`.
4. Prove it survives operator restarts:
   ```bash
   kubectl -n elastic-licensed-system delete pod elastic-operator-0
   kubectl -n elastic-system delete pod elastic-operator-0
   ```
   Wait 10 minutes, then repeat steps 2 and 3 with `N=5b`. Expected: `trial` on the
   licensed cluster and no `<` lines in any diff.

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
5. Final check: the phase 5 step 2 command shows `"type" : "enterprise"` on the
   licensed cluster, and snapshot 6 (`N=6`) compared with snapshot 0 shows no `<`
   lines.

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
