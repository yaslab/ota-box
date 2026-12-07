# API設計 補足

`openapi.yaml` だけでは表しにくい、APIサーバー内部の処理方式を書く。要件は仕様書（`docs/spec.md`）を参照。エンドポイントの定義は `openapi.yaml` にあり、認証まわりはステップ3で、アプリ・リリース・端末まわりはステップ4で、配布まわりはステップ5で、画面が使うホーム・管理画面まわりはステップ6で追加した。

## 認証まわりの約束

- 認証の流れ（ログイン、アクティベーション、パスワード再設定、TOTP 再登録）は `docs/design/security.md` に定める。ここでは API の形だけを補足する
- セッション Cookie は `__Host-ota_session`、一次認証後の中間 Cookie は `__Host-ota_preauth`。どちらも `Secure; HttpOnly; SameSite=Lax; Path=/`
- セッションで認可する状態変更リクエストは CSRF トークンを `X-CSRF-Token` ヘッダーで要求する。トークンはログイン完了時のレスポンスと `GET /account` で払い出す
- アクティベーションと TOTP 再登録は2段階に分ける。パスワード（再登録では現在のパスワード）の入力を受けて otpauth URL を返し、確認コードの入力で確定する。確定するまでのシークレットの扱いは `docs/design/security.md` を参照
- 認証不要のエンドポイント（ログイン、アクティベーション、パスワード再設定、TOTP 再登録）は、`openapi.yaml` で `security: []` を明示する。CI の lint（既定ルールの `security-defined`）が、認証の指定がない operation を error にするため（ADR-0010）
- エラーはすべて `{ "error": { "code", "message" } }` の形で返す。一次認証の失敗は理由を区別せず `401` で同じ文言を返す

## アプリ変更

- `PATCH /api/apps/{app_id}` でプラットフォームを変えようとした場合、そのアプリにリリースが1件でもあれば `409` で拒否する。同じプラットフォームの指定や、名前・bundle_id / package名だけの変更は通常どおり受け付ける
- ルートで事前に確認するだけでなく、リポジトリの UPDATE 文でも「プラットフォームが同じ」または「リリースが無い」ことを条件にし、確認後にリリースが登録された場合も変更が通らないようにする
- 逆向きの競合にも備える。アップロードは開始時に読んだプラットフォームをリリース登録のトランザクション内で再確認し、受信・抽出の間にプラットフォームが変わっていたら `409` で拒否してリリースを作らない（移動済みファイルも削除する）

## 端末登録

- `POST /api/devices` の単体登録（JSON）では `user_id` を必須とし、省略・null は `400` とする
- CSV 取り込みの列は `udid,user_id[,product[,os_version]]` とし、`user_id` が無い・空の行は行エラーにする
- 必須化前に登録された所有者なしの既存行は削除せず残す。応答の `user_id` が null になるのはその既存行の場合だけである
- 所有者なしの既存行を解消するには、管理者が `PATCH /api/devices/{id}` の `user_id` で所有者を付け替える。同じ UDID をユーザーが登録して保留（pending）になっている場合は、その保留中の登録を承認することでも解消できる

## 配布ページと配信（ステップ5）

