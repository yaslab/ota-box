# インフラ・運用設計

仕様書（`docs/spec.md` セクション4、10）の要件を実現するための詳細を書く。バージョンの固定と更新、ホストの構成とデプロイ、OpenAPI 定義の検査、Swift のコードの整形、Web UI のスモークテスト、開発環境（Dev Container）、大きなファイルの受け取りと送出、SQLite の設定、バックアップ、MVP の最小限の監視、構造化ログを書く。

## インフラ構成図

```mermaid
flowchart LR
    subgraph users["利用者"]
        tester["テスター<br/>iOS / Android / Desktop"]
        admin["管理者"]
        ci_upload["CI（ビルドのアップロード）"]
    end

    subgraph github["GitHub"]
        repo["リポジトリ<br/>yaslab/ota-box"]
        actions["GitHub Actions<br/>テスト・イメージビルド"]
        ghcr["GHCR<br/>ghcr.io/yaslab/ota-box-api"]
        repo --> actions -->|"イメージを push"| ghcr
    end

    local["手元の実行環境<br/>Ansible（使い捨てコンテナ）"]

    subgraph vps["VPS（Debian 13、x86_64）"]
        ufw["ufw<br/>受信は既定で拒否<br/>ホスト宛ては SSH 22 のみ"]
        sshd["sshd"]
        deploy["デプロイスクリプト<br/>/usr/local/sbin/ota-box-deploy"]
        subgraph compose["Docker Compose"]
            caddy["Caddy<br/>80、443（443/udp 含む）<br/>Docker の公開ポート（ufw を通らない）"]
            api["APIサーバー<br/>8080（ホストに非公開）"]
            subgraph phase15["フェーズ1.5（未実装）"]
                monitoring["監視・ログ基盤<br/>Vector、VictoriaLogs / Metrics、Grafana"]
            end
            caddy -->|"reverse_proxy<br/>api:8080"| api
        end
        db[("SQLite<br/>data/db/")]
        builds[("ビルド保存<br/>data/builds/")]
        timers["systemd タイマー<br/>バックアップ、チェック、再起動確認"]
        api --> db
        api --> builds
        caddy -.->|"認可済みファイルの送出<br/>読み取り専用"| builds
        ufw --> sshd -->|"Ansible（deploy.yml）が実行"| deploy
        deploy -->|"docker compose up -d"| compose
        timers -.->|"バックアップ対象（スナップショット）"| db
        timers -.->|"バックアップ対象"| builds
    end

    subgraph external["外部サービス"]
        acme["ACME<br/>証明書の発行・更新"]
        health["外部死活チェック"]
        smtp["SMTPリレー"]
        s3["S3互換オブジェクトストレージ<br/>restic バックアップ先"]
        backup_ping["バックアップ死活監視<br/>完了通知 URL"]
    end

    tester -->|"HTTPS 443<br/>HTTP 80（HTTPS へのリダイレクト）"| caddy
    admin -->|"HTTPS 443<br/>HTTP 80（HTTPS へのリダイレクト）"| caddy
    ci_upload -->|"HTTPS 443<br/>アップロード"| caddy
    local -->|"SSH 22<br/>Ansible"| ufw
    ghcr -.->|"イメージを pull<br/>ダイジェスト指定"| deploy
    caddy <-->|"注文 / ドメイン検証<br/>HTTP 80、TLS 443"| acme
    health -->|"GET /healthz<br/>HTTPS 443"| caddy
    deploy -->|"デプロイ失敗の通知<br/>ota-box-notify（msmtp）"| smtp
    api -->|"招待メールとログイン通知メール"| smtp
    timers -->|"失敗・異常の通知（msmtp）"| smtp
    timers -->|"restic"| s3
    timers -.->|"バックアップ完了 ping<br/>BACKUP_PING_URL"| backup_ping
```

- 外から届くのは Caddy（80、443）と SSH（22）だけ。Caddy の 80、443 は Docker の公開ポートで ufw を通らないため、Compose では Caddy 以外のポートをホストに公開しない。ufw は受信を既定で拒否し、ホスト宛てでは SSH 22 のみを通す（80、443/tcp の許可ルールは Docker の公開ポートには効かない）。APIサーバーの 8080 はホストに公開せず、Caddy 経由でのみ届く
- デプロイは手元から Ansible（`deploy.yml`）で SSH 経由に VPS 上のデプロイスクリプトを呼び、GHCR からダイジェスト指定でイメージを取得して入れ替える
- 監視・ログ基盤はフェーズ1.5で足すもので、MVP では未実装。MVP の監視は systemd タイマーによるバックアップ・ディスク/TLS チェックと、外部の死活チェックでまかなう

## バージョンの固定と更新

実行環境と言語・ライブラリの選択は ADR-0008 で決めた（x86_64、Debian 13、Swift 6.4、Hummingbird の最新のメジャーバージョン、sqlite-nio）。具体的なバージョンはドキュメントに書かず、次の場所で固定する。ドキュメントに書くと、更新のたびに実際とずれるため。

- Swift: `Package.swift` の `swift-tools-version` と、ビルドに使うコンテナイメージのタグ
- Swift のパッケージ（Hummingbird、sqlite-nio など）: `Package.swift` でメジャーバージョンを指定し、`Package.resolved` をリポジトリに含めて正確なバージョンを固定する
- CI で使う Redocly CLI（OpenAPI 定義の検査）: `tools/openapi-lint/package.json` で正確なバージョンを指定し、`package-lock.json` をリポジトリに含めて依存まで固定する
- CI で使う Playwright（Web UI のスモークテスト）: 同じく `tools/web-ui-smoke-test/package.json` と `package-lock.json` で固定する。ブラウザ（Chromium）は Playwright のバージョンに対応するものを CI で入れる
- コンテナのベースイメージ: 段階ごとに扱いが違う（ADR-0008 の追記）
  - ビルド段階: Swift の公式イメージの Debian 13 版を使い、Dockerfile でタグとダイジェストを指定して固定する。更新は Dependabot の PR で取り込む
  - 実行段階: 素の Debian 13（trixie-slim）を固定せず、ビルドのたびに `apt-get upgrade` でセキュリティ更新を取り込む。標準ライブラリは `--static-swift-stdlib` で静的に組み込むため、実行段階に Swift のランタイムは置かない。「何が動いているか」は、できあがったイメージのダイジェストで追跡する（ADR-0004）
- ホストの OS: Ansible の初期設定で Debian 13 であることを確かめ、違えば止める
- Dev Container の Features: `.devcontainer/devcontainer.json` でメジャーバージョンを指定し、`.devcontainer/devcontainer-lock.json` をリポジトリに含めて正確なバージョンとダイジェストを固定する。更新は Dependabot（`devcontainers`）の PR で取り込む。ただし Node.js Feature が入れる Node.js 本体のバージョンは固定されない（下記「Dev Container（開発環境）」）

固定したものの更新は Dependabot の PR で確認してから取り込む（仕様書 セクション10）。Swift のマイナーバージョンや Hummingbird のメジャーバージョンを上げる場合は、PR で動作を確認する。

## Caddy の設定（大きなファイルの受け取り）

