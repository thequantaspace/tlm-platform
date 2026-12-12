# TLM: Tenant Lifecycle Management

TLM is a Kubernetes platform that provisions isolated tenants and deploys apps into them. You declare a tenant as one `Tenant` custom resource. TLM gives it its own namespace, prerequisites, certificates and data stores, deploys every service registered for it through a `ServiceBlueprint`, and exposes it at its own subdomain.

TLM is app-agnostic. [Nexus](https://github.com/thequantaspace/nexus), a Slack-like team chat app, is the reference app it deploys.

## Docs

- [Architecture](docs/architecture.md): the full design, platform readiness, repository layout and milestones.
- [Tenant CRD and controller](docs/proposals/tenant-crd-and-controller.md)

## Status

Design complete, implementation in progress. See `docs/progress.md` once work starts.

## License

TLM is licensed under the Apache License 2.0. See [LICENSE](LICENSE).
