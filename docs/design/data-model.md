# テーブル設計（データモデル）

仕様書（`docs/spec.md` セクション5）のデータモデルを、SQLite のテーブル定義レベルに具体化する。要件は仕様書を参照。

## 共通の約束

- 主キーは `id INTEGER PRIMARY KEY AUTOINCREMENT` とする
- 日時は UTC の ISO 8601 文字列（`TEXT`）で保存する。形式は `YYYY-MM-DDTHH:MM:SSZ`（小数秒なし、`Z` 表記）に固定し、整形と解析は `Timestamp` に集約する。文字列比較で前後を判定するため、形式の揺れを持ち込まない。作成・更新を表す列は `created_at`、必要に応じて `updated_at`
- 真偽値は `INTEGER`（0 / 1）で保存する
- 列挙値（ステータス等）は `TEXT` で保存し、取りうる値を各テーブルの備考に書く。DB 側にも `CHECK` 制約を付ける
- 外部キーには `REFERENCES` を付け、`PRAGMA foreign_keys=ON` で有効にする。削除の伝播は原則として付けず、削除はステータス変更で表す
- パスワードハッシュ、トークン類のハッシュは `TEXT`、暗号化した値は `BLOB` で保存する。暗号化した値の形式は、先頭に形式バージョン（1バイト）と親鍵の世代番号（4バイト、ビッグエンディアン）を付け、続けて nonce と暗号文を1つにまとめた形式（AES-GCM の combined 形式）とする。復号は、値に付いた世代番号の親鍵から導出した鍵で行う（仕様書 セクション6.2）

## schema_migrations

適用済みマイグレーションの管理（実装都合のテーブル）。

| 列 | 型 | 備考 |
|---|---|---|
| version | INTEGER PRIMARY KEY | マイグレーション番号 |
| applied_at | TEXT NOT NULL | 適用日時 |
| min_compatible_version | INTEGER NOT NULL | 互換下限。そのマイグレーション適用後の DB で動ける、最も古いスキーマのバージョン（仕様書 セクション4の8）。デプロイ時の互換性確認に使う |

## apps

テーブル自体はステップ3で作成する（`api_tokens` が参照するため）。エンドポイントはステップ4。

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| name | TEXT NOT NULL | 表示名 |
| platform | TEXT NOT NULL | `ios` / `android` / `desktop` |
| bundle_id | TEXT | iOS の Bundle ID、Android の package 名。ios / android では必須（空文字も不可。アプリ側で検証する）、desktop では NULL 可 |
| icon_path | TEXT | 旧形式の列。アイコンはリリース単位で持つため新規には使わない。前方互換のため当面残し、次以降のマイグレーションで削除する |
| created_at | TEXT NOT NULL | |
| updated_at | TEXT NOT NULL | |

## releases

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| app_id | INTEGER NOT NULL REFERENCES apps(id) | |
| version | TEXT NOT NULL | 表示バージョン |
| build_number | TEXT NOT NULL | |
| release_notes | TEXT | |
| uploaded_by_user_id | INTEGER REFERENCES users(id) | ユーザー経由の場合 |
| uploaded_by_token_id | INTEGER REFERENCES api_tokens(id) | CI 経由の場合 |
| status | TEXT NOT NULL | `active` / `disabled` / `deleted`（deleted は実ファイルを保持ポリシーで削除済み。deleted から他の状態には戻さない） |
| is_protected | INTEGER NOT NULL DEFAULT 0 | 1 なら保持ポリシーの自動削除の対象外 |
| icon_path | TEXT | そのリリースのビルドから抽出したアイコンの保存先（ビルド保存ディレクトリ内の相対パス）。抽出できなかった場合は NULL。リリースごとの既定アイコンは DB やビルド保存ディレクトリには持たず、表示・配信時はサーバーに同梱する代替画像を使う |
| created_at | TEXT NOT NULL | |

索引: `(app_id, created_at)`。