- リクエストボディの上限（`request_body` の `max_size`）は経路ごとに分ける
  - アップロード（`POST /api/apps/*/releases`）: 4GiB＋64MiB（Caddyfile では `4160MiB`）。マルチパートの区切りやヘッダーの分だけ、ファイルの合計より少し大きくなるため余裕を持たせる。仕様書の上限（1ファイル 2GB、合計 4GB。GB は 2^30 バイト）の厳密な判定は APIサーバーが行う（`api/api.md`）
  - それ以外: 1MiB（フォームや JSON の API には十分。大きなボディによる資源の浪費を防ぐ）
  - Caddy の単位は `MB` が10進（10^6 バイト）、`MiB` が2進（2^20 バイト）で、意味が違う。APIサーバーの上限と食い違わないよう、Caddyfile では必ず `MiB` で書く
- クライアントからの読み取りのタイムアウトは、Caddy のサーバー単位の設定（グローバルオプションの `servers` → `timeouts`）で、経路ごとには分けられない。そのため次のようにする
  - ヘッダーの読み取り（`read_header`）: 30秒。ヘッダーを少しずつ送って接続を占有する攻撃を短く打ち切る
  - リクエスト全体の読み取り（`read_body`）: 30分。上限いっぱいのアップロードが通るように、アップロードに合わせる。アップロード以外の経路はボディが 1MiB に制限されるため、読み取りの時間が長くても抱え込む資源は小さい
- `reverse_proxy` はリクエストボディをバッファせずに APIサーバーへ流す（`request_buffers` を設定しない）。Caddy 側でディスクやメモリに溜めると、上限いっぱいのファイルで資源を使い切るため
- APIサーバー（Hummingbird）側でも、アップロードの経路にだけ同じ上限を設定し、ボディをストリーミングで受け取る（処理方式は `api/api.md`）

## Caddy の設定（ファイルの送出）

- ビルド保存ディレクトリ（ホストの `data/builds/`）を Caddy のコンテナに `/srv/builds` として読み取り専用でマウントする。Caddyfile にはこのディレクトリを直接公開する経路は置かず、API サーバーの認可を通った応答だけがファイルを指せるようにする
- API サーバーは認可を通した場合に、空の本文と `X-Accel-Redirect: /<ビルド保存ディレクトリ内の相対パス>`、`Content-Type`、`Content-Disposition`、`Cache-Control` を返す。Caddy は `reverse_proxy` の `handle_response` でこのヘッダーを見て、`root /srv/builds` でパスを書き換えて `file_server` に渡す（nginx の `X-Accel-Redirect` 相当）。Range リクエスト、`Content-Length`、sendfile は Caddy が担う
- `file_server` は拡張子から Content-Type を推定し、保存先のファイル名も元のファイル名と一致しないため、API サーバーが決めた `Content-Type` と `Content-Disposition`（と `Cache-Control`）を応答に付け直し、`X-Accel-Redirect` 自体はクライアントに返さない
- アップロードの一時ディレクトリ（`builds/.tmp/`）は `file_server` の `hide` で隠す。認可を通らないパスでファイルが返ることはないが、万一 API サーバーが一時ファイルを指しても送出されないようにする
- ローカル開発（`compose.dev.yaml`）には Caddy が無いため、ファイル配信の応答は空の本文になる。本番は常に Caddy 経由とする

## ホスト上の配置

Ansible が作る VPS 上の配置。ベースディレクトリは `/srv/ota-box` に固定する（デプロイスクリプトもこのパスを前提にする）。

| パス | 所有者・権限 | 内容 |
|---|---|---|
| `.env` | root、0600 | ホスト用の値（GHCR の読み取り用のユーザー名とトークン等）。手動で置く（`.env.example` の [host]） |
| `app.env` | root、0600 | APIサーバーのコンテナに渡す値（親鍵、SMTP 等）。手動で置く（`.env.example` の [app]） |
| `app-tz.env` | root、0644 | APIサーバーのコンテナに渡すタイムゾーン（`TZ`）。Ansible がインベントリの `ota_timezone` から作る |
| `compose/docker-compose.yml` | root、0644 | 本番の Compose ファイル（`infra/compose/`）。Ansible が置く |
| `compose/.env` | root、0644 | 動かす APIサーバーのイメージのダイジェスト（`OTA_IMAGE_DIGEST=sha256:...`）だけを書く。デプロイスクリプトと復旧プレイブック（`restore-db.yml`）だけが書き換える |
| `caddy/config/Caddyfile` | root、0644 | `infra/caddy/Caddyfile`。Ansible が置く |
| `caddy/caddy.env` | root、0644 | Caddy のコンテナに渡す値（`OTA_DOMAIN`）。Ansible がインベントリの `ota_domain` から作る |
| `data/db/`、`data/builds/` | uid 10001 | SQLite のファイルとビルドの実ファイル。APIサーバーのコンテナの実行ユーザーが所有する |
| `state/` | root、0700 | デプロイ履歴（`deploy-history.tsv`）とロックファイル |
| `backups/pre-deploy/` | uid 10001、0700 | デプロイ前の SQLite のバックアップ（直近5世代） |
| `backups/before-restore-<日時>/` | root、0700 | 復旧プレイブック（`restore-db.yml`）が退避した復旧前の DB。自動では消えないので、不要になったら手で消す |

- ダイジェストを `compose/.env` に書くのは、Compose がプロジェクトのディレクトリにある `.env` を自動で読むため。ホスト上で `docker compose exec api ...`（管理コマンド等。仕様書 セクション4の9）を実行するときに、ダイジェストを指定し直さずに済む
- Caddy のドメインは、Compose の変数展開ではなくコンテナの環境変数（`env_file`）で渡す。これで Compose の変数展開に使う値がダイジェストだけになり、`compose/.env` をデプロイスクリプトと復旧プレイブックだけが持てる。APIサーバーのタイムゾーン（`TZ`）も同じ方式で、`app-tz.env` として `env_file` で渡す。設定する場所はインベントリの `ota_timezone` の1か所だけにする（ホストのタイムゾーンと同じ値。コンテナはホストのタイムゾーンを引き継がないため、日次ジョブの 03:00 をホスト側の時刻に合わせるには明示的に渡す必要がある）
- Caddyfile はファイル単位ではなく、ディレクトリ（`caddy/config/`）単位でコンテナにマウントする。Ansible はファイルを置き換えるとき別ファイルからの rename で入れ替えるため、ファイル単位のマウントだとコンテナが古い内容を見続ける

## Compose の構成

- サービスは Caddy と APIサーバー（監視・ログ基盤はフェーズ1.5で足す）
- メモリ上限（`mem_limit`）: APIサーバー 768MB、Caddy 256MB。メモリ 2GB の VPS で、OS と監視・ログ基盤（合計 500MB 程度。仕様書 セクション4）の分を残す。実際の使用量を見て調整する
- APIサーバーのポートはホストに公開しない。外からは Caddy 経由だけで届く
- Caddy にはビルド保存ディレクトリ（ホストの `data/builds/`）を `/srv/builds` として読み取り専用でマウントする（上記「ファイルの送出」）
- APIサーバーには、データのディレクトリを環境変数 `DATA_DIR`（コンテナの中では `/data`。ホストの `data/` をマウントする）で渡す。APIサーバーはその下に次を置く。デプロイスクリプトのバックアップもこの配置を前提にするため、ステップ2以降で変える場合はデプロイスクリプトも合わせて変える
  - SQLite の DB: `$DATA_DIR/db/ota-box.sqlite3`
  - ビルドの実ファイル: `$DATA_DIR/builds/`
