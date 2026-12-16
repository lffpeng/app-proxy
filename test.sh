#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
test_dir=$(/usr/bin/mktemp -d -t app-proxy-test)
trap '/bin/rm -rf "$test_dir"' EXIT
/usr/bin/swiftc -target arm64-apple-macosx14.0 \
    Sources/{ProxyRouting,FlClash,ListedApp,ClientHello,HostnameRelay}.swift \
    Tests/AntigravityRegression.swift -o "$test_dir/AntigravityRegression"
"$test_dir/AntigravityRegression"
