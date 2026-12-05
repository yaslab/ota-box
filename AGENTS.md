# AGENTS.md

OTA Box（テストビルドの自前配布サーバー）の開発ガイド。作業前に [仕様書](docs/spec.md) と `docs/adr/` を読むこと。

## ルール

- ドキュメントは日本語で書く（README のみ英語）
- 意思決定は新しい ADR を連番で追加して記録する（`docs/adr/NNNN-<slug>.md`）。既存の ADR は書き換えず、変更する場合は新しい ADR で置き換えて旧 ADR のステータスを Superseded にする。ADR には「なぜ」だけを書き、手順や実装の詳細は仕様書・設計書に書く
