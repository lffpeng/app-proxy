#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
name="应用代理"
destination="${1:-$PWD/$name.app}"
stage="$(/usr/bin/mktemp -d -t app-proxy-build)"
trap '/bin/rm -rf "$stage"' EXIT
bundle="$stage/$name.app"
/bin/mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
/bin/cp Info.plist "$bundle/Contents/Info.plist"
if [[ -n "${APP_PROXY_REVISION:-}" ]]; then
  /usr/bin/plutil -insert AppProxyRevision -string "$APP_PROXY_REVISION" "$bundle/Contents/Info.plist"
fi
if [[ -f AppIcon.icns ]]; then
  /bin/cp AppIcon.icns "$bundle/Contents/Resources/"
fi
if [[ -n "${APP_PROXY_BRIDGE_PACKAGE:-}" ]]; then
  expected_hash='e962f9288a186a0a0e2862d19d4ae39a21913e0ea99853017ecfd7ef43b320ac'
  actual_hash=$(/usr/bin/shasum -a 256 < "$APP_PROXY_BRIDGE_PACKAGE")
  if [[ "${actual_hash%% *}" != "$expected_hash" ]]; then
    printf '%s\n' 'The ProxyBridge 4.1.3 installer does not match the expected SHA-256.' >&2
    exit 1
  fi
  /bin/cp "$APP_PROXY_BRIDGE_PACKAGE" "$bundle/Contents/Resources/ProxyBridge-4.1.3-Installer.pkg"
  /bin/cp ProxyBridge-LICENSE.txt "$bundle/Contents/Resources/"
fi

/usr/bin/swiftc -O -target arm64-apple-macosx14.0 \
    Sources/*.swift -o "$bundle/Contents/MacOS/AppProxy" \
    -framework AppKit -framework SwiftUI -framework Security -framework Network
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
if [[ -e "$destination" ]]; then
  identifier=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist")
  [[ "$identifier" == 'com.ping.local.appproxy' ]]
  backup="$stage/previous.app"
  /bin/mv "$destination" "$backup"
  if ! /bin/mv "$bundle" "$destination"; then
    /bin/mv "$backup" "$destination"
    exit 1
  fi
else
  /bin/mv "$bundle" "$destination"
fi
printf '%s\n' "$destination"
