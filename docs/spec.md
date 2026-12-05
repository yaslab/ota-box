# OTA Box — 自前OTA配布サーバー 仕様ドラフト

- プロジェクト名: **OTA Box**（2026-12-05に決定）
- 作成: 2026-12-05
- 目的: Firebase App Distribution / DeployGate 等の外部サービスを使わず、テストビルド（iOS / Android / デスクトップ）を自前で配布するためのサーバー仕様を定める

## 1. 前提とスコープ

- 対象: 社内・テスター向けの未公開ビルド配布
  - iOS: Ad Hoc 署名IPAのOTAインストール（Enterprise証明書がある場合はIn-Houseも同じ仕組みで可）
  - Android: APKの直接配布（AABは配布不可。APKを別途生成する）
  - デスクトップ: macOS / Windows / Linux ビルドの単純ダウンロード
- 非対象: App Store / Google Play 公開、TestFlight連携、MDMによる強制インストール
- 制約（Apple側の仕様であり、自前化しても回避できない）
  - iOS Ad Hoc はプロビジョニングプロファイルに登録された端末（製品ファミリーごと年100台まで）しかインストールできない
  - 端末追加のたびにプロファイル再作成＋再署名（または再ビルド）が必要

## 2. iOS OTAインストールの技術要件

インストールの流れ: テスターがSafariで配布ページを開く → `itms-services://` リンクをタップ → iOSが manifest.plist を取得 → 記載されたURLからIPAをダウンロード → 署名とプロファイルを検証してインストール。

サーバー側の必須要件:

- manifest.plist と IPA の両方を **HTTPS（端末が信頼する証明書）** で配信する。HTTPや自己署名証明書は不可
- 両URLとも **ログイン・Cookie・同意画面リダイレクトなしで直接ファイルが返る** こと。iOSはブラウザセッションではないため、認証付きURLではインストールできない（＝配布ファイルは実質「URLを知る者は取得可能」になる。対策はセクション8）
- MIMEタイプ: `.plist` → `text/xml`（または `application/xml`）、`.ipa` → `application/octet-stream`
- manifest.plist の構造（サーバーがリリースごとに動的生成する）
  - `items[0].assets`: `software-package`（IPAのURL、必須）、`display-image`（57×57、任意）、`full-size-image`（512×512、任意）
  - `items[0].metadata`: `bundle-identifier`、`bundle-version`、`kind = software`、`title`
- itms-services リンクの形式: `itms-services://?action=download-manifest&url=<manifestのURLを全体URLエンコード>`
  - manifest URL自体にクエリ文字列（署名付きURL等）が含まれる場合は、全体をパーセントエンコードしないと途中で切れる
  - リンクは配布ページの `<a href>` に直接置く（短縮URL等のリダイレクト経由は不安定）。アプリ内WebViewでは開けないため「Safariで開く」案内を併記する

## 3. 全体アーキテクチャ

```
[CI / 開発者] --アップロードAPI--> [APIサーバー] --保存--> [オブジェクトストレージ]
                                        |                        (IPA/APK/デスクトップ/アイコン)
                                        +--メタデータ--> [DB]
[テスター] --> [配布ページ(Web)] --> manifest生成 --> [ストレージ/CDN] から直接ダウンロード
[テスター] --> [端末登録ページ] --> .mobileconfig --> コールバックでUDID受信 --> [DB]
[管理者] --> [管理画面] / [ASC API連携ジョブ]（フェーズ3）
```

コンポーネント:

| 層 | 役割 |
|---|---|
| リバースプロキシ / TLS | HTTPS終端、静的ファイルとmanifestの配信、レート制限 |
| APIサーバー | アップロード、メタデータ管理、配布ページ・マニフェスト生成、UDID受信、管理API |
| ストレージ | ビルド実ファイル（バージョンごとに不変。差し替え禁止） |
| DB | アプリ、リリース、配布ページ、テスター、端末、インストール記録 |
| Web UI（フロントエンド） | 配布ページ（テスター向け）、端末登録ページ、管理画面 |

## 4. インフラ（決定: VPS単体構成）

採用構成（2026-12-05に決定。経緯と代替案の検討は `docs/adr/0001-infrastructure-single-vps.md` を参照）:

- VPS 1台にすべてを同居させる
  - リバースプロキシ / TLS: Caddy（Let's Encrypt の証明書を自動取得・更新）
  - APIサーバー: 単一プロセス（配布ページ・管理画面のHTML生成も担う）
  - DB: SQLite（ファイル1つ。バックアップはファイルコピーで足りる規模）
  - ビルド実ファイル: ローカルディスク上の専用ディレクトリ