- ログ: どのコンテナも標準出力・標準エラーに出し、Docker のログ（`json-file`）に任せる。フェーズ1.5で Vector が Docker からログを集めるため（仕様書 セクション10）
  - Caddy のアクセスログも、ファイルではなく標準エラー（Caddy の既定の出力）に JSON で出す。ただし `format filter` で、トークンを含むパスのセグメント（`/d/`、`/i/`、アクティベーション等のワンタイムトークン、`/api/distribution-pages/`）を `***` に置き換え、そのパスのクエリ文字列を落とし、`Cookie` / `Authorization` / `Referer` ヘッダーを記録しない（下記「構造化ログ」）
  - Docker のログは、コンテナごとに `max-size: 10m`、`max-file: 3`（30MB）で回す。アクセスログはトークン部分を伏せてはいるが配布ページへのアクセス自体は残るため、量で上限をかけて、古いものが長く残らないようにする（仕様書 セクション10「保持は短め」）。期間での保持（30日）は、フェーズ1.5で VictoriaLogs の設定で行う。MVP の間は量でしか上限をかけないため、アクセスが少ないと古いアクセスログが長く残る（「保持は短め」は量でしか守れない）。ログは `/var/lib/docker/containers/` の下に root だけが読める形で置かれる
- Caddy のイメージはダイジェストで固定し、Dependabot で更新する（仕様書 セクション4の7）

## デプロイスクリプト

仕様書 セクション4「デプロイフロー」の5を実装するシェルスクリプト。リポジトリでは `infra/deploy/ota-box-deploy.sh` に置き、Ansible が VPS の `/usr/local/sbin/ota-box-deploy` に配置する。MVP では手元から `infra/ansible/playbooks/deploy.yml` で呼び出す。

- 呼び出し方: `ota-box-deploy sha256:<64桁の16進数> [--rollback]`。これ以外の引数は受け付けない。イメージ名（`ghcr.io/yaslab/ota-box-api`）はスクリプトに固定する
- 処理の順序
  1. `flock` で `state/deploy.lock` を取る。取れなければ失敗する
  2. ロールバックの指定があれば、入れ替え先がロールバックで戻せる範囲（下記）にあるかを確かめる
  3. イメージを取得する。ホストの `.env` に `GHCR_USERNAME` と `GHCR_TOKEN`（classic の個人用アクセストークンで、スコープは `read:packages` だけ。GitHub Packages は fine-grained の個人用アクセストークンに対応していない）があれば、GHCR にログインしてから取得し、取得が終わったらログアウトする（`docker login` は認証情報を `/root/.docker/config.json` にも保存するため、トークンを `.env` 以外に残さない）。両方とも空なら、ログインせずに取得する（パッケージが public の間はログインなしで取得できる。公開範囲は未決で、private にする場合は必須になる）。片方だけ設定されている場合は失敗する。`.env` はシェルとして読み込まず、`KEY=VALUE` の行として読む
  4. ロールバックの指定がなければ、入れ替え先のビルド日時を、いま動いているイメージのビルド日時と比べ、古ければ拒否する。ビルド日時はイメージのラベル `org.opencontainers.image.created`（CI が付ける。UTC の ISO 8601）から読む。ラベルが無いイメージは拒否する
  5. 入れ替え先のイメージが今の DB のスキーマで動けるかを確かめる（下記「スキーマの互換性の確認」）。動けなければ入れ替えずに拒否する
  6. SQLite のオンラインバックアップ（`.backup`）を `backups/pre-deploy/` に取り、直近5世代を残す。DB がまだ無ければ飛ばす。`sqlite3` は APIサーバーのコンテナと同じ uid 10001 で実行する（root で実行すると、`-wal` や `-shm` ファイルが root の所有で作られ、APIサーバーが DB を開けなくなることがあるため）
  7. `compose/.env` のダイジェストを書き換え、`docker compose up -d` で入れ替える
  8. Caddy のコンテナから `http://api:8080/healthz` を確かめる（APIサーバーのポートはホストに公開していないため、Caddy のイメージに入っている `wget` を使う）。60秒以内に通らなければ失敗を返す。戻し方は次のとおり。Caddy が動いていないと、APIサーバーに問題がなくてもこの確認は通らないため、失敗したときは Caddy が動いていたかどうかと、各コンテナの状態（`docker compose ps -a`）も出力する
     - 直前のイメージがある場合は、まず直前のイメージが今の DB のスキーマで動けるかを確かめる（新しいイメージがマイグレーションを適用して互換下限を上げていることがある）。動ける場合だけ直前のダイジェストに書き戻して入れ替え直す
     - 直前のイメージが今の DB で動けない場合は戻さない。新しいイメージのまま配布が止まっていることと、下記「DB を戻して旧イメージで起動する手順」のプレイブックによる復旧を通知する。互換性のない旧イメージに戻すと、「戻した」と通知されたまま壊れた状態で動き続けるため
     - 戻した先でもヘルスチェックが通らない場合も、配布が止まっていることと復旧プレイブックを通知する
  9. 結果をデプロイ履歴に追記する。成功したら、ロールバックで戻せる範囲にない古い APIサーバーのイメージを VPS から消す
- デプロイ履歴（`state/deploy-history.tsv`）: 1回の実行につき1行。タブ区切りで「日時（UTC）、種別（`deploy` / `rollback` / `restore`）、旧ダイジェスト（無ければ `-`）、新ダイジェスト、結果」。結果は `success`、`failed`（入れ替えたが切り戻した、または切り戻せなかった。種別 `restore` では復旧が途中で失敗したことで、切り戻しはしない）、`refused`（入れ替える前に拒否した）のどれか
- ロールバックで戻せる範囲: デプロイ履歴で結果が `success` の行の新ダイジェストのうち、直近5件
- 同じダイジェストがすでに動いている場合は、何もせずに成功を返す（履歴にも書かない）
- 最初のデプロイ: 今の GHCR にある、この仕組みより前にビルドしたイメージには、ビルド日時のラベルが無いため、デプロイスクリプトに拒否される。最初に VPS に入れられるのは、ラベルを付ける CI（ステップ1）が main に入った後にビルドされたイメージになる。手順は次のとおり
  1. 手元のローカル用 inventory（下記「Ansible の inventory」）に VPS を書く
  2. `infra/ansible/playbooks/setup.yml` を実行する
  3. VPS に `.env` と `app.env` を置く（`.env.example` を元にする。root、0600）
  4. CI のジョブのサマリーからダイジェストを取り、`infra/ansible/playbooks/deploy.yml` を実行する。最初のデプロイで Caddy も起動する
- スキーマの互換性の確認（仕様書 セクション4の8、ステップ7）: CI はマイグレーションの最大バージョンをイメージのラベル `io.github.yaslab.ota-box.schema-version` に記録し、ビルドしたイメージのバイナリの `schema-version` コマンドの出力と突き合わせて、食い違えば CI を失敗させる（ラベルが実装からずれないようにする）。APIサーバー自身も起動時に DB の互換下限を読み、自分のスキーマバージョンを超えていれば起動を拒否する（デプロイスクリプトの確認を迂回して旧イメージを起動した場合の防衛線）。デプロイスクリプトは取得したイメージのラベルを読み、DB の `schema_migrations` の最新行の `min_compatible_version`（互換下限）より小さい場合は入れ替え前に拒否する。ヘルスチェック失敗時に直前のイメージへ戻す前にも、同じ確認を直前のイメージに対して行う（上記8）。ラベルが無い・数値でないイメージも拒否する。確認を飛ばすのは、DB ファイルがまだ無い場合と、管理テーブルに行が無い場合だけである。DB ファイルがあるのに読めない場合（壊れている、管理テーブルが無い、`sqlite3` が無い等）は、確認を飛ばさずに拒否する。読めないことを「互換性あり」とみなすと、互換性のないイメージへの入れ替えを通してしまうため
  - 移行時の注意: このラベルが付く前（ステップ7より前）にビルドしたイメージにはラベルが無いため、デプロイスクリプト経由ではロールバックできない。ロールバックで戻せる範囲（直近5世代）にそうしたイメージが含まれていても同じである。ステップ7を入れた直後は、ラベル付きイメージが5世代たまるまで、戻せる先が実質少なくなる
