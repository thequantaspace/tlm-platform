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

3. **We declare ingress exposure on the ServiceBlueprint.** A blueprint lists the HTTP paths its service serves in an optional `spec.ingress` list. Each entry has `path`, `pathType` and `servicePort`. The tenant operator builds the tenant's Ingress from these entries, and a blueprint without `spec.ingress` gets no route. Where prefixes overlap, the blueprint uses a regex path. For example, messaging serves `/channels/{id}/messages`, while workspace serves `/channels`.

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

## Consequences

- The ServiceBlueprint CRD gains `spec.ingress`, plus `spec.parameters`, the parameter schema the video blueprint already uses.
- The tenant operator needs a ConfigMap for plans.
- The tenant operator resolves blueprints before it creates the ExtendedNamespace, because it passes their names in `spec.services[]`.
