# Linux 版 Swift の ABI と標準ライブラリの静的組み込み

- 確認日: 2026-12-06
- 関連: ADR-0008（追記 2026-12-06）、`docs/design/infrastructure.md`「バージョンの固定と更新」、`server/Dockerfile`、PR #7

## 要点

- Swift の ABI が安定しているのは Apple のプラットフォームだけ。Swift 5.0 で安定を宣言したが、Linux や Windows は対象外で、Swift 6 になっても変わっていない
- そのため Linux では、ビルドに使ったコンパイラと、実行時に読み込む Swift のランタイムの版が揃っている必要がある（版をまたいだ互換性は約束されていない）
- `--static-swift-stdlib` で標準ライブラリを静的に組み込めば、実行環境に Swift のランタイムが要らなくなり、版のずれの問題自体がなくなる

## 詳細

### なぜ Apple のプラットフォームだけなのか

Apple の OS には Swift のランタイムが組み込まれており、アプリは OS に入っている版と互換性を保つ必要があるため、ABI を固定した。Linux には OS に組み込まれたランタイムがなく、ビルドに使ったツールチェインのライブラリを一緒に配る前提なので、互換性は保証されていない。

- swift.org の公式ブログ（2019年）は、安定を宣言したのは Apple のプラットフォームについてで、Linux や Windows は成熟に応じて Core Team が今後検討するとしている
- Swift Evolution の ABI 安定性の方針文書（vision）も、公式に ABI が安定しているのは Apple のプラットフォームだけとしている
- Linux で安定を宣言した公式の発表は見つからなかった（2026-12-06時点）

### コンテナでの組み合わせの注意

Swift の公式イメージには、ビルド用（`swift:<版>-<OS>`）と実行用（`swift:<版>-<OS>-slim`）がある。動的にリンクする場合、ビルド用と実行用で6.4.x のパッチ版がずれると、実行時に問題が起きる恐れがある。実際に壊れることは多くないと思われるが、保証はない。ビルド用だけを固定し、実行用は固定しない、という組み合わせは避ける。

### 静的組み込みで残る動的リンク

`--static-swift-stdlib` でビルドしたこのリポジトリのバイナリ（Hummingbird と Foundation を使用）は、次のライブラリだけを動的にリンクしていた（PR #7 でローカルで確認）。

- libc、libm、libstdc++、libgcc_s

`debian:trixie-slim` の上で起動し、`/healthz` に応答することも CI で確認した（2026-12-05）。

Foundation の通信系（`FoundationNetworking`）や XML（`FoundationXML`）を使うと、libcurl や libxml2 などが別に必要になると思われる（未確認）。これらを使い始めるときは、動的リンクの一覧（`ldd`）と、実行用イメージでの起動を確かめ直す。

## このリポジトリでの影響

- `server/Dockerfile` は、ビルド段階を Swift の公式イメージ（ダイジェストで固定）、実行段階を素の `debian:trixie-slim`（固定しない）にし、`--static-swift-stdlib` でビルドしている（ADR-0008 の追記）
- 実行段階では `libstdc++6` を明示的にインストールしている。ベースイメージを変えるときは、上の動的リンクの一覧が満たされるかを確かめる
- 実行段階に Swift の公式イメージ（`-slim`）を使う構成に戻す場合は、ビルド段階と同じ版に揃える（両方ダイジェストで固定するか、両方タグだけにする）

## 出典

- [ABI Stability and More（swift.org）](https://swift.org/blog/abi-stability-and-more/)
- [Evolving Swift On Apple Platforms After ABI Stability（swift.org）](https://swift.org/blog/abi-stability-and-apple/)
- [ABI stability vision（swift-evolution）](https://github.com/swiftlang/swift-evolution/blob/main/visions/abi-stability.md)
- [Stabilizing Swift on Linux（Swift Forums）](https://forums.swift.org/t/stabilizing-swift-on-linux/68743)
- [Platform Support（swift.org）](https://swift.org/platform-support/)
