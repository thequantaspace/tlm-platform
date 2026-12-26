# TLM API reference

TLM serves three cluster-scoped kinds in `tlm.quantaspace.com/v1alpha1`: `Tenant`, `ServiceBlueprint` and `ExtendedNamespace`. The Go types are in `api/v1alpha1`, and the generated CRDs are in `config/crd/bases`. [The architecture](architecture.md) explains how the operators use them.

## Tenant

A Tenant is one customer. You write its spec, and the tenant operator writes its status.

```yaml
apiVersion: tlm.quantaspace.com/v1alpha1
kind: Tenant
metadata:
  name: acme
  labels:
    beta: "true"
spec:
  displayName: Acme
  subdomain: acme             # served at https://acme.<rootDomain>
  plan: subscription          # free | subscription, default free
  features:                   # keyed by ServiceBlueprint name
    video-calls:
      enabled: true
      parameters:
        maxParticipants: 50
    search:
      enabled: false          # overrides an optOut blueprint
  admin:
    firstName: Jane
    lastName: Doe
    email: admin@acme.example.com
```

The root domain is not in the spec. It comes from the tenant operator's config (`rootDomain`, the flag `--root-domain` or `TLM_ROOT_DOMAIN`), and defaults to `127.0.0.1.nip.io`.

### Metadata

| Field | Rules |
| --- | --- |
| `metadata.name` | A DNS label of at most 56 characters, so that `tenant-<name>` is a namespace name. Enforced by the CRD. |
| `metadata.labels` | Matched against each blueprint's `eligibility.tenantSelector`. |
| `metadata.annotations["tlm.quantaspace.com/resend-invite"]` | Any value that differs from `status.inviteResendHandled` asks for one new setup token and invitation. |
| `metadata.finalizers` | The tenant operator adds `tlm.quantaspace.com/cleanup`. |

### Spec

| Field | Type | Required | Rules |
| --- | --- | --- | --- |
| `displayName` | string | yes | At least 1 character. |
| `subdomain` | string | yes | A DNS label of at most 63 characters. Immutable (CRD). Unique across Tenants (webhook, and oldest wins in the operator). |
| `plan` | `free` or `subscription` | no | The CRD defaults it to `free`. |
| `features` | map of blueprint name to `FeatureSpec` | no | Every key must name a registered ServiceBlueprint (webhook). |
| `features.<name>.enabled` | bool | no | Overrides the blueprint's `defaultEnablement` when set. |
| `features.<name>.parameters` | object | no | Checked against the blueprint's `spec.parameters`. Passed to the child CR through `valueMapping`. |
| `admin.firstName`, `admin.lastName` | string | yes | At least 1 character. |
| `admin.email` | string | yes | At most 254 characters. The CRD checks the shape, and the webhook requires a plain `local@domain` address. |

`spec.admin` can't change once `status.adminProvisioned` is true, because the app's admin was created from these values. A CEL transition rule on the CRD and the webhook both enforce this.

### Status

| Field | Meaning |
| --- | --- |
| `phase` | `Pending`, `Provisioning`, `Ready`, `Degraded` or `Deleting`. `Ready` exactly when TenantReady is True. |
| `url` | `https://<subdomain>.<rootDomain>`. Empty while another Tenant holds the subdomain. |
| `services[]` | Per applicable blueprint: `name`, `readyReplicas`, `desiredReplicas`, summed over the release's Deployments and StatefulSets. |
| `adminProvisioned` | True once `provisionAdmin` created the admin. |
| `invitationSent` | True once `inviteAdmin` accepted the invitation. A resend sets it back to false. |
| `invitationSentAt` | When the app last accepted an invitation. Written in the same patch as `invitationSent: true`, and never cleared. |
| `adminActivated` | True once the app reports the admin `active`. Never goes back to false. |
| `inviteResendHandled` | The last resend annotation value acted on, at most 253 characters. A longer value is stored as `sha256:<hex digest>`. |
| `observedGeneration` | The generation the status was computed for. |
| `conditions[]` | See below. |

