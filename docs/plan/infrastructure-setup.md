# OTA Box インフラ構築手順書

新しい VPS に OTA Box を構築し、最初の管理者がログインできるまでの作業手順。上から順に実行し、各ステップの「確認」を満たしてから次に進む。

本書は仕様書（`docs/spec.md` セクション4・10・11）と `docs/design/infrastructure.md`、`infra/` 配下の実装に基づく実行手順であり、新しい決定は含まない。背景や理由は末尾の「付録: 背景」と設計書に置き、本文には作業に要ることだけを書く。実環境での確認は実装計画のステップ8で行う。

## この手順書の読み方

- 各ステップの見出しの下に、**実行場所**を書く
  - 💻 手元: このリポジトリをクローンしたマシン
  - 🐳 Ansible のコンテナ: ステップ1の手順で手元に起動する、使い捨てのコンテナ。作業ディレクトリは `/work/infra/ansible`（リポジトリの `infra/ansible`）
  - 🖥 VPS: SSH でログインした VPS 上
- `<ドメイン>` のような山括弧は、ステップ0のワークシートの値に置き換える
- 各ステップは「手順 → 確認 → うまくいかないとき」の順に書く。確認を満たしたら、手元の写しのチェックボックスに印を付ける
- 秘密の値（パスワード、トークン、鍵）は、この手順書やその写し、チャット、チケットに書かない。パスワードマネージャーにだけ置く

## 全体の流れ

| ステップ | 内容 | 実行場所 | 目安 |
|---|---|---|---|
| 0 | 値を集める（ワークシート） | — | 外部サービスの契約次第 |
| 1 | 手元の準備（Ansible のコンテナ） | 💻 | 10分 |
| 2 | VPS を用意し、SSH で入れることを確かめる | 💻 | 15分 |
| 3 | DNS を設定する | DNS 事業者 | 5分＋反映待ち |
| 4 | inventory を作り、Ansible のコンテナを起動する | 💻 🐳 | 10分 |
| 5 | 初期設定（`setup.yml`） | 🐳 | 10分 |
| 6 | 秘密情報のファイルを置く | 🖥 | 10分 |
| 7 | 構成の反映（`apply.yml`） | 🐳 | 3分 |
| 8 | バックアップ先を初期化する | 🖥 | 5分 |
| 9 | 最初のデプロイ（`deploy.yml`） | 🐳 💻 | 5分 |
| 10 | 最初の管理者を作る | 🖥 | 10分 |
| 11 | 仕上げの確認 | 💻 🖥 | 20分 |

ステップ5で、バックアップ（毎日 04:30）と監視チェック（毎日 05:00）のタイマーが有効になる。ステップ9まで終わらないうちにこの時刻を過ぎると、失敗の通知メールが届く（通知を設定している場合）。ステップ5から9は同じ日のうちに続けて行うとよい。

## ステップ0: 値を集める（ワークシート）

次の表の値がすべて揃うまで、ステップ1に進まない。**未決**の行は、事業者やサービスを決めて契約するところから始まる。決めた内容は、必要に応じて仕様書・設計書・ADR に反映する。

「秘密」の列が ✔ の値はパスワードマネージャーに保管し、ステップ6で VPS に直接入力する。

