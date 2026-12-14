# ADR 0001: Design clarifications before implementation

Status: Accepted

## Context

Before writing any code, we reviewed `docs/architecture.md`, `docs/proposals/tenant-crd-and-controller.md` and the Nexus service docs. We found fields and behaviour that the docs leave undefined or describe inconsistently. We're settling them here so the first milestone starts from a complete design.

## Decisions

1. **We build the app code in Nexus.** Milestones 4 and 5 cover the stub services, Dockerfiles, Helm charts, Helm operators and default ServiceBlueprints. We build them in the `nexus` repository as stubs, and we replace each stub with the real service during the Nexus phase. This keeps `tlm-platform` app-agnostic.

2. **We give ExtendedNamespace three spec fields.** The cluster-scoped `ExtendedNamespace` has:
   - `spec.tenantName`: the Tenant it belongs to. The namespace is `tenant-<tenantName>`.
   - `spec.plan`: `free` or `subscription`. It drives the namespace labels, the ResourceQuota and the LimitRange.
   - `spec.services[]`: the names of the ServiceBlueprints that apply to the tenant. Each one gets a ServiceAccount, RBAC and a Certificate.

   Its status has `conditions[]` with a `Ready` condition, plus `observedGeneration`.

3. **We declare ingress exposure on the ServiceBlueprint.** A blueprint lists the HTTP paths its service serves in an optional `spec.ingress` list. Each entry has `path`, `pathType` and `servicePort`. `pathType` takes the Gateway API path match types `Exact`, `PathPrefix` and `RegularExpression`. The tenant operator builds the tenant's HTTPRoute from these entries, and a blueprint without `spec.ingress` gets no route. Where prefixes overlap, the blueprint uses a `RegularExpression` path. For example, messaging serves `/channels/{id}/messages`, while workspace serves `/channels`.

4. **We don't add a `required` field.** Instead, the validating webhook rejects `features.<name>.enabled: false` whenever another applicable blueprint lists `<name>` in `dependsOn`. This enforces the auth rule from the Nexus auth doc without TLM naming any Nexus service.

5. **We defer per-plan parameter bounds.** A parameter schema supports `type`, `default`, `minimum` and `maximum`, with one value for every plan. The optional per-plan upper bound in the Nexus video doc waits until a tenant needs it.

6. **We load plan values from operator config.** The tenant operator reads a plan table from a ConfigMap at startup, and the `plan.*` sources in `valueMapping` resolve against it. A plan change then needs no rebuild. These are the defaults:

   | Value | free | subscription |
   | --- | --- | --- |
   | `plan.replicas` | 1 | 2 |
   | `plan.autoscaling` | `enabled: false` | `enabled: true`, min 2, max 10, 70% CPU |
   | `plan.pdb` | `enabled: false` | `enabled: true` |
   | `plan.postgresInstances` | 1 | 3 |
   | `plan.redisReplicas` | 1 | 3 |

7. **We run one Postgres cluster per tenant.** The `postgres` blueprint creates one CloudNativePG `Cluster` for each tenant. Auth, workspace and messaging each get their own database and role through CloudNativePG `Database` objects and managed roles. We keep the documented Secret names `pg-auth-app`, `pg-workspace-app` and `pg-messaging-app`. Three clusters per tenant would triple the memory use on a small kind cluster.

8. **We put every Helm operator at `operators/helm/<name>` in Nexus.** That includes redis, so all seven operators follow one layout.

9. **We install observability as part of platform readiness.** We install kube-prometheus-stack, the OpenTelemetry Collector, Tempo and Grafana alongside the shared PKI in milestone 2. Each service brings its own ServiceMonitor and dashboard in the Nexus phase. Alerting is out of scope.

10. **We cap Tenant names at 56 characters.** The tenant namespace is `tenant-<name>`, and a namespace name is a DNS label of at most 63 characters. The `tenant-` prefix takes 7 of them, which leaves 56 for the Tenant name. The validating webhook in milestone 7 rejects longer names. The ExtendedNamespace schema already caps `spec.tenantName` at 56.

11. **We license both repositories under Apache 2.0.** `LICENSE` holds the full Apache-2.0 text, and `NOTICE` holds a short notice. The copyright holder is "The TLM Authors" in tlm-platform and "The Nexus Authors" in nexus, with no personal names. Go files carry the standard Apache-2.0 header through `hack/boilerplate.go.txt`, and hand-written `.go` files and shell scripts carry it too, after the shebang in scripts. Each README has a License section that points to `LICENSE`.

