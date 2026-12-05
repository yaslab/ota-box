# OTA Box

外部サービスを使わず、テストビルド（iOS / Android / Desktop）を自前で配布するためのサーバーです。

- iOS: Ad Hoc 署名 IPA の OTA インストール（manifest.plist の動的生成、UDID 収集）
- Android: APK の直接配布
- Desktop: macOS / Windows / Linux ビルドのダウンロード配布

## ドキュメント

- [仕様書](docs/spec.md) — 対象プラットフォーム、技術要件、アーキテクチャ、データモデル、API、Web UI、セキュリティ設計、運用、決定事項
- ADR（意思決定の記録）
  - [ADR-0001](docs/adr/0001-infrastructure-single-vps.md) — インフラは VPS 単体構成（Debian ＋ Docker ＋ Ansible）
  - [ADR-0002](docs/adr/0002-authentication.md) — 認証は個人アカウント ＋ TOTP 必須、登録は管理者の招待制
  - [ADR-0003](docs/adr/0003-swift-hummingbird.md) — API 実装は Swift ＋ Hummingbird
  - [ADR-0004](docs/adr/0004-deployment-pipeline.md) — デプロイは GitHub Actions → GHCR → Ansible

## 技術スタック

- API サーバー: Swift ＋ Hummingbird、SQLite
- インフラ: VPS 1 台（Debian）、Docker / Docker Compose、Caddy（HTTPS）
- 構築・デプロイ: Ansible、GitHub Actions、GHCR
- 運用: restic（バックアップ）、Loki / Prometheus / Grafana（ログ・メトリクス）

## 状態

仕様確定済み（2026-12-06）。これから実装に入ります。

## ライセンス

MIT License
