# インフラ・運用設計

仕様書（`docs/spec.md` セクション4、10）の要件を実現するための詳細を書く。現時点では、バージョンの固定と更新、ホストの構成とデプロイ、OpenAPI 定義の検査、大きなファイルの受け取りと送出、SQLite の設定、MVP の最小限の監視だけを書いている。

## バージョンの固定と更新

実行環境と言語・ライブラリの選択は ADR-0008 で決めた（x86_64、Debian 13、Swift 6.4、Hummingbird の最新のメジャーバージョン、sqlite-nio）。具体的なバージョンはドキュメントに書かず、次の場所で固定する。ドキュメントに書くと、更新のたびに実際とずれるため。

- Swift: `Package.swift` の `swift-tools-version` と、ビルドに使うコンテナイメージのタグ
- Swift のパッケージ（Hummingbird、sqlite-nio など）: `Package.swift` でメジャーバージョンを指定し、`Package.resolved` をリポジトリに含めて正確なバージョンを固定する
- CI で使う Redocly CLI（OpenAPI 定義の検査）: `tools/openapi-lint/package.json` で正確なバージョンを指定し、`package-lock.json` をリポジトリに含めて依存まで固定する
- コンテナのベースイメージ: 段階ごとに扱いが違う（ADR-0008 の追記）
  - ビルド段階: Swift の公式イメージの Debian 13 版を使い、Dockerfile でタグとダイジェストを指定して固定する。更新は Dependabot の PR で取り込む
  - 実行段階: 素の Debian 13（trixie-slim）を固定せず、ビルドのたびに `apt-get upgrade` でセキュリティ更新を取り込む。標準ライブラリは `--static-swift-stdlib` で静的に組み込むため、実行段階に Swift のランタイムは置かない。「何が動いているか」は、できあがったイメージのダイジェストで追跡する（ADR-0004）
- ホストの OS: Ansible の初期設定で Debian 13 であることを確かめ、違えば止める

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
| `compose/.env` | root、0644 | 動かす APIサーバーのイメージのダイジェスト（`OTA_IMAGE_DIGEST=sha256:...`）だけを書く。デプロイスクリプトだけが書き換える |
| `caddy/config/Caddyfile` | root、0644 | `infra/caddy/Caddyfile`。Ansible が置く |
| `caddy/caddy.env` | root、0644 | Caddy のコンテナに渡す値（`OTA_DOMAIN`）。Ansible がインベントリの `ota_domain` から作る |
| `data/db/`、`data/builds/` | uid 10001 | SQLite のファイルとビルドの実ファイル。APIサーバーのコンテナの実行ユーザーが所有する |
| `state/` | root、0700 | デプロイ履歴（`deploy-history.tsv`）とロックファイル |
| `backups/pre-deploy/` | uid 10001、0700 | デプロイ前の SQLite のバックアップ（直近5世代） |

- ダイジェストを `compose/.env` に書くのは、Compose がプロジェクトのディレクトリにある `.env` を自動で読むため。ホスト上で `docker compose exec api ...`（管理コマンド等。仕様書 セクション4の9）を実行するときに、ダイジェストを指定し直さずに済む
- Caddy のドメインは、Compose の変数展開ではなくコンテナの環境変数（`env_file`）で渡す。これで Compose の変数展開に使う値がダイジェストだけになり、`compose/.env` をデプロイスクリプトだけが持てる。APIサーバーのタイムゾーン（`TZ`）も同じ方式で、`app-tz.env` として `env_file` で渡す。設定する場所はインベントリの `ota_timezone` の1か所だけにする（ホストのタイムゾーンと同じ値。コンテナはホストのタイムゾーンを引き継がないため、日次ジョブの 03:00 をホスト側の時刻に合わせるには明示的に渡す必要がある）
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
  - Caddy のアクセスログも、ファイルではなく標準エラー（Caddy の既定の出力）に JSON で出す
  - Docker のログは、コンテナごとに `max-size: 10m`、`max-file: 3`（30MB）で回す。アクセスログには配布用のトークン入りの URL が含まれるため、量で上限をかけて、古いものが長く残らないようにする（仕様書 セクション10「保持は短め」）。期間での保持（30日）は、フェーズ1.5で VictoriaLogs の設定で行う。MVP の間は量でしか上限をかけないため、アクセスが少ないと古いアクセスログが長く残る（「保持は短め」は量でしか守れない）。ログは `/var/lib/docker/containers/` の下に root だけが読める形で置かれる
- Caddy のイメージはダイジェストで固定し、Dependabot で更新する（仕様書 セクション4の7）

## デプロイスクリプト

仕様書 セクション4「デプロイフロー」の5を実装するシェルスクリプト。リポジトリでは `infra/deploy/ota-box-deploy.sh` に置き、Ansible が VPS の `/usr/local/sbin/ota-box-deploy` に配置する。MVP では手元から `infra/ansible/playbooks/deploy.yml` で呼び出す。

