# Bring your own app

This guide is for an app team that wants TLM to deploy their app into every tenant and bootstrap each tenant's first admin. TLM knows nothing about any specific app. Everything app-specific comes from the ServiceBlueprints the app registers, and TLM calls the app only through the onboarding contract below. We use Nexus, the reference chat app, as the worked example, but nothing here depends on it.

## What an app provides

For each service:

1. A container image that serves mutual TLS on its port, using the certificate TLM issues it.
2. A Helm chart and a Helm-based operator for a custom resource kind, for example `AuthService`. The operator installs the release from the CR's `spec` and reports a readiness condition on the CR.
3. One ServiceBlueprint, which tells TLM when to create that CR and with what values.

TLM gives each service in `tenant-<name>` a ServiceAccount, a minimal Role, and a cert-manager Certificate from `platform-ca`, all named after the blueprint. The certificate's Secret is `<blueprint>-tls`. It holds `tls.crt`, `tls.key` and `ca.crt`, the platform root the service uses to verify peers, and its DNS SANs are `<blueprint>`, `<blueprint>.tenant-<name>.svc` and `<blueprint>.tenant-<name>.svc.cluster.local`. The chart should name its Service after the blueprint, because HTTPRoutes and onboarding hooks address `<blueprint>.tenant-<name>.svc`.

## ServiceBlueprints

A ServiceBlueprint is cluster-scoped, in `tlm.quantaspace.com/v1alpha1`. `docs/architecture.md` (Extensibility) covers `target`, `dependsOn`, `eligibility`, `defaultEnablement`, `parameters` and `ingress`. The fields that matter most to an app team are these.

- **Name.** Lowercase segments joined by single hyphens, each starting with a letter, at most 63 characters, so it has no dots. Names that start with `tlm-`, and the names `default` and `otel-collector`, are reserved, and the CRD rejects them.
- **valueMapping.** Maps a dotted path in the child CR's spec to a source. A value that starts with `tenant.`, `plan.` or `features.` is a reference, and keeps its type: `plan.replicas` is a number and `plan.autoscaling` an object. `features.<x>.enabled` falls back to the blueprint's `defaultEnablement`, and `features.<x>.parameters.<p>` to the parameter's `default`. Any other value is a literal string, for example `auth.existingSecret: redis-auth`.
- **readiness.** `readiness.condition` names the status condition on the child CR that means Ready. TLM rolls it up into `status.services[]` and the Tenant's `<Blueprint>ServiceReady` condition, and the Tenant is Ready only when every applicable blueprint is.
- **generatedSecrets.** Up to 8 `{name, key}` pairs. Before TLM creates the blueprint's child CR, it creates each Secret in the tenant namespace with 32 random bytes, base64url-encoded, under that key. It never overwrites an existing value, so a reconcile never rotates it, and a deleted Secret comes back within the 5-minute resync. Names that start with `tlm-` or end in `-tls` are reserved. The chart mounts the Secret by name; it never appears in the Tenant spec or in Helm values.
- **platformEgress.** Platform endpoints the blueprint's pods may reach through the tenant's default-deny NetworkPolicy. Today the only value is `mail`, the platform SMTP server.
- **onboarding.** The hooks described in the next section.

A blueprint that uses `platformEgress` or `onboarding` must put the label `tlm.quantaspace.com/service: <blueprint>` on its pods, so TLM's NetworkPolicies can select them.

## Onboarding hooks

Once a Tenant is Ready, TLM creates its first admin through hooks the app declares. A blueprint's `spec.onboarding` can declare up to three. At most one applicable blueprint may declare each hook; if two do, TLM reports `OnboardingHookConflict` and calls neither.

| Hook | Fields | What it does |
| --- | --- | --- |
| `provisionAdmin` | `path`, `servicePort`, `setupPath`, `fields` | Creates the admin as a pending account and returns a setup token |
| `inviteAdmin` | `path`, `servicePort` | Sends the admin the setup link |
| `adminStatus` | `path`, `servicePort` | Reports whether the admin has finished setup |

- `path` has no query or fragment, and `servicePort` is a port on the blueprint's own Service.
- `setupPath` is the page where the admin sets a password. It must be one of the blueprint's `Exact` ingress paths. TLM builds the setup link `https://<subdomain>.<rootDomain><setupPath>?token=<token>` from it, and before provisioning it sends `GET <setupPath>` through the shared Gateway, with no client certificate, and expects a 200.
- `fields` are up to 16 literal strings merged into the `provisionAdmin` body, such as `role: workspace-admin`. They can't override TLM's own fields.

Only `provisionAdmin` is required for onboarding to start. Without `inviteAdmin`, the setup link stays in the Secret `tlm-admin-invite` in the tenant namespace, under the key `setupURL`, for an operator to deliver by hand. Without `adminStatus`, TLM never learns that the admin finished setup.

TLM calls the hooks in this order: the smoke check, `provisionAdmin`, `inviteAdmin`, then `adminStatus` until the admin is active. It polls every tenth of the time since the last invitation, clamped between 30 seconds and 10 minutes. The annotation `tlm.quantaspace.com/resend-invite` on the Tenant, set to a new value, makes TLM call `provisionAdmin` again with `reissueSetupToken: true` and then `inviteAdmin` with the new link.

