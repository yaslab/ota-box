# Dependabot の複数ディレクトリ横断のグループ化

- 確認日: 2026-12-08
- 関連: `docs/design/infrastructure.md`「Dev Container（開発環境）」、`.github/dependabot.yml`、PR #112

## 要点

- 同じエコシステムで複数のディレクトリを指定し（`directories`）、`groups` に `group-by: dependency-name` を付けると、同じ依存の更新がディレクトリをまたいで1つの PR にまとめられる
- `group-by` が無い通常の `groups`（`patterns` だけ）では、複数ディレクトリ横断のまとめは行われない
- Docker イメージの依存名は、レジストリのホスト名を除いたリポジトリのフルネームである（公式ドキュメントの例では、ECR の `base/foo/bar/ruby` イメージに対して `base/foo/bar/ruby` を使う）。したがって `docker.io/library/swift` の依存名は `swift` ではなく `library/swift` になると考えられるが、**未確認**
- 実際にこのリポジトリで Swift イメージの更新が1つの PR になるかは**未確認**。`dependabot.yml` はデフォルトブランチのものが使われるため、確認できるのはマージ後の最初の Dependabot の実行時である

## 詳細

公式ドキュメントで確認した内容。

- `group-by: dependency-name` は複数ディレクトリを指定した設定で使い、依存ごとに、すべてのディレクトリを対象とする1つの PR を作る
- 制限: すべてのディレクトリが同じエコシステムであること、バージョン更新（version updates）にだけ適用されること、ディレクトリ間でバージョン制約が両立しない場合は別々の PR になること
- `patterns` は依存名に対するパターンで、`*` がワイルドカードになる
- Docker については、`allow` / `ignore` の `dependency-name` の形式として「リポジトリのフルネーム」が示されている。`groups` の `patterns` が同じ名前に対して照合されるかは明記されておらず、**未確認**

## このリポジトリでの影響

- `server/Dockerfile` のビルド段階と `.devcontainer/Dockerfile` は同じ Swift イメージを使う必要がある（CI の `devcontainer-check` が一致を確かめる）。別々の `docker` 設定にすると更新 PR が2つに分かれ、どちらも単体では CI が失敗する
- そのため `.github/dependabot.yml` では `docker` を1つの設定にまとめ、`directories: [/server, /.devcontainer]` と `group-by: dependency-name` を指定している
- `patterns` は `["swift"]` ではなく `["*swift*"]` にした。依存名が `swift`、`library/swift`、`docker.io/library/swift` のどれであっても一致するようにするためである（`*` が `/` を含む文字列にも一致するかは**未確認**）
- `server/Dockerfile` の他のイメージ（Debian）はパターンに一致しないため、従来どおり単独の PR になる想定である（**未確認**）
- マージ後の最初の Dependabot の実行で、Swift イメージの更新が両方の Dockerfile を含む1つの PR になるか確かめる。別々の PR になった場合は、手で揃えて取り込んだうえで、`patterns` の書き方を見直し、このノートを更新する

## 出典

- GitHub Docs「Optimizing the creation of pull requests for Dependabot version updates」 https://docs.github.com/en/code-security/tutorials/secure-your-dependencies/optimizing-pr-creation-version-updates （複数ディレクトリを依存名でまとめる例）
- GitHub Docs「Dependabot options reference」 https://docs.github.com/en/code-security/reference/supply-chain-security/dependabot-options-reference （`group-by` の説明と制限、Docker の `dependency-name` の形式）
