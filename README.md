# OTA Box

A self-hosted server for distributing test builds (iOS / Android / Desktop) without relying on external distribution services.

- **iOS**: Over-the-air installation of Ad Hoc signed IPAs (dynamic manifest.plist generation, UDID collection)
- **Android**: Direct APK distribution
- **Desktop**: Download distribution for macOS / Windows / Linux builds

## Documentation

- [Specification](docs/spec.md) (Japanese) — target platforms, technical requirements, architecture, data model, API, Web UI, security design, operations, and decisions
- [Architecture Decision Records](docs/adr/) (Japanese)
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
