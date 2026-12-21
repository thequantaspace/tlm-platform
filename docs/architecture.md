# TLM: overview

This document describes the design of TLM (Tenant Lifecycle Management), a multi-tenant provisioning platform for a Slack-like chat product. The platform is built from Kubernetes operators. A tenant is declared as a single custom resource, and the platform reconciles it into an isolated namespace that runs the full set of application services, reachable at the tenant's own subdomain. The design follows the Tenant Lifecycle Management (TLM) pattern used in production multi-tenant SaaS platforms. Status: draft.

## Goal

When a customer company signs up, an admin applies one `Tenant` custom resource. The operator then:

1. Creates a dedicated namespace for the tenant.
2. Creates the auth service CR first and waits until its status reports Ready.
3. Creates the remaining service CRs in dependency order. The ServiceBlueprint catalog, the plan and the tenant's features decide which ones apply and with what Helm values.
4. Exposes the tenant at `<subdomain>.<root-domain>`, for example `acme.example.com`, through HTTPRoutes on the shared Gateway, one per service that serves HTTP paths.
5. Creates the workspace admin and sends a welcome invite with a single-use link where the admin sets their own password.
6. Reports progress and the tenant URL in `status`.
7. Cleans up everything when the Tenant is deleted, using a finalizer.

## Architecture

The system has two layers of operators. The tenant operator is a Go operator built with Kubebuilder, in the style of TLM. It never creates Deployments itself.

- **Tenant operator**: reconciles each `Tenant` CR into one CR per service, with the tenant-specific Helm values filled in, such as replicas, autoscaling, feature flags and the tenant URL. It watches those CRs and rolls their status up into the Tenant's status.
- **Service operators (one per service kind)**: each service is packaged as a Helm chart with defaults in `values.yaml`. Each one has its own Helm-based operator, scaffolded with `operator-sdk init --plugins helm`, and its own CRD, such as `AuthService`. The CR's `spec` is merged over the chart defaults. The operator installs or upgrades the release, keeps it in the desired state, and reports the release status on the CR.

The flow is Tenant CR, then the tenant operator, then the service CRs, then the Helm operators, then the Helm releases. Status flows back the other way.

Service CRDs use the API group `nexus.quantaspace.com/v1alpha1`. The service kinds are `AuthService`, `WorkspaceService`, `MessagingService`, `RealtimeGateway`, `NotificationService` and `VideoService`, plus the optional `SearchService` (milestone 10), and the data stores add `PostgresInstance` and `RedisInstance`. Charts live under `/charts/<name>`, and the Helm operators live under `/operators/helm/<name>`.

```mermaid
flowchart TB
  subgraph cluster["Cluster scope"]
    catalog["ServiceBlueprint catalog"]
    tenant["Tenant CR"]
    top["Tenant operator (Kubebuilder, Go)"]
    ens["Extended namespace operator"]
    helm["Helm operators (one per service kind)"]
  end
  subgraph ns["Namespace tenant-name"]
    crs["Service CRs (one per applicable blueprint)"]
    rel["Helm releases: Deployments, Services, HPAs, PDBs"]
    pre["Prerequisites: service accounts, network policies, connections"]
  end
  top -- reads --> catalog
  top -- watches --> tenant
  top -- creates --> ens
  top -- creates --> crs
  crs -. status .-> top
  ens -- creates --> pre
  helm -- watches --> crs
  helm -- installs, upgrades --> rel
```

The tenant operator watches the cluster-scoped Tenant CR. It asks the extended namespace operator for the tenant namespace and its prerequisites, then creates the service CRs in that namespace. The Helm operators turn those CRs into releases, and the status flows back up to the Tenant.

## Extended namespace operator

Every tenant runs in its own namespace, `tenant-<name>`. Kubernetes already has a built-in `Namespace` kind, so this operator owns a separate kind called `ExtendedNamespace`. It's cluster-scoped and lives in the API group `tlm.quantaspace.com/v1alpha1`.

- The tenant operator creates one `ExtendedNamespace` CR per Tenant, owned by that Tenant.
- The extended namespace operator creates the namespace, plus every prerequisite the services need in it: service accounts, network policies and service connections.
- It reports Ready in its status. The tenant operator creates the service CRs only after that.
- When the CR is deleted, the namespace and everything in it are deleted too. The tenant operator deletes it with foreground propagation, so it stays, with the `foregroundDeletion` finalizer, until `tenant-<name>` is gone. The operator adds no finalizer of its own. While the CR is deleting, it applies and prunes nothing, and reports `Ready=False` with reason `Terminating`. The message says what the namespace still waits for: the messages of its True `NamespaceFinalizersRemaining`, `NamespaceContentRemaining` and deletion-failure conditions, in that order so the cap never cuts the blocking finalizer's name, for example `Some content in the namespace has finalizers remaining: helm.sdk.operatorframework.io/uninstall-release in 1 resource instances`, capped at 1024 characters. Once the namespace is gone, it says `namespace tenant-<name> is gone`; for a namespace it doesn't control, `namespace tenant-<name> is not controlled by this ExtendedNamespace`.

### Prerequisites per tenant namespace

