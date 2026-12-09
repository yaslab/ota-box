# ADR 一覧

- [ADR-0001](0001-infrastructure-single-vps.md) — インフラにVPS単体構成を採用する
- [ADR-0002](0002-authentication.md) — 認証は個人アカウント＋TOTP必須とする
- [ADR-0003](0003-swift-hummingbird.md) — APIの実装に Swift ＋ Hummingbird を採用する
- [ADR-0004](0004-deployment-pipeline.md) — デプロイは GitHub Actions → GHCR → Ansible の流れとする
- [ADR-0005](0005-design-documents.md) — 設計ドキュメントの構成と形式を定める
- [ADR-0006](0006-adr-addendum.md) — 決定を覆さない変更は ADR への追記で記録する
- [ADR-0007](0007-mvp-scope.md) — MVP から運用基盤を切り離す
- [ADR-0008](0008-runtime-versions.md) — 実行環境と言語・ライブラリのバージョンを定める
- [ADR-0009](0009-docker-engine-auto-update.md) — Docker Engine の更新も自動で適用する
- [ADR-0010](0010-openapi-lint-in-ci.md) — CI で OpenAPI 定義を Redocly CLI の既定ルールで検査する
- [ADR-0011](0011-home-distribution-by-page-id.md) — ホームからは配布ページへページ ID でリンクする
- [ADR-0012](0012-swift-format.md) — Swift のコードの整形に swift format を使う
- [ADR-0013](0013-web-ui-smoke-test-in-ci.md) — CI でビルドしたイメージに対して Web UI のスモークテストを行う
- [ADR-0014](0014-devcontainer-egress-firewall.md) — Dev Container の外への通信を許可した宛先だけに絞る
- [ADR-0015](0015-ci-skip-build-for-docs-only.md) — ドキュメントだけのプルリクエストでは CI のビルドを省き、古い実行を止める
- [ADR-0016](0016-ci-parallel-test-and-image-build.md) — CI の Swift のテストとイメージのビルドを別のジョブで並行して動かす