12. **We report readiness per blueprint, plus one overall `TenantReady` condition.** For every applicable blueprint, the tenant operator sets a condition named `<Blueprint>ServiceReady`. We convert the blueprint name to PascalCase by splitting on `-` and `.`, so `auth` gives `AuthServiceReady`, `video-calls` gives `VideoCallsServiceReady` and `realtime-gateway` gives `RealtimeGatewayServiceReady`. `TenantReady` is True only when NamespaceReady, every `<Blueprint>ServiceReady` and IngressReady are all True, and `status.phase` is Ready exactly when `TenantReady` is True. The fixed condition types are NamespaceReady, IngressReady, TenantReady and AdminProvisioned. We remove `AuthReady` and `ServicesReady`: one condition per blueprint says which service is holding a tenant back, and TLM no longer names auth. The admin bootstrap in milestone 8 waits for `TenantReady`. The api package provides `ServiceReadyConditionType(blueprintName string) string`, with unit tests, because it defines the API's condition names.

13. **We fix the `valueMapping` syntax.** Keys are dotted paths into the child CR's spec. A value that starts with `tenant.`, `plan.` or `features.` is a reference, and any other value is a literal string, for example `auth.existingSecret: redis-auth`. `features.<x>.enabled` resolves to the tenant's own setting if it has one, and otherwise to the blueprint's `defaultEnablement`. A platform feature such as crossTenantCommunication resolves to false when unset. `features.<x>.parameters.<p>` falls back to the blueprint's parameter `default`. References keep their type, so `plan.autoscaling` is an object and `plan.replicas` is a number. The field stays `map[string]string`, so the API doesn't change.

14. **We use Envoy Gateway and the Gateway API instead of ingress-nginx.** The platform installs Envoy Gateway v1.10.1 from the Helm chart `oci://docker.io/envoyproxy/gateway-helm`, plus one shared `GatewayClass` and one shared `Gateway` that every tenant's HTTPRoute attaches to. The tenant operator in milestone 6 creates a Gateway API `HTTPRoute` for `<subdomain>.<rootDomain>`, not an `Ingress`. The ServiceBlueprint keeps the field name `spec.ingress`, meaning incoming traffic, and its `pathType` enum becomes `Exact`, `PathPrefix` and `RegularExpression`. The Tenant condition keeps the name `IngressReady`. The shared Gateway accepts HTTPRoutes only from namespaces labelled `tlm.quantaspace.com/tenant`, which the extended namespace operator sets on every tenant namespace, so no other namespace can attach routes to it. The NetworkPolicy rule that allowed traffic from ingress-nginx now allows it from the Envoy Gateway proxy pods in `envoy-gateway-system`. WebSocket handling for the realtime gateway moves from nginx annotations to Envoy Gateway route timeouts or policies, and we settle the exact mechanism when we build the realtime gateway. The HTTPS listener, with a wildcard certificate from `platform-ca`, arrives in milestone 2 once cert-manager exists, so the milestone 1 Gateway listens on HTTP only. `platform-up` installs Envoy Gateway, the GatewayClass and the Gateway. `platform-check` checks that the envoy-gateway Deployment is Available, the GatewayClass is Accepted and the Gateway is Programmed, then sends a real HTTP request to `http://check.127.0.0.1.nip.io/` from the host and expects Envoy's 404. `platform-down` doesn't change.

15. **We make feature keys equal blueprint names, which are lowercase.** Kubernetes rejects `metadata.name: videoCalls`, because object names must be lowercase RFC 1123 subdomains, and we confirmed this on kind. The video blueprint and its Tenant feature key both become `video-calls`. Platform feature keys such as `crossTenantCommunication` aren't object names, so they keep their spelling.

16. **Each service trusts the `ca.crt` in its own certificate Secret.** cert-manager writes `tls.crt`, `tls.key` and `ca.crt` into every certificate Secret it issues, and `platform-ca` signs every certificate directly with the root CA, so `ca.crt` is the root CA certificate. A service mounts its one Secret and has everything mutual TLS needs. We add no trust-manager and copy no CA into tenant namespaces. This holds while one root signs everything; decision 17 records what that costs.

