# Apple Developer アカウントへの端末一括登録ファイルの形式

- 確認日: 2026-12-07
- 関連: `docs/spec.md` セクション6.1、`docs/design/api/api.md`、PR #78

## 要点

Apple Developer アカウントに複数端末を一括登録するプレーンテキスト形式は、タブ区切りの `.txt` で、1行に端末ID・端末名・プラットフォーム名をこの順で書く。先頭行はヘッダーとして読み飛ばされる。カンマ区切りの CSV はそのままでは取り込めない。

## 詳細

公式の Developer Account Help「Register multiple devices」によると、対応形式は Apple Configurator 2 が書き出す `.deviceids`（プロパティリスト）とプレーンテキストの2つ。プレーンテキストは「タブ区切りで、1行に端末ID1つ・端末名1つ・プラットフォーム名1つ。先頭行はヘッダーに使え、解析時に読み飛ばされる」とされている。

列の見出し表記（`Device ID` / `Device Name` / `Device Platform`）とプラットフォーム名の値（iOS 端末では `ios`）は、公式ヘルプ本文には例示がなく、Firebase App Distribution の UDID エクスポート形式など複数の実装例で共通している形を確認した（未確認: Apple ポータルへ実際にアップロードしての検証）。

## このリポジトリでの影響

- 端末エクスポートは CSV ではなく上記のタブ区切りテキストとし、`GET /api/devices/export.txt` で返す。端末名は所有者名と製品名から組み立て、タブ・改行は列ずれ防止のため空白に置き換える
- すでに Apple 側に登録済みの端末も含めて有効な端末すべてを出すため、再アップロード時の扱い（重複行でエラーになるか読み飛ばされるか）は未確認。必要なら管理者が行を除いてから取り込む

## 出典

- https://developer.apple.com/help/account/register-devices/register-multiple-devices
- https://firebase.google.com/codelabs/appdistribution-ios （エクスポート形式の例）
