# Argon2 のリファレンス実装（同梱している C のソース）

- 確認日: 2026-12-06
- 関連: `docs/design/security.md`「パスワード」、`server/Sources/CArgon2/`、`server/Package.swift`、PR #15

## 要点

- `server/Sources/CArgon2/` は、Argon2 の公式リファレンス実装（P-H-C/phc-winner-argon2）の `20190702` リリースを取り込んだもの。公式のソースからの変更は include のパスだけ
- `20190702` は最新のリリースで、実装している Argon2 のバージョン1.3（ハッシュ文字列の `v=19`）は、RFC 9106（2021年）で標準化されたものと同じ。リリースが古いのはアルゴリズムが変わっていないため
- 確認日の時点で、このリファレンス実装の脆弱性（CVE）は見つからなかった（Web 検索の範囲。NVD を直接は引いていない。未確認）
- ライセンスは CC0 1.0 と Apache License 2.0 の選択制。MIT ライセンスのこのリポジトリに同梱して問題ない
- C のソースを直接取り込んでいるため、Dependabot などによる更新の通知は来ない。更新は手で追う必要がある

## 詳細

### 取り込んだ内容

- 出典: `https://github.com/P-H-C/phc-winner-argon2` のタグ `20190702`
- ファイル: `src/argon2.c`、`src/core.c`、`src/core.h`、`src/encoding.c`、`src/encoding.h`、`src/ref.c`、`src/thread.c`、`src/thread.h`、`src/blake2/` の4ファイル、`include/argon2.h`、`LICENSE`（`LICENSE.txt` として置く）
- 公式のソースとファイルごとに比較し、次の2ファイルの include のパスだけが違うことを確認した（2026-12-06）。`blake2/` の下にあるファイルを同じディレクトリに並べたため
  - `core.c`: `#include "blake2/blake2.h"` → `#include "blake2.h"`、`#include "blake2/blake2-impl.h"` → `#include "blake2-impl.h"`
  - `ref.c`: `blake2/blamka-round-ref.h`、`blake2/blake2-impl.h`、`blake2/blake2.h` の3つを同様に変更
- それ以外のファイルと `LICENSE` は公式のものと完全に一致する
- 公式にある CPU 依存の高速化版（`opt.c`）は取り込んでいない。移植性重視の `ref.c` だけをコンパイルする

### アルゴリズムのバージョン

- Argon2 は、PHC（Password Hashing Competition）の優勝後にバージョン1.3（0x13）で一度修正され、作者はこれで既知の攻撃手法の1つに対処したとしている
- RFC 9106（2021年）は、このバージョン1.3を標準として定めている
- 2019年のリリース以降、アルゴリズム自体は変わっていない

### 脆弱性の確認

- Web 検索（2026-12-06）では、このリファレンス実装の CVE は見つからなかった。見つかったのは、仕様書と実装の細かな食い違いを指摘した報告で、脆弱性として扱われたものではなかった
- NVD や GitHub Security Advisories を直接は引いていない（未確認）

### ライセンス

- `LICENSE` とソースの各ファイルに、CC0 1.0 と Apache License 2.0 のどちらかを選んで使えると書かれている
- CC0 を選べば条件はない。Apache 2.0 を選ぶ場合は、ライセンス文の同梱と、変更したファイルに変更した旨を示すことが条件になる
- このリポジトリでは、ライセンス文を `server/Sources/CArgon2/LICENSE.txt` として同梱している。include のパスを変えた `core.c` と `ref.c` の変更点は、このノートの「取り込んだ内容」に記録している

## このリポジトリでの影響

- 外から入る値はパスワードの文字列だけ。もう一方の入力であるハッシュ文字列は自分の DB の値で、パラメータ（メモリ19MiB、2回、並列度1）はコードに固定されている。並列度が1なのでスレッド処理（`thread.c`）は使われない
- 更新の通知が来ないため、次のときに確認し直す。確認したら、このノートの確認日を更新する
  - 年に1回（目安）
  - Argon2 や phc-winner-argon2 についてセキュリティ情報が出たとき
  - パラメータを上げる、または取り込むファイルを変えるとき
- 差し替えるときは、公式のタグから同じファイルを取り直し、include のパスを同じように直す。変更点はこのノートの「取り込んだ内容」を更新して記録する

## 出典

- [P-H-C/phc-winner-argon2（GitHub）](https://github.com/P-H-C/phc-winner-argon2)
- [RFC 9106: Argon2 Memory-Hard Function for Password Hashing and Proof-of-Work Applications](https://www.rfc-editor.org/rfc/rfc9106)
- [Argon2（Wikipedia）](https://en.wikipedia.org/wiki/Argon2)
- [MSYS2 の mingw-w64-argon2（`20190702` を現行版として配布）](https://packages.msys2.org/base/mingw-w64-argon2)
