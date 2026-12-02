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
xcodebuild -project Vamos.xcodeproj -scheme VamosUnit -destination 'platform=macOS' test   # 単体テストだけ
```

普段使いには Release でビルドしたものを使う。`tools/build-app.sh` が `build/Vamos.app` を作る（`--open` で起動まで）。Debug と同じバンドル ID・署名なので、Space・タブ・ログインはそのまま引き継ぐ。既定のブラウザにするなら、これを「アプリケーション」フォルダへ移してから設定の「既定にする」を押す。

単体テストは `VamosUnit` スキームで走らせる。`Vamos` スキームは UI テストを含むため、`-only-testing` を付けても macOS が「自動操作モード」の許可（Touch ID かパスワード）を求めることがある。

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
- Info.plist はビルド設定（`INFOPLIST_KEY_*`）から作り、ビルド設定で書けないもの（http・https の URL の種類、日本語の地域化）だけを `Config/Info.plist` に置いて合わせる。
- メニューの項目は、受け取る相手のいない動作は自動で無効になる。機能を実装したら、レスポンダチェーン上に同名の `@objc` メソッドを置く。まだない機能（分割・翻訳、v0.3）の項目は、使えるようになるまでメニューに置かない。

## 同梱するデータの更新

```sh
tools/update-psl.sh        # Public Suffix List（URL バーの登録可能なドメイン、パスキーの rpID）
tools/update-blocker.sh    # 広告ブロックのリスト（EasyList・EasyPrivacy・AdGuard 日本語フィルタを WebKit の規則に変える）
```

どちらも取り直したあとにアプリをビルドし直す。広告ブロックでサイトが壊れたときは、`-VamosUITest` で起動し、コンテナの `tmp/VamosBlockerOverride/` に規則の一部（`blocker-manifest.json` と JSON）を置いて、どの規則が原因かを絞り込める。広告ブロックは、リストの版が変わったときだけアプリが初回の起動でコンパイルし直す（それぞれ約 1.5 秒、裏で行う）。

`Vamos/Resources/Blocker/` の規則は [EasyList](https://easylist.to/)（EasyList・EasyPrivacy、The EasyList authors）から変換したもの。EasyList は GPLv3 と CC BY-SA 3.0 の二重ライセンスで、変換したものも同じ条件に従う。 `adguard-japanese.json` は [AdGuard 日本語フィルタ](https://github.com/AdguardTeam/AdguardFilters)（AdGuard、GPLv3）から変換したもの。

## 状況

v0.1（F-01〜F-09）と、v0.2 の大半（前倒し）ができている。課題の一覧は [docs/ISSUES.md](docs/ISSUES.md)。

- できている：状態の保存と復元（13 章）、ページ表示の基本（F-01）、サイドバー（F-02）、Space とプロファイル（F-03）、コマンドバー（F-04：候補・サイト内検索・検索候補・履歴・インライン補完）、Arc からの取り込み（F-06）、パスキー（F-07：アプリ内の認証器、Secure Enclave）、パスワードの自動入力（F-08）、Chrome で開く（F-09）、タブの自動アンロード（F-11、前倒し）、自動アーカイブと ⌘⇧T（F-12）、履歴（F-13）、ダウンロード（F-16）、ページ内検索（F-17）、カメラとマイクの権限（F-15、前倒し）、広告ブロック（F-18、前倒し。EasyList・EasyPrivacy・AdGuard 日本語フィルタ、YouTube の動画広告、サイトごとに切れる）、既定のブラウザ（F-19、前倒し）、通知（F-14）、タブのミュート、リンクの行き先の表示、設定ウィンドウ
- 見た目：Arc に合わせたテーマ（Space の色のグラデーションと粒子）、サイドバー最上段の操作ボタン、URL バーの 2 方式（隠す／常に表示、⌘⇧S）、細いスクロールバー、無地の板（コマンドバー・確認・吹き出し・トースト）
- 利用者の確認待ち：Touch ID を通したパスキーの登録とログイン（webauthn.io、GitHub、Google）、2 つのプロファイルでの同時ログイン、実際のカメラ・マイクでのビデオ会議（初回に macOS の許可が出る）、UI テストの実行（自動操作モードの許可が要る）
- まだ：通知（F-14）、分割（F-20）、翻訳（F-21）、位置情報（F-22）

UI テスト（`VamosUITests`）は `-VamosUITest` を付けて起動し、利用者の状態ではなく空の一時フォルダを使う。