## The onboarding contract, version 1

TLM owns this contract. Every call goes to `https://<blueprint>.tenant-<name>.svc:<servicePort><path>` over mutual TLS 1.3, with `Accept: application/json`, and `Content-Type: application/json` when there is a body. TLM follows no redirects and reads at most 64 KiB of response. It ignores unknown response fields. Error responses are `{"error": "<code>"}`, where the code is lowercase letters, digits, `_` and `-`, at most 64 characters. TLM shows the code in the Tenant's condition; any other code shows as `unknown`.

### Status codes

| Response | How TLM treats it |
| --- | --- |
| The documented 2xx | Success |
| 4xx | Rejected. TLM records the app's error code in the condition. Only a person can fix it, but TLM keeps retrying with backoff up to every 5 minutes, and a change to the Tenant or a blueprint retries at once |
| 5xx, a timeout, or a dial or TLS failure | Unavailable. TLM retries with backoff from 2 seconds up to 5 minutes |

A hook that returns a 2xx the contract doesn't list for it, or a body TLM can't parse, is treated as rejected with code `invalid_response`.

TLM may call any hook more than once with the same request, after a crash, a timeout or a lost status write. Delivery is at least once (ADR 0001 decision 46). Every hook must therefore be idempotent on its `Idempotency-Key`: a replay must not create a second admin or send a different link.

### provisionAdmin

`POST <path>`, with header `Idempotency-Key: tlm-admin-<Tenant UID>`. The key is the same for every call about this Tenant's admin, reissues included.

```json
{"firstName": "Jane", "lastName": "Doe", "email": "admin@example.com", "reissueSetupToken": false, "role": "workspace-admin"}
```

| Response | Meaning |
| --- | --- |
| `201 {"state":"pending","setupToken":"<t>","setupTokenExpiresAt":"<RFC 3339>"}` | Created. A 201 without a token is rejected |
| `200 {"state":"pending"}` | Replay of the same key with no reissue asked. TLM then asks again with `reissueSetupToken: true`, because it never stored the first token |
| `200 {"state":"pending","setupToken":...,"setupTokenExpiresAt":...}` | Reissue. Every earlier token for this admin must now be invalid |
| `200 {"state":"active"}`, or `409 {"error":"already_active"}` | The admin has finished setup. TLM records the admin as provisioned and activated |
| 4xx with an error code | Rejected, for example `409 email_taken` (the email belongs to a user created under another key), `422 idempotency_key_reused` (the same key with a different email), `400 invalid_request` or `403 forbidden_client` |
| 5xx | Unavailable |

TLM treats the token as opaque. It must be 16 to 512 printable ASCII characters, and the expiry must parse as RFC 3339. TLM puts it into the link with URL query escaping, so a URL-safe token keeps the link readable.

### inviteAdmin

`POST <path>`, with header `Idempotency-Key: tlm-invite-<Tenant UID>-<first 16 hex digits of SHA-256(token)>`. The same token always gives the same key, so a retry carries the same key and the same link, and a resend carries a new one.

```json
{"email": "admin@example.com", "firstName": "Jane", "lastName": "Doe", "tenantURL": "https://<host>", "setupURL": "https://<host><setupPath>?token=<t>", "expiresAt": "<RFC 3339>"}
```

| Response | Meaning |
| --- | --- |
| `202` | Sent. TLM doesn't read the body |
| `200 {"status":"duplicate"}` | This key was already sent, so nothing was sent again. Any other 200 body is rejected |
| 4xx | Rejected |
| 5xx | Unavailable, for example `502 {"error":"smtp_unavailable"}` |

The recipient and names come from the admin that `provisionAdmin` actually received, which TLM keeps in the Secret `tlm-admin-invite`, not from the live Tenant spec.

### adminStatus

`GET <path>?key=tlm-admin-<Tenant UID>`, with no body and no `Idempotency-Key`.

| Response | Meaning |
| --- | --- |
| `200 {"state":"pending"}` | Not yet. TLM polls again |
| `200 {"state":"active"}` | Done. TLM sets `adminActivated`, which never goes back to false |
| `404` | Unavailable, because TLM asks only after provisioning, so the app may be restoring |
| Other 4xx | Rejected |
| 5xx | Unavailable |

## Mutual TLS and the caller's identity

The onboarding hooks create admins, so only the tenant operator may call them. TLM's NetworkPolicy `allow-from-tenant-operator` admits the tenant operator's pods only to the blueprints that declare hooks and only on the hook ports, but the app must also check the caller itself.

The tenant operator presents the client certificate `tlm-tenant-operator-client`, issued by `platform-ca` with the `client auth` usage only. Its identity is the DNS SAN `tlm-tenant-operator.tlm-system.svc`. On every hook endpoint, the app must:

1. Require a client certificate and verify its chain against the `ca.crt` in its own `<blueprint>-tls` Secret, which is the platform root.
2. Require the `clientAuth` extended key usage.
3. Accept the caller only if a DNS-type SAN equals `tlm-tenant-operator.tlm-system.svc` exactly. Don't match a prefix, a suffix, the Common Name or a URI SAN.

