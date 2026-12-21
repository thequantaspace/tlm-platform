# CLAUDE.md (tlm)

This repository is TLM (Tenant Lifecycle Management), a Kubernetes platform that provisions isolated tenants and deploys apps into them through ServiceBlueprints. The design lives in `docs/`. Read `docs/architecture.md` (the TLM overview) and `docs/proposals/tenant-crd-and-controller.md` before writing any code.

## Ground rules

- The design docs are the source of truth. If the code needs something the docs don't cover, or the docs look wrong, stop and ask. Don't invent behaviour.
- TLM knows nothing about any specific app. Never hardcode a Nexus service name or kind in the tenant operator. Everything app-specific comes from ServiceBlueprints.
- API groups: `tlm.quantaspace.com/v1alpha1` for Tenant, ExtendedNamespace and ServiceBlueprint. Nexus kinds are in `nexus.quantaspace.com`.
- Operators are Go, built with Kubebuilder and controller-runtime. Reconcilers must be idempotent, use server-side apply, and set owner references.
- Secrets never go in specs, Helm values or logs.
- Write code and docs for human engineers: clear names, small functions, comments only where intent isn't obvious.

## Workflow: one milestone at a time

Work through the milestones in `docs/architecture.md`, in order. For each one:

1. **Read**: re-read the relevant sections of the design docs and list the exact acceptance criteria.
2. **Plan**: write a short plan in `docs/progress.md`, covering the files to create or change and the tests to add. Wait for approval if the plan departs from the design.
3. **Build**: implement the smallest change that meets the criteria.
4. **Test**: add unit tests and envtest controller tests. Every reconcile path needs a test: create, update, dependency not ready, delete.
5. **Review**: before calling it done, review your own diff against this checklist:
   - It matches the design doc, with no extra features.
   - It's idempotent, so a second reconcile changes nothing.
   - Errors are returned and requeued, never swallowed.
   - RBAC markers are minimal.
   - It holds no app-specific logic.
6. **Verify**: run `make test` and `make lint`, then `make platform-up` on a fresh kind cluster and `hack/platform-check.sh`. For tenant milestones, apply a sample Tenant from `deploy/samples/` and confirm the expected resources and status conditions.
7. **Record**: update `docs/progress.md` with what was done, how it was verified, and any open questions. Commit with a clear message.
8. **Move on** only when every check above passes. If something fails, fix it before starting the next milestone.

## Commands

- `make test`: unit and envtest tests
- `make lint`: golangci-lint
- `make platform-up`: kind cluster plus the full platform install
- `hack/platform-check.sh`: platform readiness check
- `make walkthrough`: `hack/walkthrough.sh` on a running cluster with Nexus installed: the Tenants `nexus-free` and `nexus-premium`, the premium admin's sign-in, a message and search, premium's token refused by `nexus-free`, then both deletions (`make record-walkthrough` regenerates `docs/walkthrough/`)
- `TLM_ROOT_DOMAIN=<domain> TLM_CLOUDFLARE_TOKEN_GCP_SECRET=projects/<project>/secrets/<name> TLM_ACME_EMAIL_GCP_SECRET=projects/<project>/secrets/<name> make platform-up`: the platform on a real domain with a Let's Encrypt wildcard; set `TLM_ACME_SERVER` to the staging directory first (README, "Run on a real domain")

## Definition of done

A milestone is done when its tests pass, the kind verification passes, the self-review checklist is clean, and `docs/progress.md` is updated.