### Conditions

| Type | Written by | Meaning |
| --- | --- | --- |
| `NamespaceReady` | tenant controller | The ExtendedNamespace is Ready. |
| `<Blueprint>ServiceReady` | tenant controller | One per applicable blueprint. The blueprint's service is ready. |
| `IngressReady` | tenant controller | Every HTTPRoute and BackendTLSPolicy is accepted. |
| `TenantReady` | tenant controller | True only when all of the above are True. |
| `AdminProvisioned` | onboarding controller | The admin bootstrap. TenantReady and `phase` never read it. |

`<Blueprint>ServiceReady` is the blueprint name split on `-` and `.`, each segment capitalized, followed by `ServiceReady`. `auth` gives `AuthServiceReady`, and `video-calls` gives `VideoCallsServiceReady`. `ServiceReadyConditionType` in `api/v1alpha1/tenant_types.go` builds it.

Reasons marked failure make the phase `Degraded`. The others are waits.

| Condition | Reason | Failure | When |
| --- | --- | --- | --- |
| NamespaceReady | `NamespaceReady` | | The ExtendedNamespace is Ready. |
| NamespaceReady | `NamespaceProvisioning` | | It is not Ready yet. |
| NamespaceReady | `NamespaceFailed` | yes | It reported a failure. |
| NamespaceReady | `NamespaceConflict` | yes | Another owner controls the ExtendedNamespace or `tenant-<name>`. |
| NamespaceReady | `Deleting` | | The Tenant is being deleted. |
| any of the three | `ApplyFailed` | yes | An API call failed. |
| ServiceReady | `ServiceReady` | | Ready condition True, not Irreconcilable, every workload rolled out. |
| ServiceReady | `ConditionNotTrue` | | The child CR's readiness condition isn't True yet. |
| ServiceReady | `WorkloadsNotReady` | | A Deployment, StatefulSet or `readinessKinds` object isn't ready. |
| ServiceReady | `DependenciesNotReady` | | Waiting for NamespaceReady or a `dependsOn` blueprint. |
| ServiceReady | `Irreconcilable` | yes | The child CR is `Irreconcilable=True`. |
| ServiceReady | `ManifestUnreadable` | yes | The release manifest can't be parsed. |
| ServiceReady | `BlueprintInvalid` | yes | The blueprint's `tenantSelector` is invalid. |
| ServiceReady | `DependencyCycle` | yes | The blueprint is in a `dependsOn` cycle. |
| ServiceReady | `DependencyNotApplicable` | yes | A dependency doesn't apply to this Tenant. |
| ServiceReady | `ValueMappingFailed` | yes | A `valueMapping` reference can't be resolved. |
| ServiceReady | `TargetKindNotServed` | yes | The API server doesn't serve the target kind. |
| ServiceReady | `ChildConflict` | yes | An object of the child's name exists and another owner controls it. |
| ServiceReady | `ParameterInvalid` | yes | A stored parameter no longer fits the blueprint's schema. The child CR is left as it was. |
| ServiceReady | `SecretConflict` | yes | A generated Secret exists that another owner controls. |
| IngressReady | `RouteAccepted` | | Every route and policy is accepted. |
| IngressReady | `NoIngressPaths` | | No applicable blueprint declares `spec.ingress`. True. |
| IngressReady | `RoutePending`, `BackendTLSPolicyPending` | | The Gateway hasn't processed the current generation. |
| IngressReady | `RouteNotAccepted`, `BackendTLSPolicyNotAccepted` | yes | The Gateway refused a route or policy. |
| IngressReady | `PathConflict` | yes | Two blueprints declare the same path. The first by name keeps it. |
| IngressReady | `RouteConflict` | yes | A route or policy of that name exists and another owner controls it. |
| IngressReady | `SubdomainConflict` | yes | An older Tenant holds the subdomain. |
| TenantReady | `TenantReady` | | Everything is ready. |
| TenantReady | `NamespaceNotReady`, `ServicesNotReady`, `IngressNotReady` | | What holds the Tenant back. |
| TenantReady | `Deleting` | | The finalizer is waiting. The message starts `deleting: `. |
| TenantReady | `DeletionBlocked` | | The deletion has waited longer than `--deletion-blocked-after`. |

