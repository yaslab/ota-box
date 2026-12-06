# fine-grained PAT の権限と API の制約

- 確認日: 2026-12-06
- 関連: PR #7、PR #8、PR #12（API 経由の作業全般）

## 要点

- fine-grained PAT には Checks の権限そのものが存在しない。check-runs の API は 403 になるため、CI の結果は Actions の API（ワークフローの実行、ジョブ、ログ）で確認する
- Packages の API（GHCR のバージョン一覧など）には `read:packages` の権限が別途必要で、ない場合は 403 になる
- ジョブサマリー（`$GITHUB_STEP_SUMMARY` の内容）は API から読めない。サマリーにしか出していない値は、ジョブのログから拾うか、対象サービスの側で確認する

## 詳細

### Checks が読めない

- このリポジトリの作業で使っている fine-grained PAT には Contents、Pull requests、Actions、Workflows などの権限はあるが、Checks は権限の一覧自体にない（GitHub Apps だけが扱える）
- `GET /repos/{owner}/{repo}/commits/{ref}/check-runs` などは 403 になる
- 代わりに `GET /repos/{owner}/{repo}/actions/runs` と `.../actions/runs/{run_id}/jobs` で実行とジョブの成否を確認する。ジョブのログは `GET /repos/{owner}/{repo}/actions/jobs/{job_id}/logs` で取得でき、署名付き URL へのリダイレクト（302）の先にある

### ジョブサマリーは API で読めない

- ステップ0の確認で、イメージのダイジェストをジョブサマリーに出す設計にした（ADR-0004）。マージ後にサマリーの値と GHCR 側の値を突き合わせようとしたが、サマリーを読む API はない
- ジョブのログには `docker push` の出力（`タグ: digest: sha256:… size: …`）が残っており、サマリーに出した値（ローカルの RepoDigests から取得）と同じダイジェストだったため、ログで代替できた
- GHCR 側のダイジェストは、レジストリ API で確認した（ghcr-package-visibility.md の「公開範囲とダイジェストの確認方法」）

### Packages の API には別の権限が要る

- `GET /users/{user}/packages/container/{package}/versions` は、このトークンでは 403 になった。fine-grained PAT では Packages の権限（`read:packages`）を別途付ける必要がある
- パッケージが public であれば、権限なしでもレジストリ API（ghcr.io）からタグとダイジェストを確認できる

## このリポジトリでの影響

- CI の確認やマージ後確認は Actions の API で行う。Checks の API が 403 でも、トークンの設定ミスとは限らない
- サマリーにしか出ていない値の照合が必要な作業では、ジョブログか対象サービス側での確認を前提にする

## 出典

- [Permissions required for fine-grained personal access tokens（GitHub Docs）](https://docs.github.com/en/rest/authentication/permissions-required-for-fine-grained-personal-access-tokens)
- [REST API endpoints for workflow runs（GitHub Docs）](https://docs.github.com/en/rest/actions/workflow-runs)
- [REST API endpoints for packages（GitHub Docs）](https://docs.github.com/en/rest/packages/packages)
