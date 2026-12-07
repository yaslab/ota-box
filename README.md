# OTA Box

A self-hosted server for distributing test builds (iOS / Android / Desktop) without relying on external distribution services.

- **iOS**: Over-the-air installation of Ad Hoc signed IPAs (dynamic manifest.plist generation, UDID collection)
- **Android**: Direct APK distribution
- **Desktop**: Download distribution for macOS / Windows / Linux builds

## Documentation

- [Specification](docs/spec.md) (Japanese) — target platforms, technical requirements, architecture, data model, API, Web UI, security design, operations, and decisions
- Architecture Decision Records (Japanese):
  - [ADR-0001](docs/adr/0001-infrastructure-single-vps.md) — Single-VPS infrastructure (Debian + Docker + Ansible)
  - [ADR-0002](docs/adr/0002-authentication.md) — Personal accounts with mandatory TOTP; admin-invited registration
  - [ADR-0003](docs/adr/0003-swift-hummingbird.md) — API implemented in Swift with Hummingbird
  - [ADR-0004](docs/adr/0004-deployment-pipeline.md) — Deployment via GitHub Actions → GHCR → Ansible
  - [ADR-0005](docs/adr/0005-design-documents.md) — Structure and format of design documents
  - [ADR-0006](docs/adr/0006-adr-addendum.md) — Recording non-overturning changes as ADR addenda
  - [ADR-0007](docs/adr/0007-mvp-scope.md) — Separating the operations platform from the MVP
  - [ADR-0008](docs/adr/0008-runtime-versions.md) — Runtime environment and language/library versions
  - [ADR-0009](docs/adr/0009-docker-engine-auto-update.md) — Automatic updates for Docker Engine as well
  - [ADR-0010](docs/adr/0010-openapi-lint-in-ci.md) — Checking the OpenAPI definition in CI with Redocly CLI's default rules
  - [ADR-0011](docs/adr/0011-home-distribution-by-page-id.md) — Linking from home to distribution pages by page ID
- [Design documents](docs/design/) (Japanese)
- [Notes](docs/notes/) (Japanese) — findings about external services and tools (e.g. SHA-256 repositories and actions/checkout, GHCR package visibility, Swift ABI on Linux)

## Tech Stack

- API server: Swift + Hummingbird, SQLite
- Infrastructure: a single VPS (Debian), Docker / Docker Compose, Caddy (HTTPS)
- Build & deploy: Ansible, GitHub Actions, GHCR (approval-gated deployment with artifact attestation, from phase 1.5)
- Operations: restic (backups), VictoriaMetrics / VictoriaLogs / Vector / Grafana (logs and metrics, from phase 1.5)

## Status

Specification finalized (2026-12-06). Implementation has not started yet.

## License

MIT License
