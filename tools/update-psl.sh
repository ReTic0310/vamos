#!/bin/sh
# Public Suffix List を取り直す（10.2）。更新したらアプリをビルドし直す
set -eu
cd "$(dirname "$0")/.."
curl -sSfL https://publicsuffix.org/list/public_suffix_list.dat -o Vamos/Resources/public_suffix_list.dat
wc -l Vamos/Resources/public_suffix_list.dat
