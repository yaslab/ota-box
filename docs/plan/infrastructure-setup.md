# OTA Box インフラ構築手順

新しい VPS に OTA Box を構築し、最初の管理者がログインできる状態にするまでの手順。仕様は `docs/spec.md` セクション4・10・11、実現方法の詳細は `docs/design/infrastructure.md`、受け入れ確認の項目は `docs/plan/implementation-plan.md` のステップ8を参照する。本書はそれらに基づく実行手順であり、新しい決定は含まない。実環境での確認はステップ8で行う。

構築の流れは次のとおり。

1. VPS・ドメイン・外部サービスを用意する
2. Ansible の inventory を作り、初期設定（`setup.yml`）を実行する
3. 秘密情報（`.env` / `app.env`）を VPS に手動で置く
4. 構成の反映（`apply.yml`）を実行し、バックアップ先を初期化する
5. 最初のデプロイ（`deploy.yml`）を実行する
6. 最初の管理者を作成し、動作を確認する

## 1. 前提・用意するもの

### VPS

- OS: **Debian 13（x86_64）**。Ansible の初期設定が Debian 13 であることを確かめ、違えば止まる（ADR-0008）。VPS 事業者のイメージで Debian 13 を選ぶ。arm64 のプランは使わない（Docker の apt リポジトリも `arch=amd64` で登録する）
- メモリ: **2GB 程度**を前提とする（仕様書セクション4。Compose のメモリ上限は APIサーバー 768MB、Caddy 256MB）
- ディスク: 決まった容量はない。ビルド保存ディレクトリが大半を占めるため、「1リリースのサイズ × 保持されるリリース数（保持ポリシーは最新10件かつ90日。仕様書セクション10）」に、DB、デプロイ前バックアップ（直近5世代）、バックアップのスナップショット、コンテナイメージ（ロールバック用に直近5世代分）の分を加えて見積もる。ディスク使用率が80%を超えると日次チェックが通知する
- 転送量: 仕様書セクション4の目安（IPA 100MB × 50台 × 月4リリース = 20GB/月）を参考に、VPS の転送量枠を確認する
- SSH: 鍵でログインできるユーザー（`sudo` が使えること）を用意する。Ansible はこのユーザーで接続し、`sudo` で特権昇格する。inventory の例ではユーザー名は `debian`。`sudo` にパスワードが要る場合は、Ansible 実行時に `--ask-become-pass` を付ける
- 事業者側のファイアウォール（セキュリティグループ等）がある場合は、受信で **22/tcp、80/tcp、443/tcp、443/udp** を許可する。443/udp は Caddy の HTTP/3 用。ホスト側の ufw は Ansible が 22、80、443/tcp だけを受け付けるよう設定する（Docker が公開するポートは ufw を通らないため、443/udp は Compose の公開設定どおり通る）
- 外向きの通信も必要になる。apt リポジトリ、Docker 公式リポジトリ（`download.docker.com`）、GHCR、SMTP リレー、バックアップ先のオブジェクトストレージ、死活監視の完了通知 URL へ接続できること

### ドメインと DNS

- OTA Box 用のドメイン（例: `ota.example.com`）を用意し、A レコード（IPv6 を使う場合は AAAA レコードも）を VPS のアドレスに向ける
- TLS 証明書は Caddy が Let's Encrypt から自動取得する。最初のデプロイで Caddy が起動する前に DNS が引ける状態にしておく。AAAA レコードを置く場合は、その IPv6 アドレスで実際に 80/443 に届くこと（届かない AAAA があると証明書取得や接続に失敗することがある）
- ドメインは inventory の `ota_domain` と、`app.env` の `PUBLIC_BASE_URL`（`https://<ドメイン>`）の両方に書く。2か所が食い違うと、メール内のリンクや manifest の URL がずれる

### SMTP リレー

