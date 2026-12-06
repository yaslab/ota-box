# Redocly CLI の lint

- 確認日: 2026-12-06
- 関連: ADR-0010、`docs/design/infrastructure.md`「OpenAPI 定義の検査」、Issue #61

## 要点

- Redocly CLI の `lint` は、設定がなければ recommended を使う。`security-defined` は recommended では error、`minimal` では warning になる
- `spec` は OpenAPI の仕様への適合だけを見る。このリポジトリの `openapi.yaml` は3つのどれでも読める
- warning だけなら終了コードは 0 になり、error があると 1 になる

## 詳細

Redocly CLI 2.87.0（Node.js v22、`npx`）で `docs/design/api/openapi.yaml`（1481行）を検査した結果。

| 設定 | error | warning |
|---|---|---|
| 既定（recommended） | 7 | 36 |
| `extends: [minimal]` | 0 | 40 |
| `extends: [spec]` | 0 | 0 |

recommended の内訳:

- `security-defined`: 7件（error）。認証が未指定の operation。認証不要の operation は `security: []` と書けば解消する
- `operation-operationId`: 33件（warning）
- `info-license`: 1件、`operation-4xx-response`: 1件、`no-illogical-composition-keywords`: 1件（warning）

`minimal` は `security-defined` を warning にするため、warning が 36 + 4 = 40件になる（`operationId` 33件と `security-defined` 7件）。

## このリポジトリでの影響

- 認証不要の 7 エンドポイントに `security: []` を明示して、recommended で error 0 件にした
- Docker のデーモンが無い環境では `redocly/cli` のイメージで実行できない。npm で入れて実行する（CI では `tools/openapi-lint` の `package-lock.json` から `npm ci` で入れる）

## 出典

- Redocly CLI「lint」 https://redocly.com/docs/cli/commands/lint （設定がなければ recommended を使うこと）
- Redocly CLI「Built-in rules」 https://redocly.com/docs/cli/rules/built-in-rules
- Redocly CLI「Recommended ruleset」「Minimal ruleset」「Spec ruleset」 https://redocly.com/docs/cli/rules/recommended 、 https://redocly.com/docs/cli/rules/minimal 、 https://redocly.com/docs/cli/rules/spec （`security-defined` の重さ。spec は仕様への適合だけを見るルールで、`security-defined` を含まないこと）
- Redocly CLI「security-defined」 https://redocly.com/docs/cli/rules/oas/security-defined （認証不要の API にも空の `security` を書くよう勧めていること）
- 終了コード（warning だけなら 0、error があると 1）と、operation に書いた `security: []` でこのルールが通ることは、ドキュメントに明記がなく、2.87.0 での実行結果で確かめた
