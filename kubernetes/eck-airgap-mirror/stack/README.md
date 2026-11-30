# Elastic stack

## TL;DR

One `kubectl apply -k` builds Elasticsearch, Kibana, Fleet Server, the Elastic Package Registry (EPR), artifact serving, TLS, Keycloak OIDC login, custom roles and OIDC group role mappings.

## Requirements

- ECK 3.5 CRDs/operator, cert-manager, ingress-nginx and an enforcing NetworkPolicy CNI.
- A default ReadWriteOnce StorageClass: three 40 GiB Elasticsearch claims and one 20 GiB artifact claim. Rook-Ceph RBD works; file-serving storage can also use a suitable NFS or CephFS claim.
- Capacity for three 8 GiB Elasticsearch pods, 2 GiB Kibana, 2 GiB EPR requests, 1 GiB Fleet Server and the file server. This example uses three voting/data nodes.
- An existing Keycloak confidential client, its client secret, corporate CA chain, DNS records and a corporate cert-manager ClusterIssuer for ingress certificates.
- A Platinum/Enterprise Elasticsearch licence or a fresh cluster trial for OIDC. No ECK Enterprise operator licence is needed: roles and mappings go in through the Elasticsearch API.
- A Keycloak `groups` claim (group membership mapper, full path off) on the client.

## Minimum configuration

The complete resources are in this directory. Set site values before applying:

| Req | Input | Location |
|---|---|---|
| Required | Keycloak issuer/endpoints, client ID and callback/logout URLs | `base/elasticsearch.yaml` |
| Required | Kibana/Fleet/files hostnames and corporate ingress issuer | `base/ingress.yaml`, `base/kibana.yaml`, `base/files.yaml` |
| Required | Imported EPR image by digest; other pinned images available internally | `base/package-registry.yaml` and workload image fields |
| Required | Identity IP allowlist and ingress-controller pod labels | `base/networkpolicy.yaml` |
| Required | Keycloak group names in the role mappings | `base/security/role-mappings/*.json` |

Keep the namespace as `elastic`, or update every namespace-bearing service URL, association CA path and certificate DNS name in your overlay as well as the Kustomize namespace.

Supply these ignored files from your secret manager:

- `base/secrets/ca.crt`: PEM corporate CA chain trusted by the Keycloak HTTPS client.
- `base/secrets/oidc.env`: `xpack.security.authc.realms.oidc.oidc1.rp.client_secret=<client-secret>`.
- `base/secrets/dockerconfig.json`: Kubernetes Docker config JSON for your internal image registry.
- `base/secrets/kibana.env`: the three Kibana encryption keys. Generate them once, store them in your secret manager and reuse the same values on every rebuild:

  ```sh
  for k in xpack.encryptedSavedObjects.encryptionKey xpack.security.encryptionKey xpack.reporting.encryptionKey; do
    echo "$k=$(openssl rand -hex 32)"
  done > base/secrets/kibana.env
  ```

## Usage

```sh
kubectl apply -k .
```

For a new disposable evaluation cluster, use `kubectl apply -k overlays/trial` instead. Its licence applies to the new Elasticsearch cluster, not the shared ECK operator. The observer annotation is a test-only workaround for affected ECK 3.5 builds; use an operator-managed licence in production.

Wait for the ECK resources and certificates to become healthy. Supply the exported artifact bundle to the file server's PVC:

```sh
tar -C /path/to/bundle-9.5.2 -cf - . \
  | kubectl -n elastic exec -i deploy/files -- tar -xf - -C /srv/mirror
kubectl -n elastic exec deploy/files -- sh -c 'cd /srv/mirror && sha256sum -c MANIFEST.sha256'
```

Pre-populating the claim through your storage/transfer process works too. Transfer completion is separate from Kubernetes resource readiness.

## Behaviour

Keycloak authenticates OIDC users. The `security-bootstrap` Job waits for Elasticsearch, then PUTs every file in `base/security/roles/` as a native role and every file in `base/security/role-mappings/` as a role mapping. Both show in Kibana under Stack Management. Every mapping also requires realm `oidc1`.

| Keycloak group | Roles |
|---|---|
| `es-admins` | `superuser` |
| `es-infrastructure-admins` | `infrastructure_admin`, `inference_admin` |
| `es-analysts` | `editor` |
| `es-viewers` | `viewer` |
| `es-log-readers` | `logs-read` |

Add a role or mapping: add the JSON file, list it in `base/kustomization.yaml`, apply. The Job deletes itself 5 minutes after success, so the next apply runs it again; within those 5 minutes, delete the Job first. Removing a file does not remove the role or mapping from Elasticsearch.

Kibana's encryption keys come from `base/secrets/kibana.env` through the Kibana keystore, which takes precedence over the keys ECK generates. ECK deletes its generated keys with the Kibana resource, so without fixed keys a rebuilt Kibana cannot decrypt the Fleet message signing key pair. Fleet's default output is the in-cluster Elasticsearch service, and its default Fleet Server host is the fleet Ingress URL.

Fleet Server uses evaluation-only `emptyDir` state; pod replacement re-enrolls it. Use persistent Agent state for production. Monitoring uses the process runtime on the qualified 9.5.2 stack while keeping logs and metrics enabled; requalify the default runtime when upgrading. Fleet Server enrolls against the preconfigured `eck-fleet-server` policy. Kibana installs pinned System, Elastic Agent and Fleet Server packages from the native EPR; `eck-agent` provides the System monitoring policy. Kibana's OIDC login, basic break-glass provider and package registry association are preconfigured.

The namespace CA signs EPR and file-server certificates; ECK supplies their CA trust to Kibana. Elasticsearch's init container imports that CA and the corporate CA into a copy of the JDK truststore. Ingress certificates come from your corporate issuer. NetworkPolicy allows the namespace, DNS, the ECK operator, ingress and the configured identity address, while other external egress is denied.

## Expected result

`kubectl -n elastic get elasticsearch,kibana,agent,packageregistry,pods,pvc,certificate` shows healthy components, bound storage and ready certificates. Then check:

- Kibana, Stack Management: Roles lists `logs-read` and `infrastructure_admin`; Role Mappings lists the five `oidc-*` mappings.
- Fleet: one Fleet Server agent online on policy `eck-fleet-server`, output `eck-elasticsearch`, the System, Elastic Agent and Fleet Server packages installed.
- Log in with Keycloak as a member of one of the groups above. Dev Tools `GET _security/_authenticate` shows realm `oidc1` and the mapped roles.
- `kubectl -n elastic delete kibana kb && kubectl apply -k .`: Fleet still loads with no message signing key error.

## Out of scope

The manifest apply does not carry container images or artifact bytes across an air gap. Keep `../scripts/mirror-bundle.sh` for connected-side export, or supply equivalent mirrored content through your existing transfer system.

On Kibana 9.5.2, configure the agent binary download source in Fleet Settings after deployment; the newer declarative `binaryDownloadSource` setting is rejected by this version. Agent enrollment on external hosts, Endpoint policy setup, detection-rule activation, inference-provider connectors and product-documentation/model downloads require their own configuration and validation. Their presence in the UI is not evidence that they are ready.
