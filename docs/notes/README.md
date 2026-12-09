# ナレッジ（docs/notes）

外部のサービス・ツール・言語について調べて分かった事実と、それがこのリポジトリに与える影響を残す場所。

## 他の文書との役割分担

| 置き場所 | 書くこと |
|---|---|
| `docs/spec.md` | 何を満たすか（要件・制約） |
| `docs/adr/` | なぜそう決めたか（決定と理由） |
| `docs/design/` | どう実現するか（このシステムの設計の詳細） |
| `docs/plan/` | どの順序で作るか |
| `docs/notes/` | 調べて分かった外部の事実と注意点（このリポジトリの決定ではないもの） |

決定そのものは ADR に、実現方法は設計書に書き、ナレッジは根拠として参照される側に置く。

## 書き方

- 1つの話題につき1ファイルとし、ファイル名は `<対象>-<話題>.md`（英小文字とハイフン）にする。連番は付けない
- 先頭に「確認日」と「関連」（関係する ADR、仕様書・設計書の節、PR）を書く
- 本文は次の節で構成する
  - 要点: 数行で結論を書く
  - 詳細: 経緯、確認した内容、手順
  - このリポジトリでの影響: 一般的な事実と分けて、このプロジェクト固有の話を書く
  - 出典: URL。可能なら公式のドキュメントやリリースノートにする
- 確認していないこと（推測）は「未確認」と明記する
- 外部の仕様は変わるため、内容が古くなったら確認し直し、確認日を更新して書き換えてよい（ADR と違い、行を書き換えないルールは適用しない）

## 一覧

- [github-sha256-repository.md](github-sha256-repository.md): SHA-256 形式のリポジトリと `actions/checkout`
- [ghcr-package-visibility.md](ghcr-package-visibility.md): GHCR のパッケージの公開範囲の決まり方と、private で作る手順
- [swift-linux-abi.md](swift-linux-abi.md): Linux 版 Swift の ABI と、標準ライブラリの静的組み込み
- [github-fine-grained-pat.md](github-fine-grained-pat.md): fine-grained PAT の権限（Checks は存在しない）と、ジョブサマリーが API で読めないこと
- [github-stacked-pr-merge.md](github-stacked-pr-merge.md): スタックした PR のマージ方法（非同期マージの API）と、マージ後の自動リベース
- [argon2-reference-implementation.md](argon2-reference-implementation.md): 同梱している Argon2 のリファレンス実装の出典、公式からの変更点、脆弱性とライセンスの確認
- [github-actions-runner-performance.md](github-actions-runner-performance.md): 標準ランナーの速さのばらつき（同じビルドで約1.8倍の差）と、CI のジョブを1つにまとめた理由
- [swiftpm-build-cache.md](swiftpm-build-cache.md): 依存がビルド時間に占める割合と、ビルド結果を Docker の層としてランナーをまたいで使い回したら全部コンパイルし直しになったこと、その原因の推測
- [redocly-cli-lint.md](redocly-cli-lint.md): Redocly CLI のプリセット（recommended / minimal / spec）ごとの違いと、このリポジトリの openapi.yaml に実行した結果
- [apple-device-bulk-registration.md](apple-device-bulk-registration.md): Apple Developer アカウントへの端末一括登録ファイル（タブ区切りテキスト）の形式
- [swift-format-configuration.md](swift-format-configuration.md): swift format の設定ファイルの探し方と、`rules` を書くと書いていないルールが無効になること
- [dependabot-cross-directory-grouping.md](dependabot-cross-directory-grouping.md): Dependabot で複数ディレクトリの同じ依存の更新を1つの PR にまとめる `group-by: dependency-name` と、Docker イメージの依存名
- [podman-machine-memory.md](podman-machine-memory.md): podman machine の既定のメモリ（2GB）では Swift のビルドが途中で止まること、8GB にして使うこと