| Resource | What it does |
| --- | --- |
| Namespace | `tenant-<name>`, labelled `tlm.quantaspace.com/tenant: <name>` and `tlm.quantaspace.com/plan: <plan>`. Pod Security Admission is set to `restricted`. The shared Gateway accepts HTTPRoutes only from namespaces that carry the tenant label. |
| ServiceAccounts | One per service, so each service runs with its own identity. |
| RBAC | A minimal Role and RoleBinding for each service account. |
| NetworkPolicies | Deny all by default. Then allow traffic within the namespace, from the Envoy Gateway proxy pods in `envoy-gateway-system` and from Prometheus, and egress to the OpenTelemetry Collector and cluster DNS. The pods that send mail may also reach the SMTP port of the shared Mailpit in `platform-mail`, and nothing else in that namespace (ADR 0001 decision 44). When a blueprint declares onboarding hooks, `allow-from-tenant-operator` admits the tenant operator's pods from `tlm-system`, only to those blueprints' pods and only on the hook ports (ADR 0001 decision 45). Services request certificates through the Kubernetes API, so no rule opens a path to `platform-pki`. |
| Certificates | One cert-manager Certificate per service from `platform-ca`. Its Secret holds the service's certificate, key and `ca.crt`, the root CA certificate the service uses to verify peers. |
| Service connections | An `ExternalName` Service that points to the Collector. |
| ResourceQuota and LimitRange | Sized by plan, so a free tenant can't exhaust cluster capacity. |

The service list comes from the blueprints that apply to the tenant. A new blueprint service gets its service account, RBAC and certificate with no change to this operator.

## Shared PKI

All traffic between services is encrypted with mutual TLS. A shared PKI, built on cert-manager, runs in its own namespace, `platform-pki`, and issues and verifies certificates for every tenant.

- **Issuer**: cert-manager runs in `platform-pki` with a root CA. That CA backs a cluster-wide `ClusterIssuer` called `platform-ca`.
- **Per-tenant certificates**: the extended namespace operator creates a cert-manager `Certificate` for each service in `tenant-<name>`, issued by `platform-ca`. cert-manager stores them as Secrets and rotates them before they expire.
- **Trust**: every service mounts its own certificate Secret and verifies peers against the `ca.crt` in it, which is the root CA certificate. The root CA isn't rotated; see ADR 0001 decisions 16 and 17.
- **Gateway to services**: the shared Envoy proxy presents a client certificate from `platform-ca` to tenant services, and each routed tenant Service has a `BackendTLSPolicy`, so Envoy verifies the backend's certificate against the root CA and the Service's DNS name. The policy reads the root CA from the `ca.crt` in the service's own `<blueprint>-tls` Secret, so no CA ConfigMap is needed. Services keep requiring client certificates on 8443. See ADR 0001 decision 35.
- **Public certificate (optional)**: on a real domain, the shared Gateway's wildcard certificate comes from an optional ACME `ClusterIssuer` that uses Cloudflare's DNS-01 solver. `platform-up` can create the Cloudflare API token Secret from GCP Secret Manager, or the person operating the cluster creates it. The repository holds no token or email, and its default domain stays `127.0.0.1.nip.io`. `platform-ca` still issues every internal certificate. See ADR 0001 decisions 23, 37 and 85.
- **No network path to the PKI**: cert-manager works through the Kubernetes API, and no service connects to it. Tenant namespaces get no `ExternalName` Service for the PKI and no egress rule to `platform-pki`, so nothing in a tenant can reach the namespace that holds the root CA key. See ADR 0001 decision 18.

The shared PKI is installed once per cluster, before any tenant is created. It lives under `deploy/platform/pki`.

## Extensibility: ServiceBlueprint

The tenant operator has no hardcoded knowledge of individual services. Services are registered through a cluster-scoped catalog CRD, `ServiceBlueprint` (`tlm.quantaspace.com/v1alpha1`), and the operator reconciles every Tenant against that catalog. Adding a service needs a container image, a Helm operator for its kind, a ClusterRole that grants the tenant operator that kind, and one ServiceBlueprint. It needs no change to the tenant operator or to the Tenant CRD: milestone 10 added Nexus's `search` service this way (`docs/bring-your-own-app.md`, Worked example 2).

A blueprint declares:

- **target**: the CR kind and API group to create, for example `VideoService` in `nexus.quantaspace.com/v1alpha1`.
- **dependsOn**: the blueprints that must be Ready first. The operator orders creation by this graph instead of hardcoding auth first.
- **eligibility**: the plans the service is allowed on, plus an optional `tenantSelector` (a label selector on Tenant objects).
- **defaultEnablement**: `optIn`, which is off unless the tenant enables it, or `optOut`, which is on for every eligible tenant unless the tenant disables it.
- **valueMapping**: how Tenant fields map to the child CR's Helm values, such as the plan to replicas and autoscaling, or a feature parameter to a chart value.
- **ingress**: optional HTTP paths the service serves, each with `path`, `pathType` (`Exact`, `PathPrefix` or `RegularExpression`) and `servicePort`. The tenant operator builds one HTTPRoute per blueprint from them, all on the tenant's host (ADR 0001 decision 39).
- **readiness**: the status condition on the child CR that means Ready, used for the Tenant status roll-up.
- **onboarding**: optional hooks on the blueprint's own Service that TLM calls to bootstrap the tenant's first admin: `provisionAdmin`, `inviteAdmin` and `adminStatus`. At most one applicable blueprint may declare each hook. See Onboarding below.
- **generatedSecrets**: optional `{name, key}` pairs. The tenant operator creates each Secret in the tenant namespace with a random value before it creates the blueprint's child CR, and never overwrites it.
- **platformEgress**: optional platform endpoints the blueprint's pods may reach. Today the only value is `mail`.