17. **We don't rotate the root CA.** cert-manager renews every service certificate before it expires, but the 10-year root CA in `platform-root-ca` has no rotation process. Replacing it safely needs a trust bundle with both roots and a staged reissue, which a demo cluster that lives for days doesn't need. We record it as a known limitation. If TLM targets long-lived clusters, we add a trust bundle and revisit decision 16 at the same time.

18. **We don't connect tenant namespaces to the shared PKI over the network.** cert-manager is a controller: it reads `Certificate` objects through the Kubernetes API and writes Secrets, and no service ever connects to it. A tenant namespace therefore gets no `ExternalName` Service for the PKI and no egress rule to `platform-pki`. Opening that path would let every tenant reach the namespace that holds the root CA key, for traffic no one sends. The `ExternalName` Service and egress rule for the OpenTelemetry Collector stay, because services send it traces.

19. **We validate ExtendedNamespace service names and pin its tenant.** Each `spec.services` entry becomes a ServiceAccount, Role, RoleBinding and Certificate name, so the schema requires a lowercase DNS label of at most 63 characters. `spec.tenantName` decides which namespace the operator manages, so a CEL rule makes it immutable; repointing it would orphan one namespace and adopt another.

20. **Per-service Roles grant nothing, and charts mount Secrets through the pod spec.** Granting a service account read access to even its own TLS Secret would require the extended namespace operator to read every Secret in the cluster, including the root CA key in `platform-pki`, because Kubernetes only lets you grant permissions you hold. The grant would also be unused: the kubelet mounts Secrets into pods without any service-account permission, and the tenant NetworkPolicies block egress to the API server. So each service keeps its own ServiceAccount and an empty Role and RoleBinding, which a later service that needs API access can extend through its blueprint, and charts set `automountServiceAccountToken: false`.

21. **We size tenant quotas for a small kind cluster.** The docs ask for a ResourceQuota and LimitRange sized by plan but give no numbers, so we start small and revisit once the milestone 4 stub services report real usage. The values live in one Go table in the extended namespace operator:

    | Value | free | subscription |
    | --- | --- | --- |
    | quota `requests.cpu` / `requests.memory` | 1 / 1536Mi | 2 / 4Gi |
    | quota `limits.cpu` / `limits.memory` | 3 / 3Gi | 6 / 8Gi |
    | quota `pods` | 16 | 30 |
    | quota `persistentvolumeclaims` / `requests.storage` | 1 / 2560Mi | 3 / 10Gi |
    | quota `services.loadbalancers` / `services.nodeports` | 0 / 0 | 0 / 0 |
    | LimitRange `defaultRequest` cpu / memory | 25m / 32Mi | 50m / 64Mi |
    | LimitRange `default` cpu / memory | 250m / 128Mi | 500m / 256Mi |
    | LimitRange `max` cpu / memory | 500m / 512Mi | 1 / 1Gi |

22. **Tenants can't reach each other in milestone 3.** The default-deny NetworkPolicies block traffic between tenant namespaces, which also blocks crossTenantCommunication. The extended namespace operator doesn't know a tenant's features, so the tenant operator, which does, opens a path for eligible tenants in milestone 6. Both operators run in the `tlm-system` namespace.

23. **Each tenant gets one host, and real deployments get public certificates.** A tenant lives at `<subdomain>.<rootDomain>`, and its services share that host, routed by path. We keep this over a host per service (`app.<tenant>.<rootDomain>`, `auth.<tenant>.<rootDomain>`) because a wildcard certificate covers one DNS level: one `*.<rootDomain>` certificate on the shared Gateway serves every tenant, while a host per service would need a certificate and a Gateway listener for every tenant. The repository's default root domain stays `127.0.0.1.nip.io`, and a deployment sets its own, for example `tlm.example.com` with a wildcard DNS record pointing at the cluster. `platform-ca` stays private and signs only the internal mutual-TLS certificates. For a real domain, milestone 6 adds a second ClusterIssuer for a public ACME CA such as Let's Encrypt, using the DNS-01 challenge, because a local cluster can't answer HTTP-01 and only DNS-01 issues wildcards. The DNS provider's API credentials live only in a Kubernetes Secret that the person installing the platform creates.