| 項目 | 例 | 秘密 | 使う場所 | 入手元 |
|---|---|---|---|---|
| `<ドメイン>` | `ota.example.com` | | inventory の `ota_domain`、`app.env` の `PUBLIC_BASE_URL` | **未決**。DNS を編集できること |
| `<VPSのIP>` | `192.0.2.10` | | inventory の `ansible_host`、DNS の A レコード | ステップ2で決まる。VPS 事業者とプランは**未決** |
| `<VPSのIPv6>` | | | DNS の AAAA レコード（使う場合だけ） | ステップ2で決まる |
| `<SSHユーザー>` | `debian` | | inventory の `ansible_user` | ステップ2で決まる |
| `<タイムゾーン>` | `Asia/Tokyo` | | inventory の `ota_timezone` | 管理者が決める |
| `<通知先メールアドレス>` | `admin@example.com` | | inventory の `ota_alert_email` | 管理者が決める |
| SMTP のホスト・ポート | `smtp.example.net` / `587` | | inventory の `ota_smtp_host` / `ota_smtp_port`、`app.env` の `SMTP_HOST` / `SMTP_PORT` | SMTP リレーの事業者（**未決**） |
| SMTP のユーザー名 | | | inventory の `ota_smtp_user`、`app.env` の `SMTP_USERNAME` | 同上 |
| SMTP のパスワード | | ✔ | ホストの `.env` と `app.env` の `SMTP_PASSWORD` | 同上 |
| 送信元アドレス | `no-reply@example.com` | | inventory の `ota_smtp_from`、`app.env` の `SMTP_FROM` | 同上。送信ドメインの SPF / DKIM / DMARC を事業者の指示どおり DNS に設定しておく |
| restic のリポジトリ | `s3:https://<エンドポイント>/<バケット>` | | ホストの `.env` の `RESTIC_REPOSITORY` | S3 互換オブジェクトストレージの事業者（**未決**） |
| ストレージのアクセスキー | | ✔ | ホストの `.env` の `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`（必要なら `AWS_DEFAULT_REGION`） | 同上 |
| restic のパスワード | | ✔ | ホストの `.env` の `RESTIC_PASSWORD` | 管理者が生成する（例: `openssl rand -base64 32`）。失うとバックアップから復元できない |
| バックアップの完了通知 URL | | ✔ | ホストの `.env` の `BACKUP_PING_URL` | 死活監視サービス（**未決**）。使わないなら空 |
| 外部の死活チェック | | | サービス側に `https://<ドメイン>/healthz` を登録する（ステップ11） | 死活チェックのサービス（**未決**） |
| GHCR の公開範囲 | public | | public のままなら何も置かない | **未決**。パッケージ `ghcr.io/yaslab/ota-box-api` は public で作られており、設定では private に戻せない（`docs/notes/ghcr-package-visibility.md`）。private にするには、パッケージを作り直すか別のイメージ名で作る必要があり、構築とは別の作業になる（別の名前にする場合はデプロイスクリプト、Compose ファイル、`restore-db.yml` の変更も要る）。private にした場合は、classic の個人用アクセストークン（スコープは `read:packages` だけ）を作り、ユーザー名と一緒にホストの `.env` の `GHCR_USERNAME` / `GHCR_TOKEN` に置く（✔ 秘密） |

親鍵（`MASTER_KEY`）はここでは用意しない。ステップ6で VPS 上で生成する。

- [ ] 表の値がすべて揃った（秘密の値はパスワードマネージャーにある）

## ステップ1: 手元の準備（Ansible のコンテナ）

実行場所: 💻 手元

Ansible は手元に入れず、Docker か Podman で使い捨てのコンテナを起動し、その中で実行する。コンテナはこのリポジトリと `~/.ssh` を読み込み、終了すると消える。Ansible を使うのはステップ4・5・7・9なので、コンテナはステップ4で起動し、構築を終えるまで開いたままにしておく。

このステップでは、コンテナを起動できる状態にしておく。

1. Docker か Podman が使えることを確かめる。以降のコマンドは Docker で書くので、Podman の場合は `docker` を `podman` に読み替える

   ```sh
   docker version
   ```

2. このリポジトリを最新の main にする

   ```sh
   git switch main
   git pull
   ```

3. コンテナのイメージを取得しておく

   ```sh
   docker pull docker.io/library/python:3.13-slim
   ```

確認:

- 手順1〜3がエラーなく終わる

- [ ] 完了

### Ansible のコンテナの起動手順

ステップ4で使う。コンテナを閉じてしまった場合や、手元の `~/.ssh` を変えた場合（ステップ2で受け入れたホスト鍵を含む）も、この手順で起動し直す。使い捨てなので、起動するたびに Ansible を入れ直す。

コンテナのイメージ（`python:3.13-slim`）と `ansible-core` のバージョンは固定しない。構築のときに使うだけの使い捨ての作業環境で、本番で動くものには含まれないため。

1. 💻 リポジトリのルートでコンテナを起動する

   ```sh
   docker run --rm -it \
     -v "$PWD:/work" \
     -v "$HOME/.ssh:/host-ssh:ro" \
     -w /work/infra/ansible \
     docker.io/library/python:3.13-slim bash
   ```

2. 🐳 コンテナの中で、SSH クライアントと Ansible を入れる

   ```sh
   apt-get update
   apt-get install -y --no-install-recommends openssh-client
   pip install --root-user-action=ignore ansible-core
   ansible-galaxy collection install -r requirements.yml
   ```