| AdminProvisioned status | Reason | When |
| --- | --- | --- |
| False | `WaitingForTenantReady` | TenantReady isn't True in the stored status. |
| False | `NoProvisionHook` | No applicable blueprint declares `provisionAdmin`. No hook is called. |
| False | `OnboardingHookConflict` | Two applicable blueprints declare the same hook. No hook is called. |
| False | `SmokeCheckFailed` | `GET <setupPath>` through the Gateway didn't return 200. |
| False | `ProvisionFailed` | `provisionAdmin` returned 5xx, timed out or failed in transport. |
| False | `ProvisionRejected` | `provisionAdmin` returned 4xx. The message carries the app's error code. |
| False or True | `SecretConflict` | A `tlm-admin-invite` Secret exists that this Tenant doesn't control. |
| True | `InvitationPending` | The admin exists, and the invitation isn't sent yet. |
| True | `InvitationFailed` | `inviteAdmin`, or a token reissue, failed. |
| True | `InvitationSent` | `inviteAdmin` accepted the invitation. |
| True | `InvitationNotSent` | No `inviteAdmin` hook. The message names the Secret that holds the link. |
| True | `AdminActivated` | The admin finished setup. |

### Events

Events on a Tenant name Secrets and blueprints, never an email, a name or a token.

| Event | Type | When |
| --- | --- | --- |
| `GeneratedSecretCreated` | Normal | The operator created a blueprint's generated Secret. |
| `InvitationNotSent` | Normal | No `inviteAdmin` hook. Names the Secret that holds the link. |
| `ResendIgnored` | Normal | A resend was asked while the admin is active or not provisioned yet. |
| `DeletionStarted` | Normal | The stored phase first became Deleting. |
| `DeletionBlocked` | Warning | The stored TenantReady reason first became `DeletionBlocked`. |
| `DeletionCompleted` | Normal | The finalizer was removed. |

## ServiceBlueprint

A ServiceBlueprint registers one service of the app. The app writes it, and only the webhook and the CRD validate it. It has no status.

```yaml
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: video-calls
spec:
  target:
    apiVersion: nexus.quantaspace.com/v1alpha1
    kind: VideoService
  dependsOn: [auth, redis]
  eligibility:
    plans: [free, subscription]
    tenantSelector:
      matchLabels: {beta: "true"}
  defaultEnablement: optIn
  parameters:
    maxParticipants: {type: integer, default: 50, minimum: 2}
  valueMapping:
    tenantName: tenant.name
    replicaCount: plan.replicas
    autoscaling: plan.autoscaling
    maxParticipants: features.video-calls.parameters.maxParticipants
  readiness:
    condition: Deployed
  ingress:
    - {path: /rooms, pathType: PathPrefix, servicePort: 8443}
```

