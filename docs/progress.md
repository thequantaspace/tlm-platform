# TLM Platform Progress

This file tracks the status of the ten milestones in `docs/architecture.md`.

Status legend: Not started / In progress / In review / Verified / Blocked.

| # | Milestone | Status | Owner | Summary |
|---|-----------|--------|-------|---------|
| 1 | Scaffold the repo, plus the Tenant, ExtendedNamespace and ServiceBlueprint APIs | Verified | Senior Software Engineer | Kubebuilder scaffold, the Tenant, ExtendedNamespace and ServiceBlueprint APIs with schema validation, envtest suite, and minimal platform-up/platform-check (kind, Calico, Envoy Gateway); amended with ADR decisions 11–15. |
| 2 | Install the shared PKI: cert-manager, the root CA and the `platform-ca` ClusterIssuer | Verified | Senior Platform Engineer, Senior DevOps Engineer | cert-manager v1.21.3, root CA and platform-ca ClusterIssuer, HTTPS on the shared Gateway, and the observability stack (kube-prometheus-stack, OTel Collector, Tempo, Grafana) with no alerting. |
| 3 | Build the extended namespace operator: the namespace, service accounts, network policies, the PKI connection and certificates | Not started | Senior Software Engineer | Go operator for the extended namespace. |
| 4 | Write the six stub services, their Dockerfiles and their Helm charts | Not started | Senior Platform Engineer | Six stub services with Dockerfiles and charts, built in the nexus repo as stubs per ADR 0001. |
| 5 | Build one Helm operator per service kind, plus the default ServiceBlueprints | Not started | Senior Platform Engineer | One Helm operator per service kind and the default blueprints, built in the nexus repo as stubs per ADR 0001. |
| 6 | Build the tenant reconciler: the ExtendedNamespace, blueprint resolution, ordering by dependsOn, the child CRs, the tenant's HTTPRoute and the status roll-up | Not started | Senior Software Engineer | Tenant reconciler with blueprint resolution, dependsOn ordering, an HTTPRoute on the shared Gateway, and per-blueprint ServiceReady conditions rolling up into TenantReady. |
| 7 | Add the validating and defaulting webhooks | Not started | Senior Software Engineer | Validating and defaulting webhooks. |
| 8 | Add the admin bootstrap and the welcome email | Not started | Senior Software Engineer | Admin bootstrap, welcome email, and Mailpit for demo invites. |
| 9 | Add finalizer cleanup | Not started | Senior Software Engineer | Finalizer cleanup on deletion. |
| 10 | Write envtest tests and a kind e2e demo that registers a seventh service through a blueprint; then the README, a demo GIF and the sandeepu.dev project write-up | Not started | Senior Software Engineer | envtest tests, kind e2e demo, README, demo GIF and write-up. |

## Open questions

Design gaps found before milestone 1 are settled in docs/adr/0001-design-clarifications.md (decisions 1–15).

1. Blueprint names `video-calls` and `video.calls` map to the same condition `VideoCallsServiceReady`; whether the milestone 7 webhook rejects such collisions.
2. How services receive the platform CA bundle; we propose each service trusts the `ca.crt` in its own certificate Secret (needed before milestone 3).
3. The root CA has no rotation process; we propose accepting that for the demo and recording it as a known limitation.
4. The architecture's ExternalName Service and egress rule "to the shared PKI" point at an endpoint cert-manager doesn't expose; we propose dropping them in milestone 3 unless a service needs one.

## Known limitations

On single-node kind, slow etcd disk writes during the install burst can stall the control plane briefly; leader-elected components restart once and recover.
