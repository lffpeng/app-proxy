#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

if [[ "${1:-}" != --locked ]]; then
  exec /usr/bin/lockf -t 0 "${TMPDIR:-/tmp}/com.ping.local.appproxy-update.lock" /bin/bash ./update.command --locked
fi
if [[ "$(/usr/sbin/sysctl -n hw.optional.arm64)" != 1 ]]; then
  echo '应用代理需要 Apple 芯片 Mac。' >&2
  exit 1
fi
if ! /usr/bin/xcrun --find swiftc >/dev/null 2>&1; then
  echo '请先在终端运行 xcode-select --install，安装完成后再更新。' >&2
  exit 1
fi
if [[ "$(git branch --show-current)" != main ]] || ! git diff --quiet HEAD --; then
  echo '请先保存本地代码修改并切换到 main 分支，再运行更新。' >&2
  exit 1
fi

# Finder launches may lack the terminal's proxy settings. Honor a local system
# HTTPS proxy for this update only, including any ProxyBridge download.
if [[ -z "${HTTPS_PROXY:-}${https_proxy:-}${ALL_PROXY:-}${all_proxy:-}" ]]; then
  local_port=$(/usr/sbin/scutil --proxy | /usr/bin/awk '
    $1 == "HTTPSEnable" {enabled = $3}
    $1 == "HTTPSProxy" {host = $3}
    $1 == "HTTPSPort" {port = $3}
    END {if (enabled == 1 && host == "127.0.0.1" && port > 0 && port <= 65535) print port}')
  if [[ -n "$local_port" ]]; then export https_proxy="http://127.0.0.1:$local_port"; fi
fi

# Run the fetch and hand-off as one parsed block. Pulling can replace this file.
update_from_github() {
  echo '正在检查 GitHub 上的应用代理更新…'
  git fetch --no-tags origin main
  local revision
  revision=$(git rev-parse --verify FETCH_HEAD)
  if ! git merge-base --is-ancestor HEAD "$revision"; then
    echo '本地有独立提交，请先与 origin/main 合并。' >&2
    exit 1
  fi
  git merge --ff-only "$revision"
  exec /bin/bash ./install.sh "$revision"
}
update_from_github
