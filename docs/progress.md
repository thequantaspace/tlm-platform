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
| 8 | Add the admin bootstrap and the welcome email | Verified | Senior Software Engineer, Senior Platform Engineer, Senior DevOps Engineer | Admin bootstrap through blueprint onboarding hooks (decisions 45 to 50), the generated `auth-jwt` Secret, a single-use setup link in one welcome email, and one shared Mailpit in `platform-mail` with one egress NetworkPolicy per tenant (decision 44); gate fixes in decisions 51 to 55. Verified on a fresh kind cluster (see Milestone 8). |
| 9 | Add finalizer cleanup | Not started | Senior Software Engineer | Finalizer cleanup on deletion. |
| 10 | Write envtest tests and a kind e2e demo that registers a seventh service through a blueprint; then the README, a demo GIF and the sandeepu.dev project write-up | Not started | Senior Software Engineer | envtest tests, kind e2e demo, README, demo GIF and write-up. |

## Milestone 8: admin bootstrap and the welcome email

Evidence lives in `.verification/m08-admin-bootstrap/`, which git ignores. The acceptance criteria are in `00-acceptance-criteria.md` there, and the Team Lead's design brief in `01-design-brief.md`.

### Plan

We followed the design brief. Its sections give the files and owners:
- The ServiceBlueprint fields `onboarding`, `generatedSecrets` and `platformEgress`, the ExtendedNamespace fields `mailEgress` and `operatorAccess`, and Tenant `status.inviteResendHandled` (brief section 1).
- Generated Secrets and namespace-scoped Secret RBAC (section 2).
- The operator's client certificate, `allow-from-tenant-operator`, `allow-egress-platform-mail` and the smoke check (section 3).
- The `tenant-onboarding` controller (section 4), and the hook contract, version 1 (section 5).
- The Nexus side, Mailpit and the leak rules (sections 6 to 8).
- Unit, envtest, Nexus and kind e2e tests (section 9).

### What we did

- The tenant operator creates each Secret a blueprint lists in `generatedSecrets`, so `auth-jwt` comes from the auth blueprint (decisions 26 and 45). After TenantReady and a smoke check through the Tenant's URL, it calls `provisionAdmin`, `inviteAdmin` and `adminStatus` over mutual TLS with its own client identity (decision 50). It records each step once in status and the `AdminProvisioned` condition, and handles the resend annotation and the no-invite-hook case (decision 49).
- Auth creates the admin as `pending`, issues a single-use 72-hour setup token, and serves `/setup`. Notification sends one welcome email to the shared Mailpit, which `platform-up` installs and `platform-check` checks (decision 44).
- The Tenant webhook and a CEL rule freeze `spec.admin` (decision 48). The blueprint webhook checks `setupPath`, and the CRD and webhook reserve names (decision 50).
- We didn't need the fragment link (decision 47). The setup link keeps the `?token=` form, and the leak scans found no token in any log, event, status or span (`82-leak-scan.txt`, `83-observability.txt`, `32-trace-url-query.txt`).

We fixed these during the gate run:
- **Reserved probe name.** `platform-up`'s ServiceBlueprint probe used a `tlm-` name, which decision 50 reserves, so step 90 stopped there. We renamed the probe and resumed (90b).
- **Operator RBAC.** We dropped the core `events` grant. Only `events.k8s.io` remains, which decision 49's event needs.
- **Operator log wording.** No log, error or condition string says "token" or "password". The internal reject codes are now `missing_setup_credential` and `invalid_setup_credential`.
- **`adminStatus` poll interval.** It restarts at each invitation, so it counts the time since the invite (brief A15).
- **Notification SMTP timeout.** It went from 10 to 5 seconds, so `502 smtp_unavailable` comes back inside the operator's 10-second hook budget (decision 54). Brief line 450 now says so.
- **`SMTP_HOST` is absolute,** with a trailing dot. With `ndots:5` and the kind node's `localdomain` search domain, every send waited 10 seconds on DNS (decision 54).
- **Tempo** now requests 256Mi, is limited to 1Gi and runs with `GOMEMLIMIT=800MiB`, after it was OOMKilled during the e2e.
- **Auth CSP.** It keeps `frame-ancestors 'none'; base-uri 'none'` on top of the brief's section 6.2 policy (review nit N3, decision 53). Section 6.2 of the brief now says so.
- **E2e test fixes:**
  - counter increases across pod restarts (`prom_increase`)
  - scrape waits
  - the `/setup` expectations (decision 52)
  - the hygiene patterns
  - partial-group reruns (`bootstrap:<steps>`)
  - a Tempo retry
  - the `kubectl label` resourceVersion quirk

The Team Lead aligned the docs with the code: a 4xx from a hook keeps retrying with backoff under `ProvisionRejected`; no admission rule enforces one hook per blueprint, so a clash shows at runtime as `OnboardingHookConflict`; and the onboarding controller doesn't resync, it only polls `adminStatus`.

### How we verified it

We ran the gate on one fresh kind cluster. After each fix we resumed from the step that failed and never restarted from step 1.

