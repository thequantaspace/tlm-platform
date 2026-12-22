
Fixtures for hack/tenant-e2e.sh --self-test: made-up objects shaped like what the state group reads
(managedFields, an ExtendedNamespace, Deployments and StatefulSets, a Tenant status). No Secret data.
Webhooks and conflict groups (hack/e2e/webhooks.sh): a validating webhook configuration as the operator ships
it (its caBundle is a placeholder, not a certificate), a Tenant that lost a subdomain conflict,
and webhook denial log lines. The rule that the operator's ClusterRole grants nothing on Secrets, certificates,
issuers or webhook configurations reads config/tenant/rbac/role.yaml itself, so it has no fixture.
The status-*.json files are API server Status responses as the webhook, the CRD schema and an outage produce
them. kubectl-v8-denial.err (the older one-line "Response Body: {...}" format) and kubectl-v8-v137-denial.err
(kubectl v1.37's multi-line klog value) are the stderr of a kubectl --raw request run with -v=8, without the
request body, so no manifest. They test the matchers that tell a webhook refusal from a schema refusal by the Status message.

Finalizer group (hack/e2e/finalizer.sh): tenant-deleting.json, a Tenant being deleted that carries our cleanup
finalizer and the e2e dummy one, with phase Deleting, the Deleting conditions and managedFields entries of the
e2e and the tenant operator (main resource and status). Its admin is a made-up example.com address.
teardown-realtime-gateway.jsonl: the realtime-gateway Helm operator's log lines (stack traces left out) for one
teardown of a tenant namespace, from a kind run: two 204-character "is being terminated" refusals and the status
conflict after them. They test that the teardown collector's excerpt keeps the reason at the end of a long error.
teardown-redis-purge.txt, teardown-video-purge.txt and teardown-messaging-backoff.txt: excerpt lines (the
collector's "ts | level | msg | kind/name | error" form) from kind runs. Redis and video-calls: an uninstall whose
purge found no release Secret (the two ways Helm reports it), then the finalizer removed. Messaging: 13 terminating lines (12 refusals and one status conflict) from 6 refused reconciles in two
seconds. They test the collector's purge class and its backoff bound on terminating lines.

Search group (hack/e2e/search.sh): tenants-search.json, a Tenant list with made-up names and no admin, one
Tenant per case the search blueprint's eligibility must tell apart (default free and subscription, opted out,
opted in, its postgres dependency disabled, no features at all, being deleted). resourcequota.json, a tenant
ResourceQuota's status with used below hard, in the units the API server reports (cores, millicores, Gi, Mi).