| Field | Type | Required | Rules |
| --- | --- | --- | --- |
| `metadata.name` | string | yes | Lowercase segments joined by single `-`, each starting with a letter, at most 63 characters. Not `default` or `otel-collector`, and not starting with `tlm-`. |
| `target.apiVersion` | string | yes | `<group>/<version>`, for example `nexus.quantaspace.com/v1alpha1`. |
| `target.kind` | string | yes | Starts with an uppercase letter, at most 63 characters. |
| `dependsOn` | list of blueprint names | no | Must be Ready first. Can't list the blueprint itself. |
| `eligibility.plans` | list of plans | yes | At least one. |
| `eligibility.tenantSelector` | label selector | no | Further restricts eligibility to Tenants whose labels match. |
| `defaultEnablement` | `optIn` or `optOut` | yes | Whether the service runs for an eligible Tenant that doesn't mention it. |
| `parameters` | map of name to `ParameterSpec` | no | Names are letters and digits starting with a letter. |
| `parameters.<p>.type` | `integer`, `number`, `string` or `boolean` | yes | |
| `parameters.<p>.default` | any | no | Required when the blueprint's own `valueMapping` reads the parameter (webhook). |
| `parameters.<p>.minimum`, `maximum` | integer | no | Only for `integer` and `number`, and `minimum` must not exceed `maximum`. One value for every plan. |
| `valueMapping` | map of string to string | no | Key: a dotted path in the child CR's spec. Value: a `tenant.`, `plan.` or `features.` reference, or a literal string. |
| `readiness.condition` | string | yes | The condition type on the child CR that means Ready, for example `Deployed`. |
| `ingress[]` | `path`, `pathType`, `servicePort` | no | `pathType` is `Exact`, `PathPrefix` or `RegularExpression`. Paths are unique within the list. |
| `onboarding.provisionAdmin` | `path`, `servicePort`, `setupPath`, `fields` | no | `setupPath` must be one of this blueprint's `Exact` ingress paths. `fields` holds at most 16 literal strings and can't set `firstName`, `lastName`, `email` or `reissueSetupToken`. |
| `onboarding.inviteAdmin`, `onboarding.adminStatus` | `path`, `servicePort` | no | `path` has no query or fragment. |
| `generatedSecrets[]` | `name`, `key` | no | At most 8. `name` is a DNS label that doesn't start with `tlm-` or end in `-tls`. |
| `platformEgress` | list | no | Today only `mail`. |

A blueprint that uses `onboarding` or `platformEgress` must put the label `tlm.quantaspace.com/service: <blueprint>` on its pods.

### valueMapping references

| Reference | Resolves to |
| --- | --- |
| `tenant.name` | The Tenant's name. |
| `plan.<key>` | The value of `<key>` for the Tenant's plan in the operator's plan table, with its type kept. |
| `features.<x>.enabled` | The Tenant's setting, or else whether blueprint `<x>`'s `defaultEnablement` is `optOut`. |
| `features.<x>.parameters.<p>` | The Tenant's value, or else the parameter's `default`. |
| anything else | The literal string, for example `auth.existingSecret: redis-auth`. |

### Applicability

A blueprint applies to a Tenant when all of these hold, in this order:

1. The Tenant's plan is in `eligibility.plans`.
2. If `tenantSelector` is set, the Tenant's labels match it.
3. The Tenant's `features.<name>.enabled` is true, or it is unset and `defaultEnablement` is `optOut`.

## ExtendedNamespace

The tenant operator writes one ExtendedNamespace per Tenant, named after it. You don't write it by hand.

| Field | Type | Rules |
| --- | --- | --- |
| `spec.tenantName` | string | A DNS label of at most 56 characters. Immutable. The namespace is `tenant-<tenantName>`. |
| `spec.plan` | plan | Picks the ResourceQuota and LimitRange. |
| `spec.services` | list of strings | At most 64 DNS labels. Each gets a ServiceAccount, Role, RoleBinding and Certificate. |
| `spec.mailEgress` | list of strings | A subset of `services`. Their pods may reach Mailpit's SMTP port. |
| `spec.operatorAccess[]` | `service`, `ports` | `service` is one of `services`, with 1 to 8 TCP ports. The tenant operator's pods may reach those ports. |
| `metadata.annotations["tlm.quantaspace.com/child-kinds"]` | string | Written by the tenant operator: every child kind it may have created, as sorted `<apiVersion>/<Kind>` values. |
| `status.conditions[]` | | One `Ready` condition. |
| `status.observedGeneration` | int | |