| Step | What | Result | Evidence |
|------|------|--------|----------|
| 90 | `make platform-down && make platform-up`, fresh | Stopped at the reserved probe name (exit 2) | `90-platform-up-fresh.txt` |
| 90b | `make platform-up`, resumed after the probe rename | `platform-check: all checks passed` | `90b-platform-up-resume.txt` |
| 91 | `make test`, `make lint`, `make collector-redaction-test` | Every package `ok`; lint `0 issues.`; the Collector strips the query and drops `url.query` | `91-tlm-test-lint.txt` |
| 91b | `go test -v ./operators/tenant/...`, the test list | All pass; envtest `Ran 53 of 53 Specs` | `91b-tenant-test-list.txt` |
| 92 | Build and load the images | exit 0 | `92-build-images.txt` |
| 93 | Install the operators and blueprints | exit 0 | `93-install-operators.txt` |
| 94 | check-operators | `all 27 checks passed` | `94-check-operators.txt` |
| 95 | `hack/platform-check.sh` | `all checks passed` | `95-platform-check.txt` |
| 96 | Nexus static suite: test, lint, chart, generator, blueprint, CRD, RBAC, golden, contract and store contract | exit 0 | `96-nexus-static.txt` |
| 97 | Nexus operator suite | `TOTAL 179 checks, 179 PASS, 0 FAIL` | `97-nexus-operator-test.txt` |
| 97b | e2e self-test | `409 tests, 0 failed` | `97b-e2e-self-test.txt` |
| 98 | `hack/tenant-e2e.sh`, every group | `TOTAL 994 PASS, 36 FAIL` | `98-tenant-e2e.txt` |
| 98r1–98r5 | Redeploy with fixes, self-test (447 tests, 0 failed), then the failed groups | `TOTAL 731 PASS, 6 FAIL` | `98r1-platform-up.txt` to `98r5-tenant-e2e-failed-groups.txt` |
| 98s1–98s4 | Redeploy with fixes, self-test (447 tests, 0 failed), then the remaining groups (`state webhooks bootstrap:77,78`) | `TOTAL 550 PASS, 0 FAIL` | `98s1-build-images.txt` to `98s4-tenant-e2e-remaining.txt` |
| 99 | `make platform-up` again (AC 54) | `platform-check: all checks passed` | `99-platform-up-rerun.txt` |
| 100 | The AC 4 grep over both operators' Go code | `matches=1`: the contract-fixture test's `NEXUS_DIR` variable | `100-app-agnostic-grep.txt` |
| 101 | The onboarding envtest, by spec name | `Ran 20 of 20 Specs`, exit 0 | `101-onboarding-envtest.txt` |
| 102 | Settled Tenants and the Mailpit count, a second `make platform-up`, then both again | `PASS [AC 54] a second make platform-up changed no Tenant (resourceVersion, phase, status) and sent no email` | `102-ac54-rerun-settled.txt` |
| 103 | The controller envtest, by spec name | `Ran 53 of 53 Specs`, exit 0 | `103-controller-envtest.txt` |

Each group's final result is the last run that included it: 98 for the groups we didn't rerun, otherwise 98r5 or 98s4. No evidence file from 40 to 88 holds a `FAIL` line. Files 20 to 32 come from the build phase, before the gate.

### Acceptance criteria

Evidence file names are short: `71` means `71-generated-secret.txt`. "Evidence gap" means the check ran but its output isn't saved in the form the criterion asks for, so we don't mark it Verified.

