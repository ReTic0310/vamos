#!/bin/sh
# 同梱する広告ブロックのリストを取り直して、WebKit の規則とスクリプトの差し込みの索引に変える（9.10）。
# アプリは起動後に 1 日 1 回、同じリストを自分で取り直す（BlockerUpdater）。これは初めての起動で使う控え。
# 取りに行くリストは FilterSource.all（Vamos/Services/Blocker/FilterList.swift）
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
src=Vamos/Services/Blocker
swiftc -O "$src/FilterConverter.swift" "$src/FilterList.swift" "$src/ScriptletIndex.swift" "$src/BlockerBuild.swift" \
  Vamos/Services/PublicSuffixList.swift tools/convert-filters/main.swift -o "$work/convert-filters"
"$work/convert-filters" --sources | while read -r name url; do
  curl -sSfL --retry 2 "$url" -o "$work/$name.txt"
done
"$work/convert-filters" "$work" Vamos/Resources/Blocker
ls -l Vamos/Resources/Blocker