## release_artifacts

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| release_id | INTEGER NOT NULL REFERENCES releases(id) | |
| kind | TEXT NOT NULL | `ios-ipa` / `android-apk` / `macos` / `windows` / `linux` |
| abi | TEXT | Android の split APK 用。universal なら NULL |
| file_name | TEXT NOT NULL | 元のファイル名（パス部分を除いたもの）。ダウンロード時の `Content-Disposition` に使う。保存先の名前とは別に持つ |
| storage_path | TEXT NOT NULL | ビルド保存ディレクトリ内の相対パス。1リリースに同名のファイルが複数ある場合（ABI 別の APK がすべて `app.apk` など）は、保存先の名前に連番を付けて一意にする |
| size | INTEGER NOT NULL | バイト数 |
| sha256 | TEXT NOT NULL | 16進小文字 |
| content_type | TEXT NOT NULL | |
| profile_type | TEXT | iOS のみ: `adhoc` / `inhouse` |
| profile_expires_at | TEXT | iOS のみ |
| signing_cert_expires_at | TEXT | iOS のみ。`DeveloperCertificates` が無い場合は NULL |
| created_at | TEXT NOT NULL | |

## release_provisioned_devices

iOS の Ad Hoc ビルドに含まれる端末。In-House では作らない。

| 列 | 型 | 備考 |
|---|---|---|
| release_artifact_id | INTEGER NOT NULL REFERENCES release_artifacts(id) | |
| udid | TEXT NOT NULL | |

主キーは `(release_artifact_id, udid)`。

## distribution_pages

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| app_id | INTEGER NOT NULL REFERENCES apps(id) | |
| name | TEXT NOT NULL | 用途名（社内用 / 顧客確認用など） |
| access_token_hash | TEXT NOT NULL UNIQUE | ページ URL のトークンはハッシュで保存 |
| status | TEXT NOT NULL | `active` / `revoked` |
| expires_at | TEXT | NULL は無期限。期限を過ぎたページは表示も配信もしない（管理画面での設定はステップ6） |
| release_mode | TEXT NOT NULL | `latest` / `pinned` |
| pinned_release_id | INTEGER REFERENCES releases(id) | `pinned` の場合のみ |
| created_at | TEXT NOT NULL | |
| updated_at | TEXT NOT NULL | |

## distribution_page_users

| 列 | 型 | 備考 |
|---|---|---|
| page_id | INTEGER NOT NULL REFERENCES distribution_pages(id) | |
| user_id | INTEGER NOT NULL REFERENCES users(id) | |

主キーは `(page_id, user_id)`。`distribution_pages` には `app_id` の索引、`distribution_page_users` には `user_id` の索引を置く。`release_mode` と `pinned_release_id` の組み合わせ（`latest` では NULL、`pinned` では必須）は CHECK 制約でも担保する。マイグレーション v6 で追加する（テーブル追加のみのため互換下限は 1）。

## users

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| name | TEXT NOT NULL | |
| email | TEXT NOT NULL UNIQUE | ログイン ID。比較は大文字小文字を区別しない（`COLLATE NOCASE`） |
| password_hash | TEXT | Argon2id。有効化前は NULL |
| totp_secret | BLOB | 暗号化して保存。登録前は NULL |
| totp_last_used_step | INTEGER | 同じ TOTP コードの再利用防止 |
| role | TEXT NOT NULL | `admin` / `tester` |
| status | TEXT NOT NULL | `invited` / `active` / `disabled` |
| created_at | TEXT NOT NULL | |
| password_changed_at | TEXT | |

## recovery_codes

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| user_id | INTEGER NOT NULL REFERENCES users(id) | |
| code_hash | TEXT NOT NULL | |
| used_at | TEXT | NULL は未使用 |
| created_at | TEXT NOT NULL | |

1ユーザーにつき10個発行する。

## sessions

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| user_id | INTEGER NOT NULL REFERENCES users(id) | |
| session_id_hash | TEXT NOT NULL UNIQUE | Cookie の値そのものは保存しない |
| csrf_token | TEXT NOT NULL | セッションに紐づく CSRF トークン。発行時にランダム生成し、画面と API レスポンスで払い出す（`docs/design/security.md`） |
| created_at | TEXT NOT NULL | |
| last_accessed_at | TEXT NOT NULL | |
| expires_at | TEXT NOT NULL | |
| ip_address | TEXT | |
| user_agent | TEXT | |
| totp_verified | INTEGER NOT NULL DEFAULT 0 | TOTP 完了済みのセッションかどうか |

## one_time_tokens

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| user_id | INTEGER NOT NULL REFERENCES users(id) | |
| kind | TEXT NOT NULL | `activation` / `password_reset` / `totp_reset` |
| token_hash | TEXT NOT NULL UNIQUE | |
| expires_at | TEXT NOT NULL | |
| used_at | TEXT | |
| failed_attempts | INTEGER NOT NULL DEFAULT 0 | 上限に達したら無効にする |
| created_at | TEXT NOT NULL | |

