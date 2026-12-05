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

## Tech Stack

- API server: Swift + Hummingbird, SQLite
- Infrastructure: a single VPS (Debian), Docker / Docker Compose, Caddy (HTTPS)
- Build & deploy: Ansible, GitHub Actions, GHCR
- Operations: restic (backups), Loki / Prometheus / Grafana (logs and metrics)

## Status

Specification finalized (2026-12-06). Implementation has not started yet.

## License

MIT License
