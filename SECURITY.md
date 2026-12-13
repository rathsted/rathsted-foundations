# Security Policy

## Reporting a Vulnerability

If you discover a security vulnerability in Rathsted Foundations, please report it privately rather than opening a public issue.

**Contact:** [security@rathsted.ca](mailto:security@rathsted.ca)

**Scope:** This repository, its release artifacts, and container images Rathsted publishes for optional components. Most workloads use **your** images and registries — report issues in those supply chains to their maintainers unless the flaw is in Foundations code or bundled manifests.

**Response:** We will acknowledge your report within 48 hours and provide an initial assessment within 5 business days.

## Supported Versions

| Version | Supported |
|---------|-----------|
| 3.x     | Yes       |
| 2.x     | Frozen at 2.2.3: no further releases unless something blocks the upgrade to 3.0 ([upgrade guide](docs/upgrade-guide.md#upgrading-from-2x-to-30)) |
| 1.x     | No — upgrade to 3.x ([upgrade guide](docs/upgrade-guide.md)) |
| < 1.0   | No        |