A blueprint that uses `onboarding` or `platformEgress` puts the label `tlm.quantaspace.com/service: <blueprint>` on its pods, so the NetworkPolicies can select them. TLM reserves some names: a blueprint can't be named `default` or `otel-collector` or start with `tlm-`, and a generated Secret can't start with `tlm-` or end in `-tls` (ADR 0001 decision 50). `docs/bring-your-own-app.md` walks an app team through all of this.

This is the real blueprint of Nexus's seventh service, `search`, which milestone 10 added with no TLM change (`nexus/blueprints/extra/search.yaml`, ADR 0001 decisions 68, 69 and 79):

```yaml
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: search
spec:
  target:
    apiVersion: nexus.quantaspace.com/v1alpha1
    kind: SearchService
  dependsOn: [auth, messaging]   # the auth-jwt key, and the messages it searches; search keeps no data
  eligibility:
    plans: [free, subscription]
  defaultEnablement: optOut
  valueMapping:
    tenantName: tenant.name
    replicaCount: plan.replicas
    autoscaling: plan.autoscaling
    podDisruptionBudget: plan.pdb
    podAntiAffinity: plan.pdb
  readiness:
    condition: Deployed
  ingress:
    - {path: /search, pathType: Exact, servicePort: 8443}
```

To limit a service to a group of tenants, a blueprint adds `eligibility.tenantSelector`, for example `matchLabels: {beta: "true"}`.

We prove that a route reaches the right service with a response header, not a status code. Every Nexus response on 8443 carries `X-Nexus-Service: <service>`, including its 401s and its router's 404, and Envoy's own answers don't. So a 401 with `x-nexus-service: search` came from search, and a 404 without the header never left the Gateway (ADR 0001 decision 78). An app that wants the same proof adds one header in its own code; TLM needs nothing for it.

The app installs its operator, and so its CRD, before it registers the blueprint. A blueprint whose kind isn't served yet reports `<Blueprint>ServiceReady=False` with reason `TargetKindNotServed`, and every Tenant it applies to goes Degraded. The tenant operator re-reads API discovery on each pass and starts the new kind's watch with no restart, but nothing triggers a pass when the CRD arrives: we don't watch CRDs, and the failing pass waits on the workqueue backoff, which doubles from 5 ms up to 1000 s. If the blueprint came first, change it once the CRD is installed, for example by adding a label (ADR 0001 decision 71).

### Per-tenant control

Whether a service runs for a tenant is decided in this order:

1. The tenant's plan must be listed in `eligibility.plans`.
2. If `tenantSelector` is set, the Tenant's labels must match it.
3. The Tenant's own `spec.features.<name>.enabled` wins if it's set.
4. Otherwise, `defaultEnablement` applies.

For example, to roll search out to every tenant except a few, set the blueprint to `optOut` and set `features.search.enabled: false` on those tenants. To roll it out to a group, label those Tenants and set `tenantSelector` to match.

`spec.features` on the Tenant is a generic map keyed by blueprint name, so a new service's flag and parameters need no schema change. The validating webhook checks each key against the registered blueprints.

### valueMapping syntax

Each key in `valueMapping` is a dotted path into the child CR's spec. A value that starts with `tenant.`, `plan.` or `features.` is a reference, and any other value is a literal string, for example `auth.existingSecret: redis-auth`. We resolve references as follows:

- `features.<x>.enabled` resolves to the tenant's own setting if it has one, and otherwise to the blueprint's `defaultEnablement`.
- `features.<x>.parameters.<p>` falls back to the blueprint's parameter `default`.
- References keep their type, so `plan.autoscaling` is an object and `plan.replicas` is a number.

The field is a `map[string]string`, so the syntax needs no change to the API.

## Onboarding: the admin bootstrap

Once a Tenant is Ready, we create its first admin in the app and send them a single-use setup link. TLM names no app service, endpoint or Secret for this. The app declares hooks in its blueprints, and TLM calls them through one generic HTTP contract, version 1, which `docs/bring-your-own-app.md` specifies (ADR 0001 decisions 45 to 50).

A separate controller in the tenant operator, `tenant-onboarding`, runs the bootstrap. It writes only the onboarding status fields, the AdminProvisioned condition and one Secret, always as field owner `tlm-tenant-onboarding`. It never writes `phase`, TenantReady or any other condition, so a failing bootstrap leaves the Tenant Ready. It acts one step at a time from persisted state: the Tenant status, the Secret `tlm-admin-invite` and the admin record in the app.

### Order of steps