- 実行形態: Caddy と APIサーバーは Docker コンテナとして動かし、Docker Compose で管理する。SQLite ファイルとビルド保存ディレクトリはホスト側のボリュームに永続化する（ADR-0001）
- 構築・デプロイ: VPS の初期設定とデプロイは Ansible プレイブックで行い、手順をコードとしてリポジトリに残す（ADR-0001）
- 月額目安: 数百〜1,500円

帯域の目安: IPA 100MB × 50台 × 月4リリース = 20GB/月。VPSの転送量枠で概ね足りるが、デスクトップビルドを混ぜると増えるため、保持ポリシー（セクション10）でディスクと転送量を抑える。

将来の移行パス: 帯域やディスクが問題になったら、ビルド実ファイルの置き場だけをオブジェクトストレージ（S3 / Cloudflare R2 等）へ移す。配信URLはAPIサーバーが生成する設計（セクション6.2）のため、向き先の変更だけで移行できる。それ以外の構成（PaaS等）は現時点の規模では採用しない。

## 5. データモデル

- `apps`: id、名前、プラットフォーム（ios/android/desktop）、bundle_id / package名、アイコン
- `releases`: id、app_id、バージョン、ビルド番号、ファイルの保存先、サイズ、SHA-256、リリースノート、アップロード者、日時、ステータス（有効/無効）
- `distribution_pages`: id、app_id、名前（用途別: 社内用 / 顧客確認用など）、アクセストークン（URL用）、パスワードハッシュ（必須）、有効期限、対象リリース（最新固定 / 特定リビジョン固定）
- `testers`: id、名前、メール、所属ページ
- `devices`: id、tester_id、UDID、製品名（PRODUCT）、OSバージョン、Apple登録状態（未登録/登録済/プロファイル反映済）
- `install_events`: ページ、リリース、端末（UA）、日時（インストール開始の記録。iOSは完了通知がないため「manifest取得＝インストール試行」までしか追えない）

## 6. API仕様

### 6.1 管理API（認証必須: 管理者トークン / CIトークン）

- `POST /api/apps/{app_id}/releases` : マルチパートでビルドをアップロード。サーバー側でIPA/APKからメタデータ（bundle_id、バージョン、ビルド番号、アイコン）を自動抽出して登録する
- `GET /api/apps`, `GET /api/apps/{app_id}/releases` : 一覧
- `PATCH /api/releases/{id}` : リリースノート編集、有効/無効の切り替え
- `POST /api/pages`, `PATCH /api/pages/{id}` : 配布ページの作成・設定（対象リリース、期限、パスワード）
- `GET /api/devices` : 登録端末の一覧とApple登録状態。UDIDのCSVエクスポート（Apple Developerポータルへの一括登録用）

### 6.2 配布API（テスター向け）

- `GET /d/{page_token}` : 配布ページ（HTML）。パスワード認証必須（セッションCookieで保持）。未認証ではリリース情報も表示しない
- `GET /d/{page_token}/manifest.plist` : 対象リリースのmanifestを動的生成（IPAの配信URL入り）
- `GET /d/{page_token}/download` : Android / デスクトップ向け。実ファイルへリダイレクトまたは直接配信（APKは `application/vnd.android.package-archive`）
- `GET /d/{page_token}/icon.png` : アイコン（manifestの画像アセット用）

### 6.3 端末登録API（iOS UDID収集）

- `GET /register/{token}` : 登録案内ページ（名前・メールの入力 → プロファイル取得へ誘導）
- `GET /register/{token}/enroll.mobileconfig` : Profile Service ペイロード（`PayloadType: Profile Service`、`DeviceAttributes: [UDID, DEVICE_NAME, PRODUCT, VERSION, SERIAL]`、コールバックURLにワンタイムトークンを含む）を返す。Content-Type は `application/x-apple-aspen-config`。可能ならTLS証明書で署名すると「未署名」警告を出さずに済む
- `POST /register/{token}/callback` : プロファイル導入時にiOSがデバイス属性をplist（PKCS#7署名付きの場合あり）でPOSTしてくる。パースして `devices` に保存し、完了ページへリダイレクト

### 6.4 バージョンチェックAPI（任意）

- `GET /api/check/{app_key}?version=x.y.z` : 最新リリースの有無、バージョン、配布ページURLをJSONで返す。Android / デスクトップアプリ内からの更新確認用（iOSはアプリ内から他アプリを更新できないため対象外）

