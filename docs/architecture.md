# TLM architecture

TLM (Tenant Lifecycle Management) is a set of Kubernetes operators that turns one `Tenant` resource into an isolated, routed and observable copy of an app. This document explains how TLM works: the platform it runs on, the two operators it adds, what each one watches and creates, and how the pieces connect. Every claim names the file that implements it, so you can check it against the code.

For field-by-field API detail, see the [API reference](api-reference.md). For what an app team ships, see [Bring your own app](bring-your-own-app.md).

## What TLM is

A multi-tenant SaaS product gives each customer its own copy of the app, with its own namespace, data stores, certificates and subdomain. We want the platform to know nothing about the app. The app describes each of its services once, as a `ServiceBlueprint`, and TLM applies those descriptions to every Tenant that qualifies, keeps them converged, and removes them when the Tenant goes.

The system has three layers:

- **The platform** is installed once per cluster by `hack/platform-up.sh`: a kind cluster with Calico, cert-manager and the platform CA, Envoy Gateway, the observability stack, Mailpit and CloudNativePG.
- **TLM** is three CRDs (`Tenant`, `ExtendedNamespace`, `ServiceBlueprint`, all in `tlm.quantaspace.com/v1alpha1`, all cluster-scoped) and two Go operators built with controller-runtime: the tenant operator and the ExtendedNamespace operator. Both run in `tlm-system`.
- **The app** brings one Helm chart and one Helm-based operator per service kind, and a catalog of ServiceBlueprints. Our reference app is [Nexus](https://github.com/thequantaspace/nexus), a team chat app. TLM's Go code never names it.

```mermaid
flowchart TB
  subgraph platform["Platform, installed once by platform-up"]
    pki["cert-manager and the platform-ca ClusterIssuer"]
    gw["Envoy Gateway and the shared Gateway tlm-gateway"]
    obs["Prometheus, OpenTelemetry Collector, Tempo, Grafana"]
    mail["Mailpit in platform-mail"]
    cnpg["CloudNativePG operator"]
  end
  subgraph tlm["TLM, in tlm-system"]
    top["Tenant operator"]
    ens["ExtendedNamespace operator"]
  end
  subgraph app["App, in nexus-system"]
    helm["Helm operators, one per service kind"]
  end
  catalog["ServiceBlueprint catalog, cluster-scoped"]
  subgraph tns["Namespace tenant-acme"]
    pre["Prerequisites: ServiceAccounts, Certificates, NetworkPolicies, quota"]
    crs["Child CRs, one per applicable blueprint"]
    rel["Helm releases: Deployments, StatefulSets, Services"]
    routes["HTTPRoutes and BackendTLSPolicies"]
  end
  tenant["Tenant acme"]
  tenant --> top
  catalog --> top
  top --> ens
  ens --> pre
  pki --> pre
  top --> crs
  top --> routes
  crs --> helm
  helm --> rel
  gw --> routes
  routes --> rel
```

The main flow is Tenant, then the tenant operator, then child CRs, then the app's Helm operators, then Helm releases. Status flows back the same way: each Helm operator writes its release status on the child CR, and the tenant operator rolls the child CRs up into the Tenant's status.

We use these terms throughout:

| Term | Meaning |
| --- | --- |
| Platform | The cluster services that `hack/platform-up.sh` installs before any Tenant exists. |
| Tenant | One customer. A cluster-scoped CR with a subdomain, a plan, an admin and feature settings. |
| ServiceBlueprint | One service of the app: the CR kind to create, its dependencies, eligibility, value mapping, readiness condition, routes and onboarding hooks. |
| ExtendedNamespace | The tenant's namespace and its prerequisites. The tenant operator writes it, and the ExtendedNamespace operator reconciles it. |
| Child CR | The CR the tenant operator creates in `tenant-<name>` for one applicable blueprint, such as an `AuthService` named `auth`. |
| Plan | `free` or `subscription`. It picks plan values for the child CRs and the namespace quota. |

## The platform

`make platform-up` runs `hack/platform-up.sh`, which installs the platform in a fixed order and then runs `hack/platform-check.sh`. Every step is safe to rerun. The diagram shows the order as `main()` runs it. Steps 10 and 11 are one function, `install_operators`, which installs CloudNativePG before the TLM operators.

```mermaid
flowchart LR
  kind["1 kind cluster"] --> calico["2 Calico"]
  calico --> dns["3 CoreDNS localdomain block"]
  dns --> eg["4 Envoy Gateway chart"]
  eg --> pki["5 cert-manager, platform CA, optional ACME issuer"]
  pki --> obs["6 Prometheus, Tempo, Collector, dashboards"]
  obs --> mail["7 Mailpit"]
  mail --> gwobj["8 GatewayClass, Gateway, certificates"]
  gwobj --> crds["9 TLM CRDs"]
  crds --> cnpg["10 CloudNativePG"]
  cnpg --> ops["11 TLM operators"]
  ops --> check["12 platform-check"]
```

Each step comes after the steps it needs:

- The Envoy Gateway chart installs the controller and the Gateway API CRDs. The Gateway objects that use them come later.
- Observability comes before the Gateway objects. The `EnvoyProxy` sends traces to the Collector Service, and Envoy Gateway marks the Gateway `Accepted=False` while that Service has no ready endpoints.
- The Gateway objects need `platform-ca` for the wildcard and the Envoy client certificate.
- The tenant operator comes last. Its webhook certificates need cert-manager's cainjector, and its ServiceMonitor needs the Prometheus CRDs. `hack/deploy-operator.sh tenant` returns only when the API server reaches its webhooks.

TLM's platform does not install the app. The app installs its own operators and blueprints afterwards, for Nexus with `make install-operators install-blueprints` in the nexus repository.

### kind and Calico

We run one kind node, named `tlm` by default (`deploy/kind/cluster.yaml`).

- `disableDefaultCNI: true` replaces kindnet with Calico (`install_calico`), because kindnet does not enforce NetworkPolicy, and tenant isolation depends on it.
- Host ports 80 and 443 map to the node ports 30080 and 30443 of the Envoy proxy Service.
- A `KubeletConfiguration` patch sets `maxPods: 250`. The full end-to-end run keeps about 130 pods on the one node, more than the default 110.

### CoreDNS

kind copies the host's search domain, `localdomain`, into every pod's `resolv.conf`. With `ndots:5`, a relative name such as `postgres-db-rw` tries that domain last, and CoreDNS forwarded it upstream, where it could wait several seconds. `configure_coredns` adds the server block in `deploy/kind/coredns-localdomain.conf`, which answers every query in `localdomain` with NXDOMAIN. It replaces the block between its marker comments instead of appending, and restarts nothing when the Corefile already matches. `platform-check` asserts that a `.localdomain` name gets NXDOMAIN and a relative name resolves, each within 1 second.

### cert-manager and the platform CA

cert-manager runs in `platform-pki` (`install_pki`, values in `deploy/platform/pki/cert-manager-values.yaml`). `clusterResourceNamespace: platform-pki` makes ClusterIssuers read their Secrets there, and `crds.keep: true` keeps every Certificate if the release is uninstalled.

`deploy/platform/pki/platform-ca.yaml` builds one private CA:

1. The self-signed Issuer `platform-pki-bootstrap` signs
2. the Certificate `platform-root-ca`, an ECDSA P-256 CA valid for 10 years, whose key lives in the Secret `platform-root-ca`, which backs
3. the ClusterIssuer `platform-ca`. It signs every internal certificate directly with the root.

Trust is simple because one root signs everything. cert-manager writes `tls.crt`, `tls.key` and `ca.crt` into every Secret it issues, and `ca.crt` is the root. A service mounts its own `<blueprint>-tls` Secret and has everything mutual TLS needs. We install no trust-manager bundle and copy no CA into tenant namespaces. The cost is that the root does not rotate. cert-manager renews every leaf before it expires, but replacing the root needs a trust bundle that holds both roots, which we haven't built.

Nothing reaches `platform-pki` over the network. cert-manager reads `Certificate` objects through the API server and writes Secrets. No tenant namespace gets an egress rule or an `ExternalName` Service for the PKI, so no tenant pod can reach the namespace that holds the root key.

### The ACME option for a real domain

By default the root domain is `127.0.0.1.nip.io`, and `platform-ca` issues the Gateway's wildcard. On a domain in Cloudflare, `platform-up` can issue a public Let's Encrypt wildcard instead (`install_acme_issuer`):

- The ClusterIssuer `tlm-acme-cloudflare` (`deploy/platform/pki/acme/cloudflare-clusterissuer.yaml`) uses the DNS-01 solver with Cloudflare. We use DNS-01 because only DNS-01 issues wildcards, and a laptop cluster can't answer HTTP-01. It needs only outbound HTTPS.
- The Cloudflare API token reaches the Secret `cloudflare-api-token` in `platform-pki` through a pipe from `gcloud secrets versions access` when `TLM_CLOUDFLARE_TOKEN_GCP_SECRET` is set. It never sits in an argument, a file, a log or a shell variable. The ACME email comes from `TLM_ACME_EMAIL_GCP_SECRET` the same way, or from `TLM_ACME_EMAIL`. `hack/platform-up.sh --render-only` prints the email as `<redacted>`.
- With ACME on, cert-manager gets `--dns01-recursive-nameservers-only` and `--dns01-recursive-nameservers=1.1.1.1:53,8.8.8.8:53`, because the kind resolver chain can cache a negative answer for the TXT record.
- `TLM_ACME_SERVER` selects the ACME directory. We issue from Let's Encrypt staging first, because production allows 5 duplicate certificates a week. When the server changes between runs, `platform-up` deletes `tlm-gateway-wildcard-tls` so cert-manager reissues it.
- Each tenant host gets its own A record, not a wildcard record, so a mistyped subdomain does not resolve.

`platform-ca` keeps issuing every internal certificate in both modes. The repository holds no token, no email and no real domain. Scripts read the domain from `TLM_ROOT_DOMAIN` at run time.

### Envoy Gateway and the shared Gateway

Envoy Gateway v1.10.1 runs in `envoy-gateway-system` (`install_envoy_gateway`). `install_gateway` applies `deploy/platform/gateway/`:

- The `EnvoyProxy` `tlm-proxy` makes the proxy Service a NodePort on 30080 and 30443. Its `backendTLS` presents the client certificate `tlm-gateway-client-tls` to backends, with TLS 1.3 as the minimum. It traces every request (`samplingRate: 100`) to the Collector over OTLP gRPC on port 4317. Its JSON access log writes the path with `%REQ_WITHOUT_QUERY(...)%`, so the single-use token in a setup link never reaches the log.
- The `GatewayClass` `tlm` points at that `EnvoyProxy`.
- The `Gateway` `tlm-gateway` has an `http` listener on 80 and an `https` listener on 443, both for `*.<root-domain>`. The HTTPS listener terminates TLS with `tlm-gateway-wildcard-tls`. Both listeners accept routes only from namespaces that carry the label `tlm.quantaspace.com/tenant`, which the ExtendedNamespace operator sets on each tenant namespace. Tenant routes attach to the `https` listener only.
- The Certificate `tlm-gateway-client` (SAN `tlm-gateway`, `client auth` only, 90 days) and the Certificate `tlm-gateway-wildcard` both come from `platform-ca`, unless the ACME issuer issues the wildcard.

We chose Envoy Gateway and the Gateway API over ingress-nginx. The Gateway API gives us a per-namespace route object that the Gateway admits by label, and Envoy Gateway supports `BackendTLSPolicy` with a Secret as the CA reference. That is how Envoy authenticates to tenant services with mutual TLS.

### Observability

One shared stack runs in `platform-observability` (`install_observability`). A stack per tenant would multiply cost for no benefit.

- **kube-prometheus-stack** (`kube-prometheus-stack-values.yaml`) runs Prometheus with 2 days of retention and Grafana. Alertmanager and the default rules are off, because alerting is out of scope. Prometheus selects every ServiceMonitor and PodMonitor in the cluster, so an app's chart brings its own ServiceMonitor.
- **Tempo** (`tempo-values.yaml`) receives OTLP and keeps traces for 24 hours.
- **The OpenTelemetry Collector** (`opentelemetry-collector-values.yaml`) receives OTLP from services and Envoy and exports to Tempo. Its `transform/strip-url-query` processor removes the query string from `http.url`, `url.full`, `url.original` and `http.target`, and deletes `url.query`, so a setup token in a URL never reaches Tempo. `make collector-redaction-test` proves it.
- **PodMonitors** scrape the Envoy proxy, with a `tenant` label taken from the route's cluster name (`envoy-proxy-podmonitor.yaml`), and every CloudNativePG instance, with the pod's `tlm.quantaspace.com/tenant` label (`cnpg-podmonitor.yaml`).
- **Dashboards** `tlm-onboarding` and `tlm-deletion` load into Grafana as ConfigMaps (`deploy/platform/observability/dashboards/`).

Charts label every metric and span with `tenant`, from the `tenantName` value that every blueprint maps.

### Mailpit

One Mailpit (`deploy/platform/mail/`) catches every tenant's mail in `platform-mail`. It delivers nothing onward, so no real mail leaves the cluster. It keeps up to 500 messages on a 256 MiB volume. The namespace denies all traffic by default and admits SMTP on port 1025 only from namespaces labelled `tlm.quantaspace.com/tenant`. On the tenant side, only the pods of blueprints that declare `platformEgress: [mail]` get an egress rule to it. Its web UI on 8025 has no route. We reach it only through `kubectl port-forward`, because it shows every tenant's live setup links, and we treat access to it like access to the cluster. A real deployment points the app's SMTP settings at a real provider instead.

### TLM CRDs, CloudNativePG and the operators

`install_crds` applies `config/crd/bases/`, the three TLM CRDs. `install_cnpg` installs CloudNativePG 1.31.0 into `cnpg-system`. It is platform infrastructure because an app's data-store operator creates its `Cluster` objects. `install_operators` builds the two operator images, loads them into kind and applies `config/extended-namespace` and `config/tenant` (`hack/deploy-operator.sh`). For the tenant operator it also writes `TLM_ROOT_DOMAIN` into the operator's ConfigMap and fills `--gateway-address` with the Envoy proxy Service. The manifest leaves that flag empty, and then the onboarding smoke check dials the tenant host itself.

`hack/platform-check.sh` is read-only. It checks every step above, including a real HTTP request through the Gateway that must get Envoy's 404, the wildcard and client certificates, the webhook CA bundles, denied and admitted dry-run probes against the webhooks, Mailpit's policies and an SMTP probe, and the CoreDNS block. For each TLM operator, it also checks that one of its running pods holds the leader Lease and renewed it recently, because Ready pods alone would hide an operator that [nobody leads](#availability-and-leader-election). It reads the root domain from the tenant operator's ConfigMap and the wildcard's issuer from its Certificate, so it checks whichever setup `platform-up` installed, and it prints what it expects before the first check. The `platform-up` TLS variables override what it reads.

## What TLM adds and what the app brings

| Piece | Owner | Where | What it does |
| --- | --- | --- | --- |
| `Tenant`, `ServiceBlueprint`, `ExtendedNamespace` CRDs | TLM | `api/v1alpha1`, `config/crd/bases` | The API. |
| ExtendedNamespace operator | TLM | `operators/extended-namespace`, `config/extended-namespace` | Builds `tenant-<name>` and its prerequisites. |
| Tenant operator | TLM | `operators/tenant`, `config/tenant` | Reconciles Tenants, validates Tenants and blueprints, runs onboarding and cleanup. |
| Service images | App | `nexus/services/<name>` | Serve mutual TLS on 8443, and health and metrics on 9090. |
| Helm charts | App | `nexus/charts/<name>` | One per service, plus `postgres` and `redis`. |
| Helm operators | App | `nexus/operators/helm/<name>` | One per kind, scaffolded with the Operator SDK Helm plugin, running in `nexus-system`. |
| ServiceBlueprints | App | `nexus/blueprints/*.yaml` and `blueprints/extra/` | The catalog: eight default blueprints and the optional `search`. |
| Tenant operator grant | App | `nexus/deploy/tlm/tenant-operator-rbac.yaml` | A ClusterRole that lets the tenant operator manage the app's kinds. |

Each Nexus Helm operator watches one kind in `nexus.quantaspace.com/v1alpha1`, such as `AuthService`, and installs `helm-charts/<name>` with the CR's `spec` merged over the chart's `values.yaml` (`nexus/operators/helm/auth/watches.yaml`). It reports the release on the CR: the `Deployed` condition, `Irreconcilable` when the values can't render, and `status.deployedRelease.manifest`, which the tenant operator reads to find the release's workloads. It adds the finalizer `helm.sdk.operatorframework.io/uninstall-release`, so deleting the CR uninstalls the release.

The Nexus catalog has these blueprints:

| Blueprint | Kind | dependsOn | Enablement | Routed paths |
| --- | --- | --- | --- | --- |
| `postgres` | `PostgresInstance` | none | optOut | none |
| `redis` | `RedisInstance` | none | optOut | none |
| `auth` | `AuthService` | postgres | optOut | `/login`, `/setup` |
| `workspace` | `WorkspaceService` | auth, postgres | optOut | `/channels`, `/channels/[^/]+/members`, `/members` |
| `messaging` | `MessagingService` | auth, workspace, postgres, redis | optOut | `/messages`, `/channels/[^/]+/messages` |
| `realtime-gateway` | `RealtimeGateway` | auth, messaging, redis | optOut | `/ws` |
| `notification` | `NotificationService` | auth, redis | optOut | none |
| `video-calls` | `VideoService` | auth, redis | optIn | `/rooms` and below |
| `search` (in `extra/`) | `SearchService` | auth, messaging | optOut | `/search` |

The `postgres` blueprint's Helm operator renders one CloudNativePG `Cluster` per tenant, with one database, role and credentials Secret per app (`pg-auth-app`, `pg-workspace-app`, `pg-messaging-app`). The `redis` blueprint runs one primary with asynchronous replicas and no automatic failover. Only browser and public API endpoints get a route. Internal endpoints, such as the onboarding hooks, stay reachable only inside the tenant namespace over mutual TLS.

## The ExtendedNamespace operator

Kubernetes already has a `Namespace` kind, so TLM's namespace with its prerequisites is a separate kind, `ExtendedNamespace`. The tenant operator writes one per Tenant, named after the Tenant and owned by it. The ExtendedNamespace operator turns it into `tenant-<tenantName>`.

- **Where it runs:** the Deployment `tlm-extended-namespace-operator` in `tlm-system` (`config/extended-namespace/manager.yaml`), one replica by default, with [leader election](#availability-and-leader-election), metrics off.
- **What it watches:** `For(ExtendedNamespace)`, and `Owns` Namespace, ServiceAccount, Service, ResourceQuota, LimitRange, Role, RoleBinding, NetworkPolicy and cert-manager Certificate (`extendednamespace_controller.go`, `SetupWithManager`). It also watches the EndpointSlice `default/kubernetes` and requeues every ExtendedNamespace when the API server's addresses change (`apiserver.go`).
- **What it reads:** the spec's `tenantName`, `plan`, `services`, `mailEgress` and `operatorAccess` (`api/v1alpha1/extendednamespace_types.go`).
- **How it writes:** server-side apply with the field owner `tlm-extended-namespace-operator`. Every object has a controller owner reference to the ExtendedNamespace with `blockOwnerDeletion`.

It creates these objects (`desired.go`, sizes in `plans.go`):

| Object | Name | Content |
| --- | --- | --- |
| Namespace | `tenant-<tenantName>` | Labels `tlm.quantaspace.com/tenant`, `tlm.quantaspace.com/plan`, and Pod Security Admission `restricted` at `v1.37`. |
| ServiceAccount, Role, RoleBinding | `<service>` | One set per service. The Role has no rules. See Least privilege in the [security model](#security-model) for why. |
| Certificate | `<service>`, Secret `<service>-tls` | From `platform-ca`, 90 days, renewed 30 days before expiry, `server auth` and `client auth`, SANs `<service>`, `<service>.tenant-<t>.svc`, `<service>.tenant-<t>.svc.cluster.local`. |
| RoleBinding | `tlm-tenant-operator` | Binds the ClusterRole `tlm-tenant-operator-tenant-secrets` to the tenant operator's ServiceAccount, in this namespace only. |
| Service | `otel-collector` | `ExternalName` for `otel-collector.platform-observability.svc.cluster.local`, ports 4317 and 4318. |
| ResourceQuota | `tenant-quota` | See the plan table below. |
| LimitRange | `tenant-limits` | Container default request, default limit and max, by plan. |
| NetworkPolicies | see below | Default deny, then narrow allows. |

| Plan | requests cpu, memory | limits cpu, memory | pods | PVCs, storage | LimitRange default limit | LimitRange max |
| --- | --- | --- | --- | --- | --- | --- |
| free | 1, 1536Mi | 3, 3Gi | 16 | 1, 2560Mi | 250m, 128Mi | 500m, 512Mi |
| subscription | 2, 4Gi | 6, 8Gi | 30 | 3, 10Gi | 500m, 256Mi | 1, 1Gi |

Both plans allow no LoadBalancer or NodePort Services. We sized them for one small kind node.

The NetworkPolicies are:

| Policy | Selects | Allows |
| --- | --- | --- |
| `default-deny` | all pods | nothing, ingress and egress |
| `allow-same-namespace` | all pods | ingress from and egress to pods in the same namespace |
| `allow-from-envoy-gateway` | all pods | ingress from the Envoy proxy pods in `envoy-gateway-system` |
| `allow-from-prometheus` | all pods | ingress from Prometheus in `platform-observability` |
| `allow-egress-otel-collector` | all pods | egress to the Collector on 4317 and 4318 |
| `allow-egress-dns` | all pods | egress to kube-dns on 53, UDP and TCP |
| `allow-from-cnpg-operator` | pods with `cnpg.io/cluster` | ingress from the CloudNativePG operator on 8000 and 5432 |
| `allow-egress-kube-apiserver-cnpg` | pods with `cnpg.io/cluster` | egress to the API server's addresses from `default/kubernetes` |
| `allow-from-tenant-operator` | pods of blueprints with onboarding hooks | ingress from the tenant operator's pods, on the hook ports only |
| `allow-egress-platform-mail` | pods of blueprints with `platformEgress: [mail]` | egress to Mailpit on 1025 |

The last two exist only when their spec list is non-empty. They select pods by the label `tlm.quantaspace.com/service: <blueprint>`, which the app's chart must set. No rule opens a path between tenant namespaces, so tenants can't reach each other. Only CloudNativePG's instance pods reach the API server. App pods have no path to it.

Readiness is the `Ready` condition. It is True with reason `Ready` once the namespace is `Active` and every service certificate is Ready. It is False with one of these reasons: `NamespaceConflict` (a namespace of that name exists and is not controlled by this ExtendedNamespace), `NamespaceNotReady`, `CertificatesNotReady`, `ApplyFailed`, `APIServerEndpointsUnavailable`, `ReservedServiceName` or `Terminating` (`status.go`, `apiserver.go`).

Two guards protect identities. The CRD requires each service name to be a DNS label and makes `tenantName` immutable, because repointing it would orphan one namespace and adopt another. The operator also drops reserved service names (`default`, `otel-collector` and anything starting with `tlm-`) from every list and reports `ReservedServiceName`, so an ExtendedNamespace written by hand can't get a certificate with a TLM identity (`withoutReservedServices`).

Prune deletes the per-service objects of services no longer in the spec, and the optional policies whose lists are empty (`prune.go`).

**Deletion.** The operator adds no finalizer of its own. When an ExtendedNamespace has a `deletionTimestamp`, it applies and prunes nothing. It writes `Ready=False` with reason `Terminating` and a message that says what the namespace still waits for, taken from the namespace's own `NamespaceFinalizersRemaining`, `NamespaceContentRemaining` and deletion-failure conditions, capped at 1024 characters. Once the namespace is gone, the message is `namespace tenant-<name> is gone`.

## The tenant operator

The tenant operator is one binary, `operators/tenant/main.go`, deployed as `tlm-tenant-operator` in `tlm-system` (`config/tenant/manager.yaml`). It runs one replica by default, with [leader election](#availability-and-leader-election). It holds four parts that share one manager and one cache:

1. the tenant controller, which converges each Tenant,
2. the validating webhooks for Tenant and ServiceBlueprint,
3. the onboarding controller `tenant-onboarding`, with its own workqueue,
4. the cleanup finalizer, which runs inside the tenant controller, and its metrics.

### The tenant controller

The tenant controller is `operators/tenant/internal/controller`.

**What it watches** (`watches.go`, `SetupWithManager`):

| Source | Event filter | Enqueues |
| --- | --- | --- |
| `Tenant` (For) | generation or label change | that Tenant |
| `ExtendedNamespace`, `HTTPRoute`, `BackendTLSPolicy` (Owns) | all | the controlling Tenant |
| `ServiceBlueprint` | all | every Tenant |
| `Tenant` | create and delete only | the other Tenants with the same subdomain |
| `Deployment`, `StatefulSet` | all | Tenant `<t>` for an object in `tenant-<t>` |
| Each child kind, started at run time | all | the controlling Tenant |
| Each `readinessKinds` kind found in a release, started at run time | all | Tenant `<t>` for an object in `tenant-<t>` |

Child kinds are not known at compile time. On each pass, the controller resolves every applicable blueprint's `target` through the manager's RESTMapper and starts a watch the first time a kind resolves (`resolveTargets`, `watchSet.Ensure`). A new kind needs no rebuild and no restart. Watches are never removed. A deleted blueprint's informer lives until the operator restarts.

It reads the Tenant live through the API reader on every pass, because its own last status write decides what may happen next, and the cache can lag behind it. It runs up to 4 Tenants at once. A settled Tenant is reconciled again every 5 minutes. A pass that turns a dependency ready requeues after 100 ms, so its dependents start soon. A configuration fault returns an error, so the workqueue backs off and a Tenant or blueprint event retries at once.

**What it creates and owns**, all with a controller owner reference to the Tenant:

- the ExtendedNamespace `<name>`, with the applicable blueprints as `services`, the blueprints with `platformEgress: [mail]` as `mailEgress`, the blueprints with hooks and their ports as `operatorAccess`, and the annotation `tlm.quantaspace.com/child-kinds` that records every child kind it may have created, so a restarted operator can still prune a kind whose blueprint is gone (`namespace.go`);
- one child CR per applicable blueprint, named after the blueprint, in `tenant-<name>`, by server-side apply with strict field validation and the field owner `tlm-tenant-operator` (`children.go`);
- each blueprint's `generatedSecrets`, created before that blueprint's child CR with 32 random bytes encoded as base64url, and never overwritten (`secrets.go`);
- one HTTPRoute and one BackendTLSPolicy per routed blueprint, both named after the blueprint (`ingress.go`, `internal/ingress/route.go`).

**The reconcile pass.** This sequence shows a new Tenant on the free plan going Ready.

```mermaid
sequenceDiagram
  participant U as kubectl
  participant API as API server
  participant WH as Tenant webhook
  participant TC as Tenant controller
  participant EO as ExtendedNamespace operator
  participant CM as cert-manager
  participant HO as Helm operator
  participant GW as Envoy Gateway
  U->>API: create Tenant acme
  API->>WH: validate against the catalog
  WH-->>API: allowed
  TC->>API: add finalizer tlm.quantaspace.com/cleanup
  TC->>API: apply ExtendedNamespace acme
  EO->>API: apply namespace tenant-acme and prerequisites
  CM->>API: issue one certificate Secret per service
  EO->>API: ExtendedNamespace Ready
  TC->>API: status NamespaceReady True
  TC->>API: apply child CRs with no unready dependency
  TC->>API: apply HTTPRoutes and BackendTLSPolicies
  HO->>API: install Helm release, set Deployed
  TC->>API: status ServiceReady True for each ready blueprint
  TC->>API: apply dependents and their routes, repeat until every blueprint is ready
  GW->>API: routes and policies Accepted
  TC->>API: status TenantReady True, phase Ready, url
```

In detail, one pass does this (`tenant_controller.go`):

1. **Finalizer.** Add `tlm.quantaspace.com/cleanup` with a merge patch under an optimistic lock, before writing anything else. A Tenant with a `deletionTimestamp` runs the cleanup instead of the steps below.
2. **Resolve the catalog.** List every ServiceBlueprint. A blueprint applies when the Tenant's plan is in `eligibility.plans`, the Tenant's labels match `eligibility.tenantSelector` if it is set, and the feature is enabled, by the Tenant's own `spec.features.<name>.enabled` or else by `defaultEnablement` (`internal/blueprint/resolve.go`, `applies.go`).
3. **Resolve targets** through the RESTMapper. An unserved kind gives `TargetKindNotServed`.
4. **Apply the ExtendedNamespace** and read its `Ready` condition into NamespaceReady.
5. **Walk the blueprints** in `dependsOn` order (`internal/blueprint/graph.go`). For each one, it checks, in order: an invalid selector (`BlueprintInvalid`), a cycle (`DependencyCycle`), a dependency that does not apply (`DependencyNotApplicable`), the value mapping (`ValueMappingFailed`), the target kind, an object of that name that another owner controls (`ChildConflict`), and the parameters against the blueprint's schema (`ParameterInvalid`). It then creates the generated Secrets. It applies the child CR only when NamespaceReady and every dependency's `<Blueprint>ServiceReady` are True, both in this pass and in the stored status. Otherwise the child waits with `DependenciesNotReady`. Last, it evaluates the child's readiness.
6. **Prune** child CRs that this Tenant controls and whose blueprint no longer applies, or now targets another kind (`prune.go`). Their Helm operators uninstall the releases. A child whose target didn't resolve in this pass is kept, so a typo never deletes a release.
7. **Route** the tenant, or give the host up if an older Tenant holds the subdomain.
8. **Write status** with a merge patch under an optimistic lock, only when it changed.

**Value mapping.** Each `valueMapping` key is a dotted path into the child CR's spec. A value that starts with `tenant.`, `plan.` or `features.` is a reference, and keeps its type. Any other value is a literal string. `plan.*` resolves against the plan table in the operator's ConfigMap (`config/tenant/operator-config.yaml`), which the operator reads at startup:

| Plan value | free | subscription |
| --- | --- | --- |
| `plan.replicas` | 1 | 2 |
| `plan.autoscaling` | `enabled: false` | `enabled: true`, min 2, max 10, 70% CPU |
| `plan.pdb` | `enabled: false` | `enabled: true` |
| `plan.postgresInstances` | 1 | 3 |
| `plan.redisReplicas` | 1 | 3 |

Every Nexus service blueprint maps `plan.pdb` to both its PodDisruptionBudget and its preferred pod anti-affinity by hostname, so each subscription service gets both. `features.<x>.enabled` falls back to the blueprint's `defaultEnablement`, and `features.<x>.parameters.<p>` to the parameter's `default` (`internal/blueprint/values.go`).

**Readiness.** A Helm operator sets `Deployed` before the release's pods are ready, and keeps it True when a later change can't render. So a blueprint's service is ready only when all three hold (`internal/readiness/evaluate.go`):

- the child CR's `readiness.condition` is True;
- the child CR has no `Irreconcilable=True`;
- every Deployment and StatefulSet in `status.deployedRelease.manifest` has observed its current generation and has its replicas, ready replicas and updated replicas at the desired count, a StatefulSet also has `currentRevision` equal to `updateRevision`, and every object of a `readinessKinds` kind has `Ready=True`. The code default for `readinessKinds` is empty. The shipped ConfigMap sets it to the CloudNativePG `Cluster`.

The controller finds the workloads from the release manifest, so it names no app object. Only then does `<Blueprint>ServiceReady` turn True, and only then are the dependents created.

**Ingress.** For each applicable blueprint with `spec.ingress` whose child CR exists, the controller applies an HTTPRoute `tenant-<name>/<blueprint>` for the host `<subdomain>.<rootDomain>`, attached to `envoy-gateway-system/tlm-gateway`, listener `https`, with that blueprint's paths sent to its Service. It also applies a BackendTLSPolicy for the Service, which verifies the backend against the `ca.crt` in `<blueprint>-tls` and the hostname `<blueprint>.tenant-<name>.svc.cluster.local`. Two blueprints that declare the same path give `PathConflict`, and the first by name keeps it. IngressReady rolls up every route and policy: `RouteAccepted` when all are accepted, `RoutePending` and `BackendTLSPolicyPending` while the Gateway hasn't processed the current generation, and `RouteNotAccepted` or `BackendTLSPolicyNotAccepted` otherwise (`internal/ingress/status.go`).

We emit one HTTPRoute per blueprint, not one per tenant. Envoy Gateway names upstream clusters by route and rule index. In one shared route, adding a service shifted the clusters of the services after it, and Envoy briefly paired them with the wrong backend TLS context, so the first requests to unrelated paths got 503. With one route per blueprint, enabling a feature on a live tenant doesn't disturb its other services.

**Subdomains.** The webhook rejects a subdomain another Tenant already uses, but two Tenants created at the same moment can both pass it. So the controller also gives the host only to the oldest claimant, by `creationTimestamp` and then by name. Every other claimant removes its routes, keeps its namespace and child CRs, and shows `IngressReady=False` with reason `SubdomainConflict` and an empty `url`. A deleting holder still holds the host. The next claimant takes it over when the holder Tenant is gone, which the Tenant delete event triggers.

**Status roll-up** (`internal/rollup`). The controller writes `status.services[]` (ready and desired replicas per blueprint), `url`, `observedGeneration`, and these conditions: NamespaceReady, one `<Blueprint>ServiceReady` per applicable blueprint, IngressReady and TenantReady. TenantReady is True only when all the others are True. The phase follows this state diagram.

```mermaid
stateDiagram-v2
  [*] --> Pending
  Pending --> Provisioning: NamespaceReady True
  Pending --> Degraded: failure reason
  Provisioning --> Ready: TenantReady True
  Ready --> Provisioning: rollout in progress
  Ready --> Degraded: failure, or not ready with nothing in progress
  Provisioning --> Degraded: failure reason
  Degraded --> Ready: TenantReady True
  Degraded --> Provisioning: new generation in progress
  Pending --> Deleting: deletionTimestamp set
  Provisioning --> Deleting: deletionTimestamp set
  Ready --> Deleting: deletionTimestamp set
  Degraded --> Deleting: deletionTimestamp set
  Deleting --> Deleting: DeletionBlocked after the timeout
  Deleting --> [*]: namespace gone, finalizer removed
```

Degraded means something needs a fix: a condition is False with a failure reason, such as `TargetKindNotServed`, `ParameterInvalid` or `SubdomainConflict`, or a Ready tenant lost readiness at the same generation while nothing is in progress. We read "in progress" from each object's own persisted status, so a restarted operator reaches the same phase. A Deployment is in progress while its `observedGeneration` lags or its `Progressing` reason isn't `NewReplicaSetAvailable`. A StatefulSet is in progress while its `updateRevision` differs from its `currentRevision`. A plan change therefore shows Provisioning while it rolls out, and a crashing pod on a settled release shows Degraded.

### The validating webhooks

`config/tenant/webhook/manifests.yaml` registers two validating webhooks, `vtenant.tlm.quantaspace.com` and `vserviceblueprint.tlm.quantaspace.com`, for CREATE and UPDATE. There is no defaulting webhook. The CRD itself defaults `plan` to `free`. Both use `failurePolicy: Fail` and a 5-second timeout, and both skip objects that are being deleted (`matchConditions`), so a deletion never needs the webhook.

The webhook server listens on 9443 with TLS 1.3. Its serving certificate comes from its own CA, not from `platform-ca` (`config/tenant/webhook/certificates.yaml`): a self-signed Issuer signs `tlm-tenant-operator-ca`, which issues `tlm-tenant-operator-tls`, and cert-manager's cainjector writes that CA into the webhook configuration. The operator reports ready only once the webhook server runs and its cache has synced.

The rules live in `operators/tenant/internal/admission` and call the same `internal/blueprint` functions as the reconciler, so admission and reconciliation can't disagree. Each rule has an ID that labels the denial counter `tlm_webhook_denials_total`.

| ID | Tenant rule |
| --- | --- |
| `T-email` | `spec.admin.email` is a plain `local@domain` address. |
| `T-feature-unknown` | Every `spec.features` key names a registered blueprint. |
| `T-feature-plan`, `T-feature-selector` | An enabled feature is eligible on the Tenant's plan and labels. |
| `T-param-*` | Parameters match the blueprint's schema: declared, not null, of the right type, within `minimum` and `maximum`. |
| `T-dependency` | No applicable blueprint depends on one that won't apply to this Tenant: disabled, optIn and not enabled, not eligible on the plan, or not matching the labels. |
| `T-subdomain-unique` | On create, no other Tenant uses the subdomain, including one being deleted. |
| `T-admin-frozen` | `spec.admin` can't change once `status.adminProvisioned` is true. |

On update, the Tenant webhook ratchets: it denies only violations the old object didn't already have, so a catalog change doesn't freeze the Tenants it broke. The reconciler reports those instead, for example as `ParameterInvalid`.

| ID | ServiceBlueprint rule |
| --- | --- |
| `B-reserved-name`, `B-generated-secret-name` | Repeats the CRD's reserved-name rules, in case the CRD was applied without them. |
| `B-onboarding-setup-path` | `provisionAdmin.setupPath` is one of the blueprint's `Exact` ingress paths. |
| `B-selector` | `tenantSelector` parses. |
| `B-vm-*` | `valueMapping` keys are valid paths that don't collide, and references are well formed and name declared parameters. |
| `B-param-default-needed`, `B-param-default` | A parameter that `valueMapping` reads has a default, and every default fits its type and bounds. |
| `B-path`, `B-path-regex` | Paths follow the Gateway API rules, and regular expressions compile as RE2. |

The blueprint webhook never looks at Tenants, so a catalog change that breaks a Tenant is accepted, and the reconciler reports it. A plan key that no plan defines, or a feature that names no blueprint, gives a warning, not a denial. Other rules live in the CRD schema as CEL, so they hold without the webhook: the 56-character Tenant name, the immutable subdomain, the `spec.admin` freeze, the blueprint name pattern, the reserved names and the reserved `provisionAdmin.fields` keys. The [API reference](api-reference.md#admission-rules) lists them all with their messages.

### The onboarding controller

Once a Tenant is Ready, we create its first admin in the app and send a single-use setup link. TLM names no app service for this. The app declares hooks on its blueprints, and the controller `tenant-onboarding` calls them through one HTTP contract, which [Bring your own app](bring-your-own-app.md#the-onboarding-contract-version-1) specifies.

- **What it watches** (`internal/onboarding/setup.go`): Tenants, on create, delete and updates that change the generation, TenantReady, the resend annotation or an onboarding field, and every ServiceBlueprint, which requeues every Tenant because a hook can appear later.
- **What it writes:** only `adminProvisioned`, `invitationSent`, `invitationSentAt`, `adminActivated`, `inviteResendHandled`, the `AdminProvisioned` condition and the Secret `tlm-admin-invite`, always as field owner `tlm-tenant-onboarding`. It never writes `phase` or TenantReady, so a failing bootstrap leaves the Tenant Ready.
- **How it runs:** up to 4 Tenants at once, with its own backoff from 2 seconds up to 5 minutes. It reads the Tenant and the Secret live, and keeps no onboarding state in memory, so a restart or a new leader changes nothing.

```mermaid
sequenceDiagram
  participant OC as Onboarding controller
  participant GW as Shared Gateway
  participant P as provisionAdmin hook
  participant S as Secret tlm-admin-invite
  participant I as inviteAdmin hook
  participant M as Mailpit
  participant A as adminStatus hook
  OC->>OC: wait for TenantReady True
  OC->>GW: GET setupPath on the tenant host
  GW-->>OC: 200
  OC->>P: POST with Idempotency-Key tlm-admin-UID
  P-->>OC: 201 with setup token
  OC->>S: store token, setup URL and admin snapshot
  OC->>OC: status adminProvisioned true
  OC->>I: POST setup link with Idempotency-Key
  I->>M: send welcome email over SMTP
  I-->>OC: 202
  OC->>OC: status invitationSent true and invitationSentAt
  OC->>S: delete
  loop until active
    OC->>A: GET adminStatus
    A-->>OC: pending or active
  end
  OC->>OC: status adminActivated true
```

The steps run one at a time from persisted state (`internal/onboarding/reconciler.go`, `decide.go`):

1. **Smoke check.** `GET https://<subdomain>.<rootDomain><setupPath>` through the shared Gateway, with no client certificate. Only a 200 passes. It runs on every pass until `adminProvisioned` is true. The controller dials `--gateway-address`, the Envoy proxy Service, and trusts the system roots plus the platform root. With the flag empty, it dials the tenant host itself.
2. **provisionAdmin** creates the admin as a pending account and returns a setup token. The controller stores the token, the setup link `https://<host><setupPath>?token=<token>` and the admin it provisioned in `tlm-admin-invite` before it records `adminProvisioned`.
3. **inviteAdmin** sends the link to the admin stored in the Secret, not to the live `spec.admin`. Once `invitationSent` is recorded, the controller deletes the Secret.
4. **adminStatus** is polled until the app reports `active`. The interval is the time since the last invitation divided by 10, clamped between 30 seconds and 10 minutes, measured from `status.invitationSentAt`.

Without a `provisionAdmin` hook, no hook is called. Without `inviteAdmin`, the setup link stays in the Secret for a person to deliver, and an event names the Secret, never the link. Without `adminStatus`, activation is not observable. Two applicable blueprints that declare the same hook give `OnboardingHookConflict`, and no hook is called.

The welcome email is delivered at least once. If the operator stops after `inviteAdmin` succeeds and before it records `invitationSent`, the retry sends it again with the same idempotency key and the same link, because the token waits in the Secret. We prefer a rare duplicate of one link to a lost invitation. The annotation `tlm.quantaspace.com/resend-invite`, set to a new value, asks for one new token and invitation.

**Identity.** The controller calls `https://<blueprint>.tenant-<name>.svc:<servicePort><path>` over mutual TLS 1.3 with the client certificate `tlm-tenant-operator-client` (`config/tenant/client-certificate.yaml`). It comes from `platform-ca` with `client auth` only and the DNS SAN `tlm-tenant-operator.tlm-system.svc`. No tenant certificate can carry that SAN, because blueprint names have no dots. The controller reloads its key pair on renewal without a restart (`httpclient.go`). Each call has 3 seconds to dial and 10 seconds in total, follows no redirects and reads at most 64 KiB. It exports `tlm_onboarding_steps_total` and `tlm_onboarding_step_duration_seconds`.

### The cleanup finalizer

Deleting a Tenant removes everything TLM created for it, and the Tenant stays visible until its namespace is really gone. The finalizer `tlm.quantaspace.com/cleanup` runs inside the tenant controller (`finalize.go`). Each pass reads persisted state only, so a restarted operator or a new leader resumes at the right step.

1. Read the ExtendedNamespace live. If this Tenant controls it and it isn't deleting yet, delete it with `propagationPolicy: Foreground` and a UID precondition. Because the Namespace's owner reference has `blockOwnerDeletion`, the ExtendedNamespace stays, with the `foregroundDeletion` finalizer, until `tenant-<name>` is gone.
2. The garbage collector deletes `tenant-<name>`, and the namespace controller deletes its contents in one sweep: child CRs, routes, policies and Secrets. Each Helm operator runs its uninstall finalizer, and CloudNativePG runs `cnpg.io/deleteDatabase`. We don't order the children ourselves, because an ordered walk would add a second place for a stuck child to block.
3. Once the ExtendedNamespace is gone, read `tenant-<name>` live through `get` on namespaces, and wait while it is still owned by an ExtendedNamespace of that name.
4. Remove the finalizer with a merge patch under an optimistic lock, observe the deletion duration, and emit `DeletionCompleted`.

While it waits, the Tenant shows `phase: Deleting`, TenantReady False with reason `Deleting` and a message `deleting: waiting for <what>`, and NamespaceReady False with the ExtendedNamespace's `Terminating` message. It requeues every 10 seconds. After `--deletion-blocked-after` (default 10m) the reason becomes `DeletionBlocked`, and it emits one Warning event `DeletionBlocked`. `DeletionStarted`, `DeletionBlocked` and `DeletionCompleted` each fire on a persisted transition only, so a restart repeats none.

We never remove another controller's finalizer, not even after the timeout. Removing an app's finalizer would skip its uninstall step and could hide a leak TLM can't see. A stuck child holds the Tenant in `DeletionBlocked` until a person fixes its operator. To recover:

1. Read the blocking finalizer and kind from the message: `kubectl get tenant <name> -o jsonpath='{.status.conditions[?(@.type=="TenantReady")].message}'`.
2. Fix the controller that owns that finalizer, for example scale its operator back up. The deletion then completes on its own.
3. Only if that controller is gone for good, remove its finalizer from each blocking object, knowing that its cleanup step is skipped: `kubectl -n tenant-<name> patch <kind>/<object> --type=merge -p '{"metadata":{"finalizers":null}}'`.

`kubectl delete tenant <name> --cascade=orphan` adds the `orphan` finalizer. While it is present, we delete nothing. The garbage collector removes our owner reference from the ExtendedNamespace, which is then no longer ours, so the cleanup is done and the Tenant goes. The ExtendedNamespace and `tenant-<name>` stay, and a new Tenant of the same name reports `NamespaceConflict` until someone deletes them.

The deletion metrics are `tlm_tenant_deletion_duration_seconds`, a histogram with no labels and buckets from 5 s to 1 h, observed once per completed cleanup, and `tlm_tenants_deleting{state="in_progress"|"blocked"}`, a gauge computed at scrape time from the stored TenantReady reasons, so it is right after a restart (`metrics.go`). Every replica exports the gauge with the same value, so query it with `max by (state)`, not `sum`. The Grafana dashboard `tlm-deletion` shows both. Once a Tenant is gone, the onboarding controller drops its `tlm_onboarding_steps_total` series.

### Configuration, flags, metrics and RBAC

The ConfigMap `tlm-tenant-operator` (`config/tenant/operator-config.yaml`) holds `rootDomain`, `readinessKinds` and the plan table. The flag `--root-domain` or the environment variable `TLM_ROOT_DOMAIN` overrides `rootDomain` (`internal/config/config.go`). Other flags include `--config-file`, `--gateway-namespace`, `--gateway-name`, `--gateway-listener`, `--client-cert-dir`, `--gateway-address`, `--deletion-blocked-after`, `--webhook-port`, `--webhook-cert-dir`, `--health-probe-bind-address`, `--metrics-bind-address`, `--leader-elect` (default true) and `--leader-election-namespace` (`main.go`). The last one is only for a run outside a cluster. See [Run an operator locally](#run-an-operator-locally).

Metrics serve on 8443 over TLS 1.3, and every scrape is authenticated with a TokenReview and authorized with a SubjectAccessReview. A ServiceMonitor in `config/tenant/monitoring` scrapes them.

The ClusterRole `tlm-tenant-operator` (`config/tenant/rbac/role.yaml`, generated from the `+kubebuilder:rbac` markers) grants:

- `get`, `list`, `watch` and `patch` on `tenants`, `get` and `patch` on `tenants/status`, and `update` on `tenants/finalizers`;
- `get`, `list` and `watch` on `serviceblueprints`;
- `get`, `list`, `watch`, `create`, `patch` and `delete` on `extendednamespaces`, `httproutes` and `backendtlspolicies`;
- `get`, `list` and `watch` on Deployments and StatefulSets, and `get` only on namespaces, so no namespace informer starts;
- events, TokenReviews and SubjectAccessReviews.

The Role `tlm-tenant-operator`, in `tlm-system` only and from the same markers, covers leader election:

- `get`, `list`, `watch`, `create`, `update` and `patch` on Leases;
- `create` and `patch` on core `events`, because controller-runtime still records election events there. The operator's own events go to `events.k8s.io`.

The ExtendedNamespace operator has the same Role under its own name, `tlm-extended-namespace-operator`. Neither Role can delete a Lease. Each one also reaches the other operator's Lease, because limiting it by name would break `list` and `watch`.

The ClusterRole grants nothing on Secrets cluster-wide, because that would reach the root CA key in `platform-pki`. The ClusterRole `tlm-tenant-operator-tenant-secrets` grants `get`, `create`, `patch` and `delete` on Secrets, with no `list` or `watch`, and the ExtendedNamespace operator binds it inside each tenant namespace only. The ExtendedNamespace operator holds `bind` on that one ClusterRole and no Secret permission itself. The ClusterRole `tlm-tenant-operator-readiness` grants read access to CloudNativePG Clusters, for `readinessKinds`. TLM's roles name no app kind. The app grants its own kinds to the ServiceAccount `tlm-tenant-operator`.

## Availability and leader election

Both operators elect a leader. The leader holds a Lease in `tlm-system` and is the only replica that reconciles, so two replicas don't reconcile the same Tenant. The other replicas stand by and take over when the leader stops. Extra replicas add availability, not throughput, because only the leader reconciles.

| Operator | Lease |
| --- | --- |
| tenant | `tenant.tlm.quantaspace.com` |
| ExtendedNamespace | `extended-namespace.tlm.quantaspace.com` |

**What runs where.** A standby is Ready, and a standby of the tenant operator validates writes like the leader does.

| Runs on | Tenant operator | ExtendedNamespace operator |
| --- | --- | --- |
| every replica | the webhook server, the metrics and health servers, the cache and its readiness check, the client certificate watcher | the health server and the cache |
| the leader only | the tenant controller with the cleanup finalizer, and the onboarding controller | the ExtendedNamespace controller |

**See who leads.** The holder is the pod name, then `_` and an ID that is new for each process:

```sh
kubectl -n tlm-system get lease
```

Ready pods don't prove that anyone leads. An operator without its Lease permissions has Ready pods and reconciles nothing. `make platform-check` therefore checks each Lease as well as each Deployment.

**Add replicas.** We ship one replica of each operator. To run more, set `replicas` in `config/tenant/manager.yaml` or `config/extended-namespace/manager.yaml`, and deploy with `hack/deploy-operator.sh tenant` or `hack/deploy-operator.sh extended-namespace`. The manifest is the source of truth. A count set with `kubectl scale` lasts only until the next deploy.

### How a takeover works

| The leader | What happens | Time to a new leader (on our kind cluster) |
| --- | --- | --- |
| stops cleanly: a rollout, a deleted pod or a drained node | It stops its work, releases the Lease and exits. The tenant operator's pod first waits 5 s in its `preStop` hook (see [Rollouts](#rollouts-upgrades-and-rollbacks)). A standby tries for the Lease every 2 to 4.4 s, so it takes over at its next try. | About 7 s for the tenant operator, 1 s for the ExtendedNamespace operator |
| crashes | Nobody releases the Lease. A standby waits until it expires, 25 s after the last renewal the standby saw. | 26 to 28 s |

No reconcile runs between the two leaders. Tenants wait and then continue, because both operators read their state from the cluster and keep none in memory. An onboarding call that the stop cancels is retried with the same idempotency key. The new leader's metric counters start from zero.

A leader that can't renew its Lease for 10 s exits, and its container restarts. A stalled API server can therefore restart an operator.

We set the Lease to 25 s, not controller-runtime's default of 15 s, because a leader that loses the API server needs up to 22 s to exit: up to 2 s until its next renewal, 10 s of retries, and 10 s while it tries to release the Lease. With 15 s, a standby could start while the old leader still ran. A Lease isn't a lock on our writes, so a short overlap is still possible in rare cases, such as an API server that recovers just as the leader gives up. Our writes tolerate it, because server-side apply and the idempotency keys give the same result twice.

On a clean stop, the leader releases the Lease only after its work has ended. The manager waits up to 30 s for that work, longer than the pod's grace period. Work that doesn't stop in time is killed with the Lease still held, so a standby waits for it to expire.

### Rollouts, upgrades and rollbacks

Both Deployments use `RollingUpdate` with `maxSurge: 1` and `maxUnavailable: 0`. A new pod is Ready before an old one stops, so the tenant operator's webhooks stay up, and an image that can't start never replaces a working pod. Leader election keeps the old and the new pod from reconciling together. With three replicas, the Lease may move up to three times in one rollout.

The tenant operator's pods also sleep for 5 s in a `preStop` hook, inside a 15 s grace period. Kubernetes stops a pod while kube-proxy may still send it webhook calls, and the sleep keeps the webhook server up until that ends. The ExtendedNamespace operator serves no webhooks, so it has no such hook.

Versions of TLM from before leader election ignore the Lease, so one of their pods must never run beside an electing pod:

- **Upgrade from such a version** with `hack/deploy-operator.sh`. If the running operator doesn't elect a leader, the script scales it to 0 and waits until its pods are gone before it applies the new manifest. Tenant and ServiceBlueprint writes fail from then until the new tenant operator is Ready. Later upgrades have no such gap. If the script fails or is interrupted before the new version is applied, it puts the old operator's replicas back, and we rerun it. Don't apply the manifests with `kubectl apply`, because that skips this step.
- **Roll back to such a version** with that version's own `hack/deploy-operator.sh`. Its manifest sets the strategy `Recreate`, which stops every old pod first. Don't use `kubectl rollout undo`. It keeps `RollingUpdate`, so it would start a pod that ignores the Lease beside the leader.

### Run an operator locally

`--leader-elect=false` runs an operator outside a cluster without a Lease. Such a process ignores any leader, so first scale the same operator in that cluster to 0 and wait until its pods are gone. Otherwise both write.

For the ExtendedNamespace operator:

```sh
kubectl -n tlm-system scale deploy/tlm-extended-namespace-operator --replicas=0
kubectl -n tlm-system wait --for=delete pod -l app.kubernetes.io/name=tlm-extended-namespace-operator --timeout=60s
go run ./operators/extended-namespace --leader-elect=false
```

The tenant operator also needs its configuration file and a certificate. The cluster's webhooks call the Service in `tlm-system`, never your local process, so creating or changing a Tenant or a ServiceBlueprint fails while the Deployment is at 0. Create the Tenants you need, and wait until they have the cleanup finalizer, before you scale it down.

```sh
kubectl -n tlm-system scale deploy/tlm-tenant-operator --replicas=0
kubectl -n tlm-system wait --for=delete pod -l app.kubernetes.io/name=tlm-tenant-operator --timeout=60s
mkdir -p bin/local
kubectl create -f config/tenant/operator-config.yaml --dry-run=client -o jsonpath='{.data.config\.yaml}' > bin/local/config.yaml
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj /CN=tlm-local \
  -keyout bin/local/tls.key -out bin/local/tls.crt
cp bin/local/tls.crt bin/local/ca.crt
go run ./operators/tenant --leader-elect=false --config-file=bin/local/config.yaml \
  --webhook-cert-dir=bin/local --client-cert-dir=bin/local
```

Onboarding steps fail in such a run, because the hooks don't trust this certificate and their Service names don't resolve outside the cluster. When you finish, stop the local process, and then run `hack/deploy-operator.sh` for that operator, which restores its replicas.

Both operators serve health probes on port 8081. To run both at once, give one of them `--health-probe-bind-address=:8082`.

To run a local process that does take part in the election, keep `--leader-elect` and name the Lease's namespace with `--leader-election-namespace=tlm-system`. A pod needs no such flag, because it uses its own namespace.

### How we test it

`test/leaderelection` runs three processes of each operator's real binary against envtest, with the arguments and RBAC that `config/` ships. It checks that one leads, that standbys serve, and that a standby takes over after a clean stop and after a crash. It also checks that a process with `--leader-elect=false` needs no Lease and no namespace.

The `failover` group of the kind e2e, `hack/tenant-e2e.sh failover`, covers both operators in one run:

- a rollout of the tenant operator at its default replicas, with a dry-run Tenant sent to the webhook throughout, which must never go unanswered;
- three replicas, where all are Ready and only the Lease holder reconciles;
- leaders stopped and crashed while a Tenant provisions, which must still reach Ready with one admin account and one setup link;
- leaders stopped while that Tenant is deleted, which must still complete;
- a crash, where a standby must deny an invalid Tenant before anyone leads;
- a return to the replica counts it found.

A takeover may take at most 15 s after a clean stop and 45 s after a crash. The group fails when one takes longer.

## How the pieces connect

### Ownership and watches

Solid edges are owner references, which also drive garbage collection. Dashed edges are watches that only enqueue. The ExtendedNamespace operator also watches the API server's EndpointSlice, so it can update `allow-egress-kube-apiserver-cnpg` when the addresses change.

```mermaid
flowchart TB
  tenant["Tenant acme"]
  bp["ServiceBlueprints"]
  en["ExtendedNamespace acme"]
  ns["Namespace tenant-acme"]
  pre["ServiceAccounts, Roles, RoleBindings, Certificates, NetworkPolicies, quota, Collector Service"]
  child["Child CRs such as AuthService auth"]
  rel["Helm release objects"]
  route["HTTPRoutes and BackendTLSPolicies"]
  secret["Generated Secrets and tlm-admin-invite"]
  tc["Tenant controller"]
  oc["Onboarding controller"]
  eo["ExtendedNamespace operator"]
  ho["Helm operator"]
  tenant --> en
  tenant --> child
  tenant --> route
  tenant --> secret
  en --> ns
  en --> pre
  child --> rel
  tenant -.-> tc
  bp -.-> tc
  bp -.-> oc
  tenant -.-> oc
  en -.-> tc
  child -.-> tc
  route -.-> tc
  rel -.-> tc
  en -.-> eo
  ns -.-> eo
  pre -.-> eo
  kapi["EndpointSlice default/kubernetes"] -.-> eo
  child -.-> ho
  rel -.-> ho
```

Because every object has a controller owner reference, deleting the ExtendedNamespace removes the namespace, and deleting the namespace removes everything in it. The tenant controller learns about rollout progress from the Deployment and StatefulSet watches, mapped by namespace, and about Helm release status from the child kind watches.

### The request path and isolation

```mermaid
flowchart LR
  client["Client"] --> dns["DNS: acme.ROOT to the cluster"]
  dns --> envoy["Envoy proxy, wildcard certificate, TLS termination"]
  envoy --> route["HTTPRoute tenant-acme/workspace, host acme.ROOT"]
  route --> btp["BackendTLSPolicy: verify the backend against ca.crt in workspace-tls"]
  btp --> svc["Service workspace:8443, mutual TLS with client certificate tlm-gateway"]
  svc --> pod["workspace pod, NetworkPolicy allow-from-envoy-gateway"]
  pod -.-> otel["Collector, traces with query strings stripped"]
  otel -.-> tempo["Tempo"]
  envoy -.-> otel
  prom["Prometheus"] -.-> pod
  other["Pod in tenant-other"] -.->|"denied by default-deny"| pod
```

A request for `https://acme.<root>/channels` reaches the Envoy proxy through the host's port 443, which kind maps to node port 30443. Envoy terminates TLS with the wildcard certificate, matches the host and path against the tenant's HTTPRoutes, and opens a new TLS 1.3 connection to the Service on 8443. It presents `tlm-gateway-client-tls` and verifies the backend against the platform root and its DNS name. The service requires that client certificate. Traffic is encrypted, and both ends are authenticated, all the way to the pod.

Kubelet probes and Prometheus can't present client certificates, so each Nexus service also serves `/healthz`, `/readyz` and `/metrics` on 9090 over plain HTTP, which the NetworkPolicies limit to Prometheus and the namespace itself. A pod in another tenant's namespace has no rule that admits it.

### The certificates

```mermaid
flowchart TB
  boot["Issuer platform-pki-bootstrap, self-signed"] --> root["Certificate platform-root-ca, 10 years"]
  root --> ca["ClusterIssuer platform-ca"]
  ca --> wild["tlm-gateway-wildcard, default root domain"]
  ca --> gwc["tlm-gateway-client, SAN tlm-gateway"]
  ca --> svc["One SERVICE-tls per service per tenant"]
  ca --> opc["tlm-tenant-operator-client, SAN tlm-tenant-operator.tlm-system.svc"]
  acme["ClusterIssuer tlm-acme-cloudflare, optional"] --> wild
  acme -->|"orders from"| le["Let's Encrypt via Cloudflare DNS-01"]
  wboot["Issuer tlm-tenant-operator-selfsigned"] --> wca["tlm-tenant-operator-ca"]
  wca --> wserve["tlm-tenant-operator-tls, webhook and metrics serving"]
```

Leaf certificates last 90 days and renew 30 days before they expire. The webhook CA is separate from `platform-ca`, so the API server's trust in the webhook does not depend on the platform root.

## Security model

- **Identities.** Every service has its own ServiceAccount and its own certificate. Internal callers are identified by an exact DNS SAN on a `platform-ca` certificate with the `clientAuth` usage. The tenant operator's SAN, `tlm-tenant-operator.tlm-system.svc`, and the Gateway's SAN, `tlm-gateway`, can't appear on a tenant certificate, because blueprint names have no dots and the reserved names can't be blueprints.
- **Reserved names.** A blueprint can't be named `default` or `otel-collector`, or start with `tlm-`. A generated Secret can't start with `tlm-` or end in `-tls`. The CRD, the webhook and the ExtendedNamespace operator each enforce this.
- **Mutual TLS on every service port.** Envoy to services, services to each other, and the tenant operator to onboarding hooks. Only health and metrics on 9090 are plain HTTP, and the NetworkPolicies limit them to Prometheus and the namespace.
- **Secrets never in specs or values.** Data-store credentials and generated keys live only in Secrets in the tenant's namespace, and charts mount them by name. No Secret value appears in a Tenant, a blueprint or Helm values.
- **Least privilege.** App ServiceAccounts have empty Roles, and charts set `automountServiceAccountToken: false`. Kubernetes lets a component grant only the permissions it holds. To give a service read access to its own TLS Secret, the ExtendedNamespace operator would need read access to every Secret, the root CA key included. The kubelet mounts Secrets into pods without any ServiceAccount permission, so the services need no such grant. The tenant operator gets Secrets by name in tenant namespaces only, with no `list` or `watch`. Its client does not cache Secrets (`ClientOptions`).
- **Network isolation.** Default deny in every tenant namespace, no path between tenants, no path to `platform-pki`, and no path to the API server except for CloudNativePG's instance pods.
- **Pod Security.** Tenant namespaces and `platform-mail` enforce the `restricted` profile. The TLM operators run as non-root with a read-only root filesystem and all capabilities dropped.
- **Tokens stay out of logs and traces.** Envoy's access log drops query strings, and the Collector strips them from span URLs. Events and conditions name Secrets and blueprints, never an email, a name or a token.
- **The root CA key.** No TLM component reads `platform-root-ca`, and no TLM role grants Secret access cluster-wide. The app's Helm operators can read Secrets cluster-wide, because Helm stores releases as Secrets (see [Limitations](#limitations)).

## Design choices and why

- **Blueprints, not code.** The tenant operator has no knowledge of any service. Dependencies, eligibility, values, readiness, routes, generated Secrets, mail egress and onboarding hooks are all blueprint data. A rule such as "auth can't be disabled" is expressed as `dependsOn`, which the webhook enforces, instead of a `required` field.
- **Feature keys are blueprint names.** `spec.features` is a map keyed by blueprint name, so a new service's flag needs no schema change. Blueprint names are DNS labels whose segments start with a letter, so the PascalCase condition name maps back to exactly one blueprint.
- **Plan values in config.** The plan table is a ConfigMap read at startup, so a plan change needs no rebuild. Parameter bounds apply to every plan, and per-plan bounds wait until a tenant needs them.
- **One host per tenant.** Services share `<subdomain>.<root>`, routed by path, because one `*.<root>` wildcard covers one DNS level. A host per service would need a certificate and a listener per tenant.
- **Ready means rolled out**, and Degraded is read from persisted status, so a restart gives the same phase.
- **One HTTPRoute per blueprint**, because Envoy's cluster indexes shift within one shared route.
- **Two layers for subdomains.** The webhook gives an immediate answer, and the operator, which sees every Tenant that exists, settles races by age.
- **Dependencies are checked at admission.** A Tenant the API admits can converge. Catalog faults, such as a missing dependency or a cycle, stay with the reconciler.
- **The finalizer waits and never forces.** A deletion reports what it waits for and never skips an app's cleanup.
- **One leader, not shared work.** One replica reconciles everything, and the others stand by. Splitting Tenants between replicas would need a rule for which replica owns which Tenant, and we have measured no need for it.
- **No CRD watch.** The app installs its operator, and so its CRD, before its blueprint. A CRD watch would add a cluster-wide watch and RBAC for an install-order mistake that the app's own install avoids.
- **Optional blueprints outside the default catalog.** Nexus keeps `search` in `blueprints/extra/`, which `make install-blueprints` doesn't apply, so registering it is a deliberate act.
- **No cross-tenant communication.** Tenants are fully isolated. Cross-tenant discoverability would need its own design.
- **Coverage floors.** `make cover-check` holds each package to a statement-coverage floor in `hack/coverage-floors.txt`, and we only raise floors.

## Limitations

These are known and accepted today.

**Platform and certificates**

- The root CA isn't rotated, and neither is the webhook CA. cert-manager renews every leaf, but replacing a root needs a trust bundle we haven't built.
- We have run TLM only on one kind node. On that node, slow etcd writes during the install can briefly stall the control plane, and leader-elected components, the TLM operators included, restart once and recover.
- `maxPods: 250` applies only when kind creates the node.
- CoreDNS answers only `localdomain` locally. A host with another search domain would still stall relative names. The CoreDNS probe in `platform-check` can miss its 1-second limit on a busy node.
- Every Helm operator can read Secrets cluster-wide, because Helm stores its release records as Secrets.
- While the Collector is down, the shared Gateway reports `Accepted=False`, because Envoy Gateway validates the tracing backend's endpoints. Traffic and new routes keep working.
- Envoy Gateway sends gateway traces across namespaces only because its telemetry references are permissive. A ReferenceGrant didn't satisfy it, so we recheck tracing on every Envoy Gateway upgrade.
- Precedence across a tenant's HTTPRoutes relies on Envoy Gateway's ordering of regular-expression matches. Another Gateway implementation needs rechecking, and may need a ConfigMap instead of a Secret as the BackendTLSPolicy CA.
- Envoy's stream idle timeout (5 minutes by default) can close a quiet websocket.
- Turning the ACME option off doesn't delete a `tlm-acme-cloudflare` ClusterIssuer that's already applied.
- The full e2e, `hack/tenant-e2e.sh`, trusts `platform-ca`, so it doesn't run under the ACME issuer.
- Let's Encrypt staging certificates aren't trusted by browsers. Production certificates are rate limited, and every issuance of a wildcard is public in Certificate Transparency logs.
- We haven't run the DNS-over-HTTPS fallback for a network that blocks UDP 53 to `1.1.1.1` and `8.8.8.8`.
- On a host without Docker buildx, `hack/deploy-operator.sh` flattens an operator image before it loads it into kind, because the legacy builder's images can't be exported whole.
- When the host sleeps, the wall-clock waits in the `hack/` scripts can fail falsely, though never pass falsely.

**Tenant operator**

- We ship one replica, and its webhooks use `failurePolicy: Fail`. A rollout keeps them up. A crash or a deleted pod can still interrupt them, and Tenant and ServiceBlueprint writes then fail until the replacement pod is Ready. After a crash, reconciling may also wait for the old Lease to expire. [More replicas](#availability-and-leader-election) keep the webhooks up, except for calls that reach a crashed pod before it leaves the Service. The ExtendedNamespace operator has the same wait for the Lease, and no webhooks.
- A blueprint registered before its CRD waits. Its Tenants show `TargetKindNotServed` until a pass runs, which the workqueue backoff can put up to 1000 s away. Change the blueprint once the CRD is there.
- `status.services[]` shows postgres at 0/0 replicas, because CloudNativePG creates its pods itself, not through a Deployment or StatefulSet.
- A Deployment that hangs mid-rollout turns the tenant Degraded only at its progress deadline, 600 s by default.
- A CloudNativePG Cluster that goes not-Ready after a change only to its child CR shows Degraded, not Provisioning, because we know rollout progress only for Deployments and StatefulSets.
- It doesn't prune a generated Secret whose blueprint no longer applies. A deleted generated Secret comes back only at the next 5-minute resync.
- It can read any Secret in a tenant namespace by name.
- `kubectl` prints a webhook denial without naming the webhook, and `kubectl apply` drops explicit nulls before the webhook sees them.

**Onboarding**

- The welcome email is at least once in one crash window: the invite succeeds, and the operator stops before it records `invitationSent`. The repeat carries the same link.
- With Nexus, a Redis restart drops notification's welcome claims, because the tenant's Redis keeps no persistence. A Tenant can't disable `redis` while `notification` is enabled, because notification keeps its claims there.

**Deletion**

- A stuck deletion waits for a person, and holds the subdomain until then.
- Uninstalling TLM while Tenants exist hangs on the finalizer. Delete the Tenants first, or remove `tlm.quantaspace.com/cleanup` by hand once `tenant-<name>` is gone.
- PersistentVolumes go by their StorageClass reclaim policy. A `Retain` class keeps them after the Tenant.
- Mailpit keeps the admin's welcome email, with their name and address, until it evicts the message.
- Tenant events stay in `default` for the API server's event TTL, 1 h by default, because the Tenant is cluster-scoped. Prometheus series and Tempo traces expire with their retention.
- A clean teardown assumes that CloudNativePG's `cnpg.io/deleteDatabase` clears while its Cluster is deleted in the same sweep. It does on kind, but TLM doesn't enforce that order.

**The reference app**

- Nexus has one workspace per Tenant, public channels and no direct messages. Its JWT lasts an hour with no refresh or revocation, and the signing key never rotates, because TLM never overwrites a generated Secret.
- Search has no index of its own. It queries messaging, so it searches messages only.
- Realtime delivery is best effort. A disconnected client misses the frame and reads the history.
- Redis has no automatic failover. The Rust services use a small hand-written RESP2 client that supports only the commands Nexus uses.
- The TLM contract fixtures copy only `nexus/blueprints/*.yaml`, so optional blueprints are covered by the e2e, not by the contract tests.

## Repository layout

```
tlm-platform/
├── api/v1alpha1/               # Tenant, ExtendedNamespace and ServiceBlueprint types
├── operators/
│   ├── tenant/                 # tenant controller, webhooks, onboarding, finalizer
│   └── extended-namespace/     # the ExtendedNamespace operator
├── config/                     # CRDs, RBAC, webhooks and Deployments (kustomize)
├── deploy/
│   ├── kind/                   # kind cluster and the CoreDNS block
│   ├── platform/
│   │   ├── pki/                # cert-manager values, the platform CA, the ACME issuer
│   │   ├── gateway/            # EnvoyProxy, GatewayClass, Gateway and their certificates
│   │   ├── observability/      # Prometheus, Tempo and Collector values, PodMonitors, dashboards
│   │   └── mail/               # Mailpit
│   └── samples/                # example Tenants and ServiceBlueprints
├── docs/
│   ├── architecture.md
│   ├── api-reference.md
│   ├── bring-your-own-app.md
│   ├── tlm-platform/           # the project write-up
│   └── walkthrough/            # the recorded walkthrough, cast and GIF
├── test/leaderelection/        # several replicas of each operator against envtest
└── hack/                       # platform-up, platform-check, deploy-operator, the e2e, the walkthrough
```

The ServiceBlueprint CRD lives in this repository, and the blueprint objects live in the app's repository. The quickstart in the [README](../README.md) installs the platform first and Nexus second.
