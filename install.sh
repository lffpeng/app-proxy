#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
revision=$(git rev-parse HEAD)
if [[ "$revision" != "${1:-}" ]]; then
  echo '请运行 ./update.command 以检查并安装最新版本。' >&2
  exit 1
fi
app='/Applications/应用代理.app'
plist="$app/Contents/Info.plist"
if [[ -L "$app" ]] || [[ -e "$app" && "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$plist" 2>/dev/null || true)" != com.ping.local.appproxy ]]; then
  echo '目标位置存在其他应用或链接，请检查 /Applications/应用代理.app。' >&2
  exit 1
fi
if [[ -f "$plist" ]] && [[ "$(/usr/bin/plutil -extract AppProxyRevision raw "$plist" 2>/dev/null || true)" == "$revision" ]] &&
    /usr/bin/codesign --verify --strict "$app"; then
  echo "应用代理已经是最新版本（${revision:0:8}）。"
  /usr/bin/open -g "$app"
  exit 0
fi
if [[ ! -w /Applications ]]; then
  echo '安装需要能写入 /Applications 的 Mac 账户。' >&2
  exit 1
fi

# Compile exactly the fetched revision, including on machines with extra local files.
stage=$(/usr/bin/mktemp -d /Applications/.app-proxy-install.XXXXXXXX)
cleanup_stage() {
  if [[ -f "$stage/keep-previous" ]]; then
    echo "已保留旧版应用，位置为 $stage/应用代理.app。" >&2
  else
    /bin/rm -rf "$stage"
  fi
}
trap cleanup_stage EXIT
/usr/bin/git archive "$revision" | /usr/bin/tar -xf - -C "$stage"
cd "$stage"
echo '正在验证 AGY 更新兼容性…'
./test.sh

pkg='ProxyBridge-4.1.3-Installer.pkg'
if [[ -f "$app/Contents/Resources/$pkg" ]]; then
  export APP_PROXY_BRIDGE_PACKAGE="$app/Contents/Resources/$pkg"
elif [[ ! -x /Applications/ProxyBridge.app/Contents/MacOS/ProxyBridge ]]; then
  echo '正在从 ProxyBridge 官方发布页下载安装器…'
  if /usr/bin/curl --fail --silent --show-error --location --max-time 90 --retry 1 \
      --proto '=https' --proto-redir '=https' -o "$stage/$pkg" \
      'https://github.com/InterceptSuite/ProxyBridge/releases/download/v4.1.3_Macos/ProxyBridge-v4.1.3-Universal-Installer.pkg'; then
    export APP_PROXY_BRIDGE_PACKAGE="$stage/$pkg"
  else
    echo '可以稍后在应用中打开 ProxyBridge 官方下载页。'
  fi
fi

echo '正在编译应用代理…'
APP_PROXY_REVISION="$revision" ./build.sh "$stage/应用代理.app" >/dev/null
/usr/bin/swift Scripts/Install.swift "$stage/应用代理.app" "$app"
echo "应用代理已更新到 $(/usr/bin/plutil -extract CFBundleShortVersionString raw "$plist")（${revision:0:8}）。"