- デプロイの失敗の通知（ステップ7）: 拒否・失敗のときは、下記「ホストからのメール通知」の経路で管理者へメールを送る。メールが未設定・送信失敗でもデプロイ自体の結果は変えない
- DB を戻して旧イメージで起動する手順（仕様書 セクション4の8）: `infra/ansible/playbooks/restore-db.yml`。互換性の確認を通らないロールバックや、デプロイ失敗時に直前のイメージへ戻せなかった場合の復旧に使う。DB を戻すとバックアップ以降に書かれたデータは失われるため、確認用の変数（`ota_restore_confirm=restore-db`）と、旧イメージのダイジェスト（`ota_image_digest`）と、戻すデプロイ前バックアップのファイル名（`ota_pre_deploy_backup`、`backups/pre-deploy/` の中のもの）の明示を必須とし、欠けていれば何もせずに失敗する。処理の順序は次のとおり
  1. 確認用の変数と引数の形式を確かめ、デプロイが実行中でないことを確かめる。ロックは開始時の確認だけで実行中は保持しないため、プレイブックの実行中はデプロイしない
  2. バックアップファイルが存在し、`PRAGMA integrity_check` が通ることと、旧イメージが VPS にあることを確かめる（ここまでは何も変えない）
  3. APIサーバーを止め、今の DB（`-wal` / `-shm` を含む）を `backups/before-restore-<日時>/`（root、0700）へ退避し、退避先を表示する。失敗した場合も退避先を表示する。退避した DB は自動では消えないので、不要になったら手で消す
  4. バックアップを `data/db/ota-box.sqlite3` に置き（所有者は uid 10001）、`compose/.env` のダイジェストを旧イメージに書き換えて起動し、ヘルスチェックが通ることを確かめる。結果はデプロイ履歴に種別 `restore` で追記する
  - 実環境での確認はステップ8の確認項目に入れる
- 後のフェーズで足すもの
  - artifact attestation の検証: フェーズ1.5

## OpenAPI 定義の検査

`docs/design/api/openapi.yaml` が読めることと、設計として抜けがないことを、CI で確かめる（ADR-0010）。

- CI で、ビルドのジョブとは別のジョブ（`openapi-lint`）を並行して動かし、`tools/openapi-lint` で `npm ci` と `npm run lint`（`redocly lint docs/design/api/openapi.yaml`）を実行する。lint が失敗しても Swift のテストの結果が見えるように、ビルドのジョブには入れない。設定ファイルは置かず、Redocly CLI の既定（recommended）のルールを使う
- error があればジョブを失敗させる。warning は表示するだけで失敗させない
- Redocly CLI のバージョンは、依存も含めて `tools/openapi-lint/package-lock.json` で固定する。更新は他の依存と同じく Dependabot の PR で取り込む。新しいバージョンで既定ルールが増えて error が出た場合は、その PR の CI が失敗するので、定義を直すか更新を見送るかをその PR で決める
- 認証不要のエンドポイント（`/auth/login` など）は、`security: []` を明示する（`security-defined` のルールが、認証の指定がない operation を error にするため）
- 手元で確かめるには、`tools/openapi-lint` で `npm ci` と `npm run lint` を実行する（Node.js が必要）
- 現時点の warning は、`operationId` が無い operation、`info` の `license` が無いこと、4XX レスポンスが無い operation が1つあること、`oneOf` の候補が排他になっていない箇所が1つあることの4種類。直すかどうかは別に決める
- 各プリセットの違いと確認した結果は `docs/notes/redocly-cli-lint.md` を参照

## Swift のコードの整形

`server/` の Swift のコードは `swift format` で整形する（ADR-0012）。

- 設定ファイルは `server/.swift-format` に置く。既定値と違う整形の項目だけを書く（インデントはスペース4つ、1行の上限は256文字、行末コメントの前の空白は1つ）
- `rules` には既定の一覧をすべて書き、`AlwaysUseLowerCamelCase` だけを false にする。`rules` を書くと、書いていないルールが無効になるため（`docs/notes/swift-format-configuration.md`）。Swift を上げたときは、`swift format dump-configuration` の `rules` と見比べ、増えたルールを足す
- `swift format` は Swift のツールチェーンに含まれるものを使い、別にバージョンを固定しない
- Swift のコードを変更したら、コミットの前に `server/` で `swift format -i -r Sources Tests Package.swift` を実行する。整形せずに確かめるだけなら `swift format lint --strict -r Sources Tests Package.swift` を使う
- CI で、ビルドのジョブとは別のジョブ（`swift-format-lint`）を並行して動かし、`server/` で `swift format lint --strict --parallel -r Sources Tests Package.swift` を実行する。Swift は `server/Dockerfile` のビルド段階のイメージ（ダイジェスト固定）を Dockerfile から読み取って使う。こうすると、ビルドと同じ Swift のバージョンになり、Dependabot が Dockerfile を更新すると lint の Swift も一緒に上がる
- `--strict` を付け、警告が1件でもあればジョブを失敗させる。既存のコードは一括整形済み（ADR-0012 の追記）
- 一括整形のコミットは `.git-blame-ignore-revs` に書き、`git blame` で飛ばせるようにする。手元では `git config blame.ignoreRevsFile .git-blame-ignore-revs` を設定すると使われる。このリポジトリは SHA-256 形式のため、コミットの識別子は64桁で書く（`docs/notes/github-sha256-repository.md`）。今後、ツールの更新などで一括整形をしたら、そのコミットも足す
- 手元の Swift が CI（ビルド段階のイメージ）と違うバージョンだと、整形や lint の結果が CI と違うことがある。そのときは、CI と同じイメージで整形する（リポジトリのルートで実行。Podman なら `docker` を `podman` に読み替える）

  ```sh
  image=$(sed -n 's/^FROM \(.*swift:[^ ]*\) AS build$/\1/p' server/Dockerfile)
  docker run --rm -v "$PWD/server:/src" -w /src "$image" swift format -i --parallel -r Sources Tests Package.swift
  ```

## Web UI のスモークテスト

Web UI の画面はすべて `web-ui.js` が描画するため、構文エラーや例外が1つ入るだけで全画面が使えなくなる。これを CI で見つけるため、ビルドしたイメージを起動して、Playwright（Chromium）で主要画面を開く（ADR-0013）。

