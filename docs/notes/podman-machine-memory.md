# podman machine のメモリサイズと Swift のビルド

- 確認日: 2026-12-08
- 関連: `.devcontainer/`、`compose.dev.yaml`、`scripts/web-ui-smoke-test.sh`、`docs/design/infrastructure.md`「Dev Container（開発環境）」

## 要点

- macOS や Windows で Podman を使うと、コンテナは `podman machine` が作る Linux の仮想マシンの中で動く。コンテナが使えるメモリは、この仮想マシンのメモリサイズまでになる
- `podman machine init` で作った仮想マシンのメモリは、既定で 2GB だった
- 2GB のままでは、このリポジトリの Swift のビルドが途中で止まり、ビルドできなかった
- このリポジトリでは、podman machine のメモリを 8GB にして使う

## 詳細

### 起きたこと

既定の 2GB の podman machine の上で Swift のビルドをすると、ビルドが途中で止まって完了しなかった。メモリを 8GB にすると、ビルドできた。

止まった原因は、メモリが足りずにコンパイラ（`swift-frontend`）のプロセスが強制終了されたためと考えられる（**未確認**。仮想マシンの中のカーネルのログは確かめていない）。

### メモリサイズの変え方

メモリの単位は MiB。8GB は `8192` と指定する。

作り直さずに変える場合（仮想マシンを止めてから変える）:

```bash
podman machine stop
podman machine set --memory 8192
podman machine start
```

新しく作る場合:

```bash
podman machine init --memory 8192
```

今の値は `podman machine inspect` の `Resources.Memory` で確かめられる。

## このリポジトリでの影響

- 次のものは、どれも podman machine の中で Swift をビルドするので、メモリが 2GB だとビルドできない
  - Dev Container の中での `swift build` / `swift test`
  - `compose.dev.yaml` の `--build`（`server/Dockerfile` のビルド段階）
  - Web UI のスモークテストに使うイメージのビルド
- Docker Desktop など他のコンテナ実行環境でも、割り当てたメモリが少なければ同じことが起きると考えられる（**未確認**）
- 並列にコンパイルするジョブの数を減らせば（`swift build -j` など）少ないメモリでも通る可能性があるが、試していない（**未確認**）。このリポジトリではメモリを増やすほうを採る

## 出典

- このリポジトリでの開発中の経験（2026-12-08。既定の 2GB ではビルドが止まり、8GB ではビルドできた）
- [podman-machine-init](https://docs.podman.io/en/latest/markdown/podman-machine-init.1.html)、[podman-machine-set](https://docs.podman.io/en/latest/markdown/podman-machine-set.1.html)（Podman の公式ドキュメント。確認日には Dev Container のファイアウォールで docs.podman.io に接続できず、既定値と `--memory` の説明は公式のドキュメントで確かめていない。**未確認**）