| AC | Criterion | Status | Evidence |
|----|-----------|--------|----------|
| 1 | `make test` and `make lint` | Verified | 91 |
| 2 | envtest covers every bootstrap path as a named test | Verified. 101 names a passing spec for every onboarding path; a change to `spec.admin` after provisioning is now denied by CEL (decision 50), so that spec checks the denial rather than an ignored change. 103 names the seven generated-Secret specs (created before the child, kept and recreated, never overwritten, `SecretConflict`) and the ExtendedNamespace `mailEgress` and `operatorAccess` spec | 101, 103 |
| 3 | Errors are returned and requeued with a reason | Verified: the failure specs show `ProvisionFailed`, `ProvisionRejected` and `InvitationFailed`, each error names its step, and the next pass retries | 77, 101 |
| 4 | No Nexus name in the TLM operators | Verified. The grep's one match is `NEXUS_DIR` in the contract-fixture test, an environment variable that holds the app repository's path. It names no Nexus service, kind, group, endpoint or Secret, so it isn't a named exception. The names appear in the nexus blueprints | 100, 70 |
| 5 | Nexus tests and the store contract suite on both backends | Verified | 27, 28, 29, 30, 96 |
| 6 | `auth-jwt` created from the blueprint | Verified | 70, 71 |
| 7 | Created once, survives reconciles (decision 51) | Verified | 75 |
| 8 | A deleted `auth-jwt` comes back within 6 minutes | Verified | 75 |
| 9 | Owned by the Tenant, removed with it | Verified | 71, 87 |
| 10 | Auth consumes it | Verified | 71 |
| 11 | The key never leaves the Secret | Verified | 71, 82 |
| 12 | The bootstrap waits for TenantReady | Verified | 86 |
| 13 | The smoke check gates the bootstrap | Verified | 76 |
| 14 | One admin, created once | Verified | 72 |
| 15 | Status records each step once | Verified | 72, 86 |
| 16 | A second reconcile changes nothing | Verified | 75 |
| 17 | Restarts don't repeat a step | Verified: three restart points on kind; in envtest, six restart points with a fresh manager and the invite-window fault | 75, 76, 77, 101 |
| 18 | Idempotency from persisted state only | Verified: each restart spec starts a fresh manager against a fake app that keeps only the app's persisted state | 101 |
| 19 | The bootstrap doesn't degrade the Tenant | Verified | 76, 77, 86 |
| 20 | Two Tenants bootstrap independently | Verified | 72, 82 |
| 21 | `POST /users` contract and caller limits | Verified | 74 |
| 22 | The single-use setup token | Verified | 72, 73 |
| 23 | The setup link's form and host | Verified | 73 |
| 24 | `POST /setup` sets the password | Verified | 74 |
| 25 | The token works once | Verified | 74 |
| 26 | Activation reaches the Tenant | Verified | 74, 78, 86 |
| 27 | The setup page and its headers (decision 53) | Verified | 74, 78 |
| 28 | No generated or emailed passwords | Verified | 73 |
| 29 | `POST /welcome` contract | Verified | 74 |
| 30 | The email's content in Mailpit | Verified | 73, 77 |
| 31 | The link in the email works | Verified | 74 |
| 32 | One email per Tenant | Verified | 73, 75 |
| 33 | No invite hook: the link goes to a Secret | Verified | 72, 73, 79 |
| 34 | Resend | Verified | 78, 86 |
| 35 | A mail outage retries without duplicates | Verified | 77 |
| 36 | Mailpit installed by `platform-up` | Verified | 20, 24, 70 |
| 37 | `platform-check` checks Mailpit | Verified | 25, 26, 95 |
| 38 | A `platform-up` rerun keeps Mailpit | Verified | 24, 99 |
| 39 | The Mailpit UI has no route | Verified | 26, 99 |
| 40 | No real mail leaves the cluster | Verified | 20 |
| 41 | `allow-egress-platform-mail` | Verified | 70, 79, 80 |
| 42 | Notification pods reach SMTP | Verified | 80 |
| 43 | Other tenant pods can't | Verified | 80 |
| 44 | No tenant reaches the Mailpit UI | Verified | 26, 80 |
| 45 | The new rules open nothing else; forged identities get 403 | Verified | 80, 88 |
| 46 | No admin personal data in logs | Verified | 20, 82 |
| 47 | No secrets in logs, traces or events | Verified | 32, 82, 83 |
| 48 | Minimal RBAC (decision 51) | Verified | 80, 85 |
| 49 | Metrics with the `tenant` label | Verified | 83 |
| 50 | Traces with the `tenant` attribute | Verified | 83 |
| 51 | The M6 and M7 e2e passes in full (decision 52) | Verified | 98, 98r5, 98s4 |
| 52 | The quiet period holds | Verified | 84 |
| 53 | Shipped objects pass validation | Verified | 31, 61 |
| 54 | Fresh install and a rerun | Verified: before and after a second `make platform-up`, four settled Tenants and the Mailpit total of 20 are identical | 90b, 95, 99, 102 |
| 55 | `docs/progress.md` records milestone 8 | Verified | this section |
| 56 | `spec.admin` is frozen | Verified | 76, 81 |
| 57 | `setupPath` and the reserved names | Verified | 81 |

Every criterion has saved evidence, so milestone 8 is Verified.

## Open questions

Design gaps found before milestone 1 are settled in docs/adr/0001-design-clarifications.md (decisions 1–55).

Parked: cross-tenant discoverability, which replaces cross-tenant communication (ADR 0001 decision 36) and needs its own design.

From milestone 8:
1. Should we add a durable invite timestamp to Tenant status, so the `adminStatus` poll interval survives an operator restart?
2. Should we fix the DNS stall for the whole platform by stopping CoreDNS from forwarding `localdomain` upstream?
3. Should we stop the cross-replica duplicate email with a shared idempotency store or a single notification replica (ADR 0001 decision 55)?
4. The milestone 8 commits and push are waiting for the owner's approval.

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

The tenant operator doesn't prune a generated Secret whose blueprint no longer applies.

The tenant operator can read any Secret in a tenant namespace by name (ADR 0001 decisions 45 and 51).

The welcome email is at-least-once in one crash window: the invite succeeds, and the operator stops before it records `invitationSent` (ADR 0001 decision 46).

A retry that reaches another notification replica can send a second email, because notification has no shared idempotency store (ADR 0001 decision 55).

A deleted generated Secret comes back only at the next requeue of a settled Tenant, up to 5 minutes later (ADR 0001 decision 50).

The `adminStatus` poll interval lives in the operator's memory. After an operator restart it starts from the `AdminProvisioned` condition's `lastTransitionTime`, so it polls less often than it would right after an invite.

On kind, `postgres-db-rw` has the same 10-second DNS stall that `SMTP_HOST` had before we made it absolute (ADR 0001 decision 54).