- 実行場所: CI のビルドのジョブ（`build`）で、`/healthz` の確認のあと `scripts/web-ui-smoke-test.sh <イメージ>` を実行する。失敗したら `publish` ジョブが動かないので、main でもイメージを公開しない（「CI のジョブの構成」）。テストは `tools/web-ui-smoke-test/smoke.spec.mjs`
- 準備（スクリプトが行う）: 使い捨ての DB でイメージを起動し（`MASTER_KEY` は毎回ランダム、`PUBLIC_BASE_URL` はブラウザが使う URL。CSRF の確認で Origin と比べるため）、`ota-box create-admin` で管理者を作る。メールを設定しないので、有効化の URL が標準出力に出る。テストが終わったらコンテナを消す。失敗したときはサーバーのログを表示する
- テストの流れ
  1. ログインせずに開く画面: ログイン、パスワード再設定
  2. 有効化（パスワード設定、TOTP 登録）と、ログイン（パスワードとリカバリーコード）。TOTP のコードはテストの中で計算する。ログインの2要素目にリカバリーコードを使うのは、有効化で使った TOTP のコードを同じ30秒の間に使い回せないため
  3. JSON API で、Desktop のアプリ、ダミーファイルのリリース、配布ページ（最新固定、管理者に閲覧権あり）を作ってから、管理者セッションで画面を開く: ホーム、配布ページ（ページ ID とページトークンの両方）、アカウント、端末登録、管理画面のすべての画面。最後にログアウトする
- 各画面で確かめること: 期待する見出し（`#main h1`）が出ること、エラー表示（`.error`）が出ていないこと、捕まえられていない例外（`pageerror`）とコンソールのエラーが出ていないこと。CSP 違反もコンソールのエラーとして出るので、ここで見つかる。API の失敗によるコンソールの「Failed to load resource」は除く（ログイン画面で `/account` が 401 を返すのは正常なため）。予期しない API の失敗は、見出しの確認で見つかる
- 画面の操作の細部（フォームの入力検証、ボタンごとの動き）は確かめない。ステップ8の受け入れ確認とリリース前の手動確認で行う
- 手元で確かめるには、Docker と Node.js が必要。`tools/web-ui-smoke-test` で `npm ci` と `npx playwright install chromium` を実行してから、`scripts/web-ui-smoke-test.sh <イメージ>` を実行する。ポートは既定で 8080（`OTA_BOX_SMOKE_PORT` で変えられる）。2つ目以降の引数は `playwright test` にそのまま渡す

## CI のジョブの構成

`.github/workflows/ci.yml` のジョブは次のとおり（ADR-0016）。

| ジョブ | 内容 | 動く条件 |
|---|---|---|
| `changes` | ビルドが要る変更かを調べる（「CI の実行の絞り込み」） | 常に |
| `test` | Swift のテスト（`swift test`。debug ビルド） | `changes` がビルドが要ると判断したとき |
| `build` | イメージのビルド（Dockerfile の中で release ビルド）、`/healthz` の確認、Web UI のスモークテスト、スキーマバージョンのラベルの確認 | 同上 |
| `publish` | `build` が確かめたイメージを GHCR に push し、ダイジェストをジョブのサマリーに書く | main への push で、`test` と `build` の両方が成功したとき |
| そのほか | OpenAPI の検査、swift format の検査、Dev Container の確認、QR の検査、シェルのテスト、Caddyfile の検証 | 常に |

- `test` と `build` は並行して動く。2つのコンパイルは設定（debug と release）が違い、互いのビルド結果を使い回さないので、順番に動かす理由がない
- `test` は、Dockerfile のビルド段階の Swift のイメージ（ダイジェスト固定）を Dockerfile から読み取り、`server/` をマウントして `swift test` を実行する。ビルド段階のイメージ自体はビルドしない
- `build` は `docker/build-push-action` でイメージを1回でビルドする（`load: true`。push はしない）。main への push のときは、確かめたイメージを `docker save` で保存し、アーティファクト（保持1日）として `publish` に渡す
- `publish` は、受け取ったファイルを `docker load` で読み込んで push する。ビルドし直さないので、確かめたイメージと公開するイメージは同じになる（ランタイム段階はビルドのたびに Debian のパッケージを更新するため、ビルドし直すと違うイメージになりうる）。`docker save` と `docker load` でイメージのダイジェストは変わらない（Docker 29、containerd のイメージストアで確認）
- プルリクエストでは `publish` は動かず、イメージは公開しない

## CI の実行の絞り込み

CI（`.github/workflows/ci.yml`）の時間のほとんどは `test` ジョブと `build` ジョブの Swift のコンパイルで、それぞれ数分かかる（「CI のジョブの構成」）。ビルドが要らない実行を減らすため、次の2つを行う（ADR-0015）。

- ドキュメントだけのプルリクエストではビルドのジョブを飛ばす
  - 最初に `changes` ジョブが、プルリクエストで変わったファイルを調べる。`pull_request` のチェックアウトはマージコミットなので、その1つ目の親（ベースブランチ）との差分（`git diff --name-only --no-renames HEAD^1 HEAD`）を取る。`--no-renames` で名前の変更の前後を両方とも数えるので、`server/` から `docs/` へ移したファイルも `server/` の変更として扱われる
  - 変わったファイルがすべて `docs/` の下か、ルートの `README.md`・`AGENTS.md`・`LICENSE` のときだけ、`test` ジョブと `build` ジョブを飛ばす（ジョブの `if`）。それ以外のパスが1つでもあればビルドする。差分が取れず空だった場合もビルドする
  - main への push では、常にビルドする（イメージを公開するため）
  - ほかのジョブ（OpenAPI の検査、swift format の検査、Dev Container の確認、QR の検査、シェルのテスト、Caddyfile の検証）は絞らずに毎回動かす。どれも1分以内に終わる。`docs/design/api/openapi.yaml` の検査もこちらに含まれる
  - ワークフローの `paths` / `paths-ignore` は使わない。ワークフローごと動かなくなり、軽いジョブまで止まるため
- 同じプルリクエストへの新しい push で、前の実行を止める
  - `concurrency` のグループをプルリクエストの番号にし、`cancel-in-progress` をプルリクエストのときだけ有効にする
  - main への push の実行はコミットごとに別のグループにして、止めない
- 今は main のルールセットに必須のステータスチェックを設定していない。必須にする場合は、スキップされた `test` ジョブ・`build` ジョブがどう扱われるかを確かめてから決める
- ビルドの入力になるファイル（`server/`、`tools/web-ui-smoke-test/`、`scripts/web-ui-smoke-test.sh`、ワークフロー）を、飛ばしてよいパスに置かないこと。置く場合は `changes` ジョブの列挙を見直す

## Dev Container（開発環境）

開発環境を CI と揃えるため、Dev Container（`.devcontainer/`）を用意する。手元やクラウドの環境ごとに Swift のバージョンや道具が違い、ビルド・テスト・lint の結果が変わることを防ぐ。

