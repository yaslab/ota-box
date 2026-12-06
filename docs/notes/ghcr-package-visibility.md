# GHCR のパッケージの公開範囲

- 確認日: 2026-12-06
- 関連: ADR-0004、`docs/spec.md` セクション4「デプロイフロー」、`.github/workflows/ci.yml`、PR #7

## 要点

- 個人アカウントのパッケージを最初に publish したときの公開範囲は、通常は private
- ただし、GitHub Actions のワークフローが `GITHUB_TOKEN` でパッケージを新しく作った場合は、実行元のリポジトリの公開範囲を引き継ぐ。public のリポジトリなら public になる
- **一度 public にしたパッケージは private に戻せない**
- public のパッケージは、GHCR では認証なしで pull できる

## 詳細

### 公開範囲の決まり方

GitHub のドキュメントの記述:

- 個人アカウントのパッケージ: "When you first publish a package that is scoped to your personal account, the default visibility is private and only you can see the package."
- ワークフローから作った場合: "by default if a workflow creates a package using the `GITHUB_TOKEN`, then: The package inherits the visibility and permissions model of the repository where the workflow is run."
- 公開後の変更: "Once you make a package public, you cannot make it private again."
- 匿名での取得: "in the Container registry, public packages allow anonymous access and can be pulled without authentication or signing in via the CLI."

別のページには、リポジトリに紐づけたパッケージは「アクセス権限を引き継ぐが、公開範囲は引き継がない（but not the visibility）」という記述もある。これはパッケージとリポジトリの紐づけ一般についての説明で、ワークフローから `GITHUB_TOKEN` で作った場合は上の記述が当てはまる（実際に public になったことでも確認した）。

### リポジトリとの紐づけ

- コマンドラインから push したイメージは、名前空間がリポジトリ名と同じでも、既定ではリポジトリに紐づかない
- ワークフローから `GITHUB_TOKEN` で publish すると、そのリポジトリに自動で紐づく
- リポジトリに紐づけていないパッケージが同じ名前空間にすでにある場合、`GITHUB_TOKEN` ではそこに push できない

### 最初から private で作る手順

1. 手元で個人用アクセストークン（classic、`write:packages` 権限）を使って `docker login ghcr.io` し、仮のイメージを1つ push する。リポジトリに紐づかないので private で作られる
2. パッケージの設定画面（Package settings）の「Connect repository」でリポジトリを紐づける。公開した後で紐づけた場合は、既存の権限が保たれ、private のままになる
3. 同じ画面の「Manage Actions access」で、そのリポジトリに Write の権限を与える（手順2・3がないと `GITHUB_TOKEN` で push できない）
4. そのあとでワークフローから push する

その他の方法:

- リポジトリを private にすると、ワークフローから作るパッケージも private になる
- Organization では「Package creation」の設定で、メンバーが作れるパッケージを private だけに制限できる（個人アカウントには該当する設定がない）

### public になってしまった後で private にしたい場合

設定では戻せないので、次のどれかになる。

- パッケージを削除して、上の手順で作り直す。削除したパッケージは30日間は復元できる。同じ名前ですぐに作り直せるかは未確認
- 別のイメージ名で、上の手順で作る
- public のまま運用する

### 公開範囲とダイジェストの確認方法

パッケージが public かどうかと、タグに対応するダイジェストは、認証なしでレジストリ API から確認できる（PR #7 のマージ後確認で実施）。

1. `https://ghcr.io/token?scope=repository:yaslab/ota-box-api:pull` に認証なしでアクセスし、トークンを得る。public のパッケージならこれで得られる
2. `GET https://ghcr.io/v2/yaslab/ota-box-api/tags/list`（上のトークンを Bearer で付ける）でタグの一覧が返る
3. `HEAD https://ghcr.io/v2/yaslab/ota-box-api/manifests/<タグ>` の応答ヘッダー `Docker-Content-Digest` が、そのタグのダイジェスト。リクエストには `Accept` ヘッダーで、対応するマニフェストの型を示す（このパッケージは OCI のイメージインデックスなので `application/vnd.oci.image.index.v1+json` を含める。実際の確認では、インデックスとマニフェストの型を列挙して送った）。型を示さないと、レジストリによってはエラーになったり別の表現が返ったりして、ダイジェストが期待と違う、または取れないことがある。同じパスで `<タグ>` の代わりにダイジェストを指定して引ければ、`docker pull ghcr.io/yaslab/ota-box-api@<ダイジェスト>` の形で取得できることも確認できる

## このリポジトリでの影響

- `ghcr.io/yaslab/ota-box-api` は、PR #7 のマージ後の main での CI（2026-12-05）が `GITHUB_TOKEN` で最初に push したため、public で作られた。リポジトリ `yaslab/ota-box` が public のため
  - 最初のタグは `4244105-202612052350`。CI の `docker push` が出したダイジェストと、GHCR から返るダイジェスト（`sha256:53c598c1…`、OCI のイメージインデックス）が一致することを確認した
- このパッケージは private に戻せない
- 仕様書（セクション4）は、VPS が読み取り用のアクセストークン（`GHCR_TOKEN`）で pull する前提で書かれている。public のまま運用するならトークンは不要になる。どちらにするかは未決（2026-12-06時点）
- 新しいパッケージをこのリポジトリのワークフローから作る場合も、同じく public で作られる

## 出典

- [Configuring a package's access control and visibility（github/docs のソース）](https://github.com/github/docs/blob/main/content/packages/learn-github-packages/configuring-a-packages-access-control-and-visibility.md)
- [Publishing and installing a package with GitHub Actions（github/docs のソース）](https://github.com/github/docs/blob/main/content/packages/managing-github-packages-using-github-actions-workflows/publishing-and-installing-a-package-with-github-actions.md)
- [Working with the Container registry（github/docs のソース）](https://github.com/github/docs/blob/main/content/packages/working-with-a-github-packages-registry/working-with-the-container-registry.md)
- [visibility-and-access-permissions（github/docs の共通の記述）](https://github.com/github/docs/blob/main/data/reusables/package_registry/visibility-and-access-permissions.md)