- 呼び出し方: `ota-box-deploy sha256:<64桁の16進数> [--rollback]`。これ以外の引数は受け付けない。イメージ名（`ghcr.io/yaslab/ota-box-api`）はスクリプトに固定する
- 処理の順序
  1. `flock` で `state/deploy.lock` を取る。取れなければ失敗する
  2. ロールバックの指定があれば、入れ替え先がロールバックで戻せる範囲（下記）にあるかを確かめる
  3. イメージを取得する。ホストの `.env` に `GHCR_USERNAME` と `GHCR_TOKEN`（classic の個人用アクセストークンで、スコープは `read:packages` だけ。GitHub Packages は fine-grained の個人用アクセストークンに対応していない）があれば、GHCR にログインしてから取得し、取得が終わったらログアウトする（`docker login` は認証情報を `/root/.docker/config.json` にも保存するため、トークンを `.env` 以外に残さない）。両方とも空なら、ログインせずに取得する（パッケージが public の間はログインなしで取得できる。公開範囲は未決で、private にする場合は必須になる）。片方だけ設定されている場合は失敗する。`.env` はシェルとして読み込まず、`KEY=VALUE` の行として読む
  4. ロールバックの指定がなければ、入れ替え先のビルド日時を、いま動いているイメージのビルド日時と比べ、古ければ拒否する。ビルド日時はイメージのラベル `org.opencontainers.image.created`（CI が付ける。UTC の ISO 8601）から読む。ラベルが無いイメージは拒否する
  5. SQLite のオンラインバックアップ（`.backup`）を `backups/pre-deploy/` に取り、直近5世代を残す。DB がまだ無ければ飛ばす。`sqlite3` は APIサーバーのコンテナと同じ uid 10001 で実行する（root で実行すると、`-wal` や `-shm` ファイルが root の所有で作られ、APIサーバーが DB を開けなくなることがあるため）
  6. `compose/.env` のダイジェストを書き換え、`docker compose up -d` で入れ替える
  7. Caddy のコンテナから `http://api:8080/healthz` を確かめる（APIサーバーのポートはホストに公開していないため、Caddy のイメージに入っている `wget` を使う）。60秒以内に通らなければ、直前のダイジェストに書き戻して入れ替え直し、失敗を返す。Caddy が動いていないと、APIサーバーに問題がなくてもこの確認は通らないため、失敗したときは Caddy が動いていたかどうかと、各コンテナの状態（`docker compose ps -a`）も出力する
  8. 結果をデプロイ履歴に追記する。成功したら、ロールバックで戻せる範囲にない古い APIサーバーのイメージを VPS から消す
- デプロイ履歴（`state/deploy-history.tsv`）: 1回の実行につき1行。タブ区切りで「日時（UTC）、種別（`deploy` / `rollback`）、旧ダイジェスト（無ければ `-`）、新ダイジェスト、結果」。結果は `success`、`failed`（入れ替えたが切り戻した、または切り戻せなかった）、`refused`（入れ替える前に拒否した）のどれか
- ロールバックで戻せる範囲: デプロイ履歴で結果が `success` の行の新ダイジェストのうち、直近5件
- 同じダイジェストがすでに動いている場合は、何もせずに成功を返す（履歴にも書かない）
- 最初のデプロイ: 今の GHCR にある、この仕組みより前にビルドしたイメージには、ビルド日時のラベルが無いため、デプロイスクリプトに拒否される。最初に VPS に入れられるのは、ラベルを付ける CI（ステップ1）が main に入った後にビルドされたイメージになる。手順は次のとおり
  1. 手元のローカル用 inventory（下記「Ansible の inventory」）に VPS を書く
  2. `infra/ansible/playbooks/setup.yml` を実行する
  3. VPS に `.env` と `app.env` を置く（`.env.example` を元にする。root、0600）
  4. CI のジョブのサマリーからダイジェストを取り、`infra/ansible/playbooks/deploy.yml` を実行する。最初のデプロイで Caddy も起動する
- 後のステップで足すもの
  - スキーマの互換性の確認（仕様書 セクション4の8）: 互換下限をマイグレーションの管理テーブル（`schema_migrations.min_compatible_version`）に記録するところまではステップ2で実装済み。イメージへのスキーマバージョンのラベル付けと、デプロイスクリプトがそのラベルと管理テーブルの互換下限を比べる確認はステップ7で足す。それまでは確認しない
  - デプロイの失敗の管理者への通知: メール送信を設定するステップ7で足す。それまでは Ansible の実行結果で気づく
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
- 再起動が必要な更新のあとは 04:00 に自動で再起動する。再起動の実施の通知と、再起動待ちが続いたときのアラート（仕様書 セクション10）は、メール送信を設定するステップ7で足す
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
- DB のファイルは `data/db/ota-box.sqlite3`（コンテナの中では `$DATA_DIR/db/ota-box.sqlite3`。上記「Compose の構成」）に置く
- バックアップは `sqlite3` のオンラインバックアップ（`.backup`）で取る（仕様書 セクション10）。WAL のまま取得しても整合性は保たれる。DB ファイルだけを `cp` すると、WAL に残った変更が欠けるため使わない

## MVP の最小限の監視

監視・ログ基盤（フェーズ1.5）を入れるまでの間、次だけを動かす（仕様書 セクション11）。

- 外部からの死活チェック: 外部の監視サービスから `GET /healthz` を定期的に確認し、応答しなければ管理者へ通知する
- ディスク使用率と TLS 証明書の簡易チェック: systemd timer で日次にシェルスクリプトを実行し、次のどちらかに当てはまれば管理者へメールを送る。メールはホストからメール送信サービス（SMTPリレー）経由で送る（`msmtp` 等の軽量な送信プログラムを Ansible で入れる）
  - ビルド保存ディレクトリのあるファイルシステムの使用率が80%を超えている
  - 公開しているドメインの TLS 証明書の残りの有効期間が、証明書の有効期間全体の4分の1を切っている（外部から接続したときと同じ証明書を確かめるため、`openssl s_client` 等で自ドメインに TLS 接続して発行日と有効期限を読む）。Caddy は有効期間の残りが3分の1になると更新を始めるので、4分の1を切っているのは更新が失敗し続けている状態。日数ではなく割合で判定するのは、証明書の有効期間が短くなっていく流れ（90日から45日等）に追従するため
- バックアップの死活監視: バックアップのジョブが完了したら、外部の監視サービスへ完了を知らせる。一定時間知らせが来なければ、そのサービスから通知が来るようにする（仕様書 セクション10）
