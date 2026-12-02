# Vamos

macOS 向けの自作 Web ブラウザ。エンジンは OS 標準の WebKit（WKWebView）、UI は AppKit、外部ライブラリなし。
要件と設計は [docs/Vamos 要件定義書.md](docs/Vamos%20要件定義書.md) にある。迷ったら要件定義書の 2 章（設計方針）に従う。

## 必要なもの

- macOS 26 以上、Xcode 26
- 署名：Apple Development（チーム RETICLAB）

## ビルドと実行

```sh
open Vamos.xcodeproj          # Xcode で ⌘R
# またはコマンドラインで
xcodebuild -project Vamos.xcodeproj -scheme Vamos -destination 'platform=macOS' build
xcodebuild -project Vamos.xcodeproj -scheme Vamos -destination 'platform=macOS' test -only-testing:VamosTests
```

## 構成

要件定義書 6.1 の 4 層に合わせる。依存は上から下への一方向。

| フォルダ | 層 | 中身 |
| --- | --- | --- |
| `Vamos/App/` | — | 起動（`AppDelegate`）と、ショートカットを定義する唯一の場所であるメインメニュー（`MainMenu`） |
| `Vamos/UI/` | UI | `MainWindowController`、`WebContainerView` など。状態は持たない |
| `Vamos/State/` | 状態 | `Browser`（唯一の状態）と、保存される値 `BrowserState` |
| `Vamos/Web/` | — | WebKit まわり（`VamosWebView`） |
| `Vamos/Services/` | サービス | `TabRuntime`、`StateStore`、`HistoryStore`、`DownloadManager`、`ArcImport` など |
| `VamosTests/` | — | 単体テスト（Swift Testing、UI を介さない） |
| `VamosUITests/` | — | キー入力の回帰を防ぐ UI テスト |
| `Config/` | — | entitlements（サンドボックスの権限は N-09 の 8 つだけ） |

- Xcode のプロジェクトはフォルダ同期方式。`Vamos/` などにファイルを置けば、プロジェクトを編集しなくてもビルドに入る。
- Info.plist はビルド設定（`INFOPLIST_KEY_*`）から作る。
- メニューの項目は、受け取る相手のいない動作は自動で無効になる。機能を実装したら、レスポンダチェーン上に同名の `@objc` メソッドを置く。

## 状況

v0.1（F-01〜F-09）の大半と、v0.2 の一部ができている。課題の一覧は [docs/ISSUES.md](docs/ISSUES.md)。

- できている：状態の保存と復元（13 章）、ページ表示の基本（F-01）、サイドバー（F-02）、Space とプロファイル（F-03）、コマンドバー（F-04：候補・サイト内検索・検索候補・履歴・インライン補完）、Arc からの取り込み（F-06）、パスワードの自動入力（F-08）、Chrome で開く（F-09）、自動アーカイブと ⌘⇧T（F-12）、履歴（F-13）、ダウンロード（F-16）、ページ内検索（F-17）、設定ウィンドウ
- 見た目：Arc に合わせたテーマ（Space の色のグラデーションと粒子）、サイドバー最上段の操作ボタン、URL バーの 2 方式（隠す／常に表示、⌘⇧S）、細いスクロールバー
- まだ：パスキー（F-07）、15 章の v0.1 の確認（サンドボックス下の自動入力とパスキー、Secure Enclave）、通知（F-14）、サイトの権限（F-15）、広告ブロック（F-18）

UI テスト（`VamosUITests`）は `-VamosUITest` を付けて起動し、利用者の状態ではなく空の一時フォルダを使う。
