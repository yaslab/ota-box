# API設計 補足

`openapi.yaml` だけでは表しにくい、APIサーバー内部の処理方式を書く。要件は仕様書（`docs/spec.md`）を参照。エンドポイントの定義は `openapi.yaml` にあり、認証まわりはステップ3で追加した（アプリ・リリース・配布まわりはステップ4以降で追加する）。

## 認証まわりの約束

- 認証の流れ（ログイン、アクティベーション、パスワード再設定、TOTP 再登録）は `docs/design/security.md` に定める。ここでは API の形だけを補足する
- セッション Cookie は `__Host-ota_session`、一次認証後の中間 Cookie は `__Host-ota_preauth`。どちらも `Secure; HttpOnly; SameSite=Lax; Path=/`
- セッションで認可する状態変更リクエストは CSRF トークンを `X-CSRF-Token` ヘッダーで要求する。トークンはログイン完了時のレスポンスと `GET /account` で払い出す
- アクティベーションと TOTP 再登録は2段階に分ける。パスワード（再登録では現在のパスワード）の入力を受けて otpauth URL を返し、確認コードの入力で確定する。確定するまでのシークレットの扱いは `docs/design/security.md` を参照
- エラーはすべて `{ "error": { "code", "message" } }` の形で返す。一次認証の失敗は理由を区別せず `401` で同じ文言を返す

## ビルドのアップロード処理

対象: `POST /api/apps/{app_id}/releases`（仕様書 セクション6.1）

数百MB〜数GBのファイルを、APIサーバーのメモリに載せずに受け取る。

- リクエストボディはストリーミングで読み、マルチパートもストリーミングで分解する（ボディ全体やパート全体をメモリに溜める実装は使わない）
- 各ファイルのパートは、ビルド保存ディレクトリと同じファイルシステム上の一時ディレクトリ（例: `builds/.tmp/`）に書き出す。書き出しと同時に次を行う
  - SHA-256 を計算する（読み直さずに済むようにする）
  - 書き込んだバイト数を数え、仕様書の上限（1ファイル 2GB、合計 4GB）を超えた時点で受信を打ち切り、`413` を返す
- すべてのパートを受け取ったら、メタデータの抽出と検証（下記）を行う。失敗したら一時ファイルを削除してエラーを返す
- 成功したら、一時ファイルを `fsync` してから最終的な保存先（例: `builds/<app_id>/<release_id>/<artifact_id>`）へ `rename` で移し、移し先のディレクトリも `fsync` する（しないと、電源断で移動そのものが失われることがある）。そのうえで DB への登録を1つのトランザクションで行う。`rename` は同じファイルシステム内なので原子的で、途中の状態のファイルが配信されることはない
- 接続が途中で切れた場合や、処理中にプロセスが落ちた場合に備え、一時ディレクトリに残ったファイルは、起動時と日次のジョブで削除する（作成から一定時間を過ぎたもの）

## メタデータの抽出

アップロードされたファイルは、認証済みの CI・管理者から届くものだが、壊れたファイルや意図しない内容にも耐えるよう、次を守る。

- ZIP（IPA / APK）は中央ディレクトリから必要なエントリだけを読む。ディスクには展開しない（パスの細工によるディレクトリ外への書き込みを避ける）
- 読み出すエントリごとに、展開後のサイズに上限を設ける（例: Info.plist やプロファイルは数MB、アイコンは数十MB）。圧縮率の極端なファイル（ZIP 爆弾）で資源を使い切らないようにする
- 外部コマンドを使う場合は、タイムアウトを設ける

### IPA

- `Payload/<名前>.app/Info.plist`（バイナリ plist）から `CFBundleIdentifier`、`CFBundleShortVersionString`、`CFBundleVersion`、表示名（`CFBundleDisplayName`、無ければ `CFBundleName`）を読む
- アイコン: `CFBundleIcons` → `CFBundlePrimaryIcon` → `CFBundleIconFiles` に挙がっているファイル名から、`.app` 直下にある PNG のうち最も大きいものを選ぶ
  - iOS アプリに含まれる PNG は、Xcode が独自形式（CgBI 形式）に変換している。そのままでは一般的なブラウザで表示できないため、次の手順で通常の PNG に戻す: `CgBI` チャンクを取り除く → `IDAT` を zlib ヘッダーなしの deflate として展開する → 画素を BGRA から RGBA に並べ替え、乗算済みアルファを元に戻す → zlib 形式で圧縮し直し、各チャンクの CRC を計算し直す
  - アイコンがアセットカタログ（`Assets.car`）の中にしか無く、`.app` 直下に PNG が見つからない場合は、アイコンを抽出しない（アプリに登録した既定のアイコンを使う）。`Assets.car` の解析は行わない
- `embedded.mobileprovision`: CMS（PKCS#7）で署名された plist。署名は検証せず（情報の表示と期限の通知に使うだけで、セキュリティ上の判断には使わないため）、中に包まれた plist を取り出して次を読む
  - `ExpirationDate`: プロファイルの有効期限
  - `ProvisionedDevices`: 含まれる端末の UDID 一覧（Ad Hoc の場合）
  - `ProvisionsAllDevices`: `true` なら In-House（端末を限定しない）
  - `DeveloperCertificates`: 署名証明書（DER）。最初の証明書の有効期限（notAfter）を署名証明書の有効期限として記録する
  - CMS と X.509 の解析には、Apple が公開している Swift のライブラリ（swift-asn1、swift-certificates）を使う想定とする（実装時に確認する）

### APK

- `AndroidManifest.xml` と `resources.arsc` はバイナリ形式で、アプリ名やアイコンを得るにはリソースの解決が必要になる。自前で実装すると重いため、Android SDK の `aapt2`（`aapt2 dump badging`）をコンテナイメージに含めて使う
  - 実装時に次の2点を確認する。(1) 動作環境: `aapt2` の Linux 版は主に x86_64 向けに配布されている。VPS とコンテナイメージは x86_64 に決めた（ADR-0008）ため、確認するのは APIサーバーのコンテナイメージ（Debian ベース）の中で動くかだけになる。(2) ライセンス: 入手元によって Android SDK の利用規約がかかるため、コンテナイメージに含めて配布してよいか
  - どちらかで使えない場合は、`AndroidManifest.xml`（バイナリ XML）と `resources.arsc` の解析を自前で実装する。その場合でも最低限 `package`、`versionCode`、`versionName` は取れるようにし、アプリ名とアイコンが取れなければアプリに登録した値を使う
  - 取り出すもの: `package` の `name`、`versionCode`、`versionName`、`application-label`、アイコンのパス（最も高い密度のもの）
  - アイコンが XML（アダプティブアイコンやベクター）の場合は描画できないため、同じ名前の PNG（`mipmap-*` 等）があればそれを使い、無ければアイコンを抽出しない
- split APK の場合は、ABI（`native-code`）も記録する