`Ready` reasons: `Ready`, `NamespaceConflict`, `NamespaceNotReady`, `CertificatesNotReady`, `ApplyFailed`, `APIServerEndpointsUnavailable`, `ReservedServiceName` and `Terminating`.

## Admission rules

The API server enforces the CRD rules on its own, so they hold without the webhook. These are their messages.

| Kind | Rule | Message |
| --- | --- | --- |
| Tenant | name length and pattern | `metadata.name must be a DNS label of at most 56 characters, so that tenant-<name> is a namespace name` |
| Tenant | admin freeze | `spec.admin can't change once status.adminProvisioned is true: the admin was provisioned from these values` |
| Tenant | subdomain | `subdomain is immutable` |
| ServiceBlueprint | name pattern | `metadata.name must be lowercase segments joined by single '-', each starting with a letter, at most 63 characters` |
| ServiceBlueprint | reserved names | `metadata.name is reserved: names starting with tlm-, default and otel-collector are already used by TLM and every tenant namespace` |
| ServiceBlueprint | self dependency | `spec.dependsOn must not list the blueprint itself` |
| ServiceBlueprint | generated Secret names | `Secret names starting with tlm- are reserved`, `Secret names ending in -tls are reserved for the blueprint's certificate Secrets` |
| ServiceBlueprint | provisionAdmin fields | `fields may not override TLM's request fields` |
| ServiceBlueprint | parameter names | `parameter names are letters and digits starting with a letter, so valueMapping can reference them` |
| ServiceBlueprint | parameter bounds | `minimum must be less than or equal to maximum`, `minimum and maximum apply only to integer and number parameters` |
| ExtendedNamespace | tenant name | `tenantName is immutable` |
| ExtendedNamespace | lists | `every mailEgress item must be one of spec.services`, `every operatorAccess service must be one of spec.services` |

The validating webhooks add the rules a schema can't express. They run on CREATE and UPDATE, skip objects being deleted, and fail closed. Each rule has an ID, which is the `rule` label of `tlm_webhook_denials_total`.

| ID | Kind | Denies |
| --- | --- | --- |
| `T-email` | Tenant | An admin email that isn't a plain `local@domain` address, with a dot-atom local part and a DNS domain. |
| `T-feature-unknown` | Tenant | A `features` key that names no ServiceBlueprint. |
| `T-feature-plan` | Tenant | An enabled feature whose blueprint isn't eligible on the Tenant's plan. |
| `T-feature-selector` | Tenant | An enabled feature whose `tenantSelector` doesn't match the Tenant's labels. |
| `T-param-none`, `T-param-unknown`, `T-param-null`, `T-param-type`, `T-param-min`, `T-param-max` | Tenant | Parameters for a blueprint with none, undeclared parameters, nulls, wrong types, and values out of bounds. |
| `T-dependency` | Tenant | An applicable blueprint that depends on one that won't apply, with the message `<dependency> is required by <dependents>, which apply to this Tenant` on `spec.features[<dependency>].enabled`. |
| `T-subdomain-unique` | Tenant | On create, a subdomain another Tenant uses, including one being deleted. |
| `T-admin-frozen` | Tenant | A change to `spec.admin` after `status.adminProvisioned`. |
| `B-reserved-name` | ServiceBlueprint | A reserved blueprint name. |
| `B-generated-secret-name` | ServiceBlueprint | A generated Secret named `tlm-*` or `*-tls`. |
| `B-onboarding-setup-path` | ServiceBlueprint | A `setupPath` that isn't one of the blueprint's `Exact` ingress paths. |
| `B-selector` | ServiceBlueprint | A `tenantSelector` that doesn't parse. |
| `B-vm-key`, `B-vm-collision`, `B-vm-ref`, `B-vm-own-param` | ServiceBlueprint | An invalid `valueMapping` key, two keys that are equal or where one is a dotted prefix of the other, a malformed reference or one to a blueprint name that isn't valid, and a reference to an undeclared parameter of the blueprint itself. |
| `B-param-default-needed`, `B-param-default` | ServiceBlueprint | A parameter that `valueMapping` reads without a default, and a default that doesn't fit its type or bounds. |
| `B-path`, `B-path-regex` | ServiceBlueprint | A path that the Gateway API would refuse, and a regular expression that doesn't compile as RE2. |

