#!/bin/sh
# 広告ブロックのリスト（EasyList・EasyPrivacy）を取り直して WebKit の規則に変える（9.10）。
# 更新したらアプリをビルドし直す。アプリは版が変わったときだけコンパイルし直す
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -sSfL https://easylist.to/easylist/easylist.txt -o "$work/easylist.txt"
curl -sSfL https://easylist.to/easylist/easyprivacy.txt -o "$work/easyprivacy.txt"
swiftc -O Vamos/Services/Blocker/FilterConverter.swift tools/convert-filters/main.swift -o "$work/convert-filters"
"$work/convert-filters" "$work" Vamos/Resources/Blocker easylist easyprivacy
ls -l Vamos/Resources/Blocker