3. 🐳 SSH の鍵とホスト鍵を、コンテナの中に写して使う。手元の `~/.ssh` は読み取り専用で持ち込んでいるので、写した先で権限を整える（手元のファイルは変わらない）

   ```sh
   cp -r /host-ssh /root/.ssh
   chmod 700 /root/.ssh
   find /root/.ssh -type f -exec chmod 600 {} +
   ```

4. 🐳 SSH の鍵にパスフレーズがある場合だけ、エージェントに鍵を登録する（パスフレーズを聞かれる）

   ```sh
   eval "$(ssh-agent -s)"
   ssh-add
   ```

確認:

- 🐳 次の2つがどちらもエラーなく表示され、2つ目に `community.general` が出る

  ```sh
  ansible --version
  ansible-galaxy collection list community.general
  ```

うまくいかないとき:

- SSH や Ansible の接続で `Bad configuration option: usekeychain` と出る → 手元の `~/.ssh/config` に macOS 専用の設定がある。🐳 コンテナの中の写しにだけ、知らない設定を無視する指定を足す

  ```sh
  sed -i '1i IgnoreUnknown UseKeychain' /root/.ssh/config
  ```

- Podman で、SELinux が有効な Linux（Fedora など）で `/work` や `/host-ssh` が `Permission denied` になる → 手順1のコマンドの `podman run` の後に `--security-opt label=disable` を足して起動し直す

コンテナの中では、リポジトリのファイルを作ったり書き換えたりしない（Docker では root の所有のファイルになる）。`infra/ansible/inventory/hosts.yml` の作成と編集は 💻 手元で行う。

## ステップ2: VPS を用意し、SSH で入れることを確かめる

実行場所: 💻 手元、VPS 事業者の管理画面

1. VPS を作る
   - OS: **Debian 13**。CPU は **x86_64**（arm64 のプランは使わない）
   - メモリ: **2GB 程度**
   - ディスク、転送量の見積もりは「付録: 背景」を参照
2. SSH の公開鍵を登録し、`sudo` が使えるユーザーで入れるようにする
3. 事業者側のファイアウォール（セキュリティグループ等）がある場合は、受信で **22/tcp、80/tcp、443/tcp、443/udp** を許可する。外向きの通信は制限しない
4. 事業者の管理画面（コンソール）で、SSH のホスト鍵のフィンガープリントを確かめる（表示できる事業者の場合）
5. 一度、手で SSH ログインし、ホスト鍵を受け入れる。表示されたフィンガープリントが手順4と一致することを確かめてから `yes` と答える

   ```sh
   ssh <SSHユーザー>@<VPSのIP> 'sudo true && . /etc/os-release && echo "$PRETTY_NAME $(uname -m)"'
   ```

確認:

- `Debian GNU/Linux 13 (trixie) x86_64` のように表示される
- `sudo` にパスワードを聞かれなかった。聞かれた場合は、以降の `ansible-playbook` にすべて `--ask-become-pass` を付ける

うまくいかないとき:

- `Permission denied (publickey)` → 鍵の登録とユーザー名を確かめる
- Debian 13 でない、または `x86_64` でない → VPS を作り直す（ステップ5の初期設定は Debian 13 以外では止まる）

- [ ] 完了

## ステップ3: DNS を設定する

実行場所: DNS 事業者の管理画面、💻 手元

1. `<ドメイン>` の A レコードを `<VPSのIP>` に向ける
2. IPv6 を使う場合だけ、AAAA レコードを `<VPSのIPv6>` に向ける。その IPv6 アドレスで 80/443 に届かないなら、AAAA レコードは置かない（届かない AAAA があると、証明書の取得や接続に失敗することがある）
3. SMTP リレーの事業者の指示どおり、送信ドメインの SPF / DKIM / DMARC を設定する（まだなら）

確認（反映まで数分〜数時間かかることがある。表示されるまで待つ）:

```sh
dig +short A <ドメイン>      # <VPSのIP> が表示される
dig +short AAAA <ドメイン>   # AAAA を置いた場合は <VPSのIPv6>、置かない場合は何も表示されない
```

DNS が引けない状態でステップ9に進むと、TLS 証明書を取得できない。

- [ ] 完了

## ステップ4: inventory を作り、Ansible のコンテナを起動する

実行場所: 💻 手元（リポジトリのルート）、🐳 Ansible のコンテナ