1. **Wait** for TenantReady=True in the stored status.
2. **smoke_check**: `GET https://<subdomain>.<rootDomain><setupPath>` through the shared Gateway, with no client certificate. Only a 200 passes. We repeat it on every pass until `adminProvisioned` is true, and never after.
3. **provisionAdmin** creates the admin as a pending account and returns a setup token. We store the token and the setup link `https://<host><setupPath>?token=<token>` in the Secret `tlm-admin-invite` before we record `adminProvisioned`.
4. **inviteAdmin** sends the link. We address it to the admin stored in the Secret, not to the live `spec.admin`. Once `invitationSent` is recorded, we delete the Secret.
5. **adminStatus** polling: we poll until the app reports the admin `active`, then set `adminActivated`, which never goes back to false. The interval is the time since the last invitation divided by 10, clamped between 30 seconds and 10 minutes. We measure that time from `status.invitationSentAt`, so a restarted operator polls a fresh resend at 30 seconds, as the operator that sent it would. For a Tenant invited before that field existed, we measure from the AdminProvisioned condition's `lastTransitionTime`; when both are set, the later one counts.

If no applicable blueprint declares `provisionAdmin`, we make no call at all. Without `inviteAdmin`, the setup link stays in the Secret for an operator to deliver by hand, and an event on the Tenant names the Secret, never the link. Without `adminStatus`, we don't poll, and the condition message says activation isn't observable. A failed call is retried with a per-Tenant backoff from 2 seconds up to 5 minutes. `inviteAdmin` is delivered at least once: a crash or timeout after the app accepted the invite sends it again with the same idempotency key and the same link (decision 46).

### Status and conditions