A tenant service certificate can never carry that SAN, because blueprint names have no dots, and the shared Gateway's client identity is a different name (ADR 0001 decision 50). An app should reject any other caller with `403 {"error":"forbidden_client"}`. Make the allowed name configuration, as Nexus does with `internalClients`, rather than a constant.

The hooks are internal. Don't list them in the blueprint's `ingress`, so no HTTPRoute reaches them.

## Deletion

When a Tenant is deleted, TLM deletes its ExtendedNamespace in the foreground, so `tenant-<name>` and everything in it go: your child CRs, Deployments, Services, routes, Secrets and PVCs. The Tenant stays, with `phase: Deleting`, until the namespace is gone, and only then frees its subdomain. `architecture.md` (Deletion) has the details and the runbook.

- **Your operator clears its own finalizers.** A finalizer on your child CR, such as a Helm operator's `helm.sdk.operatorframework.io/uninstall-release` or CloudNativePG's `cnpg.io/deleteDatabase`, keeps the namespace Terminating until your operator removes it. TLM never removes another controller's finalizer. If your operator is down, the deletion waits, and after `--deletion-blocked-after` the Tenant reports `DeletionBlocked` with the namespace's own message, which names your finalizer.
- **There's no deprovision hook.** Onboarding hooks stop once the Tenant is being deleted. Keep every piece of a tenant's state inside its namespace, so the namespace delete removes it; state outside it, for example in an external service, isn't cleaned up by TLM.
- **Volumes follow the StorageClass.** A PersistentVolume goes or stays by its reclaim policy. TLM doesn't wait for it.

## Rules for app authors

- **No tokens or personal data in logs or traces.** Never log the setup token, the setup link, the admin's email or names, or a request or response body. Record route templates in spans, not URLs. The shared Gateway's access log drops query strings, and the platform OpenTelemetry Collector strips the query from span URLs (ADR 0001 decisions 47 and 50), but those protect only the hops TLM runs. Don't rely on them alone.
- **Store tokens as hashes.** Keep only a hash of the setup token, make it single-use, give it an expiry, and invalidate every earlier token on a reissue.
- **Keep handlers fast.** TLM allows 3 seconds to dial and 10 seconds in total per call, and a timeout counts as unavailable and is retried. Keep each hook well inside that budget, including any downstream call such as an SMTP send, and give those calls their own shorter timeouts.
- **Use absolute names for in-cluster hosts.** With the default `ndots: 5`, a relative name such as `mailpit.platform-mail.svc.cluster.local` first walks the pod's DNS search list. On kind, the node adds a search domain that CoreDNS forwards upstream and waits out, which cost us 10 seconds per send. A trailing dot, as in `mailpit.platform-mail.svc.cluster.local.`, makes the name absolute and skips the search list.
- **Expect retries.** Make every hook idempotent on its key. Prefer a rare duplicate of the same link to a lost invitation.

## Worked example: Nexus auth and notification

Nexus splits onboarding across two services. The auth blueprint creates the admin and serves the setup page, and the notification blueprint sends the email.

```yaml
# blueprints/auth.yaml (excerpt)
spec:
  ingress:
    - {path: /setup, pathType: Exact, servicePort: 8443}   # among its other routes
  generatedSecrets:
    - {name: auth-jwt, key: JWT_SECRET}
  onboarding:
    provisionAdmin: {path: /users, servicePort: 8443, setupPath: /setup, fields: {role: workspace-admin}}
    adminStatus: {path: /users/status, servicePort: 8443}
---
# blueprints/notification.yaml (excerpt)
spec:
  platformEgress: [mail]
  onboarding:
    inviteAdmin: {path: /welcome, servicePort: 8443}
```

- **Auth** (Go) serves `POST /users` and `GET /users/status`, neither routed. It accepts a caller only by a `platform-ca` certificate with `clientAuth` and an allowed DNS SAN, from its chart value `internalClients: [tlm-tenant-operator.tlm-system.svc]`. It stores users and setup tokens in its Postgres database, keeps only the SHA-256 of each 32-byte random token, and expires tokens after `setupTokenTTL`, 72 hours by default. `GET /setup` serves the form that the smoke check fetches, and `POST /setup` checks the token before it runs bcrypt. The generated Secret `auth-jwt` holds its JWT signing key.
- **Notification** (Python) serves `POST /welcome` with the same caller check. It sends one plain-text email through the platform SMTP server, at the absolute host `mailpit.platform-mail.svc.cluster.local.`, with a 5-second SMTP timeout that keeps it inside TLM's 10-second budget. Before it sends, it claims the idempotency key in the tenant's Redis, which every replica shares, and keeps a sent key for 7 days. It answers a repeat with `200 {"status":"duplicate"}`, a key another request is still sending with `503 in_flight`, and an unreachable Redis with `503 store_unavailable`, both of which TLM retries (ADR 0001 decision 56). The product name in the subject is its chart value `productName`, because the product is the app's.

The Nexus repo's `docs/auth.md` and `docs/notification.md` describe both services in full.