- 管理 API は `GET /api/pages`（`app_id` で絞り込み可）、`GET /api/pages/{id}`、`POST /api/pages`、`PATCH /api/pages/{id}`、`POST /api/pages/{id}/revoke`、`POST /api/pages/{id}/rotate-token`。ページトークンは 32 バイトのランダム値を base64url にしたもので、DB には SHA-256 ハッシュだけを保存する。トークンそのものとページ URL は作成時と再発行時にだけ返し、一覧・詳細には含めない
- 作成・変更では、アプリが存在すること、名前が空でないこと、`pinned` の対象リリースがそのアプリの有効なリリースであること、有効期限が未来であること、閲覧を許可するユーザーが存在することを検証する。`latest` と `pinned_release_id` の同時指定のような矛盾は `400` とする。失効済みページの変更・トークン再発行は `409`、失効の繰り返しは監査ログを増やさず現在の状態を返す。ただし変更で対象リリース（`release_mode` と `pinned_release_id`）を変えていない場合は固定先を検証し直さない。固定先が無効化・削除された後でも、名前や閲覧ユーザーの変更はできる（その間ダウンロードは不可として返る）
- 配布ページの画面が使う JSON は `GET /api/distribution-pages/{page_token}` とし、HTML の `GET /d/{page_token}` 自体はステップ6で作る。この取得の時点で表示対象リリースを確定する（`latest` はそのアプリの最新の有効リリース、`pinned` は固定したリリース。固定したリリースが無効化・削除済みの場合は、別のリリースに差し替えず、ダウンロード不可として返す）。iOS ではこの時点でユーザーごと・リリースごとのダウンロードトークンを発行し、manifest の URL と `itms-services://` のインストール URL を返す。Android / デスクトップではセッションで認可するダウンロードパスを返す
- 端末の対応状況は同じ JSON に含める。Ad Hoc ではログイン中のユーザーの有効な登録端末が `release_provisioned_devices` に含まれるかを端末ごとに返し、全体は `included` / `not_included` / `no_devices` とする。In-House は `unlimited`、iOS 以外は `not_applicable`。UDID そのものは返さない
- 「そのページで取得してよいリリース」は、特定リビジョン固定（`pinned`）のページでは固定したリリースだけ、最新固定（`latest`）のページではそのアプリの有効なリリースすべてとする。この規則を、バージョン履歴、セッション認可のダウンロード（トークン経路とホームの ID 経路で共通の処理）、アイコン取得、ダウンロードトークンの発行（表示対象と履歴に含まれる、取得してよいリリースに対してだけ発行する）のすべてに適用する。固定ページで別のリリースの `release_id` を指定したセッション認可ダウンロードは `404` とし、アイコンは代替画像を返す。発行済みのダウンロードトークンは、固定先を変えた後も旧リリースのまま有効期限（24時間）まで有効とする（`docs/design/security.md`）
- 失効・期限切れのページは、配布 JSON、セッションでのダウンロード、ダウンロードトークンでの取得のすべてで `410` とする。閲覧を許可されていないユーザーは `403`、存在しないページトークンは `404` とする。管理者は閲覧を許可するユーザーに含まれていなくてもすべてのページを閲覧・ダウンロードできる
- ダウンロードトークンの形式は `v1.<親鍵の世代>.<base64url の JSON>.<base64url の署名>` とする。JSON はユーザー ID、ページ ID、リリース ID、有効期限（発行から24時間）を持ち、署名は `v1.<世代>.<JSON>` に対する HMAC-SHA256（鍵は親鍵から用途 `download-token-signing` で導出）。検証では署名と期限に加え、ユーザーが有効か、ページが失効・期限切れでないか、リリースが有効か、閲覧権が残っているか（管理者は除く）を DB で確認する。形式不正・署名不正・期限切れは `401`、状態による拒否は `403`（ページの失効・期限切れは `410`）とする
- ファイル本体は API サーバーでは流さず、認可を通った場合に空の本文と `X-Accel-Redirect: /<ビルド保存ディレクトリ内の相対パス>` を返し、Caddy の `handle_response` で `file_server` に渡す（`docs/design/infrastructure.md`）。保存先パスは各要素をパーセントエンコードし、絶対パスや `..` を含む行では配信しない。`Content-Type` は `release_artifacts` の値、`Content-Disposition` は元のファイル名（ASCII の代替名と RFC 5987 の UTF-8 形式の両方）とする。認可が要る応答には `Cache-Control: private, no-store` を付ける
- インストールイベントは manifest 取得（`manifest`）とファイル取得（`file`）で記録し、アイコン取得では記録しない。Range リクエストの続き（先頭以外）と HEAD は同じダウンロードの一部として数えない。ページ、リリース、ファイル、ユーザー、ユーザーエージェント、クライアント IP を残し、保持は1年とする

## 配布用アイコンと manifest