## api_tokens

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| name | TEXT NOT NULL | |
| token_hash | TEXT NOT NULL UNIQUE | 値は発行時に一度だけ表示 |
| kind | TEXT NOT NULL | `upload` / `version_check` |
| app_id | INTEGER NOT NULL REFERENCES apps(id) | 必ず1つのアプリに絞る |
| created_by_user_id | INTEGER NOT NULL REFERENCES users(id) | |
| created_at | TEXT NOT NULL | |
| expires_at | TEXT | アップロード用は必須（最長1年）。バージョンチェック用は NULL 可 |
| last_used_at | TEXT | |
| revoked_at | TEXT | |

## audit_logs

追記専用。アプリケーションからは更新・削除しない。

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| created_at | TEXT NOT NULL | |
| actor_type | TEXT NOT NULL | `user` / `api_token` / `system` / `admin_command` |
| actor_id | INTEGER | ユーザーまたは API トークンの id。system の場合は NULL |
| action | TEXT NOT NULL | 操作種別（例: `user.created`） |
| target_type | TEXT | 対象の種別 |
| target_id | INTEGER | 対象の id |
| ip_address | TEXT | |
| details | TEXT | JSON |

索引: `(created_at)`、`(actor_type, actor_id)`。

## email_outbox

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| recipient | TEXT NOT NULL | 宛先メールアドレス |
| kind | TEXT NOT NULL | `invitation` / `login_notification` / `password_reset` / `totp_reset` / `other` |
| subject | TEXT NOT NULL | |
| body_encrypted | BLOB | 本文は暗号化して保存し、送信完了（成功または最終失敗）の時点で消去する（NULL にする） |
| status | TEXT NOT NULL | `pending` / `sent` / `failed` |
| attempts | INTEGER NOT NULL DEFAULT 0 | |
| next_attempt_at | TEXT | 再試行の予定 |
| last_error | TEXT | |
| created_at | TEXT NOT NULL | |
| sent_at | TEXT | |

索引: `(status, next_attempt_at)`。

## devices

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| user_id | INTEGER REFERENCES users(id) | 所有者。新規登録（単体・CSV）では必須。列自体は、必須化前に登録された所有者なしの既存行を残すため NULL 可のままにする（既存行は削除しない）。保留中の登録では確定前のユーザー |
| udid | TEXT NOT NULL | 一意性は下記の注記を参照 |
| product | TEXT | 製品名（PRODUCT） |
| os_version | TEXT | |
| apple_registration_status | TEXT NOT NULL | `unregistered` / `registered` |
| status | TEXT NOT NULL | `active` / `pending`（重複により保留中） |
| created_at | TEXT NOT NULL | |

注記（ステップ4で具体化）: UDID の一意性は `active` な行に対してのみ部分ユニーク索引（`WHERE status = 'active'`）で担保する。同じ UDID の登録が別のユーザーから来た場合、その登録を `pending` の行として並べて保持し、管理者の承認（所有者の移転）・却下を待つ必要があるため、列そのものへの単純な UNIQUE 制約では両立しない。

## install_events

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| page_id | INTEGER REFERENCES distribution_pages(id) | |
| release_id | INTEGER REFERENCES releases(id) | |
| release_artifact_id | INTEGER REFERENCES release_artifacts(id) | |
| user_id | INTEGER REFERENCES users(id) | |
| user_agent | TEXT | |
| ip_address | TEXT | クライアント IP（仕様書 セクション4の判定による） |
| kind | TEXT NOT NULL | `manifest` / `file` |
| created_at | TEXT NOT NULL | |

保持は1年。日次のジョブで古いものを削除する。`created_at` と `(page_id, created_at)` に索引を置く。マイグレーション v6 で追加する。

## expiry_notifications

プロファイルと署名証明書の期限通知の送信記録（マイグレーション v4 で追加）。同じ期限について毎日送り続けないよう、日次ジョブが通知済みをここに記録する。

| 列 | 型 | 備考 |
|---|---|---|
| id | INTEGER PK | |
| artifact_id | INTEGER NOT NULL REFERENCES release_artifacts(id) | |
| kind | TEXT NOT NULL | `profile` / `signing_cert` |
| expires_at | TEXT NOT NULL | 通知した期限 |
| notified_at | TEXT NOT NULL | 通知日時 |

索引: `(artifact_id, kind, expires_at)` にユニーク索引（UNIQUE 制約）。期限が変われば別の行になり、再通知される。
