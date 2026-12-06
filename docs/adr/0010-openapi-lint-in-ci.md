# ADR-0010: CI で OpenAPI 定義を Redocly CLI の既定ルールで検査する

- ステータス: Accepted
- 日付: 2026-12-06
- 関連: Issue #61、ADR-0005（設計書）、`docs/spec.md` セクション4、`docs/design/infrastructure.md`

## 背景（Context）

`docs/design/api/openapi.yaml` の description にクォート無しで `Content-Type: text/csv` と書いたため、YAML として読めなくなったことがあった（PR #52）。CI は Swift のビルドとテストだけで、設計書の壊れ方は見つからない。

検討した選択肢:

| 案 | 内容 |
|---|---|
| 1: YAML として読めることだけ確認する | 構文の誤りだけを見つける |
| 2: Redocly CLI の `minimal` または `spec` | OpenAPI の仕様に沿っているかを確認する。運用上のルールは見ない |
| 3: Redocly CLI の既定（recommended） | 仕様への適合に加えて、運用上の推奨ルールも見る |

## 決定（Decision）

**案3を採用する。** CI で `docs/design/api/openapi.yaml` を Redocly CLI の既定ルールで検査し、error があればジョブを失敗させる。warning では失敗させない。

## 理由

- 案1・2では、認証の指定漏れのような、仕様としては正しいが設計として抜けている状態を見つけられない。既定ルールの `security-defined` は、認証の要否を全エンドポイントで明示させる。設計書として意味のある検査である
- 既定ルールの warning（`operationId` の欠落など）は、今は直さなくても読めるため、失敗の条件にしない。warning を直す・設定で止めるかは、必要になったときに決める

## 帰結（Consequences）

- 認証不要のエンドポイントは `security: []` を明示する必要がある
- Redocly CLI は、他の依存と同じく依存まで固定し、Dependabot で更新する（仕様書セクション10）。そのために CI 用の小さな npm パッケージ（`package.json` と `package-lock.json`）をリポジトリに置く
- 新しいバージョンで既定ルールが増えると、更新時に error が増えることがある
