# TLM Platform Progress

This file tracks the status of the ten milestones in `docs/architecture.md`.

Status legend: Not started / In progress / In review / Verified / Blocked.

| # | Milestone | Status | Owner | Summary |
|---|-----------|--------|-------|---------|
| 1 | Scaffold the repo, plus the Tenant, ExtendedNamespace and ServiceBlueprint APIs | Verified | Senior Software Engineer | Kubebuilder scaffold, the Tenant, ExtendedNamespace and ServiceBlueprint APIs with schema validation, envtest suite, and minimal platform-up/platform-check (kind, Calico, Envoy Gateway); amended with ADR decisions 11–15. |
| 2 | Install the shared PKI: cert-manager, the root CA and the `platform-ca` ClusterIssuer | Verified | Senior Platform Engineer, Senior DevOps Engineer | cert-manager v1.21.3, root CA and platform-ca ClusterIssuer, HTTPS on the shared Gateway, and the observability stack (kube-prometheus-stack, OTel Collector, Tempo, Grafana) with no alerting. |
| 3 | Build the extended namespace operator: the namespace, service accounts, network policies, the PKI connection and certificates | Verified | Senior Software Engineer, Senior Platform Engineer | Extended namespace operator in tlm-system: namespace with tenant/plan labels and restricted PSA, per-service ServiceAccount, empty Role, RoleBinding and Certificate, default-deny NetworkPolicies, Collector ExternalName, and plan-sized quota and limits. |
| 4 | Write the six stub services, their Dockerfiles and their Helm charts | Verified | Senior Software Engineer, Senior Platform Engineer, Senior DevOps Engineer | Six stub services in nexus (Go, Python, Rust) serving mTLS on 8443 and health and metrics on 9090, with images, Helm charts, ServiceMonitors and a tenant-filtered Grafana dashboard. |
| 5 | Build one Helm operator per service kind, plus the default ServiceBlueprints | Verified | Senior Platform Engineer, Senior Software Engineer, Senior DevOps Engineer | Eight Helm operators in nexus (six services, Redis, Postgres), the default ServiceBlueprints, CloudNativePG in platform readiness, and CloudNativePG network rules and CPU quota in the extended namespace operator. |
| 6 | Build the tenant reconciler: the ExtendedNamespace, blueprint resolution, ordering by dependsOn, the child CRs, the tenant's HTTPRoute and the status roll-up | Verified | Senior Software Engineer, Senior Platform Engineer, Senior DevOps Engineer | Tenant operator with blueprint resolution, dependsOn ordering, and one HTTPRoute per routed blueprint (decision 39) whose BackendTLSPolicies trust each service's own Secret; an Envoy client certificate; readiness per decision 34 and phase from workload rollout progress per decision 40; an optional Cloudflare DNS-01 issuer; the cross-tenant communication feature removed (decision 36). |
| 7 | Add the validating and defaulting webhooks | Verified | Senior Software Engineer, Senior Platform Engineer, Senior DevOps Engineer | Validating webhooks for Tenants and ServiceBlueprints in the tenant operator, sharing the reconciler's applicability code; CRD rules that hold without the webhook, including the plan default; blueprint names whose segments start with a letter (decision 41); subdomain uniqueness with the oldest Tenant keeping the host (decision 42); the dependency rule and `ParameterInvalid` (decision 43); webhook TLS from its own CA; HTTPS metrics with denial counters. |
| 8 | Add the admin bootstrap and the welcome email | Not started | Senior Software Engineer | Admin bootstrap, welcome email, and Mailpit for demo invites. |
| 9 | Add finalizer cleanup | Not started | Senior Software Engineer | Finalizer cleanup on deletion. |
| 10 | Write envtest tests and a kind e2e demo that registers a seventh service through a blueprint; then the README, a demo GIF and the sandeepu.dev project write-up | Not started | Senior Software Engineer | envtest tests, kind e2e demo, README, demo GIF and write-up. |

## Open questions

Design gaps found before milestone 1 are settled in docs/adr/0001-design-clarifications.md (decisions 1–43).

1. Where Mailpit runs and how tenants reach it over SMTP (needed before milestone 8).

Parked: cross-tenant discoverability, which replaces cross-tenant communication (ADR 0001 decision 36) and needs its own design.

## Known limitations

On single-node kind, slow etcd disk writes during the install burst can stall the control plane briefly; leader-elected components restart once and recover.

The root CA isn't rotated; cert-manager renews service certificates, but replacing the root needs a trust bundle we haven't built (ADR 0001 decision 17).

On a host without Docker buildx, deploying an operator image to kind flattens it first, because the legacy builder's images can't be exported whole.

Every Helm operator can read Secrets cluster-wide, because Helm operators manage their release records as Secrets.

Redis runs one primary with asynchronous replicas and no automatic failover.

During an OpenTelemetry Collector outage the shared Gateway reports `Accepted=False`, because Envoy Gateway validates the tracing backend's endpoints; traffic, new routes and proxy restarts keep working.

`status.services[]` shows postgres at 0/0 replicas, because CloudNativePG creates its pods itself rather than through a Deployment or StatefulSet.

A Deployment that hangs mid-rollout turns the tenant Degraded only when it reaches its progress deadline, 600 seconds by default; until then it shows Provisioning.

Precedence across a tenant's HTTPRoutes relies on Envoy Gateway's ordering of regular-expression matches, so another Gateway implementation needs rechecking.

A CloudNativePG Cluster that goes not-Ready after a change only to its child CR shows the tenant as Degraded rather than Provisioning, because the tenant operator knows rollout progress only for Deployments and StatefulSets (ADR 0001 decision 40).

Turning the ACME opt-in off later doesn't delete a `tlm-acme-cloudflare` ClusterIssuer that's already applied.

Envoy Gateway v1.10.1 sends gateway traces to the Collector in another namespace only because its telemetry references are permissive; a ReferenceGrant didn't satisfy it, so we recheck tracing on every Envoy Gateway upgrade.

The tenant operator's webhook CA isn't rotated; cert-manager renews the serving certificate from it, but replacing the CA itself has no process yet.

The tenant operator runs one replica and its webhooks use `failurePolicy: Fail`, so Tenant and ServiceBlueprint writes fail for a few seconds while the operator restarts.

`kubectl` prints a webhook denial as `The Tenant "<name>" is invalid: ...` without naming the webhook; only the API server's raw `Status` carries the admission prefix.

`kubectl apply` drops explicit nulls from a manifest before the request reaches the webhook, so the webhook can't reject a null it never sees.

On a suspended VM, the wall-clock waits in the `hack/` scripts can fail falsely, though never pass falsely.