- `GET /i/{download_token}/icon.png` は、ダウンロードトークンの検証を通った場合に、対象リリースの `releases.icon_path` が指す抽出済みアイコンを `image/png` で返す。`icon_path` が NULL の場合は 404 にせず、後述の「代替画像」の共通アセットを `image/png` で返す。デスクトップなど、そもそもアイコンを抽出できないリリースでも同じ扱いとし、別のリリースのアイコンでは代用しない。ただし `/i/...` は iOS の itms-services 用であり、代替画像になるのは、アイコンを抽出できなかった IPA の場合である（たとえばアイコンがアセットカタログの中にしか無い場合）
- ホーム・配布ページの表示には `GET /d/{page_token}/releases/{release_id}/icon.png`（ID経路では `GET /distribution/{page_id}/releases/{release_id}/icon.png`）を使う。セッションとページの閲覧権で認可し、「そのページで取得してよいリリース」（上記）のアイコンを返す。最新固定のページを開いた後に新しいリリースが上がっても、表示中のページのアイコン URL はそのまま使える。取得してよいリリースでない場合（固定ページで別のリリース、無効なリリース、別アプリのリリースなど）や抽出できなかった場合は、404 にせず代替画像を返す。表示対象リリースが無い場合は `GET /assets/fallback-icon.png` を使う
- manifest の `display-image` と `full-size-image` は、対象リリースにアイコンが無い場合も省略せず、どちらも同じ `download_token` を使った `icon.png` の URL を入れる。同じ画像を両方に使い、`display-image` の 57×57 は目安とする（iOS が縮小して表示する）。これにより、抽出済みアイコンがある場合はその画像、無い場合は代替画像が使われる。manifest の `bundle-identifier` はアプリの登録値、`bundle-version` はリリースのバージョン、`title` はアプリ名とし、XML の特殊文字はエスケープする

## ビルドのアップロード処理

対象: `POST /api/apps/{app_id}/releases`（仕様書 セクション6.1）

数百MB〜数GBのファイルを、APIサーバーのメモリに載せずに受け取る。

- リクエストボディはストリーミングで読み、マルチパートもストリーミングで分解する（ボディ全体やパート全体をメモリに溜める実装は使わない）
- 各ファイルのパートは、ビルド保存ディレクトリと同じファイルシステム上の一時ディレクトリ（`builds/.tmp/`）に書き出す。書き出しと同時に次を行う
  - SHA-256 を計算する（読み直さずに済むようにする）
  - 書き込んだバイト数を数え、仕様書の上限（1ファイル 2GB、合計 4GB）を超えた時点で受信を打ち切り、`413` を返す
- すべてのパートを受け取ったら、メタデータの抽出と検証（下記）を行う。失敗したら一時ファイルを削除してエラーを返す
- 成功したら、一時ファイルを `fsync` してから最終的な保存先（`builds/<app_id>/<UUID>/<ファイル名>`）へ `rename` で移し、移し先のディレクトリも `fsync` する（しないと、電源断で移動そのものが失われることがある）。そのうえで DB への登録を1つのトランザクションで行う。ファイルを移す時点では DB 登録前でリリース ID がまだ無いため、リリースごとのディレクトリ名には UUID を使う。`<ファイル名>` は元のファイル名の `lastPathComponent` だけを取り（空・`.`・`..` の場合は `file`）、同じリリース内で名前が重なった場合は拡張子の前に `-<連番>` を付ける（例: `app-2.apk`）。`rename` は同じファイルシステム内なので原子的で、途中の状態のファイルが配信されることはない
- 接続が途中で切れた場合や、処理中にプロセスが落ちた場合に備え、一時ディレクトリに残ったファイルは、起動時と日次のジョブで削除する（作成から一定時間を過ぎたもの）

### アップロードのフォーム構成（ステップ4で具体化）