24. **Services serve mutual TLS from their first stub.** Each Nexus service listens on two ports. Port 8443 serves its API over TLS 1.3 and requires a client certificate that chains to the `ca.crt` in the service's own `<blueprint>-tls` Secret (decision 16). Port 9090 serves only `/healthz`, `/readyz` and `/metrics` over plain HTTP, because kubelet probes and Prometheus scrapes can't present client certificates, and the tenant NetworkPolicies already limit who reaches it. We do this in the milestone 4 stubs rather than later, so the routes and calls built in milestones 6 and 8 target the real port and protocol from the start.

25. **A free tenant may run 16 pods.** Decision 21 set 10, but six services plus Postgres and Redis already take 8, which leaves no room for a rolling update. The CPU and memory caps don't change, so a free tenant still can't use more resources.

26. **Auth reads its signing key from the Secret `auth-jwt`.** The auth doc says the key comes from a Secret the operator generates for each tenant, without naming either. The Secret is `auth-jwt`, with the key `JWT_SECRET`, and the tenant operator generates it in milestone 8 alongside the admin bootstrap. Until then the auth chart mounts it as optional. No key value ever appears in a chart, values file or the repository.

27. **Postgres gets its own Helm operator.** A blueprint creates one object, but each tenant needs a CloudNativePG `Cluster` plus a database, a role and a credentials Secret for each of auth, workspace and messaging (decision 7). An eighth Helm operator in the nexus repo, at `operators/helm/postgres`, reconciles a `PostgresInstance` (`nexus.quantaspace.com/v1alpha1`) through the `charts/postgres` chart. The chart renders the `Cluster`, one CloudNativePG `Database` and role per application, and the Secrets `pg-auth-app`, `pg-workspace-app` and `pg-messaging-app`, each holding the host, port, database, username and password. The `postgres` blueprint targets `PostgresInstance` instead of the raw `Cluster`, and its readiness is the operator's `Deployed` condition. The CloudNativePG operator itself is still installed once per cluster in platform readiness.

28. **CloudNativePG may manage its pods through the tenant NetworkPolicies.** The default-deny policies from milestone 3 would stop CloudNativePG from managing a tenant's Postgres pods, so Postgres would never become Ready. The extended namespace operator adds two narrow rules to every tenant namespace: ingress to pods labelled `cnpg.io/cluster` from the CloudNativePG operator in `cnpg-system` on TCP 8000 and 5432, and egress from those same pods to the Kubernetes API server. CloudNativePG is platform infrastructure, like the Collector, so this keeps TLM app-agnostic. Nexus service pods still have no path to the API server, which is what decision 20 relies on.

29. **The CPU limits quota is 3 on free and 6 on subscription.** Postgres and Redis pushed a tenant's combined CPU limits past decision 21's values. Only `limits.cpu` changes; CPU and memory requests, which decide guaranteed capacity, stay the same.

30. **Nexus service pods are sized from measured use.** In milestone 4 the Go and Rust stubs peaked at 2 to 9 MiB and under 1m of CPU, and the Python stubs at about 50 MiB and 4 to 6m. Go and Rust charts request 10m and 16Mi with limits of 100m and 64Mi. Python charts request 10m and 64Mi with limits of 150m and 160Mi. We revisit these as each real service replaces its stub.

31. **Redis runs one primary and asynchronous replicas, without failover.** `plan.redisReplicas` sets the total number of Redis pods. The first is the primary, and the Service sends every client to it; the others replicate from it asynchronously. Nothing promotes a replica if the primary fails, so this isn't highly available, and we document it that way. Sentinel or a Redis operator can replace it when a tenant needs failover.

32. **Every subscription service gets a PodDisruptionBudget and preferred pod anti-affinity.** The Plans section promises both on subscription, while only the auth doc and chart had a PDB. Every service chart gains an optional `podDisruptionBudget` and an optional `podAntiAffinity` (preferred, by hostname), and every service blueprint maps both from `plan.pdb`, which is enabled only on subscription.

33. **Only browser and public-API endpoints get a route.** Each route targets port 8443 (decision 24). The routed endpoints are: auth `/login` and `/setup`; workspace `/channels`, `/channels/{id}/members` and `/members`; messaging `/messages` and `/channels/{id}/messages`; realtime-gateway `/ws`; and video `/rooms` and everything under it. The two paths under `/channels` that end in `/members` or `/messages` use `RegularExpression`, and `/channels` itself is `Exact`, so workspace and messaging never compete (decision 3). Internal endpoints get no route: auth `POST /users` and `GET /validate`, realtime-gateway `POST /publish`, and all of notification. They stay reachable only inside the tenant namespace, over mutual TLS.