1. 💻 例を複製する。`infra/ansible/inventory/hosts.yml` は `.gitignore` の対象で、コミットされない

   ```sh
   cp infra/ansible/inventory/hosts.example.yml infra/ansible/inventory/hosts.yml
   ```

2. 💻 `infra/ansible/inventory/hosts.yml` をエディタで開き、ワークシートの値で書き換える。SMTP のパスワードはここに書かない（ステップ6でホストの `.env` に置く）

   ```yaml
   all:
     vars:
       ota_domain: <ドメイン>
       ota_timezone: <タイムゾーン>
       ota_alert_email: <通知先メールアドレス>
       ota_smtp_host: <SMTPのホスト>
       ota_smtp_port: 587
       ota_smtp_from: <送信元アドレス>
       ota_smtp_user: <SMTPのユーザー名>
     children:
       vps:
         hosts:
           ota-box-1:
             ansible_host: <VPSのIP>
             ansible_user: <SSHユーザー>
   ```

   ホスト側の通知メールは、STARTTLS と認証を使う前提で設定される。SMTP リレーの接続方式がこれと違う場合は、先に進む前に設定を見直す。

3. 💻 ステップ1の「Ansible のコンテナの起動手順」で、コンテナを起動する。以降のステップでも、このコンテナを開いたまま使う
4. 🐳 接続を確かめる

   ```sh
   ansible vps -m ping
   ```

確認:

- `ota-box-1 | SUCCESS` と `"ping": "pong"` が表示される

うまくいかないとき:

- `Host key verification failed` → 💻 手元でステップ2の手順5（手で一度 SSH する）を行い、コンテナを起動し直す（ホスト鍵はコンテナの起動時に写したものを使うため）
- `Permission denied (publickey)` → 鍵にパスフレーズがある場合は、ステップ1の起動手順の手順4（`ssh-add`）を行う
- `UNREACHABLE` → `ansible_host` と `ansible_user` を確かめる

- [ ] 完了

## ステップ5: 初期設定（setup.yml）

実行場所: 🐳 Ansible のコンテナ

```sh
ansible-playbook playbooks/setup.yml
```

OS の基本設定、ファイアウォール、自動更新、Docker、`/srv/ota-box` の配置、タイマーが設定される。何度実行してもよい。

確認:

- 最後の `PLAY RECAP` で `failed=0` になっている
- 次の警告は、この時点では想定どおり（ステップ6・7で解消する）
  - `/srv/ota-box/.env does not exist yet` と `/srv/ota-box/app.env does not exist yet`
  - `Host alert mail / backup may not be configured yet`
- 💻 コンテナとは別の、手元の端末から VPS にログインする

  ```sh
  ssh <SSHユーザー>@<VPSのIP>
  ```

  🖥 VPS 上で次を確かめる

  ```sh
  sudo ufw status                      # 22/tcp、80/tcp、443/tcp だけが ALLOW
  systemctl list-timers 'ota-box-*'    # ota-box-backup、ota-box-check、ota-box-reboot-check の3つ
  docker --version                     # Docker が入っている
  ```

うまくいかないとき:

- `OTA Box hosts must run Debian 13` → ステップ2に戻る
- `Set ota_timezone` → ステップ4の `ota_timezone` を確かめる

- [ ] 完了

## ステップ6: 秘密情報のファイルを置く

実行場所: 🖥 VPS

秘密の値は VPS 上で直接入力する。手元にファイルを作って転送しない（リポジトリ内に作ってコミットしたり、転送の途中で他のユーザーから読めたりするのを防ぐ）。

### 6-1. ホスト用の `.env`

1. 空のファイルを root、0600 で作り、`sudoedit` で開く

   ```sh
   sudo install -o root -g root -m 0600 /dev/null /srv/ota-box/.env
   sudoedit /srv/ota-box/.env
   ```

2. 次の内容を書き、ワークシートの値で埋める。使わない行は `=` の後を空にする

   ```
   GHCR_USERNAME=
   GHCR_TOKEN=
   RESTIC_REPOSITORY=<restic のリポジトリ>
   RESTIC_PASSWORD=<restic のパスワード>
   AWS_ACCESS_KEY_ID=<ストレージのアクセスキー ID>
   AWS_SECRET_ACCESS_KEY=<ストレージのシークレットキー>
   BACKUP_PING_URL=<バックアップの完了通知 URL>
   SMTP_PASSWORD=<SMTP のパスワード>
   ```

   - 値を引用符で囲まない（スクリプトは `.env` をシェルとして読まないため、引用符も値の一部になる）
   - リージョンの指定が要るストレージでは `AWS_DEFAULT_REGION=<リージョン>` を足す
   - GHCR を private にした場合だけ、`GHCR_USERNAME` と `GHCR_TOKEN` の**両方**を埋める（片方だけだとデプロイが失敗する）