- ベースイメージは `server/Dockerfile` のビルド段階と同じイメージ（タグとダイジェストで固定）を `.devcontainer/Dockerfile` で指定する。CI の `devcontainer-check` ジョブが2つの Dockerfile のイメージの一致と `devcontainer.json` が JSON として読めることを確かめ、ずれていれば失敗する。Dev Container 自体のビルドは CI では確かめない
- 道具は、公式の Dev Container Features（common-utils、git、Node.js）、Anthropic の Claude Code Feature と、`.devcontainer/Dockerfile` の apt（shellcheck、sqlite3、ファイアウォール用の iptables、ipset、iproute2、dnsutils、aggregate、curl、jq）で入れる。Node.js は OpenAPI lint（上記「OpenAPI 定義の検査」）と Web UI の QR テストに、shellcheck と sqlite3 はシェルスクリプトのテストに使う。Claude Code はコンテナの中でコーディングエージェントを使うためのもので、Node.js Feature に依存する。エディタの拡張は Swift（`swiftlang.swift-vscode`）と Claude Code（`anthropic.claude-code`）を指定する
- 更新は Dependabot で追従する。Features は `devcontainers`（ディレクトリは `/`）で、`devcontainer.json` と `devcontainer-lock.json` の両方を更新する。ベースイメージは `docker` の1つの設定で `/server` と `/.devcontainer` の両方を対象にし、`group-by: dependency-name` と `patterns: ["*swift*"]` で Swift イメージの更新を両方の Dockerfile を含む1つの PR にまとめる想定とする（`docs/notes/dependabot-cross-directory-grouping.md`）。実際に1つの PR になるかは未確認で、デフォルトブランチに入った後の最初の Dependabot の実行で確かめる。別々の PR になった場合は、揃うまで CI の `devcontainer-check` が失敗するので、手で両方を揃えてから取り込む
- Claude Code のログイン情報と設定は、Docker のボリューム（`ota-box-claude-config-${devcontainerId}`）に置き、コンテナを作り直してもログインし直さずに済むようにする。ボリュームは `/home/vscode/.claude` にマウントし、環境変数 `CLAUDE_CONFIG_DIR` でそこを設定の置き場所に指定する（指定しないと、ホームディレクトリ直下の `~/.claude.json` がボリュームの外に書かれ、作り直したときに消える）。マウント先は root の所有で作られるため、`postCreateCommand` で（sudo を消す前に）`vscode` の所有に直す。ボリューム名に Dev Container ごとの ID を含めるので、別のリポジトリや別のクローンの Dev Container とは共有しない。ログイン情報は Docker のホストに残るため、消したい場合はボリュームを削除する
- 外への通信は、許可した宛先だけに絞る（ADR-0014）。`.devcontainer/ota-box-init-firewall.sh` を `/usr/local/bin/ota-box-init-firewall.sh` に置き、`postStartCommand` で起動のたびに root で実行し、次のように設定する。名前に `ota-box-` を付けるのは、Claude Code Feature が自分の `/usr/local/bin/init-firewall.sh` を置き、Dockerfile の後に入るため同じパスだと上書きされるからである（Feature のスクリプトは使わない。sudo でも実行できない）
  - IPv4 は既定で拒否し、許可した宛先の IP アドレスを ipset に入れて、そこへの通信だけを通す。IPv6 はすべて拒否する
  - 常に通すもの: ループバック、DNS（UDP/TCP 53）、確立済みの通信の戻り、Docker のホストのネットワーク（既定のゲートウェイの /24）。Docker の埋め込み DNS（127.0.0.11）の NAT の規則は、消さずに残す
  - GitHub: `https://api.github.com/meta` の `web`、`api`、`git` の範囲（Swift のパッケージ、git、`gh`）
  - そのほかは名前で引いた IP アドレスを許可する: `objects.githubusercontent.com`、`codeload.github.com`、`raw.githubusercontent.com`、`registry.npmjs.org`（OpenAPI lint、Claude Code の更新）、`api.anthropic.com`、`claude.ai`、`platform.claude.com`、`console.anthropic.com`（Claude Code の API・ログイン）、`marketplace.visualstudio.com`、`vscode.blob.core.windows.net`、`update.code.visualstudio.com`、`swiftlang.gallerycdn.vsassets.io`、`anthropic.gallerycdn.vsassets.io`（VS Code の拡張）
  - 名前を引けない宛先があれば失敗する。ただしテレメトリの `sentry.io` は必須ではないので、引けなければ警告を出して飛ばす（宛先の DNS が変わったときに、コンテナの起動が止まらないようにするため）
  - 設定の最後に、許可していない宛先（`https://example.com`）に届かないことと、許可した宛先（`https://api.github.com`）に届くことを確かめ、どちらかが違えば失敗する
  - 宛先を足すときは、スクリプトの許可リストに足してコンテナを作り直す。許可は起動したときの名前の解決の結果で決まるため、宛先の IP アドレスが変わって届かなくなったら、コンテナを起動し直す
- ファイアウォールのために `runArgs` でコンテナに `NET_ADMIN` と `NET_RAW` の権限を与える。開発者（`vscode` ユーザー）が外せないよう、sudo はファイアウォールのスクリプトだけに限る。common-utils Feature が入れる全権限の sudo の設定（`/etc/sudoers.d/vscode`）は `postCreateCommand` で消し、スクリプトだけを許す設定を `.devcontainer/Dockerfile` で入れる。そのため、コンテナの中で `apt-get install` などはできない。道具は `.devcontainer/Dockerfile` か Features で入れる。一時的にファイアウォールを外したい場合は、ホストから `docker exec -u root` で入る
- Node.js のバージョンは固定していない。Node.js Feature の既定は LTS で、CI はランナーに入っている Node.js を使うため、Dev Container と CI でバージョンがずれることがある（Features 自体のバージョンは lockfile で固定されるが、入る Node.js 本体は固定されない）
- 使い方: Dev Container 対応のエディタ（VS Code など）でリポジトリを開き、コンテナで開き直す。コンテナの中では `server/` で `swift build` / `swift test` / `swift format lint --strict -r Sources Tests Package.swift`、`tools/openapi-lint/` で `npm ci` と `npm run lint` がそのまま実行できる。API サーバーを直接起動して確かめる場合はポート 8080 が転送される。Claude Code はターミナルの `claude` か VS Code の拡張から使える。最初の1回だけログインが要り、その後はコンテナを作り直してもログインし直さなくてよい
- `compose.dev.yaml`（API + Mailpit）とは別々に使う。Dev Container は編集・ビルド・テスト・lint のためのもので、Docker-in-Docker は入れない。`compose.dev.yaml` はホスト側で起動し、Web UI・認証・メールの確認に使う。両方を同時に使う場合、API サーバーのポート 8080 が重ならないようにする

## GHCR の掃除

`scripts/ghcr-cleanup.sh` を管理者が手元で実行する。`read:packages` と `delete:packages` のスコープのある classic の個人用アクセストークンが要るため（版の一覧を読むのに `read:packages`、消すのに `delete:packages`）、VPS には置かない（VPS のトークンは読み取り専用）。GitHub Packages は fine-grained の個人用アクセストークンに対応していないため、classic を使う（GitHub Docs「About permissions for GitHub Packages」）。

- 消さないもの（仕様書 セクション10）: VPS のデプロイ履歴で結果が `success` の直近5件のダイジェストと、そのうち最新のもの（いま動いているもの）より後に作られた版
- デプロイ履歴は VPS から取ってきて、ファイルで渡す。履歴に成功したデプロイが1件もない場合や、いま動いているダイジェストが GHCR に見つからない場合は、何も消さずに止まる
- タグの無い版は消さない。CI が push するイメージは OCI のイメージインデックスで、amd64 のイメージのマニフェストと、ビルドの出どころの記録（provenance。BuildKit が付ける attestation のマニフェスト）を子に持つ。GHCR ではこの子のマニフェストがタグの無い版として見えるため、タグの無い版は CI のビルドのたびに増えていく。今はこれを溜まるままにする（1件あたりは小さい）
  - 将来タグの無い版も消す場合は、残すイメージ（上記の消さないもの）のインデックスが参照している子のマニフェストを消さないように判定する必要がある。子を消すと、残したはずのイメージが取得できなくなる。フェーズ1.5の artifact attestation の署名もタグの無い版として置かれるので、あわせて見直す
