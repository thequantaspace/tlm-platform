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
| 6 | Build the tenant reconciler: the ExtendedNamespace, blueprint resolution, ordering by dependsOn, the child CRs, the tenant's HTTPRoute and the status roll-up | Not started | Senior Software Engineer | Tenant reconciler with blueprint resolution, dependsOn ordering, an HTTPRoute on the shared Gateway, and per-blueprint ServiceReady conditions rolling up into TenantReady. |
| 7 | Add the validating and defaulting webhooks | Not started | Senior Software Engineer | Validating and defaulting webhooks. |
| 8 | Add the admin bootstrap and the welcome email | Not started | Senior Software Engineer | Admin bootstrap, welcome email, and Mailpit for demo invites. |
| 9 | Add finalizer cleanup | Not started | Senior Software Engineer | Finalizer cleanup on deletion. |
| 10 | Write envtest tests and a kind e2e demo that registers a seventh service through a blueprint; then the README, a demo GIF and the sandeepu.dev project write-up | Not started | Senior Software Engineer | envtest tests, kind e2e demo, README, demo GIF and write-up. |

## Open questions

Design gaps found before milestone 1 are settled in docs/adr/0001-design-clarifications.md (decisions 1–33).

1. Blueprint names `video-calls` and `video.calls` map to the same condition `VideoCallsServiceReady`; whether the milestone 7 webhook rejects such collisions.
2. Opening a network path between tenants for crossTenantCommunication is decided in milestone 6 (ADR 0001 decision 22).
3. How the Envoy Gateway proxy authenticates to mTLS backends; we propose a client certificate from platform-ca and a BackendTLSPolicy per routed Service (needed before milestone 6).
4. Where Mailpit runs and how tenants reach it over SMTP (needed before milestone 8).
5. What counts as a ready service: the Helm operators' Deployed condition is True before pods are Ready and stays True when a chart change can't render (Irreconcilable); we propose the blueprint condition plus every workload of the release rolled out, and no Irreconcilable (needed before milestone 6).

## Known limitations

On single-node kind, slow etcd disk writes during the install burst can stall the control plane briefly; leader-elected components restart once and recover.

The root CA isn't rotated; cert-manager renews service certificates, but replacing the root needs a trust bundle we haven't built (ADR 0001 decision 17).

On a host without Docker buildx, deploying an operator image to kind flattens it first, because the legacy builder's images can't be exported whole.

Every Helm operator can read Secrets cluster-wide, because Helm operators manage their release records as Secrets.

Redis runs one primary with asynchronous replicas and no automatic failover.