- iOS: ファイルパート `file` が1つ
- Android: ファイルパート `file`（universal）または `file_<abi>`（split APK）。`<abi>` は `armeabi-v7a` / `arm64-v8a` / `x86` / `x86_64` のいずれかとし、空や未知の ABI は `400` とする。aapt2 の `native-code` が取れた場合は、パート名の ABI がその中に含まれることも確認する（`native-code` が取れない APK はパート名の ABI を記録する）。ABI はパート名の接尾辞を優先し、`file` の場合は aapt2 の `native-code` から取る（`native-code` が複数ある場合は universal APK として扱い、ABI は記録しない）
- デスクトップ: ファイルパート `file_macos` / `file_windows` / `file_linux`。テキストフィールド `version` と `build_number` が必須、`release_notes` は任意（全プラットフォーム共通で受け付ける）
- 抽出したアイコンは、そのリリースのファイルと同じ `builds/<app_id>/<UUID>/icon.png` に保存し、`releases.icon_path` に記録する。アイコンはリリース単位で持ち、抽出できなかったリリースでは `icon_path` を NULL にする。リリースごとの既定アイコンは DB やビルド保存ディレクトリには持たず、表示・配信時はサーバーに同梱する代替画像を使う。別のリリースのアイコンで代用しない。デスクトップではアイコン抽出を行わず、`icon_path` は常に NULL になる
- ZIP の読み取りは、ファイル全体をメモリに載せず、セントラルディレクトリと必要なエントリだけをランダムアクセスで読む（数GB の IPA でもメタデータ抽出のメモリ使用量はエントリの上限サイズ程度に収まる）

## メタデータの抽出

アップロードされたファイルは、認証済みの CI・管理者から届くものだが、壊れたファイルや意図しない内容にも耐えるよう、次を守る。

- ZIP（IPA / APK）は中央ディレクトリから必要なエントリだけを読む。ディスクには展開しない（パスの細工によるディレクトリ外への書き込みを避ける）
- 読み出すエントリごとに、展開後のサイズに上限を設ける（例: Info.plist やプロファイルは数MB、アイコンは数十MB）。圧縮率の極端なファイル（ZIP 爆弾）で資源を使い切らないようにする
- 外部コマンドを使う場合は、タイムアウトを設ける

### IPA

- `Payload/<名前>.app/Info.plist`（バイナリ plist）から `CFBundleIdentifier`、`CFBundleShortVersionString`、`CFBundleVersion` を読む
- アイコン: `CFBundleIcons` → `CFBundlePrimaryIcon` → `CFBundleIconFiles` に挙がっているファイル名から、`.app` 直下にある PNG のうち最も大きいものを選ぶ
  - iOS アプリに含まれる PNG は、Xcode が独自形式（CgBI 形式）に変換している。そのままでは一般的なブラウザで表示できないため、次の手順で通常の PNG に戻す: `CgBI` チャンクを取り除く → `IDAT` を zlib ヘッダーなしの deflate として展開する → 画素を BGRA から RGBA に並べ替え、乗算済みアルファを元に戻す → zlib 形式で圧縮し直し、各チャンクの CRC を計算し直す
  - アイコンがアセットカタログ（`Assets.car`）の中にしか無く、`.app` 直下に PNG が見つからない場合は、アイコンを抽出しない（そのリリースの `icon_path` は NULL になる）。`Assets.car` の解析は行わない
