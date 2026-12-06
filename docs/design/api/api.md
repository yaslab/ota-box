# API設計 補足

`openapi.yaml` だけでは表しにくい、APIサーバー内部の処理方式を書く。要件は仕様書（`docs/spec.md`）を参照。エンドポイントの定義は `openapi.yaml` にあり、認証まわりはステップ3で、アプリ・リリース・端末まわりはステップ4で追加した（配布まわりはステップ5以降で追加する）。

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

## 配布用アイコンと manifest（ステップ5で実装）

- `GET /i/{download_token}/icon.png` は、ダウンロードトークンの検証を通った場合に、対象リリースの `releases.icon_path` が指す抽出済みアイコンを `image/png` で返す。`icon_path` が NULL の場合は 404 にせず、後述の「代替画像」の共通アセットを `image/png` で返す。デスクトップなど、そもそもアイコンを抽出できないリリースでも同じ扱いとし、別のリリースのアイコンでは代用しない。ただし `/i/...` は iOS の itms-services 用であり、代替画像になるのは、アイコンを抽出できなかった IPA の場合である（たとえばアイコンがアセットカタログの中にしか無い場合）
- manifest の `display-image` と `full-size-image` は、対象リリースにアイコンが無い場合も省略せず、どちらも同じ `download_token` を使った `icon.png` の URL を入れる。同じ画像を両方に使い、`display-image` の 57×57 は目安とする（iOS が縮小して表示する）。これにより、抽出済みアイコンがある場合はその画像、無い場合は代替画像が使われる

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
- 代替画像は 512×512 の PNG を1つ用意し、ステップ5で実装に含める
