#!/usr/bin/env bash
# promtool unit tests for the rendered rules. Needs promtool, yq and envsubst.
# Run from anywhere: tests/rules-test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
"$here/render.sh" "$here/env.example" "$w" >/dev/null
for f in prometheusrule prometheusrule-feeds; do
  yq '{"groups": .spec.groups}' "$w/$f.yaml" > "$w/$f.yml"
  promtool check rules "$w/$f.yml" >/dev/null
done

n='namespace="nifi", job="nifi/nifi-metrics"'
cat > "$w/test.yml" <<YAML
rule_files: [prometheusrule.yml, prometheusrule-feeds.yml]
evaluation_interval: 1m
tests:
  - name: a node that stops answering is down, and the cluster is short a node
    interval: 1m
    input_series:
      - series: 'up{$n, pod="nifi-0", instance="nifi-0.nifi.nifi:8443"}'
        values: '1x30'
      - series: 'up{$n, pod="nifi-1", instance="nifi-1.nifi.nifi:8443"}'
        values: '1x10 0x20'
      - series: 'nifi_jvm_uptime{$n, pod="nifi-0"}'
        values: '1x30'
      - series: 'nifi_jvm_uptime{$n, pod="nifi-1"}'
        values: '1x10 _x20'
      - series: 'nifi_jvm_uptime{$n, pod="nifi-2"}'
        values: '1x30'
    alert_rule_test:
      - eval_time: 20m
        alertname: NiFiScrapeTargetDown
        exp_alerts:
          - exp_labels: {severity: critical, namespace: nifi, job: nifi/nifi-metrics, pod: nifi-1, instance: "nifi-1.nifi.nifi:8443"}
            exp_annotations:
              summary: "NiFi node nifi-1 does not answer its metrics scrape"
              description: "Prometheus cannot scrape nifi-1.nifi.nifi:8443. The node is down or restarting, or it refuses the client certificate (check the target's error in Prometheus: 401 or 403 means the certificate's identity lacks the read policy on /flow)."
      - eval_time: 20m
        alertname: NiFiClusterNodeMissing
        exp_alerts:
          - exp_labels: {severity: critical, namespace: nifi}
            exp_annotations:
              summary: "Only 2 of 3 NiFi nodes in nifi report metrics"
              description: "A NiFi node is missing from the scrape. Check the NiFi pods and the Cluster page in NiFi, then reconnect the node or restart its pod. Change NIFI_NODE_COUNT when the cluster is resized."
      - eval_time: 20m
        alertname: NiFiMetricsMissing
        exp_alerts: []
  - name: back pressure names the process group
    interval: 1m
    input_series:
      - series: 'nifi_backpressure_enabled{$n, pod="nifi-0", component_type="Connection", component_name="success", source_name="Fetch", destination_name="Put", parent_id="g1"}'
        values: '1x20'
      - series: 'nifi_amount_items_queued{$n, pod="nifi-0", component_type="ProcessGroup", component_id="g1", component_name="ingest"}'
        values: '5x20'
    alert_rule_test:
      - eval_time: 15m
        alertname: NiFiBackpressureEngaged
        exp_alerts:
          - exp_labels: {severity: warning, namespace: nifi, job: nifi/nifi-metrics, pod: nifi-0, component_type: Connection, component_name: success, source_name: Fetch, destination_name: Put, parent_id: g1, group: ingest}
            exp_annotations:
              summary: "Group ingest: back pressure on connection 'success' (Fetch to Put)"
              description: "The connection from Fetch to Put in group ingest on nifi-0 has been at its back pressure threshold for 10 minutes, so the upstream processor is blocked. Check whether Put is stopped, invalid or slow."
  # Feed counters are a rolling 5 minute window per node, sampled every minute
  # over 33 hours so offset 1d has data. A holds 5 per window (60 an hour), B stops
  # at 25h50m, C (24 an hour) drops to a quarter at 25h50m.
  - name: a feed that stops is silent, a feed at a quarter of yesterday dropped
    interval: 1m
    input_series:
      - series: 'nifi_processor_counters{$n, pod="nifi-0", processor_name="count-feed", counter_name="A"}'
        values: '5x2000'
      - series: 'nifi_processor_counters{$n, pod="nifi-0", processor_name="count-feed", counter_name="B"}'
        values: '5x1550 0x450'
      - series: 'nifi_processor_counters{$n, pod="nifi-0", processor_name="count-feed", counter_name="C"}'
        values: '2x1550 0.5x450'
    alert_rule_test:
      - eval_time: 25h
        alertname: NiFiFeedSilent
        exp_alerts: []
      - eval_time: 27h30m
        alertname: NiFiFeedSilent
        exp_alerts:
          - exp_labels: {severity: warning, namespace: nifi, counter_name: B}
            exp_annotations:
              summary: "Feed B has sent nothing to NiFi for 40 minutes"
              description: "No FlowFile for B reached count-feed in the last 30 minutes, held for 10 more, although at least 6 arrived in the same hour on one of the last 3 days. The sender has stopped or no longer reaches NiFi."
      - eval_time: 27h30m
        alertname: NiFiFeedDropped
        exp_alerts:
          - exp_labels: {severity: warning, namespace: nifi, counter_name: C}
            exp_annotations:
              summary: "Feed C is under 30% of its volume at this hour yesterday"
              description: "In the last hour C sent under 30% of the FlowFiles it sent in the same hour yesterday (at least 12 then), for 15 minutes. Some of its senders have stopped or are failing."
YAML
cd "$w" && promtool test rules test.yml