- 既定は消す対象を表示するだけ（dry-run）。`--apply` を付けたときだけ消す

## ホストの OS の設定

- `unattended-upgrades` はセキュリティ更新だけを自動で入れる。Debian の既定の設定（`50unattended-upgrades`）はポイントリリースの更新も対象にしていて、apt の設定のリストは複数のファイルで足し合わされるため、別のファイルで `#clear Unattended-Upgrade::Origins-Pattern;` によって既定のリストを消してから、セキュリティのアーカイブ（`codename=<コードネーム>-security,label=Debian-Security`）だけを指定する
- 例外として、Docker 公式のリポジトリ（Docker Engine、containerd 等）からの更新は、セキュリティ以外も含めて自動で入れる（ADR-0009）。パターンは `origin=Docker,archive=<コードネーム>`。Docker のリポジトリの Release ファイルには `Codename` の項目がなく（`Origin: Docker`、`Label: Docker CE`、`Suite: <コードネーム>` だけ）、`codename=` では一致しないため、`Suite` に対して照合する `archive=` を使う。一致しなくてもエラーにはならず更新が入らないだけなので、VPS を構築したら次の2つで確かめる
  - `apt-cache policy` で、Docker のリポジトリの行が `o=Docker,a=<コードネーム>,...` になっている（`n=` が無い）こと
  - `unattended-upgrade --dry-run --debug` の出力で、Docker のリポジトリが許可された配布元（`Allowed origins`）に含まれ、Docker のパッケージが更新の候補として扱われること
- ホストのタイムゾーンは、インベントリの `ota_timezone`（例では `Asia/Tokyo`）に設定する。下記の時刻はすべてこのタイムゾーンでの時刻（VPS の既定の UTC のままだと、深夜にならないため）
- 自動更新は深夜にまとめる（ADR-0009）。systemd のタイマーの時刻を drop-in で上書きし、ランダムな遅延をなくす
  - `apt-daily.timer`（パッケージの一覧の更新とダウンロード）: 03:00
  - `apt-daily-upgrade.timer`（`unattended-upgrades` による適用）: 03:30
  - どちらも `Persistent=true`（Debian の既定）のため、その時刻にホストが止まっていた場合は、次の起動時に実行される
- 再起動が必要な更新のあとは 04:00 に自動で再起動する。再起動の実施の通知と、再起動待ちが続いたときのアラート（仕様書 セクション10）は、下記「ホストからのメール通知」の仕組みで送る
  - 03:30 に始まった適用が 04:00 を過ぎた場合に、再起動がその日のうちに行われるか、翌日に回るかは確かめていない。普段の適用は数分で終わるため実害は小さいが、VPS を構築したら、再起動を伴う更新が入った日に、`unattended-upgrades` のログ（`/var/log/unattended-upgrades/`）と `journalctl --list-boots` で、適用と再起動の時刻を一度確かめる
- Docker のデーモンの `live-restore` を有効にする（`/etc/docker/daemon.json`）。Docker Engine の自動更新でデーモンが再起動する間も、コンテナを動かし続ける。版を飛ばす更新などで効かない場合があり、containerd の更新でも効くかは確かめていない（ADR-0009）
- ファイアウォール（ufw）は 22、80、443/tcp だけを受け付ける。Docker が公開するポートは ufw を通らないため、Compose では Caddy の 80、443（HTTP/3 用の 443/udp を含む）以外のポートをホストに公開しない

## Ansible の inventory

- リポジトリには例（`infra/ansible/inventory/hosts.example.yml`）だけを置く。実際の VPS の IP アドレスやユーザー名は、それを複製したローカル用の `infra/ansible/inventory/hosts.yml` に書く。ローカル用は `.gitignore` の対象にし、コミットしない
- `infra/ansible/ansible.cfg` はローカル用の `inventory/hosts.yml` を読む

## SQLite の設定

APIサーバーは接続を開くたびに次を設定する。

- `PRAGMA journal_mode=WAL`: 読み取りと書き込みが互いを待たないようにする（配布ページの表示中にアップロードやログ記録が走っても止まらない）
- `PRAGMA busy_timeout=5000`: 書き込みが重なったときに、すぐエラーにせず最大5秒待つ
- `PRAGMA synchronous=NORMAL`: WAL と組み合わせて、性能と耐久性の釣り合いを取る（電源断で直前のトランザクションが失われうるが、DB は壊れない）
- `PRAGMA foreign_keys=ON`

運用上の注意:

- 書き込みは1つの接続に集約し、読み取りは複数の接続で行う。SQLite は同時に1つしか書き込めないため、アプリ側で順番に並べた方が待ちの予測が立つ
- WAL を使うと、DB ファイルの隣に `-wal` と `-shm` ファイルができる。3つとも同じボリュームに置き、ネットワークファイルシステムには置かない
- DB のファイルは `data/db/ota-box.sqlite3`（コンテナの中では `$DATA_DIR/db/ota-box.sqlite3`。上記「Compose の構成」）に置く。旧ファイル名 `ota-box.sqlite` の DB だけがある場合は、起動時（管理コマンドを含む）に `-wal` / `-shm` と一緒にこの名前へ移す
- バックアップは `sqlite3` のオンラインバックアップ（`.backup`）で取る（仕様書 セクション10）。WAL のまま取得しても整合性は保たれる。DB ファイルだけを `cp` すると、WAL に残った変更が欠けるため使わない

## バックアップ（ステップ7）

- 実行するもの: `infra/backup/ota-box-backup.sh` を Ansible が `/usr/local/sbin/ota-box-backup` に置き、systemd timer（`ota-box-backup.timer`、毎日 04:30、`Persistent=true`）で実行する。自動再起動（04:00）の後に置き、再起動で飛んだ日は起動後に実行される
- 対象は仕様書 セクション10のとおり DB とビルド保存ディレクトリ。手順は次のとおり
  1. `flock` で同時実行を防ぐ
  2. SQLite のオンラインバックアップ（`sqlite3 .backup`、API サーバーと同じ uid 10001 で実行）で `backups/snapshot/db/ota-box.sqlite3` にスナップショットを取る。DB がまだ無ければ失敗として扱う（空のバックアップで成功にしない）
  3. restic でスナップショットと `data/builds/`（一時ディレクトリ `.tmp` を除く）を VPS 外の S3 互換オブジェクトストレージへ送る。タグは `ota-box`
  4. `restic forget --keep-daily 14 --keep-weekly 4 --keep-monthly 6 --prune` で世代を整理する（GFS）
  5. 成功したら死活監視の完了通知 URL（下記）へ GET し、失敗したら管理者へメールを送って非ゼロで終わる
