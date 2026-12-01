#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
trap 'exit 1' HUP INT TERM
ANYTLS_SOURCE_ONLY=yes . ./anytls-alpine.sh

binary_work="$test_dir/work"
mkdir "$binary_work"
binary_raw_url=https://raw.githubusercontent.com/test/archive.tar.gz
binary_url=https://github.com/test/archive.tar.gz
printf 'official archive fixture\n' > "$test_dir/fixture"
binary_digest=$(sha256sum "$test_dir/fixture" | awk '{print $1}')

# Simulate hosts without a GitHub route, then a raw outage, then corrupted data.
curl() {
    request_url=
    request_output=
    while [ "$#" -gt 0 ]; do
        case "$1" in
            https://*) request_url=$1 ;;
            -o) shift; request_output=$1 ;;
        esac
        shift
    done
    printf '%s\n' "$request_url" >> "$test_dir/requests"
    case "$download_test_mode:$request_url" in
        ipv6:https://github.com/*|raw-outage:https://raw.githubusercontent.com/*|offline:*)
            printf 'partial download' > "$request_output"
            return 7
            ;;
        corrupt:*) printf 'corrupted archive' > "$request_output" ;;
        *) cp "$test_dir/fixture" "$request_output" ;;
    esac
}

download_test_mode=ipv6
download_release > /dev/null
cmp "$test_dir/fixture" "$binary_work/release.tar.gz"
[ "$(wc -l < "$test_dir/requests" | tr -d ' ')" = 1 ]
grep -q '^https://raw.githubusercontent.com/' "$test_dir/requests"

: > "$test_dir/requests"
download_test_mode=raw-outage
download_release > /dev/null
cmp "$test_dir/fixture" "$binary_work/release.tar.gz"
[ "$(wc -l < "$test_dir/requests" | tr -d ' ')" = 2 ]

download_test_mode=corrupt
if (download_release > /dev/null 2>&1); then
    die '应拒绝被修改的下载文件'
fi

download_test_mode=offline
if (download_release > /dev/null 2>&1); then
    die '所有来源不可达时应明确报错'
fi
[ ! -e "$binary_work/release.tar.gz" ]
printf 'IPv6 download path, source fallback, checksum rejection and offline failure checks passed\n'