- 招待・ログイン通知・パスワード再設定などのメールは、外部の SMTP リレー経由で送る（仕様書セクション4）。**事業者は未決**。契約したら、送信ドメインの **SPF / DKIM / DMARC** を事業者の指示どおり DNS に設定する
- 接続情報の置き場所は2か所ある
  - APIサーバー用: `app.env` の `SMTP_HOST` / `SMTP_PORT` / `SMTP_SECURITY` / `SMTP_USERNAME` / `SMTP_PASSWORD` / `SMTP_FROM`
  - ホスト側の通知（バックアップ失敗、ディスク・証明書チェック、再起動、デプロイ失敗）用: inventory の `ota_alert_email` / `ota_smtp_host` / `ota_smtp_port` / `ota_smtp_from` / `ota_smtp_user` と、ホストの `.env` の `SMTP_PASSWORD`。Ansible がこれらから `/etc/msmtprc` を生成する。`ota_alert_email` を空にするとホスト側の通知は無効になる
- ホスト側の `msmtp` 設定は認証あり・TLS あり（STARTTLS）前提で生成される。事業者の接続方式がこれと違う場合は、構築時に確認する

### バックアップ先

- VPS 外の **S3 互換オブジェクトストレージ**（Cloudflare R2、Backblaze B2 等。仕様書セクション10）。**事業者は未決**
- restic のリポジトリとして使う。必要な値はホストの `.env` の `RESTIC_REPOSITORY` / `RESTIC_PASSWORD` / `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`（必要なら `AWS_DEFAULT_REGION`）。リポジトリの初期化（`restic init`）は構築手順の中で一度だけ手動で行う
- `RESTIC_PASSWORD` とオブジェクトストレージの認証情報は、バックアップとは別にパスワードマネージャーにも保管する。失うとバックアップから復元できない

### 死活チェック・死活監視

- 外部サービスが `GET https://<ドメイン>/healthz` を定期確認する（仕様書セクション11）。**サービスは未決**。設定は実環境の作業で、リポジトリには置かない
- バックアップの死活監視（dead man's switch）: バックアップ成功時にホストの `.env` の `BACKUP_PING_URL` へ GET する。**サービスは未決**。未設定なら送らない

### GHCR の公開範囲

- APIサーバーのイメージは GHCR（`ghcr.io/yaslab/ota-box-api`）からダイジェスト指定で取得する。**パッケージの公開範囲（public / private）は未決**（`docs/design/infrastructure.md`「デプロイスクリプト」）
- public の間は、ホストの `.env` の `GHCR_USERNAME` / `GHCR_TOKEN` は両方とも空でよい
- private にする場合は、classic の個人用アクセストークン（スコープは `read:packages` だけ。fine-grained トークンは GitHub Packages に対応していない）を用意し、両方を設定する。片方だけ設定するとデプロイスクリプトが失敗する

### 手元のマシン

- このリポジトリのクローンと Ansible が必要。Ansible のコレクションは `infra/ansible/requirements.yml`（`community.general`）で指定されているため、最初に一度入れる

  ```sh
  cd infra/ansible
  ansible-galaxy collection install -r requirements.yml
  ```

## 2. Ansible の inventory を作る

リポジトリには例（`infra/ansible/inventory/hosts.example.yml`）だけを置く。実際の VPS の情報は、複製したローカル用の `inventory/hosts.yml` に書く（`.gitignore` の対象で、コミットしない）。`ansible.cfg` がこのファイルを読む。

```sh
cd infra/ansible
cp inventory/hosts.example.yml inventory/hosts.yml
```

`hosts.yml` に書く値:

| 変数 | 内容 |
|---|---|
| `ota_domain` | Caddy が受けるドメイン。`/srv/ota-box/caddy/caddy.env` に書かれる |
| `ota_timezone` | ホストと APIサーバーのタイムゾーン（例: `Asia/Tokyo`）。自動更新（03:00 / 03:30）、自動再起動（04:00）、日次ジョブ（03:00）の時刻はこのタイムゾーンでの時刻になる。APIサーバーへは Ansible が作る `/srv/ota-box/app-tz.env` で渡すため、`app.env` に `TZ` は書かない |
| `ota_alert_email` | ホスト側の通知の宛先。空なら通知は無効 |
| `ota_smtp_host` / `ota_smtp_port` / `ota_smtp_from` / `ota_smtp_user` | ホスト側の通知用 SMTP リレーの接続情報。パスワードはここに書かず、ホストの `.env` の `SMTP_PASSWORD` に置く |
| `ansible_host` / `ansible_user` | VPS のアドレスと SSH ユーザー名 |