34. **We define a ready service by its release, not only by its CR.** The Helm operators' `Deployed` condition turns True before the release's pods are Ready, and it stays True when a later chart change can't render. So the tenant operator treats a blueprint's service as ready only when all three of these hold:
    - The child CR's readiness condition, as named in the blueprint's `readiness.condition`, is True.
    - Every workload the release created has rolled out. A Deployment or StatefulSet has its ready and updated replicas at the desired count for its current generation. Any other object that carries a `Ready` condition, such as a CloudNativePG `Cluster`, has it True.
    - The child CR has no `Irreconcilable=True` condition.

    Only then is that blueprint's `<Blueprint>ServiceReady` condition True, and only then may blueprints that list it in `dependsOn` be created. This definition stays app-agnostic. How the tenant operator finds a release's workloads without naming any app is a design choice for milestone 6, recorded in the Team Lead's design brief.

35. **Envoy authenticates to tenant services with mutual TLS.** Services require a client certificate on 8443 (decision 24), so the shared Gateway can't reach them with plain TLS. The shared Gateway's Envoy proxy presents a client certificate issued by `platform-ca`. Every tenant Service that a route targets gets a Gateway API `BackendTLSPolicy`, so Envoy verifies the backend's certificate against the platform root CA and the Service's DNS name. Each BackendTLSPolicy takes its CA from the service's own cert-manager Secret, `<blueprint>-tls`, whose `ca.crt` is the platform root (decision 16), so we create no CA ConfigMap and copy no CA into tenant namespaces. A Secret reference is an implementation-specific extension in the Gateway API, which Envoy Gateway v1.10.1 supports; we confirmed on kind that it resolves, that traffic flows over mutual TLS, and that an unrelated CA or a wrong hostname gives 503. Another Gateway implementation may need a ConfigMap instead. Services keep requiring client certificates on 8443; we don't add a plain port for the Gateway. Traffic is encrypted and both ends are authenticated from the Gateway to the pod.

36. **We take crossTenantCommunication out of scope.** We remove it everywhere: the TLM docs and samples, and the Nexus blueprints, charts, service config, service docs and golden tests. Tenants stay fully isolated, with no network path between tenant namespaces, and the tenant operator opens none. TLM therefore defines no platform features today, and every `features` key is a blueprint name. We want something like cross-tenant discoverability instead, and that needs its own design, so we park it as a future topic. This supersedes the crossTenantCommunication parts of decisions 13 and 15, and the part of decision 22 that has the tenant operator open a path between tenants in milestone 6. The milestone 3 isolation in decision 22 stays.

37. **A real domain gets its public certificate through Cloudflare DNS-01.** This builds on decision 23. We add an optional cert-manager ACME `ClusterIssuer` that uses Cloudflare's DNS-01 solver, and a deployment on a real domain issues the shared Gateway's `*.<rootDomain>` certificate from it. The person operating the cluster creates the Secret that holds the Cloudflare API token; the issuer only references it by name. Nothing in either repository holds a token, a real domain or an email address. The repository default stays `*.127.0.0.1.nip.io` with a wildcard from `platform-ca`, and `platform-ca` keeps issuing every internal mutual-TLS certificate.

38. **Milestone 6 gives the Tenant no finalizer.** Deletion relies on owner references: the Tenant owns its ExtendedNamespace, so deleting the Tenant garbage-collects the ExtendedNamespace, which removes the tenant namespace and the child CRs in it. We add finalizer cleanup in milestone 9 and the admin bootstrap in milestone 8, so milestone 6 doesn't set `AdminProvisioned`. Keeping each milestone to one concern keeps the reconciler small enough to test every path.

39. **We emit one HTTPRoute per routed blueprint, not one per tenant.** Each blueprint with `spec.ingress` gets its own HTTPRoute, `tenant-<t>/<blueprint>`, with the tenant's one hostname and the same Gateway listener. Envoy Gateway names upstream clusters by rule index. In one shared route, adding or removing one service's rules shifts the clusters of the services after it, and Envoy briefly paired those clusters with the wrong backend validation context. On kind, the first requests to `/setup`, `/members` and `/messages` got 503, with `envoy_cluster_ssl_fail_verify_san` counted on exactly the shifted clusters. With a route per blueprint, a service's cluster names don't depend on any other service, so enabling a feature on a live tenant doesn't disrupt its other services. Matching across routes follows Gateway API precedence: Exact, then RegularExpression, then the longest PathPrefix. The decision 33 table has no overlap that depends on the order between routes. `IngressReady` rolls up all of the tenant's routes and BackendTLSPolicies. This still keeps one host per tenant (decision 23).

