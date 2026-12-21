---
title: "TLM: Tenant Lifecycle Management on Kubernetes"
description: "How we built a Kubernetes platform that turns one Tenant resource into an isolated, routed, observable copy of an app, and added a seventh service to it without changing the platform."
date: 2026-12-21
---

# TLM: Tenant Lifecycle Management on Kubernetes

![The TLM walkthrough: the tenants nexus-free and nexus-premium created and followed to Ready, the premium admin signed in, a message posted and received on a websocket, the premium token refused by nexus-free, the search blueprint registered and the message found through search, both tenants deleted](../walkthrough/tlm-walkthrough.gif)

The recording above is `hack/walkthrough.sh`, rendered by `hack/record-walkthrough.sh`. It runs two tenants of Nexus side by side on a real domain: `nexus-free` on the free plan at `https://nexus-free.thequantaspace.com`, and `nexus-premium` on the subscription plan at `https://nexus-premium.thequantaspace.com`. Both are served with a public Let's Encrypt certificate, so no command in it needs `--cacert`. It signs the premium admin in and uses the app, shows that the premium token is refused by `nexus-free`, registers the search blueprint and finds the message through it, and then deletes both tenants and the blueprint again. The walkthrough took 143 s in the recording. The GIF is 1.17 MB (1,231,189 bytes, 40 frames) and plays for 53.3 s, because it caps every pause at 4 s (`.verification/m11-real-domain/53-gif-meta.txt`).

## The problem

A multi-tenant SaaS product gives each customer company its own copy of the app: its own namespace, its own data stores, its own certificates and its own subdomain. Doing that by hand, or with one script per service, ties the provisioning code to the app. Every new service means a change to the platform, and every platform change risks every tenant.

We wanted the opposite. The platform should know nothing about the app. The app should describe itself, and the platform should apply that description to every tenant that qualifies for it, keep it converged, and remove it cleanly.

## What TLM does

We declare a tenant as one cluster-scoped `Tenant` resource: a name, a subdomain, a plan, an admin and optional feature settings. TLM then:

1. Creates the tenant's namespace, `tenant-<name>`, with default-deny NetworkPolicies, a ResourceQuota and LimitRange sized by plan, and one ServiceAccount, Role and cert-manager Certificate per service.
2. Reads the ServiceBlueprint catalog, decides which services apply to this tenant by plan, label selector and feature flags, and creates one child resource per service in dependency order.
3. Waits until each service's Helm release has rolled out before it creates the services that depend on it.
4. Routes the tenant at `https://<subdomain>.<root-domain>` through the shared Envoy Gateway, with one HTTPRoute per service that serves public paths.
5. Creates the tenant's first admin through hooks the app declares, and sends a single-use setup link.
6. Rolls everything up into the Tenant's status, `phase` and conditions.
7. On delete, tears it all down behind a finalizer and reports what it is waiting for.

Nexus, a Slack-like chat app with services in Go, Python and Rust, is the reference app we deploy. TLM never names it.

## The architecture

```mermaid
flowchart TB
  subgraph platform["Platform (installed once)"]
    catalog["ServiceBlueprint catalog (the app registers it)"]
    tenant["Tenant"]
    top["Tenant operator (Go, controller-runtime)"]
    ens["ExtendedNamespace operator (Go)"]
    helm["App's Helm operators (one per kind)"]
    pki["cert-manager and platform-ca"]
    gw["Shared Envoy Gateway"]
  end
  subgraph ns["Namespace tenant-name"]
    pre["ServiceAccounts, Roles, Certificates, NetworkPolicies, quota"]
    crs["One child resource per applicable blueprint"]
    rel["Helm releases: Deployments, Services, HPAs, PDBs"]
    routes["HTTPRoutes and BackendTLSPolicies"]
  end
  top -- reads --> catalog
  top -- watches --> tenant
  top -- creates --> ens
  ens -- creates --> pre
  pki -- issues --> pre
  top -- creates --> crs
  top -- creates --> routes
  helm -- reconciles --> crs
  helm -- installs --> rel
  gw -- mutual TLS --> rel
  crs -. status .-> top
  top -. status .-> tenant
```

Two TLM operators do the work. The tenant operator turns each Tenant into an ExtendedNamespace, child resources and routes, and rolls their status up. The ExtendedNamespace operator turns the ExtendedNamespace into the namespace and its prerequisites. The app ships one Helm-based operator per service kind, which turns each child resource into a Helm release. Every hop inside the cluster is mutual TLS from one platform CA, including the Gateway to each service.

