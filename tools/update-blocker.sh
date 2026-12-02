#!/bin/sh
# 広告ブロックのリスト（EasyList・EasyPrivacy・AdGuard 日本語フィルタ）を取り直して WebKit の規則に変える（9.10）。
# 更新したらアプリをビルドし直す。アプリは版が変わったときだけコンパイルし直す
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -sSfL https://easylist.to/easylist/easylist.txt -o "$work/easylist.txt"
curl -sSfL https://easylist.to/easylist/easyprivacy.txt -o "$work/easyprivacy.txt"
# 日本語のサイトの広告。Safari の内容ブロッカー向けに AdGuard が出している版
curl -sSfL https://filters.adtidy.org/extension/safari/filters/7.txt -o "$work/adguard-japanese.txt"
swiftc -O Vamos/Services/Blocker/FilterConverter.swift tools/convert-filters/main.swift -o "$work/convert-filters"
"$work/convert-filters" "$work" Vamos/Resources/Blocker easylist easyprivacy adguard-japanese
ls -l Vamos/Resources/Blocker