40. **A Ready tenant turns Degraded only when something stopped working without being in progress.** When `TenantReady` is False, `status.phase` is Degraded only if some not-ready input isn't in progress, and otherwise it's Provisioning. We read "in progress" from each object's own persisted status, so a restart of the tenant operator gives the same phase:
    - A Deployment whose `status.observedGeneration` is below its `metadata.generation`, or whose `Progressing` condition has a reason other than `NewReplicaSetAvailable`.
    - A StatefulSet whose `status.observedGeneration` is below its `metadata.generation`, or whose `updateRevision` differs from its `currentRevision`.
    - A child CR that isn't created yet, or that has no release yet.
    - An HTTPRoute or BackendTLSPolicy whose status was written for an older generation.

    A plan change or a newly enabled feature therefore shows Provisioning while it rolls out, and a crashed pod on a settled release shows Degraded. The tenant operator knows rollout progress only for Deployments and StatefulSets, so another release object with a `Ready` condition that goes not-Ready counts as Degraded.

41. **ServiceBlueprint names are DNS labels whose segments start with a letter.** A blueprint name matches `^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$` and has at most 63 characters: lowercase letters, digits and single hyphens, no dots, and every `-`-separated segment starts with a letter. So `video-calls`, `s3-proxy` and `realtime-gateway` are valid, and `video.calls`, `video--calls`, `-video`, `video-` and `video-2` are not. The API server enforces this itself, through validation on `metadata.name` in the ServiceBlueprint CRD, so it holds even when no webhook runs; the Team Lead's milestone 7 brief picks the exact mechanism. We need it because decision 12 splits condition names on `-` and `.` and drops empty segments, so `video-calls`, `video.calls` and `video--calls` would all report `VideoCallsServiceReady`, and a digit can't be capitalised, so `video-2` and `video2` would both report `Video2ServiceReady`. A dotted blueprint could never be deployed anyway, because ExtendedNamespace service names must already be DNS labels (decision 19). With the pattern, the mapping can't collide: each segment starts with a letter, which the conversion capitalises, and every other character in a segment stays a lowercase letter or a digit, so each capital in the condition type marks exactly one segment start. Lowercasing the condition type's prefix and putting `-` before every capital but the first gives the name back, so two different names never produce the same condition type. This settles the condition-name question we left open in milestone 1.

42. **Subdomain uniqueness: the webhook rejects, and the oldest Tenant wins.** The Tenant validating webhook rejects a Tenant whose subdomain another Tenant already uses. The webhook can't close every gap: two Tenants created at the same moment can both pass it, because each check runs before the other Tenant is stored, and a Tenant created while the webhook wasn't running never met it. So the tenant operator also gives `<subdomain>.<rootDomain>` only to the oldest Tenant that claims it, ordered by `creationTimestamp` and then by name. Every other claimant gets no HTTPRoute for that host and shows `IngressReady=False` with reason `SubdomainConflict`. It stays that way until the Tenant that holds the host is deleted, or until the claimant is deleted and created again with a free subdomain. The subdomain stays immutable, so a conflicted Tenant can't take another subdomain in place. We keep both layers because the webhook gives the person applying a Tenant an immediate answer, while only the operator sees every Tenant that actually exists.

43. **A Tenant can't enable a blueprint whose dependency won't apply, and a parameter a catalog change makes invalid stops that service.** The validating webhook goes beyond decision 4. It also denies a Tenant on which an applicable blueprint depends on a blueprint that won't apply to it: one that is optIn and not enabled, one that isn't eligible on the Tenant's plan, or one whose `tenantSelector` doesn't match the Tenant's labels. Each of these would leave an admitted Tenant permanently not Ready, because the dependent waits for a dependency that never comes, so we tell the person applying the Tenant at once. Catalog faults, such as a dependency that isn't registered or a cycle, stay with the reconciler, which reports them. A blueprint change can still make a stored Tenant's parameter invalid, for example a lower `maximum`, because the webhook doesn't block blueprint changes. When that happens, the tenant operator doesn't pass the value through: it sets that blueprint's `<Blueprint>ServiceReady` to False with reason `ParameterInvalid` and leaves its child CR as it was, until the Tenant or the blueprint is fixed. This keeps "a Tenant the API admits can converge" true.