接続できることを確かめる。

```sh
ansible vps -m ping
```

初回接続ではホスト鍵の確認が出る（`ansible.cfg` で `host_key_checking = True`）。表示されたフィンガープリントが VPS 事業者のコンソール等で確認できるものと一致することを確かめてから受け入れる。

## 3. 初期設定（setup.yml）

```sh
cd infra/ansible
ansible-playbook playbooks/setup.yml
```

冪等で、再実行してもよい。Ansible がやることと、手作業の切り分けは次のとおり。

Ansible がやること:

- `common` ロール: Debian 13 の確認、タイムゾーンの設定、基本パッケージ（`unattended-upgrades`、`ufw`、`msmtp`、`restic`、`openssl`、`sqlite3`、`ca-certificates`、`curl`）の導入、セキュリティ更新だけの自動適用（Docker のリポジトリは例外で全更新。ADR-0009）と 04:00 の自動再起動の設定、apt タイマーの深夜（03:00 / 03:30）への移動、ufw（受信は 22、80、443/tcp のみ許可、それ以外は拒否）の有効化
- `docker` ロール: Docker 公式リポジトリからの Docker Engine と Compose プラグインの導入、`live-restore` の有効化、Docker の起動と自動起動
- `app` ロール: `/srv/ota-box` 配下のディレクトリ構成（`compose/`、`caddy/`、`data/db/`、`data/builds/`、`state/`、`backups/` 等。所有者と権限は `docs/design/infrastructure.md`「ホスト上の配置」）、本番用 Compose ファイルと Caddyfile の配置、デプロイ・バックアップ・監視スクリプトの `/usr/local/sbin/` への配置、systemd タイマー（バックアップ毎日 04:30、ディスク・TLS チェック毎日 05:00、再起動チェック）の有効化、ホスト側通知用の `/etc/msmtprc` の生成（必要な値が揃っている場合）

手作業でやること（Ansible はやらない）:

- `.env` と `app.env` の配置（次節）。Ansible は有無だけを確かめ、無ければ警告を出す
- DNS、SMTP リレーと SPF / DKIM / DMARC、バックアップ先、死活チェックの契約と設定
- restic リポジトリの初期化
- 最初の管理者の作成

なお、タイマーは初期設定の時点で有効になる。DB がまだ無い間やバックアップ先が未設定の間は、バックアップが失敗として通知されることがある（通知を設定している場合）。構築を終えるまでは想定内として扱い、構築後に手動実行で成功を確認する（「6. 構築後の確認」）。

## 4. 秘密情報を置く（.env / app.env）

リポジトリ直下の `.env.example` を元に、2つのファイルに分けて VPS に置く。実物をリポジトリにコミットしない。

| ファイル | 内容 | 所有者・権限 |
|---|---|---|
| `/srv/ota-box/.env` | ホスト用の値（`.env.example` の [host]）。GHCR の認証情報、restic とオブジェクトストレージの認証情報、`BACKUP_PING_URL`、ホスト側通知用の `SMTP_PASSWORD` | root、0600 |
| `/srv/ota-box/app.env` | APIサーバーのコンテナに渡す値（`.env.example` の [app]）。`PUBLIC_BASE_URL`、親鍵（`MASTER_KEY`）、SMTP リレーの接続情報 | root、0600 |

分けるのは、ホスト用の値（GHCR トークン等）を APIサーバーのコンテナに入れないため。書き方の注意:

- `KEY=VALUE` の行として書く。値を引用符で囲まない（スクリプトは `.env` をシェルとして読み込まずデータとして読むため、引用符が値の一部になる）
- `MASTER_KEY` は `openssl rand -base64 32` で生成し、`MASTER_KEY_GENERATION=1` とする。親鍵を失うと TOTP シークレットを復号できず全ユーザーがログインできなくなるため、パスワードマネージャーにも保管する。運用開始後に値を変えない（変える場合は仕様書セクション6.2の鍵の入れ替え手順に従う）
- `PUBLIC_BASE_URL` は `https://<ota_domain と同じドメイン>` にする
- `TZ` と `DATA_DIR` は本番では書かない（タイムゾーンは inventory の `ota_timezone` から、データディレクトリは Compose が `/data` に固定する）

