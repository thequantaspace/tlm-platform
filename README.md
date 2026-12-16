# TLM: Tenant Lifecycle Management

TLM is a Kubernetes platform that provisions isolated tenants and deploys apps into them. You declare a tenant as one `Tenant` custom resource. TLM gives it its own namespace, prerequisites, certificates and data stores, deploys every service registered for it through a `ServiceBlueprint`, and exposes it at its own subdomain. When you delete the `Tenant`, TLM removes everything it created for it.

TLM is app-agnostic. [Nexus](https://github.com/thequantaspace/nexus), a Slack-like team chat app, is the reference app it deploys. An app plugs in by registering one ServiceBlueprint per service, so we add a service to every tenant without changing TLM.

![The TLM demo: a tenant created and followed to Ready, its admin signed in and posting a message, a search service onboarded with one ServiceBlueprint, the tenant deleted](docs/demo/tlm-demo.gif)

The demo above is `hack/demo.sh`, recorded with `hack/record-demo.sh` ([cast](docs/demo/tlm-demo.cast)).

## Prerequisites

- docker
- kind
- kubectl
- helm
- go
- jq

We run everything on one local kind cluster named `tlm`. Tenants are served at `https://<subdomain>.127.0.0.1.nip.io`, so no DNS setup is needed.

## Quickstart

We keep this repository and [Nexus](https://github.com/thequantaspace/nexus) side by side, as `tlm-platform/` and `nexus/`.

1. Create the cluster and install the platform: cert-manager, the Gateway, observability, and the TLM operators and CRDs.

   ```sh
   make platform-up
   ```

2. Install Nexus: its service operators, and its default catalog of eight ServiceBlueprints.

   ```sh
   cd ../nexus && make install-operators install-blueprints check-operators && cd -
   ```

3. Create a tenant and wait until it is Ready.

   ```sh
   kubectl apply -f deploy/samples/tenant-free.yaml
   kubectl wait tenant/acme --for=jsonpath='{.status.phase}'=Ready --timeout=15m
   ```

4. Call it through the Gateway. The platform CA signs every tenant certificate, so we trust it with `--cacert`. Without a JWT, every Nexus service answers 401 and names itself in the `X-Nexus-Service` header.

   ```sh
   kubectl -n platform-pki get secret platform-root-ca -o 'jsonpath={.data.ca\.crt}' | base64 -d > platform-ca.crt
   curl -i --cacert platform-ca.crt https://acme.127.0.0.1.nip.io/channels
   ```

   To sign in as the tenant's admin, we open the welcome email in Mailpit (`kubectl -n platform-mail port-forward svc/mailpit 8025`, then http://localhost:8025), follow its setup link to choose a password, and trade the admin's email and that password for a JWT. `login.json` holds `{"email":"admin@acme.example.com","password":"<yours>"}`.

   ```sh
   JWT=$(curl -s --cacert platform-ca.crt --json @login.json https://acme.127.0.0.1.nip.io/login | jq -r .token)
   curl --cacert platform-ca.crt -H "Authorization: Bearer $JWT" https://acme.127.0.0.1.nip.io/channels
   ```

5. Run the demo. It creates a tenant, signs its admin in and posts a message, onboards the search service with one new ServiceBlueprint, deletes the tenant and removes the blueprint again, so it leaves the cluster as it found it. It takes about two minutes on a ready cluster (126 s and 117 s in the milestone 10 gate).

   ```sh
   hack/demo.sh
   ```

`make platform-down` deletes the cluster.

## Bring your own app

TLM deploys any app that ships a Helm chart, a Helm-based operator and one ServiceBlueprint per service. [Bring your own app](docs/bring-your-own-app.md) walks through the contract, with Nexus as the worked example.

## Docs

- [Architecture](docs/architecture.md): the full design, platform readiness, repository layout and milestones.
- [Bring your own app](docs/bring-your-own-app.md): what an app provides, the ServiceBlueprint fields and the onboarding contract.
- [Tenant CRD and controller](docs/proposals/tenant-crd-and-controller.md): the Tenant API and how the tenant operator reconciles it.
- [ADR 0001: design clarifications](docs/adr/0001-design-clarifications.md): the decisions we made along the way.
- [Progress](docs/progress.md): what each milestone built and how we verified it.
- [The TLM write-up](docs/tlm-platform/index.md): the project as a whole, and what we learned building it.

## Status

Milestones 1 to 10 are done: the APIs, the shared PKI, the ExtendedNamespace operator, the Nexus stub services and their Helm operators, the tenant reconciler, the webhooks, the admin bootstrap, finalizer cleanup, and the envtest suite with a kind e2e that onboards a seventh service through one blueprint. [Progress](docs/progress.md) records each one.

## License

TLM is licensed under the Apache License 2.0. See [LICENSE](LICENSE).
