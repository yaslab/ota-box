# OTA Box 運用手順書

構築を終えた OTA Box の日々の作業と、障害時の対応手順。構築は [インフラ構築手順書](infrastructure-setup.md) を参照する。

本書は仕様書（`docs/spec.md` セクション4・10）と `docs/design/infrastructure.md`、`infra/` 配下の実装に基づく実行手順であり、新しい決定は含まない。実環境での確認は実装計画のステップ8で行う。

## この手順書の読み方

- 実行場所の記号、山括弧の値、秘密の扱いは、構築手順書の「この手順書の読み方」と同じ
  - 💻 手元: 特に断りがなければ `infra/ansible` ディレクトリで実行する
  - 🖥 VPS: SSH でログインした VPS 上。`docker compose` は `/srv/ota-box/compose` で `sudo` を付けて実行する
- 困ったときは、まず次の早見表から該当する節を探す

## 早見表

| こんなとき | 見る節 |
|---|---|
| main にマージした変更を本番に出したい | [A-1. 新しいバージョンをデプロイする](#a-1-新しいバージョンをデプロイする) |
| 週次の再ビルドが終わった（毎週月曜） | [A-2. 週次の再ビルドをデプロイする](#a-2-週次の再ビルドをデプロイする) |
| Compose、Caddyfile、Caddy のイメージ、ドメイン、スクリプトを変えた | [A-3. 構成の変更を反映する](#a-3-構成の変更を反映する) |
| タイムゾーンを変えたい | [A-4. タイムゾーンを変える](#a-4-タイムゾーンを変える) |
| ユーザーが TOTP とリカバリーコードを両方失くした | [A-5. TOTP をリセットする](#a-5-totp-をリセットする) |
| 四半期の復元テストの時期になった | [B-1. 復元テスト（四半期ごと）](#b-1-復元テスト四半期ごと) |
| GHCR の古いイメージを消したい | [B-2. GHCR の掃除](#b-2-ghcr-の掃除) |
| Debian のポイントリリースを入れたい | [B-3. OS の機能更新](#b-3-os-の機能更新) |
| 「デプロイに失敗しました」のメールが来た／デプロイが失敗した | [C-1. デプロイが失敗した](#c-1-デプロイが失敗した) |
| 出したバージョンに問題があり、前に戻したい | [C-2. 前のバージョンに戻す（ロールバック）](#c-2-前のバージョンに戻すロールバック) |
| ロールバックが拒否された／配布が止まった | [C-3. DB を戻して旧イメージで起動する](#c-3-db-を戻して旧イメージで起動する) |
| 「バックアップに失敗しました」のメールが来た | [C-4. 通知メールへの対応](#c-4-通知メールへの対応) |
| 「監視チェックで異常を検出しました」のメールが来た | [C-4. 通知メールへの対応](#c-4-通知メールへの対応) |
| 「再起動待ちが 3 日以上続いています」「再起動が実行されました」のメールが来た | [C-4. 通知メールへの対応](#c-4-通知メールへの対応) |
| 外部の死活チェックが異常を知らせた | [C-5. サービスに繋がらない](#c-5-サービスに繋がらない) |
| DB やビルドファイルが壊れた・消えた | [C-6. バックアップから復元する](#c-6-バックアップから復元する) |
| VPS ごと失った | [C-7. 新しい VPS に作り直す](#c-7-新しい-vps-に作り直す) |

## A. 変更作業

### A-1. 新しいバージョンをデプロイする

実行場所: 💻 手元、ブラウザ

main にマージすると、CI がイメージをビルドして GHCR に push する（デプロイは自動では行われない。承認付きの自動デプロイはフェーズ1.5）。

1. GitHub の Actions で、マージ後の main の CI 実行が成功していることを確かめる
2. そのジョブサマリーの「Container image」の `Digest` の行から、`@` より後ろ（`sha256:` で始まる64桁）を控える
3. デプロイする

   ```sh
   ansible-playbook playbooks/deploy.yml -e ota_image_digest=sha256:<控えた64桁>
   ```

確認:

- `PLAY RECAP` で `failed=0`。出力に `Deployed sha256:...` がある（同じものがすでに動いていれば `nothing to do`）
- 💻 手元で次を実行し、`ok` が返る

  ```sh
  curl -fsS https://<ドメイン>/healthz
  ```

失敗したら [C-1](#c-1-デプロイが失敗した) へ。

### A-2. 週次の再ビルドをデプロイする

毎週月曜 03:00（UTC）に、週次の再ビルド（`.github/workflows/rebuild-base.yml`）が main をキャッシュなしでビルドし直し、実行環境のセキュリティ更新を取り込んだイメージを GHCR に push する。**デプロイしないと本番には入らない**（仕様書セクション10「セキュリティパッチの自動適用」）。

1. GitHub の Actions で「Weekly image rebuild」の最新の実行が成功していることを確かめる。今週の実行が無い場合は、ワークフローが無効になっていないかを 💻 手元で確かめる（`active` なら有効）

   ```sh
   gh api repos/yaslab/ota-box/actions/workflows/rebuild-base.yml --jq .state
   ```

   `active` 以外（`disabled_inactivity`、`disabled_manually` など）なら、Actions のタブで「Weekly image rebuild」を選び「Enable workflow」を押すか、次を実行して有効に戻す。そのうえで、同じ画面の「Run workflow」で手動で実行する

   ```sh
   gh api -X PUT repos/yaslab/ota-box/actions/workflows/rebuild-base.yml/enable
   ```

   public のリポジトリでは、一定期間コミットなどの動きが無いと、スケジュール実行のワークフローが GitHub によって自動で無効にされることがある（期間や条件は未確認）。開発が落ち着いた時期は特に注意する
2. ジョブサマリーの「Container image (weekly rebuild)」の `Digest` から、`@` より後ろを控える
3. [A-1](#a-1-新しいバージョンをデプロイする) の手順3以降と同じ

再ビルドが失敗していた場合は、main のビルドかテストが壊れている。原因を直すまで、この週の再ビルドは出せない。

### A-3. 構成の変更を反映する

実行場所: 💻 手元

対象: Compose ファイル、Caddyfile、ドメイン（`ota_domain`）、デプロイ・バックアップ・監視のスクリプト、systemd タイマー、ホスト側通知の SMTP 設定、Caddy 等のサードパーティ製イメージの更新（Dependabot の PR）。APIサーバーのイメージは対象外（A-1）。

1. 変更を main にマージし、手元を最新の main にする
2. inventory を変えた場合は、`inventory/hosts.yml` を直す
3. 反映する

   ```sh
   ansible-playbook playbooks/apply.yml
   ```

確認:

- `PLAY RECAP` で `failed=0`
- 💻 手元で次を実行し、`ok` が返る

  ```sh
  curl -fsS https://<ドメイン>/healthz
  ```

ドメインを変える場合は、先に DNS を設定し（構築手順書のステップ3）、VPS の `app.env` の `PUBLIC_BASE_URL` も同じドメインに直す。🖥 VPS 上で次を実行して編集する。

```sh
sudoedit /srv/ota-box/app.env
```

### A-4. タイムゾーンを変える

実行場所: 💻 手元

1. `inventory/hosts.yml` の `ota_timezone` を直す
2. ホストとコンテナの両方を変えるため、`setup.yml` を実行する（`apply.yml` だけだとコンテナ側しか変わらない）

   ```sh
   ansible-playbook playbooks/setup.yml
   ```

確認: 🖥 VPS 上で次を実行し、`Time zone` が新しい値になっている。

```sh
timedatectl
```

### A-5. TOTP をリセットする

実行場所: 🖥 VPS

TOTP とリカバリーコードを両方失くし、ログインできなくなったユーザーへの非常手段。本人確認を済ませてから行う。

```sh
cd /srv/ota-box/compose
sudo docker compose exec api /app/ota-box reset-totp --email <ユーザーのメールアドレス>
```

`Re-registration mail sent to ...` と表示されたら、ユーザーに届いたメールから TOTP を登録し直してもらう。メール送信が未設定の場合は `Re-registration URL: ...` が表示されるので、本人に安全な経路で渡す。

## B. 定期作業

### B-1. 復元テスト（四半期ごと）

実行場所: 🖥 VPS

バックアップから実際に復元できることを確かめる（仕様書セクション10）。本番の DB とビルドファイルには触れず、一時ディレクトリに復元するだけにする。

1. root のシェルを開き、restic の設定を読み込む（作業後はシェルを閉じる）

   ```sh
   sudo -i
   for key in RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION; do
     export "$key=$(sed -n "s/^$key=//p" /srv/ota-box/.env | tail -n 1)"
   done
   ```

2. 最新のスナップショットを一時ディレクトリへ復元する

   ```sh
   restic snapshots --tag ota-box
   restic restore latest --tag ota-box --target /srv/ota-box/restore-tmp
   ```

3. 復元した DB とビルドファイルを確かめる

   ```sh
   sqlite3 -readonly /srv/ota-box/restore-tmp/srv/ota-box/backups/snapshot/db/ota-box.sqlite3 'PRAGMA integrity_check;'
   du -sh /srv/ota-box/restore-tmp/srv/ota-box/data/builds /srv/ota-box/data/builds
   ```

4. 片付けて、シェルを閉じる

   ```sh
   rm -rf /srv/ota-box/restore-tmp
   exit
   ```

確認:

- `integrity_check` が `ok` を返す
- ビルドファイルの合計サイズが本番とおおむね同じ（前回のバックアップ以降の差分の分だけ違ってよい）

結果（日付、スナップショットの ID、確認結果）を記録に残す。

### B-2. GHCR の掃除

実行場所: 💻 手元（リポジトリのルート）

GHCR に溜まった古い APIサーバーのイメージを消す。ロールバックで戻せる直近5件と、まだデプロイしていない新しいイメージは消えない。

1. `read:packages` と `delete:packages` のスコープのある classic の個人用アクセストークンを用意する（VPS には置かない）
   手元に `jq` が要る
2. VPS からデプロイ履歴を取ってくる

   ```sh
   ssh <SSHユーザー>@<VPSのIP> sudo cat /srv/ota-box/state/deploy-history.tsv > history.tsv
   ```

3. 消える対象を確かめる（何も消さない）

   ```sh
   GHCR_TOKEN=<トークン> ./scripts/ghcr-cleanup.sh --history history.tsv
   ```

4. 表示された対象でよければ、`--apply` を付けて実行する

   ```sh
   GHCR_TOKEN=<トークン> ./scripts/ghcr-cleanup.sh --history history.tsv --apply
   ```

5. `history.tsv` を消す

トークンをシェルの履歴に残したくない場合は、先に次を実行してトークンを入力し（入力は表示されない）、手順3・4のコマンドから `GHCR_TOKEN=<トークン>` の部分を省く。

```sh
read -rs GHCR_TOKEN && export GHCR_TOKEN
```

### B-3. OS の機能更新

実行場所: 🖥 VPS

セキュリティ更新と Docker の更新は自動で入り、必要なら 04:00 に自動で再起動する。Debian のポイントリリースなど、それ以外の更新は自動では入らないため、時間の取れるときに手動で入れる。

```sh
sudo apt-get update
sudo apt-get upgrade
[ -e /var/run/reboot-required ] && sudo systemctl reboot
```

再起動した場合は、数分後に 💻 手元で次を実行し、`ok` が返ることを確かめる（コンテナは自動で起動する）。

```sh
curl -fsS https://<ドメイン>/healthz
```

## C. 障害対応

### C-1. デプロイが失敗した

デプロイの出力の `ERROR:` の行（通知メールの本文も同じ）で、次のどれかを見分ける。

| メッセージ | 状態 | 対応 |
|---|---|---|
| `... refusing to switch.`、`Could not pull ...`、`Could not log in to GHCR.`、`... before the running one ...`、`... rollback refused.`、`The pre-deploy database backup failed.` など、入れ替える前の拒否 | **何も変わっていない**。前のバージョンで配布は続いている | 理由を直してからデプロイし直す。下の補足を参照 |
| `... failed its health check; reverted to <旧ダイジェスト>.` | 新しいバージョンが起動しなかったため、**前のバージョンに戻した**。配布は続いている | 新しいバージョンの問題を調べる（下の「調べ方」） |
| `... was NOT reverted ...` または `... is not healthy either. Distribution is down.` | **配布が止まっている** | [C-3](#c-3-db-を戻して旧イメージで起動する) で復旧する |
| `Another deploy is running.` | 別のデプロイが実行中 | 終わるのを待つ |

補足（拒否の理由ごと）:

- `... schema version ... is older than the database compatibility floor ...`: DB のスキーマが、そのイメージより新しい。新しいイメージを使う。前のバージョンに戻したい場合は [C-3](#c-3-db-を戻して旧イメージで起動する)
- `... before the running one ...`: いま動いているものより古いイメージ。戻したいなら [C-2](#c-2-前のバージョンに戻すロールバック)
- `Could not pull ...`: ダイジェストの写し間違い、または GHCR が private なのに認証情報が無い

調べ方（🖥 VPS）:

```sh
cd /srv/ota-box/compose
sudo docker compose ps -a
sudo docker compose logs --tail 200 api
sudo docker compose logs --tail 200 caddy
sudo tail -n 10 /srv/ota-box/state/deploy-history.tsv
```

### C-2. 前のバージョンに戻す（ロールバック）

実行場所: 💻 手元

戻せるのは、デプロイ履歴で成功した直近5件のダイジェストだけ。

1. 戻す先のダイジェストを探す。デプロイ履歴は「日時（UTC）、種別、旧ダイジェスト、新ダイジェスト、結果」のタブ区切りで、結果が `success` の行の新ダイジェストが候補

   ```sh
   ssh <SSHユーザー>@<VPSのIP> sudo tail -n 10 /srv/ota-box/state/deploy-history.tsv
   ```

2. 戻す

   ```sh
   ansible-playbook playbooks/deploy.yml -e ota_image_digest=sha256:<戻す先のダイジェスト> -e ota_rollback=true
   ```

確認:

- `PLAY RECAP` で `failed=0`
- 💻 手元で次を実行し、`ok` が返る

  ```sh
  curl -fsS https://<ドメイン>/healthz
  ```

`... is older than the database compatibility floor ...` で拒否された場合は、新しいバージョンが DB のスキーマを上げているため、イメージだけでは戻せない。DB も戻す必要がある（[C-3](#c-3-db-を戻して旧イメージで起動する)）。

### C-3. DB を戻して旧イメージで起動する

実行場所: 💻 手元、🖥 VPS

デプロイ前に取ったバックアップへ DB を戻し、旧イメージで起動する。**バックアップ以降に書かれたデータ（アップロード、ユーザーの操作など）は失われる**。使うのは次の場合だけ。

- デプロイが失敗し、`Distribution is down` と通知された（C-1）
- ロールバックがスキーマの互換性で拒否された（C-2）

1. 🖥 VPS で、戻す先の旧イメージのダイジェストと、戻すバックアップのファイル名を探す

   ```sh
   sudo tail -n 10 /srv/ota-box/state/deploy-history.tsv
   sudo ls -l /srv/ota-box/backups/pre-deploy/
   ```

   - 旧イメージ: 問題のデプロイの行の「旧ダイジェスト」（3列目）
   - バックアップ: 問題のデプロイの直前に取られたもの。ファイル名の日時（UTC）が、問題のデプロイの行の日時の直前のもの（`ota-box-YYYYMMDDTHHMMSSZ.sqlite3`）

2. 💻 手元で、デプロイが実行中でないことを確かめてから実行する。実行中はデプロイしない

   ```sh
   ansible-playbook playbooks/restore-db.yml \
     -e ota_restore_confirm=restore-db \
     -e ota_image_digest=sha256:<旧イメージのダイジェスト> \
     -e ota_pre_deploy_backup=ota-box-<UTC日時>.sqlite3
   ```

確認:

- `PLAY RECAP` で `failed=0`。最後に `Restored ... and started ...` と表示される
- 💻 手元で次を実行し、`ok` が返る

  ```sh
  curl -fsS https://<ドメイン>/healthz
  ```

- 復旧前の DB は `/srv/ota-box/backups/before-restore-<日時>/` に退避されている。自動では消えないので、不要になったら手で消す

うまくいかないとき:

- `does not exist on the VPS` → バックアップのファイル名を確かめる
- `docker image inspect` で失敗 → 旧イメージが VPS に残っていない。ロールバックで戻せる範囲（直近5件）より古いイメージは使えない
- `The restore did not complete.` → 表示された退避先に元の DB がある。退避の前に失敗した場合は、DB は `data/db/` にそのまま残っている

### C-4. 通知メールへの対応

| 件名 | 意味 | 対応 |
|---|---|---|
| バックアップに失敗しました | その日のバックアップが取れなかった。本文に理由がある | 下の「バックアップの失敗」 |
| 監視チェックで異常を検出しました | ディスク使用率が80%超、または TLS 証明書の残り期間が少ない | 下の「ディスク使用率」「TLS 証明書」 |
| 再起動が実行されました | 自動更新のための再起動が行われた | 対応不要。気になれば下の「再起動の後の確認」 |
| 再起動待ちが 3 日以上続いています | 再起動が必要な更新が入ったのに、自動再起動が行われていない | 下の「再起動待ち」 |
| デプロイに失敗しました | — | [C-1](#c-1-デプロイが失敗した) |

**バックアップの失敗**（🖥 VPS）

```sh
sudo journalctl -u ota-box-backup.service -n 50 --no-pager
```

理由を直したら、手動で実行して `backup completed` で終わることを確かめる。

```sh
sudo systemctl start ota-box-backup.service
sudo journalctl -u ota-box-backup.service -n 20 --no-pager
```

- `RESTIC_... が .env にありません` → ホストの `.env` を確かめる
- `restic backup に失敗しました` → オブジェクトストレージの障害、認証情報の失効、容量の上限を確かめる

1日分の失敗なら、翌日のバックアップが成功すれば取り戻せる（RPO 24時間）。続く場合は早めに直す。

**ディスク使用率**（🖥 VPS）

```sh
df -h /srv/ota-box/data/builds
sudo du -sh /srv/ota-box/data/builds /srv/ota-box/data/db /srv/ota-box/backups/*
sudo docker system df
```

ビルドファイルが大半なら、管理画面で不要なリリースを削除するか、VPS のディスクを増やす。保持ポリシー（最新10件かつ90日）による自動削除は日次で行われている。

**TLS 証明書**（🖥 VPS）

Caddy の証明書の自動更新が失敗し続けている。期限が切れると iOS のインストールが止まるため、早めに対応する。

```sh
cd /srv/ota-box/compose
sudo docker compose logs --tail 200 caddy | grep -i -E 'error|acme|certificate'
```

あわせて、DNS が VPS を向いているかと、80/443 が外から届くか（事業者側のファイアウォール）を確かめる。DNS は 💻 手元で次を実行し、`<VPSのIP>` が返ることを確かめる。

```sh
dig +short A <ドメイン>
```

**再起動待ち**（🖥 VPS）

```sh
sudo ls /var/log/unattended-upgrades/
sudo tail -n 50 /var/log/unattended-upgrades/unattended-upgrades.log
```

原因を確かめ、利用の少ない時間に手動で再起動する。

```sh
sudo systemctl reboot
```

**再起動の後の確認**（💻 手元）

数分後に次を実行し、`ok` が返ることを確かめる。

```sh
curl -fsS https://<ドメイン>/healthz
```

### C-5. サービスに繋がらない

実行場所: 💻 手元、🖥 VPS

1. 💻 手元で次を実行し、どこで止まるかを見る

   ```sh
   curl -v https://<ドメイン>/healthz
   ```

   - 名前が引けない → DNS
   - 接続できない → VPS が止まっている、またはファイアウォール。2へ
   - 証明書のエラー → C-4 の「TLS 証明書」
   - `502` など → APIサーバーが応答していない。3へ
2. 💻 手元から VPS に SSH で入れるか確かめる

   ```sh
   ssh <SSHユーザー>@<VPSのIP>
   ```

   入れない場合は、事業者の管理画面で VPS の状態を確かめ、必要なら再起動する。VPS が失われていれば [C-7](#c-7-新しい-vps-に作り直す)
3. 🖥 コンテナの状態とログを見る

   ```sh
   cd /srv/ota-box/compose
   sudo docker compose ps -a
   sudo docker compose logs --tail 200 api
   sudo docker compose logs --tail 200 caddy
   df -h /srv/ota-box
   ```

4. 止まっているコンテナがあれば起動する

   ```sh
   sudo docker compose up -d
   ```

   直前にデプロイしていた場合は [C-1](#c-1-デプロイが失敗した) も確かめる。

### C-6. バックアップから復元する

実行場所: 🖥 VPS

DB やビルドファイルが壊れた・消えた場合に、restic のバックアップ（毎日 04:30）から戻す。**スナップショット以降に書かれたデータは失われる**。直前のデプロイ前のバックアップで足りる場合は、C-3 のほうが失うデータが少ない。手順の根拠は `docs/design/infrastructure.md`「バックアップ（ステップ7）」。

1. root のシェルを開き、restic の設定を読み込む（[B-1](#b-1-復元テスト四半期ごと) の手順1と同じ）
2. 戻すスナップショットを選ぶ

   ```sh
   restic snapshots --tag ota-box
   ```

3. APIサーバーを止める（Caddy は止めなくてよい）

   ```sh
   cd /srv/ota-box/compose && docker compose stop api
   ```

4. 一時ディレクトリへ復元する

   ```sh
   restic restore <スナップショットID> --tag ota-box --target /srv/ota-box/restore-tmp
   ```

5. DB を置く。今の DB と `-wal` / `-shm` を退避してから置く（古い `-wal` / `-shm` が残ると、復元した DB と組み合わさって壊れる）

   ```sh
   aside=/srv/ota-box/backups/before-restore-$(date -u +%Y%m%dT%H%M%SZ)
   mkdir -m 700 "$aside"
   mv /srv/ota-box/data/db/ota-box.sqlite3* "$aside"/ 2>/dev/null || true
   cp /srv/ota-box/restore-tmp/srv/ota-box/backups/snapshot/db/ota-box.sqlite3 /srv/ota-box/data/db/ota-box.sqlite3
   chown 10001:10001 /srv/ota-box/data/db/ota-box.sqlite3
   ```

6. ビルドファイルを戻す。`rsync` が無い場合は、先に次を実行して入れる

   ```sh
   apt-get install -y rsync
   ```

   ビルドファイルを同期し、所有者を直す

   ```sh
   rsync -a --delete /srv/ota-box/restore-tmp/srv/ota-box/data/builds/ /srv/ota-box/data/builds/
   chown -R 10001:10001 /srv/ota-box/data/builds
   ```

7. DB を確かめてから起動する

   ```sh
   sqlite3 /srv/ota-box/data/db/ota-box.sqlite3 'PRAGMA integrity_check;'   # ok
   docker compose up -d
   ```

8. 片付けて、シェルを閉じる

   ```sh
   rm -rf /srv/ota-box/restore-tmp
   exit
   ```

確認: 💻 手元で次を実行して `ok` が返り、ブラウザで配布ページが表示される。

```sh
curl -fsS https://<ドメイン>/healthz
```

退避した `before-restore-<日時>/` は、不要になったら手で消す。

### C-7. 新しい VPS に作り直す

VPS ごと失った場合。仕様書セクション10「バックアップ」の復旧手順を、構築手順書と C-6 の組み合わせで行う。目標は数時間で復旧すること（RTO）。

1. [構築手順書](infrastructure-setup.md) のステップ2〜7を行う。違いは次のとおり
   - ステップ3: DNS を新しい VPS の IP に向け直す
   - ステップ4: `inventory/hosts.yml` の `ansible_host` を新しい IP にする。同じ IP を使い回す場合は、ステップ2で SSH する前に、💻 手元の `~/.ssh/known_hosts` から古いホスト鍵を消す

     ```sh
     ssh-keygen -R <VPSのIP>
     ```

   - ステップ6: 親鍵は**生成しない**。パスワードマネージャーにある、元の `MASTER_KEY` と `MASTER_KEY_GENERATION` をそのまま書く。親鍵を入れ替えたことがある場合は、バックアップを取った時点の世代の親鍵も必要（仕様書セクション10「バックアップ」の復旧手順と、セクション6.2「鍵の管理」に従う）
2. 構築手順書のステップ8（`restic init`）は**行わない**。リポジトリはすでにある
3. C-6 の手順1・2・4〜6で、DB とビルドファイルを置く（APIサーバーはまだ動いていないので、手順3は要らない）
4. 構築手順書のステップ9で、最新の main のダイジェストをデプロイする
5. 構築手順書のステップ10（管理者の作成）は**行わない**。ユーザーは復元した DB にいる
6. 構築手順書のステップ11で確認する。新しい VPS ではデプロイ履歴が空なので、ロールバックで戻せる先は、この後のデプロイから溜まっていく