## 7. Web UI（フロントエンド）

### 配布ページ（テスター向け、モバイル最適化）

- アプリ名・アイコン・最新バージョン・ビルド番号・更新日時・リリースノート
- インストールボタン（iOSは itms-services リンク、AndroidはAPKリンク、デスクトップはダウンロードリンク）
- QRコード表示（PCで開いた場合にスマホへ渡せるように）
- バージョン履歴（過去リリースへのリンク）
- 注意書き: 「Safariで開くこと」「インストールできない場合は端末登録が必要」＋端末登録ページへの導線
- 端末判定: UAでプラットフォームを判定し、対象外プラットフォームには案内を表示

### 管理画面

- アプリ/リリース一覧、アップロード（ドラッグ&ドロップ）、リリースノート編集
- 配布ページ管理（URL発行、パスワード、期限、対象リリースの切り替え）
- 端末管理（登録状況、CSVエクスポート、残り登録枠の表示＝Apple側の登録済み総数との突合はフェーズ3）
- インストール試行ログ

## 8. セキュリティ設計

- 前提: iOSの仕様上、manifest と IPA は無認証で取得可能でなければならない。したがって「配布URLを知る者はバイナリを取得できる」ことを前提に設計する（インストール自体はプロファイルで制限される）
  - 配布ページのトークンは推測困難なランダム値（128bit以上）にし、ページ単位で失効・再発行可能にする
  - 機密性の高いビルドはページに有効期限を設定し、期限後はmanifest生成を停止する
  - 配布ページはパスワード認証を必須とする（2026-12-06に決定。ADR: `docs/adr/0002-distribution-page-password.md`）。ただしパスワード保護が効くのは配布ページ（HTML）側のみで、manifest/IPA自体は無認証で取得可能な点は変わらない。そのため manifest/IPA のURLは別途トークン付きパスにし、認証済みページからのみリンクを出す
- 管理APIはトークン認証（CI用と管理者用を分離、ローテーション可能に）
- アップロード時にSHA-256を記録し、配信時に改ざん検知できるようにする
- UDIDは個人情報に準じて扱い、管理画面以外に表示しない。コールバックはワンタイムトークンで検証する
- 監査ログ: アップロード、ページ発行・失効、端末登録を記録

## 9. 署名自動化（フェーズ3、任意）

App Store Connect API（JWT認証、APIキー .p8）で以下を自動化できる:

- `POST /v1/devices` : UDIDの端末登録
- プロビジョニングプロファイルの再作成（devices / bundleIds / certificates / profiles リソース）
- 取得したプロファイルで既存IPAを再署名（要Macまたは再署名ツール。CIのmacOSランナーで実施するのが現実的）

これにより「テスターが端末登録 → 自動でプロファイル更新 → 再署名済みビルドが配布ページに載る」までを無人化できる。実装コストが最も高い部分なので、MVPには含めない。

## 10. 運用

- 保持ポリシー: リリースはアプリごとに最新10件または90日（外部サービスの150日に準ずる形でも可）。超過分は自動削除
- バックアップ: DB（SQLiteファイル）とビルド保存ディレクトリのスナップショットを日次で取得する
- 監視: 死活監視（外部サービスから配布ページへ定期アクセス）、証明書期限（Caddy/Let's Encrypt自動更新なら監視のみ）
- ログ: アクセスログは個人情報を含むため保持期間を決める（例: 90日）

## 11. フェーズ分け

| フェーズ | 内容 |
|---|---|
| MVP | VPS単体構成の構築、アップロードAPI＋メタデータ自動抽出、配布ページ（パスワード認証を含む）、manifest生成、Android/デスクトップ配信、管理画面の最小限 |
| フェーズ2 | UDID収集フロー（mobileconfig）、端末管理・CSVエクスポート、ページの有効期限、インストール試行ログ |
| フェーズ3 | ASC API連携（端末登録・プロファイル再生成）、再署名パイプライン、バージョンチェックAPI |

## 12. 決定事項・未決事項

決定済み:

1. 対象プラットフォーム: **iOS / Android / Desktop の3つ**（2026-12-05に決定）
2. インフラ: **VPS単体構成**（2026-12-05に決定。ADR: `docs/adr/0001-infrastructure-single-vps.md`）
3. 配布ページの認証: **パスワード必須**（2026-12-06に決定。ADR: `docs/adr/0002-distribution-page-password.md`）

未決事項:

4. フェーズ3（再署名の自動化）まで見据えるか、当面は手動再ビルド運用でよいか
