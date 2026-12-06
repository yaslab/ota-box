# SHA-256 形式のリポジトリと actions/checkout

- 確認日: 2026-12-06
- 関連: `.github/workflows/ci.yml`、`.github/workflows/rebuild-base.yml`、PR #7

## 要点

- このリポジトリは、コミットの識別子に SHA-256 を使う形式（object format: sha256）で作られている。識別子は64桁になる
- `actions/checkout` は v6.0.3 で SHA-256 形式に対応した。それより前（v4 など）では、チェックアウトの段階で必ず失敗する
- v6.0.3 以降は入力の指定なしで形式を自動で判定する。v7 系にも含まれる

## 詳細

### 確認方法

```sh
git rev-parse --show-object-format   # sha256 と出る
```

### v4 での失敗のしかた

`actions/checkout@v4` は SHA-1 形式でローカルのリポジトリを作る（`git init`）。そのため、64桁の識別子をコミットとして扱えず、ブランチ名として探して見つからずに失敗する。

```
git fetch ... origin +cd8d8ec0ae09…bffb2:refs/remotes/pull/7/merge
##[error]fatal: couldn't find remote ref cd8d8ec0ae09a42a2fab4c83cce867090f940db14388ca626a9b03adf14bffb2
```

ジョブを `container:` で動かしても、ランナー上で直接動かしても同じエラーになる（git 2.47.3 と 2.56.1 の両方で確認）。エラーの文面からはコンテナやネットワークの問題に見えるが、原因は形式の不一致である。

### 対応した版

- v6.0.3 の変更点（CHANGELOG とリリースノート）
  - "Fix checkout init for SHA-256 repositories" (#2439)
  - "fix: expand merge commit SHA regex and add SHA-256 test cases" (#2414)
- v7.0.0 は v6.0.3 の続きで、この修正を含む
- `action.yml` に形式を指定する入力（`object-format` など）はない。検索で見つかる `object-format: sha256` という入力は第三者のフォークのもの
- 自動判定のログ（v7、2026-12-05 の CI で確認）:

  ```
  Determining repository object format
  Detected SHA-256 repository object format
  /usr/bin/git init --object-format=sha256 ...
  ```

- 以前の回避策として、ジョブの環境変数に `GIT_DEFAULT_HASH: sha256` を指定する方法が Issue #1843 で紹介されていたが、v6.0.3 以降では不要と報告されている

### その他の注意

- git 自体は 2.29 で SHA-256 に実験的に対応し、2.42 で実験的な扱いが外れた
- git を内部で操作する第三者の Action やツールは、識別子が40桁（SHA-1）である前提で作られているものがありうる。新しく使うときは SHA-256 形式で動くかを確かめる（個別には未確認）

## このリポジトリでの影響

- ワークフローの `actions/checkout` は v6.0.3 以上を使う（現在は v7）。Dependabot の PR で上がる分には問題ないが、これより古い版に戻さない
- 識別子の先頭7桁を使う処理（イメージタグの `<commit-sha>` など）は、64桁でも同じように動く

## 出典

- [actions/checkout CHANGELOG.md](https://github.com/actions/checkout/blob/main/CHANGELOG.md)
- [actions/checkout Releases](https://github.com/actions/checkout/releases)
- [actions/checkout action.yml](https://github.com/actions/checkout/blob/main/action.yml)
- [actions/checkout Issue #1843: actions/checkout fails on git repos that use SHA256](https://github.com/actions/checkout/issues/1843)
