# TLM Platform Progress

This file tracks the status of the ten milestones in `docs/architecture.md`.

Status legend: Not started / In progress / In review / Verified / Blocked.

| # | Milestone | Status | Owner | Summary |
|---|-----------|--------|-------|---------|
| 1 | Scaffold the repo, plus the Tenant, ExtendedNamespace and ServiceBlueprint APIs | Verified | Senior Software Engineer | Kubebuilder scaffold, the Tenant, ExtendedNamespace and ServiceBlueprint APIs with schema validation, envtest suite, and minimal platform-up/platform-check (kind, Calico, ingress-nginx). |
| 2 | Install the shared PKI: cert-manager, the root CA and the `platform-ca` ClusterIssuer | Not started | Senior Platform Engineer, Senior DevOps Engineer | Shared PKI plus observability per ADR decision 9: kube-prometheus-stack, OTel Collector, Tempo and Grafana. |
| 3 | Build the extended namespace operator: the namespace, service accounts, network policies, the PKI connection and certificates | Not started | Senior Software Engineer | Go operator for the extended namespace. |
| 4 | Write the six stub services, their Dockerfiles and their Helm charts | Not started | Senior Platform Engineer | Six stub services with Dockerfiles and charts, built in the nexus repo as stubs per ADR 0001. |
| 5 | Build one Helm operator per service kind, plus the default ServiceBlueprints | Not started | Senior Platform Engineer | One Helm operator per service kind and the default blueprints, built in the nexus repo as stubs per ADR 0001. |
| 6 | Build the tenant reconciler: the ExtendedNamespace, blueprint resolution, ordering by dependsOn, the child CRs, ingress and the status roll-up | Not started | Senior Software Engineer | Tenant reconciler with blueprint resolution, dependsOn ordering and status roll-up. |
| 7 | Add the validating and defaulting webhooks | Not started | Senior Software Engineer | Validating and defaulting webhooks. |
| 8 | Add the admin bootstrap and the welcome email | Not started | Senior Software Engineer | Admin bootstrap and welcome email. |
| 9 | Add finalizer cleanup | Not started | Senior Software Engineer | Finalizer cleanup on deletion. |
| 10 | Write envtest tests and a kind e2e demo that registers a seventh service through a blueprint; then the README, a demo GIF and the sandeepu.dev project write-up | Not started | Senior Software Engineer | envtest tests, kind e2e demo, README, demo GIF and write-up. |

## Open questions

Design gaps found before milestone 1 are settled in docs/adr/0001-design-clarifications.md.

1. Which license the repository carries (needed before publishing).
2. How AuthReady is derived without TLM naming a Nexus service (needed before milestone 6).
3. The valueMapping syntax for feature parameters and literal values (needed before milestone 6).
4. Upstream ingress-nginx is archived (controller-v1.15.1 is its last release); whether we keep it or move to another controller (needed before milestone 6).
5. Where the 56-character limit on Tenant names (tenant- prefix plus a DNS label) is enforced; we propose the milestone 7 webhook.
