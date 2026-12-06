# スタックした PR のマージ方法

- 確認日: 2026-12-06
- 関連: PR #7、PR #8、PR #12、docs/plan/implementation-plan.md（ステップごとのスタック PR）

## 要点

- base が他の PR の head ブランチになっている PR は、GitHub 上でスタックとして扱われる
- スタックに含まれる PR は、通常のマージ API（`PUT /repos/{owner}/{repo}/pulls/{n}/merge`）ではマージできず 403 になる。非同期マージの API（`.../pulls/{n}/merge-async`）を使う
- スタックに含まれる PR の base は変更できず 422 になる
- 下の PR をマージすると、GitHub が次の PR の base を自動でスタックの土台（main）へ付け替え、そのブランチをリベースする

## 詳細

### 通常のマージが 403 になる

PR #7 のマージ時に確認した。通常のエンドポイントは次のエラーを返す。

```
403 "Merging stacked PRs via this endpoint is not supported. Use the asynchronous merge endpoint instead."
```

base の変更も同様にできない。

```
422 "Cannot change the base branch because the pull request is part of a stack."
```

### 非同期マージの手順

1. `PUT /repos/{owner}/{repo}/pulls/{n}/merge-async` に `{merge_method: "squash", sha: 期待する head の SHA, merge_action: "direct_merge", commit_title: …}` を送ると、202 で `details.uuid` が返る
2. `GET /repos/{owner}/{repo}/pulls/{n}/merge-async/{uuid}` を、`status` が `merged` か `failed` になるまで確認する
3. マージ対象より下に開いている PR があると、それらもまとめてマージされる。一番下の PR だけをマージすれば、その PR だけが対象になる
4. fine-grained PAT では Contents: write と Pull requests: write で実行できた

### マージ後の自動処理

PR #7 をマージしたとき、その上に積んでいた PR #8 について、GitHub が次を自動で行った。

- base が `step/0-foundation` から `main` へ付け替わった
- ブランチ `step/1-infrastructure` が新しい main の上にリベースされた（head の SHA が変わる）

そのため、下の PR をマージした後に上の PR の SHA を使う処理（CI の確認など）は、リベース後の SHA を取り直す必要がある。

また、自動でリベースされると、手元にあった上の PR のブランチはリモートと食い違う（PR #8 の `step/1-infrastructure` で実際に起きた）。手元ではリモートから取り直し、古い手元のブランチを force push しないこと。

## このリポジトリでの影響

- 実装ステップの PR はスタックで進めるため、マージは非同期マージの API で行う。一番下から順にマージする
- 下の PR がマージされたら、上の PR は base の付け替えを手作業でしなくてよい。ただし head の SHA は変わる

## 出典

- [Merge a pull request asynchronously（GitHub Docs、REST API endpoints for pull requests）](https://docs.github.com/en/rest/pulls/pulls#merge-a-pull-request-asynchronously): 「For a stacked pull request, the operation includes all open downstack pull requests.」
- 実測: PR #7 のマージ（2026-12-06）と、それに伴う PR #8 の base 付け替えとリベース