On update, the Tenant webhook denies only violations the old object didn't already have. The blueprint webhook never looks at Tenants, and gives warnings, not denials, for a `plan.<key>` that no plan defines and for a `features.<x>` that names no registered blueprint.

## Child CRs

For each applicable blueprint, the tenant operator creates one object of the blueprint's target kind in `tenant-<name>`, named after the blueprint, with a controller owner reference to the Tenant and the labels `app.kubernetes.io/managed-by: tlm-tenant-operator`, `tlm.quantaspace.com/tenant` and `tlm.quantaspace.com/service`. Its spec holds only the `valueMapping` results, and the Helm operator merges them over the chart's defaults. For the `auth` blueprint of `acme` on the subscription plan:

```yaml
apiVersion: nexus.quantaspace.com/v1alpha1
kind: AuthService
metadata:
  name: auth
  namespace: tenant-acme
spec:
  tenantName: acme
  replicaCount: 2
  autoscaling:
    enabled: true
    minReplicas: 2
    maxReplicas: 10
    targetCPUUtilizationPercentage: 70
  podDisruptionBudget:
    enabled: true
  podAntiAffinity:
    enabled: true
```

The tenant operator reads from each child CR: the condition that `readiness.condition` names, `Irreconcilable`, and `status.deployedRelease.manifest`, to find the release's Deployments, StatefulSets and `readinessKinds` objects.

## RBAC

| Subject | Role | Grants |
| --- | --- | --- |
| `tlm-system/tlm-tenant-operator` | ClusterRole `tlm-tenant-operator` | Tenants and their status and finalizers, ServiceBlueprints read only, ExtendedNamespaces, HTTPRoutes and BackendTLSPolicies, Deployments and StatefulSets read only, `get` on namespaces, events, TokenReviews and SubjectAccessReviews. |
| `tlm-system/tlm-tenant-operator` | Role `tlm-tenant-operator`, in `tlm-system` | For leader election: `get`, `list`, `watch`, `create`, `update` and `patch` on Leases, and `create` and `patch` on core events. |
| `tlm-system/tlm-tenant-operator` | ClusterRole `tlm-tenant-operator-tenant-secrets`, bound per tenant namespace | `get`, `create`, `patch` and `delete` on Secrets. No `list` or `watch`. |
| `tlm-system/tlm-tenant-operator` | ClusterRole `tlm-tenant-operator-readiness` | Read CloudNativePG Clusters. |
| `tlm-system/tlm-tenant-operator` | the app's ClusterRole, such as `tlm-tenant-operator-nexus` | `get`, `list`, `watch`, `create`, `patch` and `delete` on the app's kinds, and `get` on their status. |
| `tlm-system/tlm-extended-namespace-operator` | ClusterRole `tlm-extended-namespace-operator` | ExtendedNamespaces and their status, Namespaces, ServiceAccounts, Services, ResourceQuotas, LimitRanges, Roles, RoleBindings, NetworkPolicies and Certificates, `bind` on `tlm-tenant-operator-tenant-secrets`, and EndpointSlices in `default`. No Secrets. |
| `tlm-system/tlm-extended-namespace-operator` | Role `tlm-extended-namespace-operator`, in `tlm-system` | For leader election: the same as the Role `tlm-tenant-operator`. |

The manifests are `config/tenant/rbac/` and `config/extended-namespace/rbac/`, generated from the `+kubebuilder:rbac` markers in the controllers and in each operator's `main.go`.
