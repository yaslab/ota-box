# swift format の設定ファイル

- 確認日: 2026-12-07
- 関連: ADR-0012、`docs/design/infrastructure.md`「Swift のコードの整形」、`server/.swift-format`、PR #108

## 要点

- `swift format` は、整形する各ファイルのディレクトリから上に向かって `.swift-format` を探し、最初に見つけたものを使う
- 設定ファイルに書かなかった整形の項目（`indentation`、`lineLength` など）には既定値が使われる
- ただし `rules` は違う。`rules` を書くと、そこに書いていないルールは既定値で補われず、**すべて無効になる**。一部のルールだけを変えたいときも、既定の一覧をすべて書く必要がある
- 既定値は `swift format dump-configuration` で出力できる

## 詳細

Swift 6.3.3（macOS、arm64）に含まれる `swift format` で確かめた。

次の内容のファイルを、`rules` の書き方だけを変えた3つの設定で lint した。

```swift
import B
import A
let created_at = 1; let x = 2
```

| 設定 | 出た警告 |
|---|---|
| `dump-configuration` の出力（既定値） | `OrderedImports`、`DoNotUseSemicolons`、`AlwaysUseLowerCamelCase` |
| `rules` を書かない | `OrderedImports`、`DoNotUseSemicolons`、`AlwaysUseLowerCamelCase` |
| `rules` に `"AlwaysUseLowerCamelCase" : false` だけを書く | なし |

最後の設定では、既定で有効な `OrderedImports` と `DoNotUseSemicolons` も効かなくなった。

## このリポジトリでの影響

- `server/.swift-format` の `rules` には、`dump-configuration` が出力する既定の一覧をすべて書き、`AlwaysUseLowerCamelCase` だけを false にしている
- Swift を上げて既定のルールが増えた場合、増えたルールは `rules` に書くまで無効のままになる。Swift を上げるときは `dump-configuration` の `rules` と見比べる
- 設定ファイルは `server/` に置いているため、`server/` の外にある Swift ファイルには使われない（今は `server/` の外に Swift のコードはない）

## 出典

- swift-format「Configuration」 https://github.com/swiftlang/swift-format/blob/main/Documentation/Configuration.md （設定項目と、設定ファイルの探し方）
- `rules` の挙動は上の手元の確認による。ドキュメントでの記載と実装は未確認