### 6-2. APIサーバー用の `app.env`

1. 親鍵を生成し、表示された値をすぐにパスワードマネージャーに保管する。**親鍵を失うと、全ユーザーがログインできなくなる**

   ```sh
   openssl rand -base64 32
   ```

2. 空のファイルを root、0600 で作り、`sudoedit` で開く

   ```sh
   sudo install -o root -g root -m 0600 /dev/null /srv/ota-box/app.env
   sudoedit /srv/ota-box/app.env
   ```

3. 次の内容を書き、埋める

   ```
   PUBLIC_BASE_URL=https://<ドメイン>
   MASTER_KEY=<手順1で生成した値>
   MASTER_KEY_GENERATION=1
   SMTP_HOST=<SMTP のホスト>
   SMTP_PORT=587
   SMTP_SECURITY=starttls
   SMTP_USERNAME=<SMTP のユーザー名>
   SMTP_PASSWORD=<SMTP のパスワード>
   SMTP_FROM=OTA Box <no-reply@example.com>
   ```

   - `PUBLIC_BASE_URL` のドメインは、inventory の `ota_domain` と同じにする（違うと、メール内のリンクや manifest の URL がずれる）
   - `TZ` と `DATA_DIR` は書かない（タイムゾーンは inventory から、データディレクトリは Compose が決める）
   - `SMTP_FROM` の山括弧の中はワークシートの送信元アドレスにする（この山括弧はメールアドレスの書式の一部なので残す）
   - SMTP リレーが暗黙の TLS（多くはポート 465）の場合は `SMTP_SECURITY=tls` にする

確認:

```sh
sudo ls -l /srv/ota-box/.env /srv/ota-box/app.env   # どちらも -rw------- root root
sudo grep -c '"' /srv/ota-box/.env /srv/ota-box/app.env   # どちらも 0（引用符が無い）
```

- [ ] `.env` を置いた
- [ ] `app.env` を置いた
- [ ] 親鍵（`MASTER_KEY` と世代 `1`）をパスワードマネージャーに保管した

## ステップ7: 構成の反映（apply.yml）

実行場所: 🐳 Ansible のコンテナ

ステップ6で置いた `SMTP_PASSWORD` から、ホスト側の通知メールの設定（`/etc/msmtprc`）が作られる。

```sh
ansible-playbook playbooks/apply.yml
```

確認:

- `PLAY RECAP` で `failed=0` になっている
- ステップ5で出ていた `.env` / `app.env` の警告と `Host alert mail / backup may not be configured yet` が出なくなった
- VPS 上で、テストのメールを送って届くこと

  ```sh
  sudo /usr/local/sbin/ota-box-notify "OTA Box テスト通知" "構築中のテストです。"
  ```

うまくいかないとき:

- `mail is not configured; skipping` と表示された → `/etc/msmtprc` が作られていない。次の「警告が消えない」を参照
- 警告が消えない → inventory の `ota_alert_email` / `ota_smtp_*` と、ホストの `.env` の `SMTP_PASSWORD` が空でないか確かめる
- メールが届かない → VPS 上の `/var/log/msmtp.log` を見る。認証エラーなら SMTP のユーザー名とパスワード、接続エラーならホスト名とポートを確かめる

- [ ] 完了

## ステップ8: バックアップ先を初期化する

実行場所: 🖥 VPS

restic のリポジトリを一度だけ初期化する。秘密の値がシェルの環境に入るため、この作業専用のシェルを開き、終わったら閉じる。

1. root のシェルを開き、ホストの `.env` から必要なキーだけを取り出す（`.env` をシェルとして読み込まない）

   ```sh
   sudo -i
   for key in RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION; do
     export "$key=$(sed -n "s/^$key=//p" /srv/ota-box/.env | tail -n 1)"
   done
   ```

2. 初期化する

   ```sh
   restic init
   ```

3. 確かめてからシェルを閉じる

   ```sh
   restic snapshots
   exit
   ```