## Key decisions

ADR 0001 records 85 decisions. These shaped the platform most.

- **Blueprints, not code.** A ServiceBlueprint names a target kind, its dependencies, the plans it is eligible for, whether it is on by default, how Tenant and plan values map to the child's Helm values, the readiness condition to wait for, and the public paths it serves. The tenant operator resolves the target kind through API discovery at run time and starts a watch the first time it sees it, so a new kind needs no rebuild and no restart. Feature flags on the Tenant are keyed by blueprint name, so a new service's flag needs no schema change either.
- **One route per blueprint.** We first built one HTTPRoute per tenant. Adding a service shifted Envoy's cluster indexes for the services after it, and for a moment Envoy paired those clusters with the wrong backend TLS context: the first requests to unrelated paths got 503. One route per blueprint keeps each service's routing independent of every other service (decision 39).
- **Ready means rolled out.** A Helm operator reports `Deployed` before the release's pods are Ready. We treat a service as ready only when its readiness condition is True and every Deployment and StatefulSet of its release has rolled out (decision 34), and we tell Provisioning from Degraded by reading rollout progress from persisted status, so a restarted operator reaches the same phase (decision 40).
- **Onboarding hooks over mutual TLS.** The app declares `provisionAdmin`, `inviteAdmin` and `adminStatus` hooks on its blueprints, and TLM calls them through one versioned HTTP contract. The tenant operator authenticates with a client certificate whose DNS name no tenant service can ever hold, because blueprint names have no dots. Every hook is idempotent on its key, so TLM can retry after any crash (decisions 45 to 50).
- **Webhooks that share the reconciler's code.** The validating webhooks reject an unknown feature, a disabled dependency, a taken subdomain, or a reserved name, using the same applicability code the reconciler runs, so admission and reconciliation can't disagree (decisions 41 to 43).
- **A finalizer that waits and never forces.** Deleting a Tenant deletes its ExtendedNamespace in the foreground and keeps the Tenant, in `phase: Deleting`, until the namespace is really gone. We never remove another controller's finalizer: a stuck app operator turns the Tenant `DeletionBlocked` and waits for a person (decisions 60 to 63).

## The app on top

Nexus started as stubs that answered 501 and named themselves, which was enough to prove routing, onboarding and deletion. In milestone 10 we made it a working app, without changing TLM, so that the walkthrough shows what a tenant actually gets (decision 76):

1. The admin opens the setup link from the welcome email and finishes setup at auth's `/setup`.
2. `POST /login` at auth returns a JWT signed with HS256 and the tenant's own key, the Secret `auth-jwt` that TLM generated from the auth blueprint. The token lasts an hour and carries a user ID, the tenant and a role, but no email or name (decision 77).
3. With that token, the admin creates a channel at workspace, which keeps channels and members in the tenant's Postgres. One Tenant is one workspace, and its channels are public inside it (decision 80).
4. A websocket on the realtime gateway's `/ws` subscribes to the tenant's channels.
5. `POST /messages` stores the message in messaging's Postgres database and hands it to the realtime gateway, which publishes it through the tenant's Redis, so every gateway replica pushes it to its sockets (decision 81).
6. Search finds the message by asking messaging, which keeps a full-text index (decision 79).

Every other service verifies the token locally with the same key, so one tenant's token fails on every other tenant. The data lives in the stores TLM already provisions for each tenant: one Postgres database per service and one Redis. The `search` group's new step checks this on two tenants, the free `romeo` and the subscription `tango`: persistence across a restart, isolation between them, the websocket on both of tango's replicas, video's participant cap and search. In the gate, all 37 app-flow checks and all 11 isolation checks passed (`.verification/m10-demo-and-docs/74-app-flow.txt`, `.verification/m10-demo-and-docs/75-app-isolation.txt`).

Once the services answered real requests, a 501 body could no longer prove which service a request reached. Every Nexus response now carries `X-Nexus-Service: <service>`, including its 401s and 404s, and Envoy's own answers don't. A header means the request reached that service; no header means it never left the Gateway (decision 78).

## The seventh service

The test of "the platform knows nothing about the app" is adding a service without touching the platform. In milestone 10 we added `search` to Nexus, and changed no TLM product code, manifest or API (decision 70).

Everything lives in the Nexus repository:

