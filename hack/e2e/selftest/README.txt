Fixtures for hack/tenant-e2e.sh --self-test: made-up objects shaped like what the state group reads
(managedFields, an ExtendedNamespace, Deployments and StatefulSets, a Tenant status). No Secret data.
Milestone 7 (hack/e2e/m07-groups.sh): a validating webhook configuration as the brief describes it (its
caBundle is a placeholder, not a certificate), a Tenant that lost a subdomain conflict, webhook denial log
lines, and the tenant operator's ClusterRole at milestone 6 (rbac-before.json, from git show) and with the
two metrics-filter permissions added (rbac-after.json).
The status-*.json files are API server Status responses as the webhook, the CRD schema and an outage produce
them. kubectl-v8-denial.err (the older one-line "Response Body: {...}" format) and kubectl-v8-v137-denial.err
(kubectl v1.37's multi-line klog value) are the stderr of a kubectl --raw request run with -v=8, without the
request body, so no manifest. They test the matchers that tell a webhook refusal from a schema refusal by the Status message.

Milestone 9 (hack/e2e/m09-groups.sh): tenant-deleting.json, a Tenant being deleted that carries our cleanup
finalizer and the e2e dummy one, with phase Deleting, the Deleting conditions and managedFields entries of the
e2e and the tenant operator (main resource and status). Its admin is a made-up example.com address.
teardown-realtime-gateway.jsonl: the realtime-gateway Helm operator's log lines (stack traces left out) for one
teardown of a tenant namespace, from a kind run: two 204-character "is being terminated" refusals and the status
conflict after them. They test that the AC 13 collector's excerpt keeps the reason at the end of a long error.

Milestone 10 (hack/e2e/m10-groups.sh): tenants-search.json, a Tenant list with made-up names and no admin, one
Tenant per case the search blueprint's eligibility must tell apart (default free and subscription, opted out,
opted in, its postgres dependency disabled, no features at all, being deleted). resourcequota.json, a tenant
ResourceQuota's status with used below hard, in the units the API server reports (cores, millicores, Gi, Mi).