確認:

- `restic init` が `created restic repository ...` を表示した
- `restic snapshots` がエラーなく終わる（スナップショットはまだ無い）

うまくいかないとき:

- `config file already exists` → すでに初期化済み。別の OTA Box のリポジトリを指していないか、`RESTIC_REPOSITORY` を確かめる
- 認証や接続のエラー → `RESTIC_REPOSITORY` の形式（`s3:https://...`）とアクセスキーを確かめる

- [ ] 完了

## ステップ9: 最初のデプロイ（deploy.yml）

実行場所: 🐳 Ansible のコンテナ、💻 手元、ブラウザ

1. GitHub の Actions で、main の最新の CI 実行が成功していることを確かめ、そのジョブサマリーの「Container image」を開く
2. `Digest` の行の `@` より後ろ（`sha256:` で始まる64桁）を控える

   ```
   - Digest: `ghcr.io/yaslab/ota-box-api@sha256:3f2a...`
                                         ^^^^^^^^^^^^^^ ここから後ろ
   ```

3. 🐳 デプロイする

   ```sh
   ansible-playbook playbooks/deploy.yml -e ota_image_digest=sha256:<控えた64桁>
   ```

   イメージの取得、Caddy と APIサーバーの起動、ヘルスチェック（60秒以内）まで行われる。Caddy はこのとき TLS 証明書を取得する。

確認:

- `PLAY RECAP` で `failed=0` になっている。出力に `Deployed sha256:...` がある
- 手元から次が `ok` を返し、証明書のエラーが出ない（証明書の取得に1分ほどかかることがある）

  ```sh
  curl -fsS https://<ドメイン>/healthz
  ```

うまくいかないとき（理由はデプロイの出力の `ERROR:` の行に出る）:

- `Pass -e ota_image_digest=...` → ダイジェストの形式を確かめる（`sha256:` と64桁の小文字16進数）
- `Could not pull ...` → ダイジェストの写し間違い、または GHCR が private なのに `GHCR_USERNAME` / `GHCR_TOKEN` が無い
- `The image has no valid org.opencontainers.image.created label` → ラベルを付ける CI より前の古いイメージ。最新の main のダイジェストを使う
- ヘルスチェックで失敗し `Caddy was not running` → 🖥 VPS 上で Caddy のログを見る。DNS（ステップ3）か、80/443 への到達性（ステップ2の手順3）が原因のことが多い

  ```sh
  cd /srv/ota-box/compose
  sudo docker compose logs caddy
  ```

- ヘルスチェックで失敗し `Caddy was running` → 🖥 VPS 上で APIサーバーのログを見る。`MASTER_KEY is not set` など `app.env` の誤りが多い

  ```sh
  cd /srv/ota-box/compose
  sudo docker compose logs api
  ```

- [ ] 完了

## ステップ10: 最初の管理者を作る

実行場所: 🖥 VPS、ブラウザ

1. 管理者を作る

   ```sh
   cd /srv/ota-box/compose
   sudo docker compose exec api /app/ota-box create-admin --email <管理者のメールアドレス> --name <名前>
   ```

2. `Invitation mail sent to ...` と表示されたら、届いた招待メールのリンクを開く。メール送信が未設定の場合は `Activation URL: ...` が表示されるので、その URL を開く。URL の有効期限は72時間
3. ブラウザでパスワードを設定し、TOTP を登録する。表示されたリカバリーコードをパスワードマネージャーに保管する

確認:

- 管理者でログイン（パスワード＋TOTP）できる
- ログイン通知のメールが届く

うまくいかないとき:

- 招待メールが届かない → 迷惑メールフォルダーと、送信ドメインの SPF / DKIM / DMARC を確かめる。そのうえで、APIサーバーのログでメール送信のエラーを確かめる

  ```sh
  cd /srv/ota-box/compose
  sudo docker compose logs api
  ```

  `app.env` の SMTP の値を直した場合は、APIサーバーを作り直す

  ```sh
  cd /srv/ota-box/compose
  sudo docker compose up -d
  ```

以降のユーザーは管理画面から招待する。

- [ ] 完了

## ステップ11: 仕上げの確認

実行場所: 💻 手元、🖥 VPS

すべて満たしたら構築完了。

