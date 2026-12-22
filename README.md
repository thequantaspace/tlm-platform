# TLM: Tenant Lifecycle Management

TLM is a Kubernetes platform that provisions isolated tenants and deploys apps into them. You declare a tenant as one `Tenant` custom resource. TLM gives it its own namespace, prerequisites, certificates and data stores, deploys every service registered for it through a `ServiceBlueprint`, and exposes it at its own subdomain. When you delete the `Tenant`, TLM removes everything it created for it.

TLM is app-agnostic. [Nexus](https://github.com/thequantaspace/nexus), a multi-channel conversational chat application, is the reference app it deploys. An app plugs in by registering one ServiceBlueprint per service, so we add a service to every tenant without changing TLM.

![The TLM walkthrough: the tenants nexus-free and nexus-premium created and followed to Ready, the premium admin signed in, posting a message, the message's trace read from Tempo, the premium token refused by nexus-free, the search blueprint registered and the message found through search, both tenants deleted](docs/walkthrough/tlm-walkthrough.gif)

The walkthrough above is `hack/walkthrough.sh`, recorded with `hack/record-walkthrough.sh` ([cast](docs/walkthrough/tlm-walkthrough.cast)). We recorded it on a real domain with a public Let's Encrypt certificate ([Run on a real domain](#run-on-a-real-domain)).

For a slower read, [How a tenant is onboarded with TLM](docs/walkthrough/tlm-walkthrough-slides.pdf) tells the same recording as a story: the eleven phases a tenant goes through, from registering the app's services to retiring one, each with its terminal output and what TLM does in that phase, and the message's trace as Grafana shows it. `make walkthrough-slides` rebuilds the slides from the cast.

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

5. Run the walkthrough. It creates two tenants, `nexus-free` on the free plan and `nexus-premium` on the subscription plan. On `nexus-premium` it signs the admin in, posts a message and reads that request's trace from Tempo as a span tree, and then shows that the premium token gets 401 on `nexus-free`. It registers the search blueprint and finds the message through search. At the end it deletes both tenants and the blueprint, so it leaves the cluster as it found it. It takes about three minutes on a ready cluster.

   ```sh
   make walkthrough
   ```

`make platform-down` deletes the cluster.

## Run on a real domain

By default, tenants are served under `127.0.0.1.nip.io` with a wildcard certificate from the platform CA. On a domain that you control in Cloudflare, `make platform-up` can get a public Let's Encrypt wildcard for `*.<your-domain>` through the DNS-01 challenge instead. The kind cluster needs only outbound HTTPS for that. [The architecture](docs/architecture.md#the-acme-option-for-a-real-domain) explains the design.

1. In Cloudflare, create a custom API token with the permissions **Zone / DNS / Edit** and **Zone / Zone / Read**, for one specific zone: `<your-domain>`.
2. Run `gcloud auth login`. Store the token in GCP Secret Manager, in a project that `gcloud` can read, with no trailing newline. Use the console, so the token stays out of your shell history. Store the ACME account email there as a second secret, also with no trailing newline.
3. For each tenant, add an A record `<subdomain>.<your-domain>` that points to `127.0.0.1`, DNS only. The records let a browser on the same machine reach the tenants. Don't add a wildcard record.
4. Install the platform with the Let's Encrypt staging server first. Staging has no tight rate limit. Browsers don't trust its certificate, so `platform-check` checks it by issuer name and SAN.

   ```sh
   TLM_ROOT_DOMAIN=<your-domain> \
   TLM_CLOUDFLARE_TOKEN_GCP_SECRET=projects/<project>/secrets/<token-secret> \
   TLM_ACME_EMAIL_GCP_SECRET=projects/<project>/secrets/<email-secret> \
   TLM_ACME_SERVER=https://acme-staging-v02.api.letsencrypt.org/directory \
   make platform-up
   ```

   `platform-up` pipes the token from GCP Secret Manager into the Secret `cloudflare-api-token` in `platform-pki` and never prints it. An existing Secret is left as it is. If you created the Secret yourself, set `TLM_ACME_EMAIL` and `TLM_CLOUDFLARE_TOKEN_SECRET` instead of the two GCP variables.
5. Run the same command without `TLM_ACME_SERVER`. `platform-up` switches to the production server, deletes the staging wildcard Secret, and cert-manager reissues it. Production allows 5 duplicate certificates a week.

Then call a tenant with no `--cacert`, for example `curl -i https://<subdomain>.<your-domain>/channels`. `make platform-check` needs no variables: it reads the domain and the issuer from the cluster. The full e2e, `hack/tenant-e2e.sh`, trusts the platform CA, so run it only on the default setup.

## Bring your own app

TLM deploys any app that ships a Helm chart, a Helm-based operator and one ServiceBlueprint per service. [Bring your own app](docs/bring-your-own-app.md) walks through the contract, with Nexus as the worked example.

## Docs

- [Architecture](docs/architecture.md): the platform, the two operators, what each one watches and creates, the security model and the known limitations.
- [API reference](docs/api-reference.md): the Tenant, ServiceBlueprint and ExtendedNamespace fields, status conditions, admission rules and RBAC.
- [Bring your own app](docs/bring-your-own-app.md): what an app provides, the ServiceBlueprint fields and the onboarding contract.
- [The TLM write-up](docs/tlm-platform/index.md): the project as a whole, and what we learned building it.

## License

TLM is licensed under the Apache License 2.0. See [LICENSE](LICENSE).
