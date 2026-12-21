# NiFi 2.x metrics in Prometheus and Grafana

Scrape every node of a NiFi 2.x cluster with the Prometheus Operator, alert on cluster, flow and
disk health, and show it in two Grafana dashboards. Plain YAML and JSON, applied by hand, so a
change to whichever chart installs NiFi cannot silently change your monitoring.

Works with any NiFi install on Kubernetes or OpenShift. The defaults suit the
[gradata-systems/nifi-helm-chart](https://github.com/gradata-systems/nifi-helm-chart).

| File | What it is |
|---|---|
| `manifests/podmonitor.yaml` | Scrapes each NiFi pod at `/nifi-api/flow/metrics/prometheus` over HTTPS with a client certificate |
| `manifests/prometheusrule.yaml` | 10 alerts: scrape down, metrics missing, node missing or disconnected, clustering bulletins, back pressure, error bulletins, repository disk, heap. Plus a recording rule that puts the process group name on connection alerts |
| `manifests/prometheusrule-feeds.yaml` | Optional: an attribute value (for example a feed) that goes silent or drops to under 30% of yesterday |
| `dashboards/nifi-overview.json` | Nodes, back pressure, queues, connection fill, bulletins, heap, threads, repositories, cluster membership |
| `dashboards/nifi-arrivals.json` | Listener receive rates and FlowFiles per attribute value, today against yesterday |
| `render.sh`, `env.example` | Fill your values into the manifests and write them to `out/` |
| `tests/rules-test.sh` | promtool unit tests for the rules |

## Why the scrape looks the way it does

- NiFi 2 removed the unauthenticated `PrometheusReportingTask` port. Metrics are only at
  `/nifi-api/flow/metrics/prometheus` on the HTTPS port, for an authorised user. A static scrape
  cannot refresh an OIDC token, so Prometheus authenticates with a client certificate instead.
- NiFi rejects a request whose `Host` header or TLS server name is not one of its own host names.
  A pod IP fails. The PodMonitor rewrites each target to `<pod name>.<NIFI_HOST_SUFFIX>:<port>`,
  the name NiFi listens on and its node certificate carries.
- The chart's own metrics option (`metrics.enabled` in the gradata chart) publishes the same
  endpoint through an Ingress per pod. That suits a Prometheus outside the cluster. In-cluster,
  scraping the pods directly needs no Ingress and no extra host name.

## Requirements

- NiFi 2.x with TLS. Each pod's host name is `<pod name>.<something>` and is in its certificate.
- Prometheus Operator CRDs (`PodMonitor`, `PrometheusRule`): kube-prometheus-stack, or OpenShift
  user workload monitoring.
- A Secret in the NiFi namespace with `ca.crt`, `tls.crt` and `tls.key` for a client certificate
  that NiFi trusts. The gradata chart creates `<release fullname>-tls`.
- Grafana 10 or later with a Prometheus data source.
- On your workstation: `envsubst` (gettext), and `promtool` and `yq` to run the tests.

## Install

1. Find your values (the commands are for the gradata chart, release `nifi`, namespace `nifi`):

   ```bash
   oc -n nifi get pods --show-labels                    # a label that selects only NiFi pods
   oc -n nifi get pod nifi-0 -o jsonpath='{.spec.containers[0].ports}'   # https port name, number
   oc -n nifi exec nifi-0 -- grep '^nifi.web.https.host' conf/nifi.properties
   oc -n nifi get secret nifi-tls -o jsonpath='{.data}' | jq 'keys'     # ca.crt tls.crt tls.key
   ```

   `nifi.web.https.host` reads `nifi-0.nifi.nifi`, so `NIFI_HOST_SUFFIX` is `nifi.nifi`.
   Use `kubectl` in place of `oc` outside OpenShift.

2. Copy `env.example` to `env` and set the values.

3. Let the client certificate read metrics. In NiFi, open **Policies**, choose
   **view the user interface**, and add a user whose identity is the certificate subject. NiFi
   maps the subject through `nifi.security.identity.mapping.*`, so check the identity it logs
   in `nifi-user.log` after the first scrape. Without this policy, the target shows `403`.
   The gradata chart's certificate is `CN=<release fullname>.<namespace>`.

4. Render and apply:

   ```bash
   ./render.sh env
   oc apply -f out/podmonitor.yaml -f out/prometheusrule.yaml
   oc apply -f out/prometheusrule-feeds.yaml   # only with the counters below
   ```

   kube-prometheus-stack selects PodMonitors and rules by label (by default
   `release: <stack release name>`). Add that label under `metadata.labels` in `out/` before you
   apply, or set the stack's `podMonitorSelectorNilUsesHelmValues` and
   `ruleSelectorNilUsesHelmValues` to `false`.

5. Check the targets: one `UP` target per NiFi node under `podMonitor/<namespace>/nifi-metrics`
   (Prometheus **Status > Targets**, or **Observe > Targets** in the OpenShift console). Then run
   `count(nifi_jvm_uptime)` and expect the node count.

6. In Grafana, **Dashboards > New > Import**, upload each file in `dashboards/`, then pick the
   Prometheus data source and the NiFi namespace from the dropdowns at the top.

## OpenShift

1. Enable user workload monitoring once per cluster:

   ```yaml
   apiVersion: v1
   kind: ConfigMap
   metadata:
     name: cluster-monitoring-config
     namespace: openshift-monitoring
   data:
     config.yaml: |
       enableUserWorkload: true
   ```

2. Grant whoever applies the manifests `monitoring-edit` in the NiFi namespace:
   `oc -n nifi adm policy add-role-to-user monitoring-edit <user>`.

3. Point Grafana at the Thanos Querier, which serves both platform and user metrics. Create a
   service account that may read metrics and a long-lived token for it:

   ```bash
   oc -n grafana create serviceaccount grafana-metrics
   oc adm policy add-cluster-role-to-user cluster-monitoring-view -z grafana-metrics -n grafana
   oc -n grafana apply -f - <<'EOF'
   apiVersion: v1
   kind: Secret
   metadata:
     name: grafana-metrics-token
     annotations:
       kubernetes.io/service-account.name: grafana-metrics
   type: kubernetes.io/service-account-token
   EOF
   ```

   Grafana data source: type Prometheus, URL
   `https://thanos-querier.openshift-monitoring.svc.cluster.local:9091`, custom HTTP header
   `Authorization` = `Bearer <token from grafana-metrics-token>`, and TLS verified against the
   service CA (`/var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt` in the Grafana pod)
   or skip verify while testing. Keep the token in a Secret, not in the dashboard.

The rules use only NiFi metrics and `up`, because rules in a user namespace see only that
namespace's metrics. NiFi pod readiness comes from the platform's kube-state-metrics, which those
rules cannot read.

## Count arrivals per attribute value

NiFi metrics carry no FlowFile attributes, so "how many FlowFiles arrived per feed" needs a counter
in the flow. Add two `UpdateCounter` processors in line after the listener (or after any step
that validates the attribute):

| Processor name | Counter Name | Delta |
|---|---|---|
| `count-feed` | `${Feed}` | `1` |
| `count-feed-bytes` | `${Feed}` | `${fileSize}` |

Use your own attribute in place of `Feed`. A ListenHTTP turns request headers into attributes
with **HTTP Headers to receive as Attributes (Regex)**. If you rename `count-feed`, set
`NIFI_FEED_COUNTER` and the dashboard's **Counter processor** box to the new name, and keep the
`-bytes` suffix on the second one.

Prometheus then gets
`nifi_processor_counters{processor_name="count-feed", counter_name="<attribute value>"}`. That
value is the count in a rolling 5 minute window per node, not a running total, so the rules and
panels use `avg_over_time` scaled by the range (`12 x` for an hour), never `increase()` or `rate()`.
In NiFi itself, the global menu's **Counters** page shows the same counters as running totals
since the node started.

Each counter value is a new series. Only count attributes whose values come from a known set
(trusted senders, or a RouteOnAttribute allowlist before the counter), or a client can create
series at will. `count(nifi_processor_counters{processor_name="count-feed"})` shows how many exist.

## Notes

- `nifi_amount_flowfiles_received`, `nifi_amount_items_input` and friends are also 5 minute
  totals, so the dashboards divide by 300 for a per-second rate.
- The silence and drop alerts compare with the same hour on earlier days, so they need at least
  one day (drop) to three days (silence) of retention before they can fire.
- Thresholds (80/95% disk, 90% heap, 30% of yesterday) are starting points. Tune them after a
  week of data.
- `tests/rules-test.sh` renders `env.example` and runs promtool unit tests on the result.