- [ ] ブラウザで `https://<ドメイン>/` を開き、証明書の警告なしにログイン画面が出る
- [ ] 🖥 VPS 上で次を実行し、`caddy` と `api` の `STATUS` が `Up` で、`api` の 8080 がホストに公開されていない（`PORTS` 列に `0.0.0.0:8080` が無い）

  ```sh
  cd /srv/ota-box/compose
  sudo docker compose ps
  ```
- [ ] バックアップを手動で実行して成功する。完了通知 URL を設定した場合は、死活監視サービス側で完了が記録される

  ```sh
  sudo systemctl start ota-box-backup.service
  sudo journalctl -u ota-box-backup.service -n 20 --no-pager   # 最後に backup completed がある
  ```

- [ ] 監視チェックを手動で実行して成功する

  ```sh
  sudo /usr/local/sbin/ota-box-check   # disk and TLS checks passed
  ```

- [ ] Docker の自動更新が効く設定になっている（`docs/design/infrastructure.md`「ホストの OS の設定」）

  🖥 VPS 上で次を実行する。1つ目で Docker のリポジトリの行が `o=Docker,a=<コードネーム>,...` になっている（`n=` が無い）こと、2つ目の `Allowed origins` に Docker が含まれることを確かめる

  ```sh
  apt-cache policy | grep -i docker
  sudo unattended-upgrade --dry-run --debug 2>&1 | grep -i 'allowed origins'
  ```
- [ ] 外部の死活チェックのサービスに `https://<ドメイン>/healthz` を登録し、正常と記録される
- [ ] 管理者の GitHub アカウントで2段階認証が有効になっている（ADR-0004）。デプロイするイメージは GitHub の CI がビルドして GHCR に置くため、このアカウントが乗っ取られると本番に入るイメージも変えられる
- [ ] パスワードマネージャーに、ホストの `.env` と `app.env` の全項目、親鍵とその世代、restic のパスワード、ストレージの認証情報が揃っている（仕様書セクション10「バックアップ」）

実機での iOS OTA インストール、Android / Desktop の配布、テスターの招待からインストールまでの流れ、バックアップからの復元の確認は、実装計画のステップ8（MVP の受け入れ確認）で行う。

## 付録: 背景

作業には要らないが、判断に迷ったときに参照する。詳細は `docs/design/infrastructure.md` にある。

### VPS のサイズの考え方

- メモリ 2GB は仕様書セクション4の前提。Compose のメモリ上限は APIサーバー 768MB、Caddy 256MB
- ディスクは、ビルド保存ディレクトリが大半を占める。「1リリースのサイズ × 保持されるリリース数（最新10件かつ90日。仕様書セクション10）」に、DB、デプロイ前バックアップ（直近5世代）、コンテナイメージ（直近5世代）の分を加えて見積もる。使用率が80%を超えると日次チェックが通知する
- 転送量は、仕様書セクション4の目安（IPA 100MB × 50台 × 月4リリース = 20GB/月）を参考にする

### Ansible のプレイブックがやること

- `setup.yml`: `common` ロール（Debian 13 の確認、タイムゾーン、基本パッケージ、セキュリティ更新だけの自動適用と Docker の全更新（ADR-0009）、04:00 の自動再起動、apt タイマーの 03:00 / 03:30 への移動、ufw）、`docker` ロール（Docker 公式リポジトリからの導入、`live-restore`）、`app` ロール（下記）
- `apply.yml`: `app` ロールだけ。`/srv/ota-box` の配置（所有者と権限は設計書「ホスト上の配置」）、Compose ファイルと Caddyfile、`caddy.env` と `app-tz.env`、デプロイ・バックアップ・監視のスクリプト、systemd タイマー、`/etc/msmtprc`
- `deploy.yml`: VPS 上のデプロイスクリプト（`/usr/local/sbin/ota-box-deploy`）を呼ぶ。処理の順序は設計書「デプロイスクリプト」

### 秘密情報を2つのファイルに分ける理由

ホスト用の値（GHCR のトークン、restic の認証情報など）を APIサーバーのコンテナに入れないため。Compose は `app.env` と `app-tz.env` だけをコンテナに渡す。

### ファイアウォールと 443/udp

ホストの ufw は 22、80、443/tcp だけを受け付ける。Docker が公開するポートは ufw を通らないため、Caddy の HTTP/3 用の 443/udp は Compose の公開設定どおりに通る。事業者側のファイアウォールでは 443/udp も開ける。
