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
| `Vamos/Services/` | サービス | `TabRuntime`、`StateStore` など（これから作る） |
| `VamosTests/` | — | 単体テスト（Swift Testing、UI を介さない） |
| `VamosUITests/` | — | キー入力の回帰を防ぐ UI テスト |
| `Config/` | — | entitlements（サンドボックスの権限は N-09 の 8 つだけ） |

- Xcode のプロジェクトはフォルダ同期方式。`Vamos/` などにファイルを置けば、プロジェクトを編集しなくてもビルドに入る。
- Info.plist はビルド設定（`INFOPLIST_KEY_*`）から作る。
- メニューの項目は、受け取る相手のいない動作は自動で無効になる。機能を実装したら、レスポンダチェーン上に同名の `@objc` メソッドを置く。

## 状況

v0.1（F-01〜F-10）の途中。

- できている：状態の保存と復元（13 章）、タブを開く・選ぶ・閉じる、ページ表示の基本（F-01：戻る・進む・再読み込み・中止・拡大縮小・印刷・ファイル選択・JS のダイアログ・Basic 認証・エラーの表示・ページが開く窓・⌘ クリック・外部アプリへの受け渡しの確認）、パスワードの自動入力（F-08）、Chrome で開く（F-09）
- 仮の実装：サイドバー（F-02）とコマンドバー（F-04）は最小限
- まだ：Space とプロファイルの操作（F-03）、Arc からの取り込み（F-06）、パスキー（F-07）、Web インスペクタ（F-10）