1. **The service.** `services/search`, a Go service with mutual TLS on 8443 and health and metrics on 9090. `GET /search?q=…` checks the caller's JWT, forwards it over mutual TLS to messaging's internal search endpoint, and returns the matching messages. Search keeps no data of its own, so it needs no database (decision 79). Its answers carry `x-nexus-service: search`, which proves the route reached it.
2. **The chart and the operator.** `charts/search` and `operators/helm/search`, a Helm operator for the kind `SearchService`.
3. **The grant.** Two lines in Nexus's ClusterRole for the tenant operator: `searchservices` and `searchservices/status`. TLM's own role names no app kind.
4. **The blueprint.** It depends on auth, for the signing key, and on messaging, which it queries. It is on by default on both plans, and routes one path:

   ```yaml
   ingress:
     - {path: /search, pathType: Exact, servicePort: 8443}
   ```

We keep it in `blueprints/extra/`, outside the default catalog, so registering it is a deliberate act and the earlier tests' expectations stay as they were (decision 69). Registering it is one command:

```sh
kubectl apply --server-side -f blueprints/extra/search.yaml
```

Every eligible tenant then gets search in its ExtendedNamespace, a `SearchService` once auth and messaging are ready, and one new HTTPRoute, while none of its other objects changes. Opted-out tenants get nothing. `kubectl delete serviceblueprint search` prunes it all again.

One thing we learned: the app must install its operator, and so its CRD, before it registers the blueprint. If the blueprint comes first, its tenants report `TargetKindNotServed` and go Degraded. TLM re-reads API discovery on every pass, so it would pick the kind up without a restart, but nothing triggers a pass when the CRD arrives, and the failing pass waits on the workqueue backoff, which doubles up to 1000 s. In envtest, a label change on the blueprint created the child 106 ms later (`.verification/m10-demo-and-docs/30-envtest-specs.txt`). We wrote that rule into the app guide rather than add a CRD watch (decision 71).

## A real domain

By default, TLM serves tenants under `127.0.0.1.nip.io` with a wildcard certificate from its own CA. That needs no DNS setup, and it is what every script in the repository uses unless we tell it otherwise. For the recording we wanted what a customer would see, so in milestone 11 we served the two tenants on the owner's domain, `thequantaspace.com`:

- `nexus-free` (plan free, workspace at 1 replica) at `https://nexus-free.thequantaspace.com`
- `nexus-premium` (plan subscription, workspace at 2 replicas) at `https://nexus-premium.thequantaspace.com`

Both hosts share one Let's Encrypt wildcard certificate for `*.thequantaspace.com` on the shared Gateway. cert-manager gets it with the DNS-01 challenge through Cloudflare, from the local kind cluster. DNS-01 needs only outbound HTTPS to Let's Encrypt and the Cloudflare API, so nothing has to reach the laptop. Two A records point the hosts to `127.0.0.1`, so a browser on the same machine reaches them.

We kept three things out of the repository (decision 85):

1. **The Cloudflare token.** It lives in GCP Secret Manager. `make platform-up` pipes it from `gcloud` straight into a Kubernetes Secret, so it never sits in a file, an argument or a log. We didn't add the External Secrets Operator, because it would be a new controller and a new download to sync one Secret.
2. **The ACME account email.** It comes from GCP Secret Manager the same way, and `--render-only` prints it as `<redacted>`.
3. **The domain itself.** Scripts read it from `TLM_ROOT_DOMAIN` at run time. Only the recording and the docs that describe it name it.

We issued from Let's Encrypt staging first, because production allows 5 duplicate certificates a week, and then reissued from production. cert-manager checks the TXT record against `1.1.1.1` and `8.8.8.8` directly, because the kind DNS chain can cache a negative answer. From its CertificateRequest to Ready, the staging certificate took 81 s, and the production one 80 s (`.verification/m11-real-domain/11-cert-staging.txt`, `.verification/m11-real-domain/12-up-prod.txt`). `openssl s_client` against `nexus-premium.thequantaspace.com`, with only the system trust store, showed the chain from Let's Encrypt `YR1` through `Root YR` to `ISRG Root X1`, the SAN `*.thequantaspace.com`, and `Verify return code: 0 (ok)` (`.verification/m11-real-domain/13-tls-prod.txt`).

## How we tested it

We tested at three levels, and we kept the evidence for every claim in a per-milestone directory under `.verification/`, which git ignores.

