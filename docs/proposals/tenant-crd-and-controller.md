# TLM: Tenant CRD and controller

## Example resource

```yaml
apiVersion: tlm.quantaspace.com/v1alpha1
kind: Tenant
metadata:
  name: anthropic
  labels:
    beta: "true"
spec:
  displayName: Anthropic
  subdomain: anthropic        # becomes anthropic.<rootDomain>
  plan: subscription          # free | subscription
  features:                   # keyed by ServiceBlueprint name
    video-calls:
      enabled: true
      parameters:
        maxParticipants: 50
    search:
      enabled: false          # overrides an optOut blueprint default
  admin:
    firstName: Jane
    lastName: Doe
    email: admin@example.com
```

The root domain, for example `slack.com`, comes from operator config through a flag or env var, not from the spec.

## Spec fields

- `displayName` (string, required)
- `subdomain` (DNS label, required, immutable, unique across tenants)
- `plan` (free or subscription, defaults to free)
- `features` (map keyed by ServiceBlueprint name). Each entry has `enabled` (bool, optional; when it's omitted, the blueprint's `defaultEnablement` applies) and `parameters` (a free-form object, passed to the child CR through the blueprint's `valueMapping`).
- `admin.firstName`, `admin.lastName`, `admin.email` (required; the CRD checks the email's shape and length, and the webhook validates it fully). `spec.admin` is frozen once `status.adminProvisioned` is true, because the app's admin was created from these values and TLM can't change an app's user. A CEL transition rule on the Tenant CRD enforces this, so it holds without the webhook, and the validating webhook denies the change too (ADR 0001 decisions 48 and 50).
- `metadata.labels`: matched against each blueprint's `tenantSelector`.
- `metadata.annotations["tlm.quantaspace.com/resend-invite"]`: any value that differs from `status.inviteResendHandled` asks for one new setup link and invitation. See Onboarding.

## Status

- `phase`: Pending, Provisioning, Ready, Degraded or Deleting. It's Ready exactly when the TenantReady condition is True.
- `url`: for example `https://anthropic.slack.com`
- `services[]`: name, ready replicas, desired replicas
- `adminProvisioned`, `invitationSent` and `adminActivated` (bools), so each onboarding step runs only once. `adminActivated` never goes back to false.
- `inviteResendHandled`: the last resend annotation value the operator acted on, at most 253 characters. A longer value is recorded as `sha256:<hex digest>`.
- `invitationSentAt` (time): when the app last accepted an invitation, the first one or a resend. It is written in the same status patch as `invitationSent: true`, and kept afterwards, also once the admin is active. The `adminStatus` poll interval is measured from it.
- `conditions[]`:
  - NamespaceReady
  - `<Blueprint>ServiceReady`, one per applicable blueprint. The name is the blueprint name in PascalCase, split on `-` and `.`, followed by `ServiceReady`: `auth` gives `AuthServiceReady`, `video-calls` gives `VideoCallsServiceReady`, and `realtime-gateway` gives `RealtimeGatewayServiceReady`. The api package's `ServiceReadyConditionType(blueprintName)` builds these names.
  - IngressReady
  - TenantReady, True only when NamespaceReady, every `<Blueprint>ServiceReady` and IngressReady are all True.
  - AdminProvisioned, written only by the onboarding controller. TenantReady and `phase` never look at it, so a failing bootstrap leaves the Tenant Ready.

    | Status | Reason | When |
    | --- | --- | --- |
    | False | WaitingForTenantReady | TenantReady isn't True in the stored status |
    | False | NoProvisionHook | No applicable blueprint declares `provisionAdmin`. No hook is ever called |
    | False | OnboardingHookConflict | Two applicable blueprints declare the same hook |
    | False | SmokeCheckFailed | The `GET <setupPath>` through the Gateway didn't return 200 |
    | False | ProvisionFailed | `provisionAdmin` returned 5xx, timed out or failed in transport |
    | False | ProvisionRejected | `provisionAdmin` returned 4xx. The message carries the app's error code |
    | False or True | SecretConflict | A `tlm-admin-invite` Secret exists that this Tenant doesn't control |
    | True | InvitationPending | The admin exists and the invitation isn't sent yet |
    | True | InvitationFailed | `inviteAdmin`, or a token reissue, failed |
    | True | InvitationSent | `inviteAdmin` accepted the invitation |
    | True | InvitationNotSent | No `inviteAdmin` hook. The message names the Secret that holds the link |
    | True | AdminActivated | The admin finished setup |
- `observedGeneration`

## Reconcile flow

1. Add the finalizer if it's missing.
2. Create the `ExtendedNamespace` CR for `tenant-<name>`. Wait until the extended namespace operator reports it Ready, with the prerequisites and certificates in place.
3. List all `ServiceBlueprint` objects and resolve which apply to this tenant. A blueprint applies when the plan is eligible, the `tenantSelector` matches, and the feature is enabled, either by the tenant's own `features.<name>.enabled` or by the blueprint's `defaultEnablement`.
4. Build the dependency graph from `dependsOn`, and reject cycles.
5. Walk the graph in order. For each blueprint whose dependencies are Ready, create or update its target CR in the tenant namespace, with values computed by `valueMapping`. Blueprints with unready dependencies wait for the next reconcile.
6. Delete child CRs whose blueprint no longer applies. Their Helm operators uninstall the releases.
7. Ensure one HTTPRoute for each blueprint that declares `spec.ingress`, named after the blueprint, for `<subdomain>.<rootDomain>` and attached to the shared Gateway, plus a BackendTLSPolicy for each routed Service. Delete the routes of blueprints that no longer apply (ADR 0001 decisions 35 and 39).
8. Admin bootstrap, if it hasn't happened yet. A separate controller runs it; see Onboarding below.
9. Roll up each child CR's readiness condition, as named in its blueprint, into `status.services[]` and that blueprint's `<Blueprint>ServiceReady` condition. Then set TenantReady from NamespaceReady, every `<Blueprint>ServiceReady` and IngressReady.

Before step 5 creates a blueprint's child CR, the reconciler creates each of the blueprint's `generatedSecrets` in the tenant namespace, with 32 random bytes encoded as base64url, if it's absent. It never changes a value that exists. It also passes the blueprints that declare `platformEgress: [mail]` to the ExtendedNamespace as `spec.mailEgress`, and the blueprints that declare onboarding hooks, with their hook ports, as `spec.operatorAccess`.

Set owner references on every child CR. Use server-side apply so reconciles are idempotent. Child kinds aren't known at compile time, so the operator works with `unstructured` objects and starts a watch for each target kind it finds in the catalog. It also watches `ServiceBlueprint` objects, so a new or changed blueprint re-queues every Tenant. A settled Tenant is reconciled again every 5 minutes. We don't watch Secrets, because the operator may not `list` them, so a generated Secret someone deleted comes back within that window (ADR 0001 decision 50).

## Onboarding

The controller `tenant-onboarding` runs step 8. It watches Tenants and re-queues every Tenant on a ServiceBlueprint event, because a hook can appear later. It reads the Tenant and the Secret `tlm-admin-invite` live from the API server, runs up to 4 Tenants at once, and backs off a failing Tenant from 2 seconds up to 5 minutes. Each write is a status merge patch with an optimistic lock, as field owner `tlm-tenant-onboarding`, and it touches only `adminProvisioned`, `invitationSent`, `invitationSentAt`, `adminActivated`, `inviteResendHandled` and the AdminProvisioned condition. On a conflict it re-reads and re-applies only the field it is recording, so a hook call that already succeeded is never repeated. It doesn't resync settled Tenants: after the invitation it requeues only to poll `adminStatus`, at clamp(age/10, 30s, 10m), age being the time since `invitationSentAt` (or the AdminProvisioned condition's `lastTransitionTime`, if later or if `invitationSentAt` is unset). It keeps no onboarding state in memory, so a restart changes no interval.

The steps are smoke_check, `provisionAdmin`, `inviteAdmin`, then `adminStatus` polling, and each runs from persisted state. `docs/architecture.md` (Onboarding) describes them, the resend annotation and the `tlm-admin-invite` Secret, and `docs/bring-your-own-app.md` specifies the HTTP contract.

## Webhooks

- Defaulting: the plan defaults to free.
- Validation: every `features` key must match a registered blueprint. Blueprint names are DNS labels, so a feature key is one too, such as `video-calls`. Features must be eligible for the plan, so subscription-only blueprints are rejected on free. The subdomain can't change and must be unique, and the admin email must be valid. Parameters are validated against the blueprint's optional parameter schema.
- Dependencies: a feature can't be disabled while an applicable blueprint depends on it, and a blueprint can't be enabled when a dependency of it wouldn't apply to the Tenant (ADR 0001 decisions 4 and 43).
- Admin freeze: any change to `spec.admin` is denied once `status.adminProvisioned` is true (ADR 0001 decision 48).
- Reserved names: a ServiceBlueprint name can't start with `tlm-` or equal `default` or `otel-collector`, and a `generatedSecrets` name can't start with `tlm-` or end in `-tls`, which would collide with a service's certificate Secret. CEL rules on the CRD enforce both, so they hold without the webhook. The extended namespace operator also refuses reserved service names, so the rule holds even for an ExtendedNamespace written by hand (ADR 0001 decision 50).
- Onboarding: the webhook requires `provisionAdmin.setupPath` to be one of the blueprint's `Exact` ingress paths, and a CEL rule keeps `provisionAdmin.fields` from overriding `firstName`, `lastName`, `email` or `reissueSetupToken`. No admission rule checks that at most one applicable blueprint declares each hook; the onboarding controller reports a clash as `OnboardingHookConflict` and calls no hook.
- Blueprint names: a ServiceBlueprint name matches `^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$` and has at most 63 characters, so it has no dots, no repeated hyphens and no segment that starts with a digit. The ServiceBlueprint CRD enforces this on `metadata.name`, so it holds without a webhook, and two blueprints can never share a `<Blueprint>ServiceReady` condition (ADR 0001 decision 41).
- Subdomain conflicts: two Tenants created at the same moment can both pass the uniqueness check. The tenant operator therefore gives the host only to the oldest Tenant that claims it, by `creationTimestamp` and then by name, and every other claimant shows `IngressReady=False` with reason `SubdomainConflict` until the holder is deleted, or until the claimant is deleted and created again with a free subdomain, because the subdomain stays immutable (ADR 0001 decision 42).

## Deletion

The finalizer deletes the ExtendedNamespace CR, which removes the namespace, waits for it to be gone, and then removes the finalizer.

## RBAC

Tenants and their status, ServiceBlueprints (read only), ExtendedNamespaces and HTTPRoutes (`gateway.networking.k8s.io`). The operator has no cluster-wide Secret access, because that would reach the root CA key in `platform-pki`. A ClusterRole, `tlm-tenant-operator-tenant-secrets`, with `get`, `create`, `patch` and `delete` on Secrets and no `list` or `watch`, is bound only inside tenant namespaces, by a RoleBinding the extended namespace operator creates (ADR 0001 decision 45). That covers the generated Secrets and `tlm-admin-invite`. For child CRs, the operator needs create, update, delete and watch on each target API group, which is `nexus.quantaspace.com` by default. Adopters who register kinds in their own group grant that through an extra ClusterRole bound to the operator's service account. Permissions for Deployments, Services, HPAs and PDBs belong to the Helm operators.

## Service CRs

The tenant operator creates one service CR per service in `tenant-<name>`. Each spec holds only the values that differ from the chart defaults.

```yaml
apiVersion: nexus.quantaspace.com/v1alpha1
kind: AuthService
metadata:
  name: auth
  namespace: tenant-anthropic
spec:
  tenantName: anthropic
  replicaCount: 2
  autoscaling:
    enabled: true
    minReplicas: 2
    maxReplicas: 10
    targetCPUUtilizationPercentage: 70
  podDisruptionBudget:
    enabled: true
```

The status roll-up maps each CR's Helm release status (deployed or failed) and its ready replicas into `status.services[]`, and into that blueprint's `<Blueprint>ServiceReady` condition, such as `AuthServiceReady` for the `auth` blueprint. A service counts as ready only when its readiness condition is True, every workload of its release has rolled out, and its CR isn't Irreconcilable (ADR 0001 decision 34).
