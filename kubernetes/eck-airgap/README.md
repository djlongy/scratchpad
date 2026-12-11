# ECK air gap

Plain manifests for `kubectl apply`. One Elasticsearch cluster (3 master, 2 data, 1 ML),
Kibana with OIDC login, three OIDC role mappings through a StackConfigPolicy, the Elastic
Package Registry (EPR), Fleet Server, stack self-monitoring, and an air-gap content
server for ELSER and the Kibana Agent Builder documentation. Trial licence through the
ECK Enterprise trial. Tested with ECK 3.5.0 and Elastic 9.5.2.

## Requirements

- ECK operator 3.5 with its CRDs. In an air gap set `container-registry` in the
  operator config (`eck.yaml`, or Helm `config.containerRegistry`) to your mirror: the
  Metricbeat and Filebeat monitoring sidecars take their image from it.
- cert-manager with a ClusterIssuer (`internal-ca` here) that chains to your root CA and
  signs both the ingress hostnames and the in-cluster Service names in
  `certificates.yaml`.
- trust-manager (cert-manager's trust distribution tool) for `trust-bundle.yaml`, and
  your root CA as a ConfigMap in its trust namespace (`cert-manager` by default).
- An ingress controller (class `nginx` here), a default StorageClass.
- An OIDC client `elastic-stack` in your identity provider (see "Keycloak client").
- Groups `elastic-admins`, `elastic-editors`, `elastic-viewers` in the directory.
- Mirrored images: `elasticsearch`, `kibana`, `elastic-agent`, `beats/metricbeat`,
  `beats/filebeat` (all `9.5.2`), `package-registry/distribution:lite-9.5.2`, and the
  content image you build from `content-image/` (see "Docs and models"), and
  `alpine/k8s:1.33.4` for `es-health-nudge.yaml`.

## What to change

| What | Where |
|---|---|
| Image registry and tags, `version:` | `elasticsearch.yaml`, `kibana.yaml`, `fleet-server.yaml`, `package-registry.yaml`, `content.yaml` |
| Registry pull Secret (or none) | `content.yaml` (`imagePullSecrets`) |
| Kibana, Fleet and Elasticsearch hostnames | `ingress.yaml`, `kibana.yaml` (`publicBaseUrl`, `fleetServerHosts`, external output), `elasticsearch.yaml` (`rp.redirect_uri`, `rp.post_logout_redirect_uri`) |
| Issuer for the in-cluster HTTP certificates | `certificates.yaml` (`issuerRef`) |
| ClusterIssuer and ingress class for the ingresses | `ingress.yaml` |
| Identity provider URLs (`op.*`) | `elasticsearch.yaml` |
| Root CA chain | `trust-bundle.yaml`: name and key of your root CA ConfigMap in trust-manager's trust namespace |
| Group names | `stack-config-policy.yaml` |
| Operator namespace | `00-bootstrap/eck-trial-license.yaml` |
| Client secret and three Kibana keys (`openssl rand -hex 32`) | `00-bootstrap/secrets.yaml`, in a copy outside git (the `CHANGE-ME` placeholders stop Kibana from starting) |
| Sizes, counts, storage | `elasticsearch.yaml` |
| Operator, ingress controller and DNS labels, identity provider address, API server endpoints | `networkpolicy.yaml` |

## Use

```sh
kubectl apply -f eck-airgap/00-bootstrap/ -f eck-airgap/
kubectl -n elastic-stack get elasticsearch,kibana,agent,packageregistry,stackconfigpolicy
```

About 5 minutes to all green on a first install, about 3 minutes for a rebuild on kept
data. Open the Kibana URL and choose "Log in with SSO". A member
of `elastic-admins` gets `superuser`. Break-glass: user `elastic`, password in Secret
`elastic-es-elastic-user`.

Teardown and rebuild, keeping the data:

```sh
kubectl delete -f eck-airgap/       # not recursive: 00-bootstrap stays
kubectl apply -f eck-airgap/
```

`00-bootstrap/` holds what a teardown must never remove: the namespace (deleting it
deletes the PVCs), the ECK trial Secret and the fixed secrets. Elasticsearch keeps its
PVCs (`volumeClaimDeletePolicy: DeleteOnScaledownOnly`), so the rebuilt cluster comes back
with the same data, the same trial licence (same `uid`) and the same Kibana saved objects.

## Checks

```sh
P=$(kubectl -n elastic-stack get secret elastic-es-elastic-user -o jsonpath='{.data.elastic}' | base64 -d)
kubectl -n elastic-stack exec elastic-es-master-0 -c elasticsearch -- \
  curl -sk -u "elastic:$P" https://localhost:9200/_license
```

- `_license`: `type: trial`, `status: active`. Note the `uid`; it is the same after a rebuild.
- `_security/role_mapping`: three `elastic-*-read-only-operator-mapping` entries.
- Kibana, Fleet, Agents: Fleet Server `Healthy` on policy `Fleet Server`.
- Kibana, Stack Monitoring: the cluster, its 6 nodes and Kibana.

## Three common air-gap problems

**"Cannot read existing Message Signing Key pair".** Fleet stores its message signing key
pair as an encrypted saved object, encrypted with `xpack.encryptedSavedObjects.encryptionKey`.
When the Kibana manifest sets no key, ECK generates a random one into a Secret it deletes
with the Kibana resource. The next Kibana gets a new key and cannot decrypt the old pair.
The key does not have to exist before the cluster: it has to stay the same for as long as
the data does. Here it comes from `00-bootstrap/secrets.yaml` through `secureSettings`.
On a cluster already broken this way, with the old key lost: set the fixed keys, then
in Kibana Dev Tools run `POST kbn:/api/fleet/message_signing_service/rotate_key_pair?acknowledge=true`,
which replaces the unreadable pair. Enrolled agents then need re-enrolling.

**Agents list empty, Fleet Server shown only in the setup tab.** No Fleet Server had
checked in. Fleet setup stops on the signing key error above, and without a Fleet Server
policy, host and output that the Fleet Server can reach, the agent cannot enrol. Here
`kibana.yaml` preconfigures all three (`xpack.fleet.agentPolicies`, `fleetServerHosts`,
`outputs`) and the EPR supplies the `fleet_server` package.

**Agent Binary Download in the air gap.** Set it only if you want to upgrade agents from
Fleet. Agents installed from a tarball or image never use it. It needs a web server that
mirrors `https://artifacts.elastic.co/downloads/` with the same paths (the agent tarball,
`.sha512` and `.asc` files, and `GPG-KEY-elastic-agent`). Kibana 9.5.2 cannot preconfigure it
(its Fleet schema has no such key, checked in the 9.5.2 image), so set it once in Fleet,
Settings, Agent Binary Download. It is stored in Elasticsearch and survives a rebuild.
Later releases document `xpack.fleet.binaryDownloadSource` for `kibana.yml`.

## Trial licence

The operator's ECK Enterprise trial lasts 30 days and covers every cluster the operator
manages; a trial starts once per operator. ECK starts the Elasticsearch trial itself, so
no file here sets a licence. ECK 3.5.0 can end an Elasticsearch trial right after a
restart (it calls `_license/start_basic` before it has read the licence). Two things
prevent it here: the operator trial Secret, and the
`eck.k8s.elastic.co/es-observer-interval: "0s"` annotation (no periodic observer, so no
window). With `"0s"` ECK reads health only when it reconciles, so after a restart the
resource can show a stale red on a green cluster, and ECK then allows no Elasticsearch
pod evictions. `es-health-nudge.yaml` triggers a reconcile every 5 minutes while the
resource is not green. Do not change the annotation on a running cluster with a live
trial: change it in this file and rebuild. Never delete `eck-trial-license` or `trial-status` in the operator
namespace. When the trial ends, apply an Enterprise licence Secret in its place.

## ML nodes and models

ML nodes need no extra volume. Elasticsearch stores an installed model (ELSER, E5) in the
system index `.ml-inference-native-*` on the data nodes, and an ML node loads it into
memory when a deployment starts. Size ML nodes by memory, not disk.

What the air gap does need is a source for the first download:
`xpack.ml.model_repository` points at the content server (next section). Every
master-eligible node must reach it, and it must not ask for a password. An HTTPS mirror
of `https://ml-models.elastic.co` works too: Elasticsearch trusts it through the JVM
truststore from `trust-bundle.yaml`.

The ML node has 8Gi. ELSER, which the documentation install deploys, does not start on
4Gi: the heap leaves about 1.1gb for ML, and the start fails with `no ML nodes with
sufficient capacity`.

## Docs and models (content server)

`content-image/` builds one image with everything the stack would otherwise download
from Elastic at run time: the Kibana product docs for one minor version, the newest
Security Labs, both ELSER v2 builds, and the bucket listing Kibana reads first. The
build checks every docs zip against the bucket's MD5 and every model against the sha256
in its metadata, and fails on a mismatch. nginx serves it unprivileged on port 8080
(`content.yaml`), read-only root filesystem.

1. Connected host, rootless podman or docker (about 1.3GB, a few minutes). `build.sh`
   builds the image, runs it read-only as uid 101, and checks every path and file
   with `smoke-test.sh`:

   ```sh
   cd content-image
   IMAGE=<registry>/elastic-content:9.5-$(date +%Y%m%d) PUSH=1 ./build.sh
   ```

   Behind a proxy, export `HTTPS_PROXY` and `NO_PROXY` first. With a registry mirror,
   set `BASE_IMAGE` to the mirrored copy of the digest the Containerfile pins.

2. Move the image into the air gap like any other image, set it in `content.yaml`, apply.
3. Kibana, Agent Builder, Documentation: install "Elastic documentation" and "Security
   labs" (several minutes each). Kibana fetches the zips from the content server, and
   Elasticsearch fetches ELSER from it on first use.

To refresh the docs, build a new tag, set it in `content.yaml`, apply, and reinstall from
the same page. Plain HTTP inside the namespace: the files are public, and Elasticsearch
checks each model's sha256 again on import. `MODELS` adds other models
(`--build-arg MODELS="elser_model_2 multilingual-e5-small"`).

## Fleet Server pod

Fleet Server runs as one StatefulSet pod, `fleet-server-agent-0`, with its agent state on
PVC `fleet-server-agent-data`. A restart, rollout or node move keeps the same agent in
Fleet. The PVC is a plain manifest in this folder, so `kubectl delete -f` removes it: the
state holds the service account token ECK issues for Fleet Server, ECK issues a new one
after a teardown, and a kept state then fails with a 401 from Elasticsearch (seen in
testing). A rebuild enrols a fresh agent. The Fleet Server policy marks the old entry
inactive 10 minutes after its last check-in, which hides it from the Agents list, and
Fleet unenrols it about an hour later (`inactivity_timeout`, `unenroll_timeout`, plus
Fleet's fixed 1 hour grace period in 9.5.2). Fleet only unenrols agents on unmanaged
policies, so the policy has `is_managed: false`. With a Deployment and `emptyDir` every new pod adds an entry.

## NetworkPolicy

`networkpolicy.yaml` denies all traffic, then allows: pods of this namespace to each
other (this includes Elasticsearch and Kibana to the content server), the ECK operator
pod to Elasticsearch 9200 and Kibana 5601 (cluster health,
licence, StackConfigPolicy, Fleet enrolment tokens), the ingress controller to 5601, 8220
and 9200, DNS, Elasticsearch to the identity provider on 443, and the es-health-nudge Job
to the API server. Without the operator rule a restarted Elasticsearch pod never turns
Ready.

The operator rule matches `app.kubernetes.io/name: elastic-operator`, the label the Helm
chart sets. The all-in-one YAML install labels the pod `control-plane: elastic-operator`
instead; check with `kubectl -n elastic-system get pods --show-labels`.

If the operator namespace also restricts egress, the operator needs a matching egress
rule there, besides DNS and the API server:

```yaml
- to:
  - namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: elastic-stack
    podSelector:
      matchLabels:
        common.k8s.elastic.co/type: elasticsearch
  ports:
  - {protocol: TCP, port: 9200}
```

For the API server rule, use the endpoint address and port, not the ClusterIP:
`kubectl get endpointslice -n default -l kubernetes.io/service-name=kubernetes`.

Restart the operator pod after a policy change to test it. An open keep-alive connection
survives a new policy, so a block only shows at the next reconnect.

## Certificates and trust

- `certificates.yaml`: cert-manager issues the HTTP certificates of Elasticsearch,
  Kibana, Fleet Server and the EPR from your issuer; each ECK resource uses its own
  through `spec.http.tls.certificate.secretName`. ECK hands the `ca.crt` (your root) to
  Kibana and Fleet Server. cert-manager keeps the Secrets when the Certificates are
  deleted, so a teardown does not change any certificate or CA. ECK still makes its own
  CA for the transport layer between Elasticsearch nodes, which no client sees.
- `trust-bundle.yaml`: trust-manager reads your root CA from a ConfigMap in its trust
  namespace and publishes it into ConfigMap
  `elastic-stack-root-ca` as `ca.crt` (the OIDC realm trusts the identity provider with
  it) and as `truststore.p12` (the Elasticsearch JVM truststore, `ES_JAVA_OPTS`).
  `useDefaultCAs: false` keeps both to your CA only, for an air gap. `true` adds the
  public CA list (needs trust-manager's default CA package, Helm
  `defaultPackage.enabled`, and its image `quay.io/jetstack/trust-pkg-debian-trixie`).
  Java reads the truststore at start: after a CA change, restart the Elasticsearch
  pods. Heap stays auto-sized, since `ES_JAVA_OPTS` sets no `-Xms`/`-Xmx`.

## Ingress

Kibana, Fleet Server and Elasticsearch are published through ingress-nginx with a
certificate from your ClusterIssuer. nginx verifies each backend certificate
(`certificates.yaml`) against the CA ECK publishes for it (`<name>-http-certs-public`). The Elasticsearch ingress publishes the whole API, which agents
outside the cluster need for their output: restrict it with
`nginx.ingress.kubernetes.io/whitelist-source-range` where you can.

## Not included

- PodDisruptionBudgets, node placement.
- GeoIP databases (`ingest.geoip.downloader.enabled: false`).

## Keycloak client

Realm of your choice, Clients, Create client:

| Setting | Value |
|---|---|
| Client type, ID | OpenID Connect, `elastic-stack` |
| Client authentication | On (confidential) |
| Flows | Standard flow on; direct access grants and implicit flow off |
| Valid redirect URIs | `https://<kibana host>/api/security/oidc/callback` |
| Valid post logout redirect URIs | `https://<kibana host>/security/logged_out` |

Put the client secret into `00-bootstrap/secrets.yaml` (in a copy outside git). Groups
claim: client scopes, `elastic-stack-dedicated`, add mapper, Group Membership, token
claim name `groups`, full group path off (emits `elastic-admins`, not `/elastic-admins`),
added to the ID token, access token and userinfo. The `op.*` endpoints in
`elasticsearch.yaml` are in `<keycloak>/realms/<realm>/.well-known/openid-configuration`.

With LDAP user federation only direct group memberships reach the token: put users
straight into the three groups, not into a group nested inside one.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Keycloak: "Invalid parameter: redirect_uri" | Client redirect URI differs from `rp.redirect_uri` | Make both `https://<kibana host>/api/security/oidc/callback` |
| Login works, then "You do not have permission" | No role mapping matched: groups claim missing, full path on, or cached groups | Check the mapper; for a user just added to a group, clear the realm's user cache (`POST /admin/realms/<realm>/clear-user-cache`) and log in again |
| `PKIX path building failed` in Elasticsearch logs | The OIDC realm does not trust the identity provider's CA | Your root CA ConfigMap must hold the CA that signs Keycloak |
| Elasticsearch shows red, the cluster is green | With `es-observer-interval: "0s"` ECK reads health only on reconcile | `es-health-nudge.yaml` fixes it within 5 minutes; check its Job logs and the API server egress in `networkpolicy.yaml` |
| Documentation install fails, `no ML nodes with sufficient capacity` | ML node too small for ELSER | 8Gi ML node; stop the failed deployment with `POST _ml/trained_models/.elser-2-elasticsearch/deployment/_stop?force=true`, install again |
| Kibana logs "Cannot read existing Message Signing Key pair" | Kibana encryption key changed | See "Three common air-gap problems" |
| `HEALTH unknown`, `PHASE ApplyingChanges`, condition `ElasticsearchIsReachable` False, while `_cluster/health` is green | A NetworkPolicy blocks the operator from Elasticsearch 9200 | Check the operator pod label and any egress policy in the operator namespace (see "NetworkPolicy"), then restart the operator pod |
| Trial gone after a restart | ECK called `start_basic` before reading the licence | Keep the operator trial Secret; a cluster cannot start a second trial |

| Change | Restarts |
|---|---|
| StackConfigPolicy (role mappings) | Nothing |
| Kibana `config` | Kibana |
| Realm settings, `secureSettings` Secret, ML or node resources | Elasticsearch, one node at a time |
