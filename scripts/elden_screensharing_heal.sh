#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# One-shot diagnosis and repair of the console user's Screen Sharing agent.
set -euo pipefail

usage() {
  cat <<'EOF'
用法: elden_screensharing_heal.sh [--check | --heal] [--dry-run]
  --check    只读检查当前连接（默认）
  --heal     连接卡住时，按需启用并重启缺失或较旧的用户 Agent
  --dry-run  只预览修复命令
退出码: 0 无需操作或命令成功，1 发现异常未修复，2 参数、读取或执行失败。
EOF
}

fail() {
  echo "ERROR: $1" >&2
  exit 2
}

mode=""
dry_run=0
for arg in "$@"; do
  case "$arg" in
    --check) [ -z "$mode" ] || fail "请选择一种模式"; mode=check ;;
    --heal) [ -z "$mode" ] || fail "请选择一种模式"; mode=heal ;;
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

uid=$(stat -f %u /dev/console 2>/dev/null) || fail "无法读取控制台 UID"
case "$uid" in
  root|0) echo "skip: LoginWindow，无已登录的控制台用户"; exit 0 ;;
  ''|*[!0-9]*) fail "控制台 UID 无效" ;;
esac
if [ "$uid" -lt 500 ]; then
  echo "skip: 控制台 UID=$uid 为系统账户"
  exit 0
fi

target="gui/$uid/com.apple.screensharing.agent"
disabled=$(launchctl print-disabled "gui/$uid" 2>/dev/null | awk '
  $1 == "\"com.apple.screensharing.agent\"" && $2 == "=>" && $3 ~ /^(disabled|true|1)$/ { found=1 }
  END { print found ? "yes" : "no" }
') || fail "无法读取 gui/$uid 禁用表，请用 sudo 重试"
echo "$target disabled=$disabled"

# Compare ages from a single snapshot. Ignore LoginWindow and other sessions.
status=$(LC_ALL=C ps -Aww -o uid=,etime=,comm= | awk -v uid="$uid" '
  # BSD ps etime: [[days-]hh:]mm:ss
  function age(t,    a,n) {
    if (t !~ /^(([0-9]+-)?[0-9]+:)?[0-9]+:[0-9]+$/) exit 2
    n=split(t,a,/[-:]/)
    return a[n] + 60*a[n-1] + (n>=3 ? 3600*a[n-2] : 0) + (n==4 ? 86400*a[1] : 0)
  }
  $NF ~ /(^|\/)screensharingd$/ { daemon=age($2); running=1 }
  $1 == uid && $NF ~ /(^|\/)ScreensharingAgent$/ { agent=age($2); present=1 }
  END {
    if (!running) print "idle"
    else if (!present) print "missing"
    else if (agent > daemon) print "stale"
    else print "healthy"
  }
') || fail "无法读取进程或启动时间"

case "$status" in
  idle) echo "idle: screensharingd 未运行，请在客户端正在连接时检查"; exit 0 ;;
  healthy)
    echo "screensharingd 运行中，ScreensharingAgent 启动时间正常"
    if [ "$disabled" = yes ]; then
      echo "disabled: Agent 已禁用，保留当前进程"
      exit 1
    fi
    exit 0 ;;
  missing) echo "missing: screensharingd 运行中，当前用户缺少 ScreensharingAgent" ;;
  stale) echo "stale: ScreensharingAgent 早于 screensharingd 启动，可能尚未重新登记" ;;
esac

if [ "$mode" != heal ] && [ "$dry_run" -eq 0 ]; then
  echo "保持连接，使用 --heal 修复"
  exit 1
fi

repair() {
  if [ "$dry_run" -eq 1 ]; then
    echo "[DRY-RUN] launchctl $*"
  else
    launchctl "$@" || fail "launchctl $1 执行失败"
  fi
}

if [ "$disabled" = yes ]; then
  repair enable "$target"
fi
repair kickstart -k "$target"
if [ "$dry_run" -eq 1 ]; then exit 1; fi
echo "已请求重启 $target，请确认客户端进入认证或显示桌面"