## Consequences

- The ServiceBlueprint CRD gains `spec.ingress`, plus `spec.parameters`, the parameter schema the video blueprint already uses.
- The tenant operator needs a ConfigMap for plans.
- The tenant operator resolves blueprints before it creates the ExtendedNamespace, because it passes their names in `spec.services[]`.
- `AuthReady` and `ServicesReady` are gone. Tenant status carries one `<Blueprint>ServiceReady` condition per applicable blueprint, and `TenantReady` drives `status.phase`.
- The api package gains `ServiceReadyConditionType`, with unit tests.
- The ServiceBlueprint `pathType` enum is `Exact`, `PathPrefix` and `RegularExpression`.
- The tenant operator creates HTTPRoutes on the shared Gateway instead of Ingresses, and its RBAC covers `httproutes` in `gateway.networking.k8s.io`.
- Platform readiness installs Envoy Gateway, the shared GatewayClass and the shared Gateway, and `platform-check` verifies them with a real request.
- The video blueprint and feature key are `video-calls`.
- Both repositories carry `LICENSE`, `NOTICE` and Apache-2.0 file headers.
- Service charts mount one certificate Secret per service, and use its `ca.crt` to verify peers.
- The extended namespace operator creates no PKI `ExternalName` Service and no egress rule to `platform-pki`.
- The ExtendedNamespace CRD gains a DNS-label rule on `spec.services` items and an immutability rule on `spec.tenantName`.
- Milestone 4 charts use the ServiceAccount named after their blueprint, set `automountServiceAccountToken: false`, mount `<blueprint>-tls`, and fit the plan's LimitRange.
- Milestone 6 adds an optional public ACME ClusterIssuer (DNS-01) and issues the shared Gateway's `*.<rootDomain>` certificate from it when a real root domain is configured; `platform-ca` keeps issuing it for `127.0.0.1.nip.io`.
- Every Nexus chart exposes port 8443 (mTLS API) and port 9090 (health and metrics); probes and the ServiceMonitor use 9090.
- The extended namespace operator's plan table allows 16 pods on the free plan.
- The tenant operator generates `auth-jwt` in milestone 8.
- The postgres blueprint targets `PostgresInstance` in `nexus.quantaspace.com`, reconciled by an eighth Helm operator.
- The extended namespace operator adds the two CloudNativePG NetworkPolicy rules to every tenant namespace, and its plan table sets `limits.cpu` to 3 and 6.
- Every Nexus chart gains an optional PDB and preferred pod anti-affinity, and smaller default resources.
- A `<Blueprint>ServiceReady` condition is True only when the child CR's readiness condition is True, every workload of the release has rolled out, and the CR isn't Irreconcilable.
- The shared Envoy proxy holds a client certificate from `platform-ca`, and every routed tenant Service has a `BackendTLSPolicy` that takes its CA from the service's `<blueprint>-tls` Secret.
- crossTenantCommunication is gone from both repositories, and the tenant operator opens no network path between tenants. Cross-tenant discoverability is parked.
- The optional public issuer is a Cloudflare DNS-01 ACME `ClusterIssuer`, whose token Secret the cluster operator creates.
- The Tenant has no finalizer until milestone 9, and `AdminProvisioned` isn't set until milestone 8.
- Each routed blueprint gets its own HTTPRoute in the tenant namespace, named after the blueprint, and `IngressReady` covers all of them.
- `status.phase` tells Provisioning from Degraded by reading rollout progress from the objects' persisted status.
- The ServiceBlueprint CRD validates `metadata.name` against `^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$`, at most 63 characters, without relying on a webhook.
- The Tenant validating webhook denies enabling a blueprint whose dependency won't apply, and the tenant operator reports a parameter made invalid by a catalog change as `ParameterInvalid` on that service's condition.
- The Tenant validating webhook rejects a subdomain another Tenant uses, and the tenant operator routes a contested host only to its oldest claimant; the others show `IngressReady=False` with reason `SubdomainConflict`.