配置は、SSH でログインしてエディタで書くか、手元で作ったファイルを転送して権限を付ける。例えば転送する場合:

```sh
scp .env app.env <ansible_user>@<VPS>:/tmp/
ssh <ansible_user>@<VPS> 'sudo install -o root -g root -m 0600 /tmp/.env /srv/ota-box/.env \
  && sudo install -o root -g root -m 0600 /tmp/app.env /srv/ota-box/app.env \
  && rm /tmp/.env /tmp/app.env'
```

置いたら構成の反映を実行する。ホスト側通知用の `/etc/msmtprc` は、inventory の値と `.env` の `SMTP_PASSWORD` が揃った時点でこの実行により生成される。値が欠けていれば警告が出る。

```sh
cd infra/ansible
ansible-playbook playbooks/apply.yml
```

`apply.yml` は Compose ファイル、Caddyfile、ドメイン、タイムゾーン、デプロイ・バックアップ・監視スクリプト、タイマー等の構成を反映する。APIサーバーのイメージは変えない（イメージの入れ替えは `deploy.yml`）。Caddy 等のサードパーティ製イメージの更新（Dependabot の PR をマージした後）もこのプレイブックで反映する。

## 5. バックアップ先を初期化する

契約したオブジェクトストレージに対して、restic リポジトリを一度だけ初期化する。VPS 上で、ホストの `.env` から必要なキーだけを取り出して実行する（`.env` をシェルとして読み込まない。秘密がシェルの環境に残るため、作業後はシェルを閉じる）。

```sh
for key in RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION; do
  export "$key=$(sed -n "s/^$key=//p" /srv/ota-box/.env | tail -n 1)"
done
restic init
```

## 6. 最初のデプロイ（deploy.yml）

デプロイ対象はタグではなくイメージのダイジェストで指定する。ダイジェストは、main の CI（ビルドのジョブ）のジョブサマリーに出力されるタグとダイジェストの対応から取る。

```sh
cd infra/ansible
ansible-playbook playbooks/deploy.yml -e ota_image_digest=sha256:<64桁の16進数>
```

デプロイスクリプトが、イメージの取得、スキーマ互換性の確認、デプロイ前バックアップ（DB がまだ無ければ飛ばす）、Compose のダイジェスト書き換えと入れ替え、ヘルスチェック（60秒以内）まで行う。最初のデプロイで Caddy も起動し、TLS 証明書を取得する。失敗した場合は理由が出力される（Caddy が動いていないとヘルスチェックは通らないため、各コンテナの状態も出力される）。

## 7. 最初の管理者を作成する

招待制のため、最初の管理者は管理画面から作れない。VPS 上で管理コマンドを実行する。

```sh
cd /srv/ota-box/compose
docker compose exec api /app/ota-box create-admin --email <メールアドレス> --name <名前>
```

管理者ユーザーが作成され、招待メールが送られる（メール送信が未設定の場合はアクティベーション URL が標準出力に表示される）。招待メール（または URL）からアクティベーションし、パスワード設定と TOTP 登録を行う。以降のユーザー作成は管理画面から行う。

TOTP とリカバリーコードを両方失った場合の非常手段として、同じ管理コマンドに `reset-totp` がある。

```sh
docker compose exec api /app/ota-box reset-totp --email <メールアドレス>
```

## 8. 構築後の確認

