# AKS Automatic Demo

A customer-neutral repository scaffold for an Azure Kubernetes Service (AKS)
Automatic resilience demonstration.

**Status:** Structure only. Application code, infrastructure, deployment tooling,
and tests are not implemented. Nothing has been deployed or validated on Azure.

## Repository layout

```text
docs/                    Architecture, runbooks, security, costs, and validation
infrastructure/          Bicep modules and example parameters
application/backend/     Planned Java backend
application/frontend/    Planned React frontend
application/Dockerfile.*  Container build placeholders
helm/aks-demo/           Helm chart scaffold
scenarios/               Failure and persistence scenario placeholders
scripts/                 Lifecycle script placeholders
tests/smoke/             Smoke test placeholder
tests/e2e/               End-to-end test placeholder
tests/resilience/        Resilience test placeholder
```

The Helm chart uses a generic name to keep the repository customer-neutral.
Placeholder scripts deliberately exit unsuccessfully without changing resources.
Windows contributors will need WSL or Git Bash for future Bash tooling.

## Publication safety

Keep all content suitable for future public release, even while the repository
is private. Do not commit customer names, customer-specific requirements, private
source documents, credentials, subscription identifiers, or deployment evidence
containing sensitive information. Downloaded source documents and local settings
are excluded by `.gitignore`; review staged changes before every commit.

Any future Azure provisioning requires explicit approval of region, resource
choices, estimated costs, and prerequisites.