- 設定と秘密はホストの `.env`（root、0600）に置き、スクリプトが `KEY=VALUE` として読む（シェルとして読み込まない）。必要な値は `.env.example` の [host] にある `RESTIC_REPOSITORY`、`RESTIC_PASSWORD`、S3 の認証情報（`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`、必要なら `AWS_DEFAULT_REGION`）。restic のリポジトリの初期化（`restic init`）は、契約した保存先に対して管理者が一度だけ手動で行う。Ansible は `restic` パッケージの導入と、設定が欠けている場合の警告までを行う
- 復旧手順は仕様書 セクション10のとおり。具体的な復元手順は次のとおり。リストアの実地確認は四半期に1回、この手順で行う（実環境が必要なため、ステップ7の PR では未実施とし、実装計画のステップ8の確認項目に移した）
  1. ホストの `.env` から restic の設定（`RESTIC_REPOSITORY`、`RESTIC_PASSWORD`、S3 の認証情報）を環境変数に読み込む。`.env` をシェルとして読み込まない（値に `$`、空白、バッククォートが含まれると展開されたりエラーになったりする）。必要なキーだけを、バックアップのスクリプトと同じ `sed` の方法で取り出す。秘密がシェルの環境に残るため、作業後はシェルを閉じる

     ```sh
     for key in RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION; do
       export "$key=$(sed -n "s/^$key=//p" /srv/ota-box/.env | tail -n 1)"
     done
     ```
  2. `restic snapshots --tag ota-box` で戻すスナップショットを選ぶ
  3. APIサーバーを止める（`docker compose stop api`。稼働中に DB ファイルを差し替えると壊れるため）。Caddy は止めなくてよい
  4. 一時ディレクトリへ復元する: `restic restore <スナップショットID> --tag ota-box --target /srv/ota-box/restore-tmp`。スナップショット内のパスは元の絶対パスで再現されるため、DB スナップショットは `restore-tmp/srv/ota-box/backups/snapshot/db/ota-box.sqlite3`、ビルドファイルは `restore-tmp/srv/ota-box/data/builds/` の下に出てくる
  5. DB を置く: 既存の `data/db/ota-box.sqlite3` と `-wal` / `-shm` を退避（または削除）してから、復元した DB を `data/db/ota-box.sqlite3` に置く。スナップショットはオンラインバックアップで取った単体ファイルなので、対応する `-wal` / `-shm` は無い。古い `-wal` / `-shm` を残すと、復元した DB と組み合わさって壊れるため、必ず消す。所有者を APIサーバーの uid 10001 にする（`chown 10001:10001 data/db/ota-box.sqlite3`）
  6. ビルドファイルを戻す: `restore-tmp/srv/ota-box/data/builds/` の中身を `data/builds/` へ同期し（`rsync -a --delete` 等）、所有者を 10001 にする（`chown -R 10001:10001 data/builds`）
  7. 置いた DB を `sqlite3 data/db/ota-box.sqlite3 'PRAGMA integrity_check;'` で確かめてから、APIサーバーを起動し（`docker compose up -d`）、`/healthz` と配布ページの表示を確認する
  - 四半期ごとの復元テストでは、手順3・5・6の本番への配置は行わず、手順4の一時ディレクトリへの復元と、手順7の `integrity_check`（復元した DB に対して）までを行い、ビルドファイルが復元できていることも確かめる

## ホストからのメール通知（ステップ7）

- ホスト側の通知（バックアップ失敗、ディスク・証明書チェック、再起動、デプロイ失敗）は `msmtp` で SMTP リレーへ送る。設定は Ansible がインベントリの値（`ota_alert_email`、`ota_smtp_host`、`ota_smtp_port`、`ota_smtp_from`、`ota_smtp_user`）と、ホストの `.env` の `SMTP_PASSWORD` から `/etc/msmtprc`（root、0600）を生成する。パスワードをインベントリやリポジトリに書かないため、生成は Ansible が `.env` を読んで行い、値が欠けていれば通知は無効として警告する。秘密を扱う Ansible のタスク（`.env` の読み取り、パスワードの抽出、`/etc/msmtprc` の生成）には `no_log: true` を付け、`-v` や `--diff` の出力に `.env` の中身やパスワードが出ないようにする
- 送信の共通部品は `infra/monitoring/ota-box-notify.sh`（`/usr/local/sbin/ota-box-notify`）。件名と本文を受け取り、`ota_alert_email` 宛に送る。件名は日本語のため RFC 2047 の encoded-word（`=?UTF-8?B?...?=`）でエンコードし、`MIME-Version: 1.0` と `Content-Transfer-Encoding: 8bit` を付ける。未設定の場合は何もせず成功を返し、呼び出し元の処理を止めない
- 自動再起動の実施通知: 起動時に `/var/run/reboot-required` が無く、前回起動時刻が変わっていたら「再起動した」ことを通知する（`ota-box-reboot-check` を起動時と日次に実行し、状態を `state/reboot-check.state` に残す）。再起動待ち（`/var/run/reboot-required` がある状態）が3日以上続いたらアラートを送る

## MVP の最小限の監視（ステップ7での具体化）

- 外部からの死活チェック: 外部サービスが `GET /healthz` を定期確認する。サービス側の設定は実環境の作業とし、リポジトリには置かない（渡すのは到達可否だけ）
- バックアップの死活監視: バックアップ成功時に、ホストの `.env` の `BACKUP_PING_URL`（外部監視サービスの完了通知 URL）へ GET する。未設定なら送らない。一定時間来なければ外部サービスが通知する
- ディスク・TLS 証明書チェック: `infra/monitoring/ota-box-check.sh`（`/usr/local/sbin/ota-box-check`）を systemd timer で日次（05:00）に実行する
  - ビルド保存ディレクトリのあるファイルシステムの使用率が80%を超えたら通知する
  - `openssl s_client` で自ドメイン（インベントリの `ota_domain` を Ansible が `/srv/ota-box/monitoring.env` に書く）に接続し、証明書の発行日と有効期限から残りの割合が全体の4分の1未満なら通知する。証明書が読めない場合も通知する。残り日数ではなく割合で判定するのは、証明書の有効期間が短くなっていく流れ（90日から45日へ）に追従するためである。日数で固定すると、有効期間が短くなったときに判定の意味が変わってしまう

## 構造化ログ（ステップ7）

- API サーバーのログは JSON 形式で1行ずつ標準エラーへ出す。各行に日時（`timestamp`、ISO 8601 UTC）、レベル（`level`）、ロガー名（`logger`）、メッセージ（`message`）と、付随するメタデータを含める
- リクエスト単位の記録（`message: "request"`）には、リクエスト ID（`request_id`、UUID）、メソッド（`method`）、パス（`path`、クエリは含めない）、ステータスコード（`status`）、処理時間（`duration_ms`）、レスポンスサイズ（`response_bytes`、本文のバイト数。Caddy が送出するファイル本体は含めない）を含める。応答には `X-Request-ID` ヘッダーで同じ ID を返す
- リクエスト ID は、リクエスト単位の記録だけでなく、そのリクエストの処理中に出るログ（ハンドラー内のログ、アップロードやメール送信などのサービス側のログ）にも同じ値で付く。ミドルウェアが ID を `context.logger` のメタデータとタスクローカルに束縛し、ログハンドラーのメタデータプロバイダがタスクローカルから `request_id` を補うためである。リクエストの外で動く定期ジョブ等のログには付かない。Hummingbird が `context.logger` に付ける自前の ID（`hb.request.id`）は、出力時に `request_id` へ寄せる
- パスに含まれるトークン（配布ページ、ダウンロード、アクティベーション等のワンタイムトークン）は、APIサーバーのログでも Caddy のアクセスログでも `***` に置き換える。APIサーバーはクエリ文字列を記録せず、Caddy はトークンを含むパスのクエリ文字列を落とし、`Cookie` / `Authorization` / `Referer` ヘッダーを記録しない（Caddyfile の `format filter`）。パスワード、TOTP コードとシークレット、リカバリーコード、API トークンはログに出力しない