- 死活と TLS: `curl https://<ドメイン>/healthz` が成功し、証明書エラーが出ないこと。ブラウザでログイン画面が開くこと
- コンテナ: VPS 上で `cd /srv/ota-box/compose && docker compose ps` により `caddy` と `api` が動いていること。APIサーバーのポート（8080）がホストに公開されていないこと
- ファイアウォール: `sudo ufw status` で受信が 22、80、443/tcp のみ許可されていること
- 自動更新: `apt-cache policy` で Docker のリポジトリの行が `o=Docker,a=<コードネーム>,...` になっていること、`unattended-upgrade --dry-run --debug` の出力で Docker のリポジトリが許可された配布元に含まれること（`docs/design/infrastructure.md`「ホストの OS の設定」）
- タイマー: `systemctl list-timers 'ota-box-*'` でバックアップ（04:30）、チェック（05:00）、再起動チェックのタイマーが有効になっていること
- ログインとメール: 管理者でログイン（パスワード＋TOTP）でき、ログイン通知メールが届くこと。招待メールが届くこと（届かない場合は SMTP リレーと SPF / DKIM / DMARC の設定を確認する）
- バックアップ: `sudo /usr/local/sbin/ota-box-backup` を手動実行して成功し、restic のスナップショットができていること。`BACKUP_PING_URL` を設定した場合は死活監視側に完了が記録されること
- 監視チェック: `sudo /usr/local/sbin/ota-box-check` が成功すること（ディスク使用率と TLS 証明書の残り期間）
- 外部の死活チェック: `https://<ドメイン>/healthz` を対象に設定し、正常として記録されること

実機での iOS OTA インストール、Android / Desktop の配布、テスターの招待からインストールまでの一連の流れ、バックアップからのリストア確認などは、実装計画のステップ8（MVP の受け入れ確認）で行う。

## 9. 運用

- APIサーバーの更新: main にマージされると CI がイメージをビルドして GHCR に push する。ジョブサマリーのダイジェストを指定して `deploy.yml` を実行する（MVP の間は手元の Ansible から。承認付きデプロイはフェーズ1.5）
- 構成の変更: Compose ファイル、Caddyfile、ドメイン、タイムゾーン、スクリプト、Caddy 等のサードパーティ製イメージの更新は、リポジトリにマージしたうえで `apply.yml` を実行する。`ota_timezone` を変えた場合は、ホストのタイムゾーンも変えるため `setup.yml` も実行する（`apply.yml` はコンテナ側のタイムゾーンだけを変える）
- ロールバック: デプロイ履歴で成功した直近5件のダイジェストにだけ戻せる。

  ```sh
  ansible-playbook playbooks/deploy.yml -e ota_image_digest=sha256:<戻す先のダイジェスト> -e ota_rollback=true
  ```

- DB を戻して旧イメージで起動する復旧: スキーマ互換性の確認を通らないロールバックや、デプロイ失敗時に直前のイメージへ戻せなかった場合に使う。バックアップ以降に書かれたデータは失われるため、確認用の変数と、旧イメージのダイジェスト、戻すデプロイ前バックアップのファイル名（`/srv/ota-box/backups/pre-deploy/` の中のもの）の明示が必須。実行中はデプロイしない。

  ```sh
  ansible-playbook playbooks/restore-db.yml \
    -e ota_restore_confirm=restore-db \
    -e ota_image_digest=sha256:<旧イメージのダイジェスト> \
    -e ota_pre_deploy_backup=ota-box-<UTC日時>.sqlite3
  ```

- バックアップからの復元: 手順は `docs/design/infrastructure.md`「バックアップ（ステップ7）」の復元手順に従う。四半期に1回、復元テストを行う（仕様書セクション10）
- ホスト OS の更新: セキュリティ更新（と Docker の更新）は自動で入り、再起動が必要な場合は 04:00 に自動再起動する。通常の機能更新は自動化しないため、Ansible 実行時に合わせて手動で行う
- GHCR の古いイメージの掃除: `scripts/ghcr-cleanup.sh` を管理者が手元で実行する（`docs/design/infrastructure.md`「GHCR の掃除」）

## 10. 未決事項・構築時に決めること

次は未決であり、構築時に決めて設定する。決めた内容は、必要に応じて仕様書・設計書・ADR に反映する。

- VPS 事業者とプラン（Debian 13、x86_64、メモリ2GB程度を満たすもの）
- ドメイン
- SMTP リレーの事業者（SPF / DKIM / DMARC の設定を含む）
- バックアップ先の S3 互換オブジェクトストレージの事業者
- 外部の死活チェックと、バックアップの死活監視のサービス
- GHCR パッケージの公開範囲（public のままか、private にして classic トークンを置くか）