- **Envtest.** The controllers run against a real API server and etcd with no cluster. Every reconcile path has a spec: create, update, dependency not ready, delete, and the failure paths. In milestone 10 we added specs for a CRD installed after the manager started, a routed blueprint onboarded onto a Ready tenant, and four onboarding edge cases. Each of the five targeted specs fails when we break the line it covers, and passes again once we restore it (`.verification/m10-demo-and-docs/32-mutation.txt`). `make cover-check` holds every package to a statement-coverage floor: the tenant controller went from 89.0% to 91.0% and onboarding from 88.7% to 92.6% (`.verification/m10-demo-and-docs/31-coverage.txt`). The gate measured 91.0% and 92.0% (`.verification/m10-demo-and-docs/10-tlm-test-lint.txt`).
- **The kind e2e.** `hack/tenant-e2e.sh` drives real Tenants on a local kind cluster, group by group, from the PKI to deletion, and checks routing through the Gateway with real requests. The full run, with the `search` group last, gave 1397 PASS and 0 FAIL in 5953 s, about 99 minutes (`.verification/m10-demo-and-docs/19-tenant-e2e.txt`, `.verification/m10-demo-and-docs/69-e2e-summary.txt`). Every group also scans its own evidence for secrets and personal data.
- **Fresh-cluster gates.** Each milestone ends with one gate on a new cluster: unit and envtest, lint, the Nexus suites, `make platform-up` from nothing, the image builds, the operator suite, the full e2e, and a second `make platform-up` that must change nothing. In milestone 10 the Nexus operator suite passed all 198 of its checks (`.verification/m10-demo-and-docs/23-nexus-operator-test.txt`), and the single-tenant walkthrough of that milestone ran twice in a row in 126 s and 117 s, against a target of 210 s (`.verification/m10-demo-and-docs/21-demo-runs.txt`). In milestone 11 the two-tenant walkthrough ran twice in 118 s and 130 s (`.verification/m11-real-domain/21-walkthrough-runs.txt`). Both runs passed but printed a harmless `grep` error from a race on the websocket's header file. We fixed that line before we recorded, and the recording's run took 143 s.

Most gate failures we hit were in the tests or the host, not the product: waits that ran out while the laptop slept, and one test cluster that ran out of pods. The single kind node's default limit of 110 pods was too few for the full e2e plus search on every tenant, so we raised it to 250 (`deploy/kind/cluster.yaml`, decision 75). On the old cluster, that limit was the one failure in the `search` group (`.verification/m10-demo-and-docs/iter/69-e2e-summary.txt`). In the milestone 10 gate, the second `make platform-up` failed once on an existing DNS probe that allows 1 s on a busy node, and passed when we ran it again; we left the check as it is (`.verification/m10-demo-and-docs/iter/20-platform-up-rerun-dns-flake.txt`, `.verification/m10-demo-and-docs/20-platform-up-rerun.txt`).

## Limitations and what's next

- **A small app.** Nexus has one workspace per tenant, public channels and no direct messages. Its tokens last an hour with no refresh or revocation, and the signing key never rotates, because TLM never overwrites a generated Secret (decisions 77 and 80). Search covers messages only, through messaging's index.
- **Install order.** A blueprint registered before its CRD waits on the backoff until something changes it (decision 71).
- **The root CA doesn't rotate.** cert-manager renews every service certificate, but replacing the root needs a trust bundle we haven't built (decision 17).
- **Stuck deletions wait for a person.** That is deliberate (decision 61), but a broken app operator can hold a tenant and its subdomain until someone acts.
- **One kind node.** We have run TLM only on a single-node kind cluster. A multi-node cluster is next.
- **The full e2e needs the platform CA.** `hack/tenant-e2e.sh` trusts `platform-ca` with `--cacert`, so we run it on the default `127.0.0.1.nip.io` setup, not under the Let's Encrypt issuer (decision 85).
- **Cross-tenant features.** Tenants are fully isolated. Something like cross-tenant discoverability needs its own design (decision 36).

The design lives in the repository: [the architecture](../architecture.md), [bringing your own app](../bring-your-own-app.md), [the decisions](../adr/0001-design-clarifications.md) and [the progress log](../progress.md). The code is at [github.com/thequantaspace/tlm-platform](https://github.com/thequantaspace/tlm-platform) and [github.com/thequantaspace/nexus](https://github.com/thequantaspace/nexus).