- `embedded.mobileprovision`: CMS（PKCS#7）で署名された plist。署名は検証せず（情報の表示と期限の通知に使うだけで、セキュリティ上の判断には使わないため）、中に包まれた plist を取り出して次を読む
  - `ExpirationDate`: プロファイルの有効期限
  - `ProvisionedDevices`: 含まれる端末の UDID 一覧（Ad Hoc の場合）
  - `ProvisionsAllDevices`: `true` なら In-House（端末を限定しない）
  - `DeveloperCertificates`: 署名証明書（DER）。最初の証明書の有効期限（notAfter）を署名証明書の有効期限として記録する。無い場合や読み取れない場合は記録しない（`null`）。CMS の証明書セットにあるのはプロファイルに署名した Apple 側の証明書で開発者の署名証明書ではないため、代わりに使わない
  - プロファイルの種別は次の順で判定し、配布ページからインストールできる Ad Hoc / In-House だけを受け付ける
    - `ProvisionsAllDevices` が `true`: In-House として受け付ける
    - `ProvisionedDevices` が無い、または空: App Store プロファイルとして拒否する（`400`）
    - `Entitlements` の `get-task-allow` が `true`: Development プロファイルとして拒否する（`400`）
    - それ以外: Ad Hoc として受け付ける
  - CMS と X.509 の解析には、Apple が公開している Swift のライブラリ（swift-asn1、swift-certificates）を使う想定とする（実装時に確認する）
  - ステップ4での確認結果（2026-12-06）: swift-certificates（1.21.2）の CMS 型（`CMSContentInfo` 等）は内部型（`@usableFromInline`）で、公開 API の `CMS` は署名と検証だけで、カプセル化されたコンテンツ（plist）を取り出す手段がない。そのため CMS の構造自体は SwiftASN1 で直接たどり（DER のノードを歩いて EncapsulatedContentInfo の OCTET STRING を取り出す）、証明書の解析だけ X509 の `Certificate` を使う方式にした。openssl で生成した CMS 署名付き plist のフィクスチャで、ExpirationDate・ProvisionedDevices が読めることを確認済み。署名証明書の有効期限は plist 内の `DeveloperCertificates` だけを情報源とし、無い場合は `null` とする（CMS 側の証明書セットへはフォールバックしない）。DER として読めない場合は、平文で見えている `<plist>…</plist>` の範囲を切り出すフォールバックも用意した

### APK

- `AndroidManifest.xml` と `resources.arsc` はバイナリ形式で、アイコンを得るにはリソースの解決が必要になる。自前で実装すると重いため、Android SDK の `aapt2`（`aapt2 dump badging`）をコンテナイメージに含めて使う
  - 実装時に次の2点を確認する。(1) 動作環境: `aapt2` の Linux 版は主に x86_64 向けに配布されている。VPS とコンテナイメージは x86_64 に決めた（ADR-0008）ため、確認するのは APIサーバーのコンテナイメージ（Debian ベース）の中で動くかだけになる。(2) ライセンス: 入手元によって Android SDK の利用規約がかかるため、コンテナイメージに含めて配布してよいか
  - ステップ4での確認結果（2026-12-06）: (1) Google の Maven リポジトリで配布されている aapt2 バイナリ（8.7.3-12006047、x86_64 ELF）は、この開発環境（x86_64 Linux、glibc 系）で `aapt2 version` と `dump badging` が動作することを確認した。リンクするライブラリは libc・libstdc++ 等の標準的なものだけで、Debian 13（glibc 2.41）はそれより新しいため、コンテナ内でも動く見込み（コンテナ内での実走は Docker が無いこの環境では未確認）。(2) Maven 配布のアーティファクトには Apache License 2.0 の NOTICE が同梱されており、aapt2 本体は Apache 2.0 で再配布できる。一方、Android SDK の zip は SDK ライセンス契約の対象で再配布に制限があるため、入手元は Maven のアーティファクトにし、Dockerfile で版と SHA-256 を固定して取得し、NOTICE もイメージに含める。実行時に aapt2 が見つからない・失敗した場合は、下記の自前解析にフォールバックする
  - どちらかで使えない場合は、`AndroidManifest.xml`（バイナリ XML）と `resources.arsc` の解析を自前で実装する。その場合でも最低限 `package`、`versionCode`、`versionName` は取れるようにし、アイコンが取れなければそのリリースの `icon_path` は NULL にする
  - 取り出すもの: `package` の `name`、`versionCode`、`versionName`、アイコンのパス（最も高い密度のもの）
  - アイコンが XML（アダプティブアイコンやベクター）の場合は描画できないため、同じ名前の PNG（`mipmap-*` 等）があればそれを使い、無ければアイコンを抽出しない
- split APK の場合は、ABI（`native-code`）も記録する。universal APK（`native-code` が複数）は ABI を記録しない

## 代替画像

