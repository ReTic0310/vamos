#!/bin/zsh
# 普段使いのアプリを Release でビルドし、build/Vamos.app に置く。
# Debug と同じバンドル ID・署名だが、Debug は別の保存場所（Vamos Debug/）とキーチェーンの名前を使うので、
# Debug で作った状態（Space・タブ・ログイン・パスワード）は引き継がない（要件定義書 13 章）。
# 使い方：tools/build-app.sh            … build/Vamos.app を作る
#         tools/build-app.sh --open     … 作ったあと起動する（起動中の Vamos は先に終了しておく）
set -euo pipefail
cd "$(dirname "$0")/.."

derived=build/DerivedData
xcodebuild -project Vamos.xcodeproj -scheme Vamos -configuration Release \
  -destination 'platform=macOS' -derivedDataPath "$derived" build -quiet

app=build/Vamos.app
rm -rf build/Vamos.app
ditto "$derived/Build/Products/Release/Vamos.app" "$app"
codesign --verify --deep --strict "$app"
echo "できた：$PWD/$app"

if [[ "${1:-}" == "--open" ]]; then
  open "$app"
fi
