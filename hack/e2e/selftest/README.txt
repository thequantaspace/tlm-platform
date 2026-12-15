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