- 代替画像は、ホーム・配布ページの表示と manifest の画像アセットで共通に使う、サーバーに同梱する静的アセットとする。DB やビルド保存ディレクトリには保存しない
- 代替画像は 512×512 の PNG を1つ用意し、`server/Sources/App/Resources/fallback-icon.png` に置いて SwiftPM のリソースとして同梱する。図柄はこのリポジトリ用に生成した単純な幾何学図形（角丸のタイル、箱、ダウンロードの矢印）で、外部の画像素材は使っていないため、第三者のライセンスはかからない
- 配信パスは `GET /assets/fallback-icon.png` とする。秘密を含まないため認証は不要で、キャッシュを許可する。セッション認可のアイコン取得と manifest 用の `icon.png` で代替画像になる場合は、認可を通った応答として同じファイルを返す

## Web UI と画面用 API（ステップ6）

- 画面は `server/Sources/App/Resources/web-ui.html` の静的なシェルと、`/assets/web-ui.css`・`/assets/web-ui.js`・`/assets/web-ui-qr.js`（QR 生成）で構成し、JSON API を呼んでブラウザ側で描画する。シェル自体にはユーザーやリリースのデータを含めないため、セッションなしで返しても情報は漏れない。未ログインの配布ページはログイン案内だけを表示する。応答には `Cache-Control: no-store`、`Referrer-Policy: no-referrer`（ページトークンを含む URL を外部へ渡さないため）と CSP を付ける。CSP の詳細は `docs/design/security.md`
- 画面のパスは `/`（ホーム）、`/login`、`/totp`、`/password-reset`、`/password-reset/{token}`、`/activate/{token}`、`/totp-reset/{token}`、`/account/settings`、`/device-registration`、`/d/{page_token}`、`/distribution/{page_id}`、`/admin` 以下（`apps` / `pages` / `users` / `tokens` / `devices` / `audit-logs` / `failed-mail` / `profile-expiry`）とする。設計モックは `docs/design/ui/` の各ファイルと対応する
- ホームの表示データは `GET /api/home`。ページトークンはハッシュだけを保存するため、ホームから既存ページのトークン URL は作れない。ホームはページ ID の配布ページへリンクし、表示データは `GET /api/distribution/{page_id}`、ダウンロードは `GET /distribution/{page_id}/releases/{release_id}/artifacts/{artifact_id}`、アイコンは `GET /distribution/{page_id}/releases/{release_id}/icon.png` とする（理由は ADR-0011）。セッションと閲覧権（管理者は全ページ可）の確認、失効・期限切れの `410`、閲覧権が無い場合の `403`、「そのページで取得してよいリリース」の規則はトークン経路と同じで、ダウンロードとアイコンの処理は両経路で共通にする。リリース ID の無い `GET /distribution/{page_id}/icon.png` は表示対象リリースのアイコンとして残す
- 配布ページの表示データには `history`（「そのページで取得してよいリリース」を新しい順に。固定ページでは固定したリリースだけ）を含め、各リリースのリンクは表示対象と同じ方式で発行する（iOS はダウンロードトークン、Android / デスクトップはセッション認可パス）
- 管理画面用の読み取り API は `GET /api/audit-logs`（`action` / `actor_type` / `actor_id` / `from` / `to` で絞り込み、`limit` は最大500、`offset` でページング）、`GET /api/failed-mail`（本文は選択も返却もしない）、`GET /api/profile-expiry`（既定30日、`days` で変更可）、`GET /api/devices/export.txt`（Apple の一括登録形式。有効な端末のみ、`Cache-Control: private, no-store`）とし、いずれも管理者セッションを要求する
- アップロード `POST /api/apps/{app_id}/releases` は、Bearer のアップロード用 API トークン（対象アプリに限定）のほか、管理画面からの管理者セッション＋CSRF でも受け付ける。監査ログの操作者と `releases.uploaded_by_user_id` / `uploaded_by_token_id` は、どちらの経路かで切り替える。どちらも無い場合は `401` とする
- QRコード（配布ページ URL と TOTP の otpauth URL）は画面の JavaScript 内で生成する（バイトモード、誤り訂正レベル M、バージョン1〜10）。ページトークンや TOTP シークレットを外部サービスへ送らないためで、外部依存も持たない。既知の文字列に対する出力行列を固定値と比べるテストを `tools/web-ui-qr-test/` に置き、CI で実行する
