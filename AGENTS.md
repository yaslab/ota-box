# AGENTS.md

OTA Box（テストビルドの自前配布サーバー）の開発ガイド。作業前に [仕様書](docs/spec.md)、`docs/adr/`、`docs/design/` を読むこと。外部のサービスやツールでつまずいたときは `docs/notes/` も確認する。

## 進め方

変更は次の順で進める。

1. 仕様の更新（仕様に影響する変更の場合）
2. 設計の更新（設計に影響する変更の場合）
3. 実装
4. 仕様・設計・実装の整合性レビュー
5. テスト
6. プルリクエスト作成

## 設計書

設計書は `docs/design/` に置く。種類は次の5つ。

- `api/openapi.yaml`: API設計。OpenAPI で定義する（補足説明は `api/api.md` に書く）
- `ui/`: UI設計。1画面につき1つのHTMLファイル（`ui/<画面ID>.html`）で作成し、外部依存のない静的なモックとする。画面一覧は仕様書セクション7と対応させる
- `data-model.md`: テーブル設計
- `security.md`: セキュリティ設計
- `infrastructure.md`: インフラ・運用設計

仕様書と設計書の役割分担: 仕様書には「何を満たすか（要件・制約）」を書き、設計書には「どう実現するか（詳細）」を書く。内容が重なる場合は詳細を設計書に置き、仕様書からは参照する。

## ナレッジ

外部のサービス・ツール・言語について調べて分かった事実と、それがこのリポジトリに与える影響は `docs/notes/` に残す（1つの話題につき1ファイル、`<対象>-<話題>.md`）。このリポジトリの決定ではないものを置く場所で、決定は ADR に、実現方法は設計書に書く。各ファイルには確認日と出典を書き、外部の仕様が変わったら確認し直して書き換えてよい。書き方の詳細は [docs/notes/README.md](docs/notes/README.md) を参照。

## リポジトリ構成

```
ota-box/
├── README.md / AGENTS.md / LICENSE
├── compose.dev.yaml        # ローカル開発用
├── .devcontainer/          # Dev Container（開発環境）
├── .env.example            # .env の雛形（実物は置かない）
├── .gitignore
├── docs/                   # spec.md、adr/、design/、plan/、notes/
├── server/                 # Swift パッケージ（Hummingbird）。Package.swift、Sources/、Tests/、Dockerfile
├── infra/
│   ├── ansible/            # プレイブック、inventory、roles
│   ├── compose/            # 本番用 docker-compose.yml
│   ├── caddy/              # Caddyfile
│   └── deploy/             # VPS に置くデプロイスクリプト
├── scripts/                # 開発・確認用の補助スクリプト
├── tools/openapi-lint/     # CI の OpenAPI lint 用 npm パッケージ（Redocly CLI を固定）
├── tools/web-ui-smoke-test/ # CI の Web UI スモークテスト用 npm パッケージ（Playwright を固定）
└── .github/workflows/
```

## ルール

- ドキュメントは日本語で書く（ルートの README のみ英語）
- Swift のコードを変更したら、コミットの前に `server/` で `swift format -i -r Sources Tests Package.swift` を実行する（ADR-0012）。CI は整形されていないコードで失敗する
- 意思決定は新しい ADR を連番で追加して記録する（`docs/adr/NNNN-<slug>.md`）。ADR には「なぜ」だけを書き、手順や実装の詳細は仕様書・設計書に書く。新しい ADR を追加するときは、`docs/adr/README.md` の一覧にも追加する
- 既存の ADR の行は書き換えない。既存の決定を変更する場合は次のどちらかにする（ADR-0006）
  - 決定そのものを覆さない変更（前提の補足、具体化、部分的な修正）: 既存の ADR の末尾に「追記（YYYY-MM-DD）」の節を足す
  - 決定そのものを覆す変更: 新しい ADR で置き換え、旧 ADR のステータスを Superseded にする
- コミットメッセージやプルリクエストの本文に Claude のセッションURL（`https://claude.ai/code/session_...`）を書かない。`Claude-Session:` トレーラーも付けない。パブリックリポジトリのため、あとでセッションを共有したときに会話の内容まで辿れないようにする