- `status.adminProvisioned`, `status.invitationSent` and `status.adminActivated`, booleans.
- `status.inviteResendHandled`, the last resend annotation value we acted on.
- `status.invitationSentAt`, when the app last accepted an invitation, the first one or a resend. We write it in the same status patch that sets `invitationSent: true`, so neither is ever recorded without the other. We keep it afterwards: a resend's `invitationSent: false` leaves the previous time in place until the new invitation overwrites it, and activation leaves it as a record of the last invitation. Nothing else writes it.
- The `AdminProvisioned` condition. It is False with reason `WaitingForTenantReady`, `NoProvisionHook`, `OnboardingHookConflict`, `SmokeCheckFailed`, `ProvisionFailed` (5xx or transport failure) or `ProvisionRejected` (4xx, with the app's error code). It is True with reason `InvitationPending`, `InvitationFailed`, `InvitationSent`, `InvitationNotSent` (no `inviteAdmin` hook) or `AdminActivated`. `SecretConflict` means a `tlm-admin-invite` Secret exists that this Tenant doesn't control.
- Events `InvitationNotSent` and `ResendIgnored`. Messages and events name Secrets and blueprints, never the admin's email, names or token.

`spec.admin` is frozen once `status.adminProvisioned` is true, by a CEL transition rule on the Tenant CRD and by the validating webhook (decisions 48 and 50).

### Resend

Setting the annotation `tlm.quantaspace.com/resend-invite` to any value that differs from `status.inviteResendHandled` asks for one new invitation. We call `provisionAdmin` with `reissueSetupToken: true`, which invalidates the old token, store the new token in the Secret, and record `invitationSent: false` and the handled value in one status write. The invitation then goes out with a new idempotency key. If the admin is already active, or isn't provisioned yet, we record the value and emit `ResendIgnored`. Re-applying the same value does nothing, and TLM never edits the Tenant's spec or metadata.

### The `tlm-admin-invite` Secret

It lives in `tenant-<name>`, is controlled by the Tenant, and holds `token`, `setupURL`, `expiresAt` and the provisioned admin's `email`, `firstName` and `lastName`. It exists only while something needs the token: until the invitation is recorded, or, without `inviteAdmin`, until the admin is active. If someone deletes it before the invitation is sent, we reissue the token and write it again. The tenant operator has no cluster-wide Secret access: a ClusterRole, `tlm-tenant-operator-tenant-secrets`, with `get`, `create`, `patch` and `delete` and no `list` or `watch`, is bound only inside tenant namespaces (decision 45).

### Identity and timeouts

The tenant operator calls hooks at `https://<blueprint>.tenant-<name>.svc:<servicePort><path>` over mutual TLS 1.3. Its client certificate, `tlm-tenant-operator-client` in `tlm-system`, comes from `platform-ca` with the `client auth` usage only, and carries the DNS SAN `tlm-tenant-operator.tlm-system.svc`. A tenant service certificate can never carry that SAN, because blueprint names have no dots (decision 50). The operator verifies the hook's server certificate against the platform root and reloads its own key pair on renewal without a restart. Each call has 3 seconds to dial and 10 seconds in total, follows no redirects, and reads at most 64 KiB of response.

## Deletion

Deleting a Tenant removes everything TLM created for it, and the Tenant stays visible until its namespace is really gone. The tenant operator's finalizer, `tlm.quantaspace.com/cleanup`, does it; `docs/proposals/tenant-crd-and-controller.md` (Deletion) has the steps.

1. `kubectl delete tenant <name>` sets the `deletionTimestamp`. The Tenant shows `phase: Deleting`, and TenantReady is False with reason `Deleting` and a message that says what it waits for. We emit the event `DeletionStarted`.
2. The finalizer deletes the ExtendedNamespace with foreground propagation. The garbage collector deletes `tenant-<name>`, and the namespace controller deletes its contents: child CRs, HTTPRoutes, BackendTLSPolicies and Secrets. Each Helm operator runs its uninstall finalizer, and CloudNativePG runs `deleteDatabase`. We don't order the children ourselves, because a second, ordered walk would add a second place for a stuck child to block.
3. Once `tenant-<name>` and the ExtendedNamespace are gone, the finalizer goes (at once when neither is ours, for example a namespace that reported NamespaceConflict), with the event `DeletionCompleted`, and the Tenant is removed. On kind this takes seconds. If another finalizer still holds the Tenant, TenantReady says `deleting: cleanup complete; waiting for finalizers <names>`.

`kubectl delete tenant <name> --cascade=orphan` keeps the ExtendedNamespace and `tenant-<name>`: while the Tenant carries the `orphan` finalizer, we delete nothing, and TenantReady says `deleting: waiting for the garbage collector to orphan ExtendedNamespace <name>`. The garbage collector then removes our owner reference, our cleanup is done, and the Tenant goes. The orphaned ExtendedNamespace stays, and a new Tenant of the same name reports NamespaceConflict until someone deletes it.

The onboarding controller calls no hook once the `deletionTimestamp` is set, and drops the Tenant's `tlm_onboarding_steps_total` series once the Tenant is gone. There's no deprovision hook: every piece of app state lives in the tenant namespace, so the namespace delete removes it.

A subdomain stays with a Tenant until it is gone, so the next claimant gets the host only after the holder's namespace is gone, and two tenants never route one host.

### Metrics

- `tlm_tenant_deletion_duration_seconds`: a histogram with no labels, buckets from 5 s to 1 h, observed once per completed cleanup, from the `deletionTimestamp` to the finalizer's removal.
- `tlm_tenants_deleting{state="in_progress"|"blocked"}`: a gauge of the Tenants being deleted that still carry our finalizer, computed at scrape time from the stored TenantReady reasons, so it is right after a restart. A deleting Tenant joins the gauge with our first status write after the `deletionTimestamp`, so while the tenant operator is down it isn't counted. A Tenant whose cleanup is done but that another finalizer still holds isn't counted. If the Tenants can't be listed, we log it and leave the gauge out of that scrape rather than fail the whole scrape.

The Grafana dashboard `tlm-deletion` shows both.

### Stuck deletion

We never remove another controller's finalizer. A child's finalizer that never clears, for example while a Helm operator or CloudNativePG is down, keeps `tenant-<name>` Terminating. After `--deletion-blocked-after` (default 10m) on the tenant operator, TenantReady turns to `DeletionBlocked` with the namespace's own condition text, we emit one Warning event `DeletionBlocked`, and `tlm_tenants_deleting{state="blocked"}` goes up. To recover:

1. Read the blocking finalizer and kind from the message: `kubectl get tenant <name> -o jsonpath='{.status.conditions[?(@.type=="TenantReady")].message}'`.
2. Fix the controller that owns that finalizer, for example scale its operator back up. The deletion then completes on its own.
3. Only if that controller is gone for good, remove its finalizer by hand from each blocking object, knowing that its cleanup step, such as a Helm uninstall, is skipped: `kubectl -n tenant-<name> patch <kind>/<object> --type=merge -p '{"metadata":{"finalizers":null}}'`.

Removing TLM while Tenants exist hangs on our finalizer, because no operator is left to remove it. Delete the Tenants first. If the tenant operator is already gone, remove `tlm.quantaspace.com/cleanup` by hand, but only once `tenant-<name>` is gone. The webhook skips objects being deleted, so a deletion needs no webhook.

### What deletion leaves behind

- **PersistentVolumes** behind the tenant's PVCs go by the StorageClass reclaim policy, not by us. On kind, `standard` uses `Delete`, so they go shortly after the namespace. We don't wait for them: a `Retain` class keeps data by design and would otherwise hold a Tenant forever.
- **Mailpit messages**: the admin's welcome email, with their name and address, stays in the shared Mailpit in `platform-mail` until Mailpit evicts it (it keeps up to 500 messages). The setup link in it is dead by then. Mailpit is the local mail catcher, so we accept this as a known limitation.
- **Tenant events** live in `default`, because the Tenant is cluster-scoped, and expire with the API server's event TTL, 1 h by default.
- **Prometheus series and Tempo traces** labelled `tenant=<name>` expire with their retention.

## Observability

Metrics and traces go to one shared stack in the `platform-observability` namespace. A stack per tenant would multiply cost and operational load without a matching benefit.

- **Metrics**: Prometheus, installed through kube-prometheus-stack, scrapes every service. Each service chart ships a `ServiceMonitor`, so a new blueprint service is picked up automatically.
- **Tracing**: services are instrumented with OpenTelemetry and send traces over OTLP to a shared OpenTelemetry Collector. The Collector forwards them to Grafana Tempo.
- **Dashboards**: Grafana reads from Prometheus and Tempo. Dashboards filter on the `tenant` label.
- **Tenant labelling**: every metric and span carries a `tenant` label or attribute, set by the chart from `tenantName`.
- **Network policy**: the extended namespace operator allows ingress from Prometheus into the tenant namespace, and egress from the tenant's services to the Collector.
- **Per-tenant access (later)**: tenant admins can be given a Grafana org or folder scoped to their `tenant` label.

The stack lives under `deploy/platform/observability`.

## Platform readiness

The platform is installed once per cluster, in this order, before the first Tenant is created:

1. **Cluster**: a kind cluster with a CNI that enforces NetworkPolicy (Calico), plus Envoy Gateway, one shared `GatewayClass` and one shared `Gateway` that every tenant's HTTPRoutes attach to. The Gateway listens on HTTP (80) and HTTPS (443), and the HTTPS listener serves a wildcard certificate from `platform-ca`, or from the optional Cloudflare DNS-01 issuer on a real domain. On kind, CoreDNS answers the host's `localdomain` search domain itself with NXDOMAIN, so a relative service name never waits on an upstream lookup (ADR 0001 decision 58). The kind node's kubelet allows 250 pods instead of the default 110, because the full e2e run keeps about 130 pods on the one node (`deploy/kind/cluster.yaml`, ADR 0001 decision 75).
2. **Shared PKI**: cert-manager, the root CA and the `platform-ca` ClusterIssuer.
3. **Observability and mail**: kube-prometheus-stack, the OpenTelemetry Collector and Tempo, then one shared Mailpit in `platform-mail`, the SMTP server that catches every tenant's email on the local platform. Its web UI has no route and is reached only through `kubectl port-forward` (ADR 0001 decision 44).
4. **CRDs**: Tenant, ExtendedNamespace, ServiceBlueprint and the service kinds.
5. **Operators**: the CloudNativePG operator, the extended namespace operator, the Helm operators, then the tenant operator with its webhooks.
6. **Catalog**: the default ServiceBlueprints.
7. **Readiness check**: `hack/platform-check.sh` confirms that every step is healthy. The cluster is ready for tenants only when it passes.

`make platform-up` runs all seven steps. We apply the shared Gateway after the shared PKI, because its HTTPS listener needs a certificate from `platform-ca`.

On a real domain, we keep the Cloudflare API token (Zone DNS edit and Zone read on one zone) and the ACME email in GCP Secret Manager, then run `TLM_ROOT_DOMAIN=<domain> TLM_CLOUDFLARE_TOKEN_GCP_SECRET=projects/<project>/secrets/<name> TLM_ACME_EMAIL_GCP_SECRET=projects/<project>/secrets/<name> make platform-up`. `platform-up` pipes the token into the Secret `cloudflare-api-token` in `platform-pki`, under the key `api-token`, when that Secret is missing, and never prints it or the email. It then applies the ClusterIssuer `tlm-acme-cloudflare` from `deploy/platform/pki/acme/` and issues the Gateway's `*.<domain>` wildcard from it, while `platform-ca` keeps issuing every internal certificate. With the issuer enabled, cert-manager checks DNS-01 propagation against `1.1.1.1:53` and `8.8.8.8:53` only. We issue from the Let's Encrypt staging server first, by setting `TLM_ACME_SERVER`, and `platform-up` reissues the wildcard when the server changes. A person who creates the token Secret by hand sets `TLM_ACME_EMAIL` and `TLM_CLOUDFLARE_TOKEN_SECRET` instead. Setting both `TLM_ACME_EMAIL` and `TLM_ACME_EMAIL_GCP_SECRET` is an error. `hack/platform-up.sh --render-only` shows the manifests before anything is applied, with the email redacted. The full e2e trusts `platform-ca`, so it runs only on the default setup. See ADR 0001 decisions 37 and 85.

## Data stores

Every tenant gets its own Postgres and Redis, running inside its own namespace from day one. Both are registered as ServiceBlueprints, so TLM provisions them like any other service, before the services that depend on them.

- **Postgres**: a `postgres` blueprint creates a Postgres `Cluster` in the tenant namespace. Free tenants get one instance, and subscription tenants get three, with automatic failover. Auth, workspace and messaging each get their own database and credentials Secret.
- **Redis**: a `redis` blueprint deploys Redis through a Helm operator in the tenant namespace. It backs realtime fan-out between gateway replicas (messaging hands each new message to the gateway, which publishes it on one channel that every replica subscribes to), video room state and notification's welcome-email claims, which stop two replicas from sending the same invite (ADR 0001 decisions 56 and 81). Messaging itself doesn't use Redis.
- **Storage interfaces**: every service talks to storage only through interfaces, such as `UserStore`, `WorkspaceStore`, `MessageStore`, `PubSub` and `RoomStore`. Business logic never imports a concrete client.
- **Swappable backends**: Postgres and Redis are the production implementations. An in-memory implementation of each interface exists for unit tests. The backend is chosen at startup through config, for example `STORE_BACKEND=postgres|memory`, so a swap needs no change to business logic.
- **Contract tests**: one shared test suite runs against every implementation of an interface, so every backend behaves the same way.

### Credentials

Credentials for both data stores live only in Kubernetes Secrets in the tenant's own namespace. They never leave it, and they never appear in the Tenant spec or in Helm values.

- **Postgres**: CloudNativePG generates a Secret for each application database: `pg-auth-app`, `pg-workspace-app` and `pg-messaging-app`. Each holds the host, port, database, username and password.
- **Redis**: the Redis Helm operator generates a random password at install and stores it in the Secret `redis-auth`, along with the host and port.
- **Consumption**: each service's Helm chart mounts only the Secrets it needs, as environment variables or volumes. The kubelet mounts them, so service accounts need no Secret permissions, and the extended namespace operator gives each one an empty Role (ADR 0001 decision 20).
- **Readiness**: a data store blueprint reports Ready only once its Secret exists, so dependent services never start without credentials.
- **App keys**: an app's own keys come from a blueprint's `generatedSecrets`. Nexus's auth blueprint declares `auth-jwt`, auth signs HS256 tokens with it, and every other Nexus service mounts it to verify them, so each tenant has its own signing key and a token from one tenant fails on every other. TLM never overwrites the Secret, so the key doesn't rotate (ADR 0001 decision 77).

### Default blueprints

```yaml
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: postgres
spec:
  target:
    apiVersion: nexus.quantaspace.com/v1alpha1
    kind: PostgresInstance
  dependsOn: []
  eligibility:
    plans: [free, subscription]
  defaultEnablement: optOut
  valueMapping:
    tenantName: tenant.name
    instances: plan.postgresInstances   # free: 1, subscription: 3
  readiness:
    condition: Deployed
---
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: redis
spec:
  target:
    apiVersion: nexus.quantaspace.com/v1alpha1
    kind: RedisInstance
  dependsOn: []
  eligibility:
    plans: [free, subscription]
  defaultEnablement: optOut
  valueMapping:
    tenantName: tenant.name
    replicas: plan.redisReplicas        # free: 1, subscription: 3
    auth.existingSecret: redis-auth
  readiness:
    condition: Deployed
```

The postgres blueprint targets a `PostgresInstance`, whose Helm operator in the nexus repo, at `operators/helm/postgres`, renders the CloudNativePG `Cluster` and the per-application databases, roles and Secrets (ADR 0001 decision 27). The redis blueprint uses a Helm operator in the nexus repo, at `operators/helm/redis`. Redis runs one primary and asynchronous replicas, without automatic failover (decision 31).

The CloudNativePG operator is installed once per cluster as part of platform readiness.

## Components

| Component | Doc | Language | Default blueprint |
| --- | --- | --- | --- |
| Tenant CRD and controller | TLM: Tenant CRD and controller | Go | n/a |
| Postgres | Data stores (this doc) | n/a | optOut, no dependencies |
| Redis | Data stores (this doc) | n/a | optOut, no dependencies |
| Auth service | Nexus: auth service | Go | optOut, depends on postgres, can't be disabled |
| Workspace service | Nexus: workspace service | Python | optOut, depends on auth and postgres |
| Messaging service | Nexus: messaging service | Go | optOut, depends on auth, workspace, postgres and redis |
| Realtime gateway | Nexus: realtime gateway | Rust | optOut, depends on auth, messaging and redis |
| Notification service | Nexus: notification service | Python | optOut, depends on auth and redis |
| Video service | Nexus: video service | Rust | optIn as video-calls, depends on auth and redis |
| Search service | Nexus: search service | Go | Not in the default catalog; registered on demand from `blueprints/extra/`. optOut on free and subscription, depends on auth and messaging; keeps no data and queries messaging (ADR 0001 decisions 68, 69 and 79) |

The six default services make up Nexus, the reference chat app that TLM deploys, and search is its optional seventh. Since milestone 10 they answer real requests: a user signs in at auth and gets a JWT, creates channels in workspace, posts messages, receives them live on the realtime gateway's websocket, finds them through search, and creates video rooms. One Tenant is one workspace, and its channels are public inside it (ADR 0001 decisions 76 to 81). Adopters can replace Nexus with their own services.

## Plans

- **free**: 1 replica per service, no HPA, no HA.
- **subscription**: multiple replicas, a HorizontalPodAutoscaler per service, PodDisruptionBudgets, and pod anti-affinity for HA.

## Feature flags

Features are entries in the Tenant's `spec.features` map, keyed by ServiceBlueprint name. TLM defines no platform features, and tenants stay fully isolated from each other (ADR 0001 decision 36). The built-in opt-in feature is:

- **video-calls**: the opt-in `video-calls` blueprint, which deploys the video service. It takes the parameter `maxParticipants`, which defaults to 50. A higher cap is set by raising the parameter on the Tenant.

A feature's key is the blueprint's name. Blueprint names are DNS labels made of lowercase letters, digits and single hyphens, where every segment starts with a letter, so these keys are too, as in `video-calls` (ADR 0001 decision 41).

Adopters add features by registering new blueprints. See Extensibility: ServiceBlueprint.

## Tech stack

- Go, Kubebuilder (controller-runtime), API group `tlm.quantaspace.com`, version `v1alpha1`, kind `Tenant`, cluster-scoped.
- Microservices: small HTTP services in any language (Go, Python or Rust), each with `/healthz` and `/readyz`, each built into its own container image from the nexus repo. TLM depends only on the images, never on the language.
- Ingress: Envoy Gateway and the Gateway API locally, with one shared Gateway, an HTTPRoute per routed blueprint in each tenant, and wildcard DNS such as `*.127.0.0.1.nip.io` on a local cluster. A deployment on a real domain adds one A record per tenant that points at the cluster, not a wildcard record, and gets the Gateway's certificate from a public ACME CA through Cloudflare's DNS-01 challenge (ADR 0001 decisions 23, 37 and 85).
- Email: one shared Mailpit in `platform-mail` for the walkthrough and the tests. It delivers nothing onward, so no real mail leaves the cluster. A real deployment points the same SMTP settings at a real mail provider (ADR 0001 decision 44).
- Tests: envtest for controller tests, plus an e2e script on kind.

## Repo layout

The project is split into two repositories. `tlm-platform` is the platform and knows nothing about any specific app. `nexus` is the reference chat app, and it doubles as the worked example of plugging an app into TLM.

```
tlm-platform/
├── README.md
├── Makefile
├── api/v1alpha1/               # Tenant, ExtendedNamespace, ServiceBlueprint types
├── operators/
│   ├── tenant/                 # Go, Kubebuilder
│   └── extended-namespace/     # Go, Kubebuilder
├── config/                     # CRDs, RBAC, webhooks (kustomize)
├── deploy/
│   ├── kind/                   # local cluster config
│   ├── platform/
│   │   ├── pki/                # cert-manager, root CA, platform-ca ClusterIssuer
│   │   ├── observability/      # kube-prometheus-stack, OTel Collector, Tempo
│   │   └── mail/               # Mailpit for local invites
│   └── samples/                # example Tenant CRs (free, subscription)
├── docs/
│   ├── architecture.md
│   ├── proposals/
│   ├── adr/
│   ├── bring-your-own-app.md   # how an app plugs in: blueprints, generated Secrets, onboarding hooks
│   ├── tlm-platform/           # the project write-up
│   └── walkthrough/            # tlm-walkthrough.cast and tlm-walkthrough.gif, from make record-walkthrough
└── hack/                       # platform-up, platform-check, the e2e, walkthrough.sh, record-walkthrough.sh, coverage-floor.sh

nexus/
├── README.md
├── Makefile
├── services/                   # one folder per service; any language (Go, Python, Rust)
│   ├── auth/
│   ├── workspace/
│   ├── messaging/
│   ├── realtime-gateway/
│   ├── notification/
│   ├── video/
│   └── search/                 # the optional seventh service (milestone 10)
├── charts/                     # one Helm chart per service, plus redis and postgres
├── operators/                  # one Operator SDK Helm operator per service kind, plus redis and postgres
├── blueprints/                 # the eight default ServiceBlueprint objects
│   └── extra/                  # optional blueprints, registered on demand: search.yaml
└── docs/                       # one design doc per service
```

The ServiceBlueprint CRD is defined in `tlm-platform`, and the blueprint objects that use it live in `nexus`. The `tlm-platform` quick start installs the platform, then installs `nexus` as the example app.

## Milestones

Milestones 1 to 11 are done. `docs/progress.md` tracks the status and the verification of each one.

1. Scaffold the repo, plus the Tenant, ExtendedNamespace and ServiceBlueprint APIs.
2. Install the shared PKI: cert-manager, the root CA and the `platform-ca` ClusterIssuer.
3. Build the extended namespace operator: the namespace, service accounts, network policies, the PKI connection and certificates.
4. Write the six stub services, their Dockerfiles and their Helm charts.
5. Build one Helm operator per service kind, plus the default ServiceBlueprints.
6. Build the tenant reconciler: the ExtendedNamespace, blueprint resolution, ordering by dependsOn, the child CRs, the tenant's HTTPRoute and the status roll-up.
7. Add the validating and defaulting webhooks.
8. Add the admin bootstrap and the welcome email (done: onboarding through blueprint hooks; see Onboarding).
9. Add finalizer cleanup (done: the Tenant finalizer `tlm.quantaspace.com/cleanup`; see Deletion).
10. Write envtest tests and a kind e2e demo that registers a seventh service through a blueprint. Then the README, a demo GIF and the project write-up (done: the optional Nexus `search` service onboarded with no TLM change, the Nexus services made real with a per-tenant JWT, envtest specs with coverage floors, a recorded walkthrough and its GIF, and `docs/tlm-platform/index.md`; see `docs/progress.md`).
11. Serve TLM on a real domain with a public Let's Encrypt wildcard, and record the walkthrough with real tenant names (done: the tenants `nexus-free` and `nexus-premium` served on the owner's domain behind a Let's Encrypt wildcard from Cloudflare DNS-01, the Cloudflare token piped from GCP Secret Manager, the repository default still `127.0.0.1.nip.io`, and the walkthrough re-recorded; ADR 0001 decision 85; see `docs/progress.md`).
