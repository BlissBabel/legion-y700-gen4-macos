#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Install or update elden-powerkey-sleep in-place on the tablet (Pitfall #59 BTM-safe:
# never deletes an existing LaunchDaemon plist; updates binary in-place and kickstarts).
#
# Usage (on the tablet):
#   sudo bash tools/EldenPowerKeySleep/install_powerkey_sleep.sh
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run with sudo on the tablet: sudo bash $0" >&2
  exit 1
fi

DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_SRC="$DIR/elden-powerkey-sleep"
if [ ! -x "$BIN_SRC" ] && [ -x "$DIR/build/elden-powerkey-sleep" ]; then
  BIN_SRC="$DIR/build/elden-powerkey-sleep"
fi
if [ ! -x "$BIN_SRC" ]; then
  bash "$DIR/build_elden_powerkey_sleep.sh"
  BIN_SRC="$DIR/build/elden-powerkey-sleep"
fi

PLIST_SRC="$DIR/org.elden.powerkey-sleep.plist"
BIN_DST="/usr/local/libexec/elden-powerkey-sleep"
PLIST_DST="/Library/LaunchDaemons/org.elden.powerkey-sleep.plist"

LABEL="org.elden.powerkey-sleep"
TARGET="system/$LABEL"
OPT_OUT="/Library/Application Support/org.elden.Toolbox/Receipts/$LABEL.no-autostart"

if [ -L "$BIN_DST" ] || [ -L "$PLIST_DST" ] ||
   plutil -extract Program raw "$PLIST_SRC" >/dev/null 2>&1 ||
   [ "$(plutil -extract Label raw "$PLIST_SRC")" != "$LABEL" ] ||
   [ "$(plutil -extract ProgramArguments.0 raw "$PLIST_SRC")" != "$BIN_DST" ]; then
  echo "ERROR: 电源键服务安装路径或启动配置异常" >&2
  exit 1
fi
/usr/bin/codesign --verify --strict "$BIN_SRC"
overrides="$(launchctl print-disabled system)"
disabled=0
if grep -Eq '"org\.elden\.powerkey-sleep"[[:space:]]*=>[[:space:]]*(disabled|true)' <<< "$overrides" ||
   [ -f "$OPT_OUT" ]; then
  disabled=1
fi

install -d -m 755 "$(dirname "$BIN_DST")"
if ! cmp -s "$BIN_SRC" "$BIN_DST"; then
  install -o root -g wheel -m 755 "$BIN_SRC" "$BIN_DST"
else
  chown root:wheel "$BIN_DST"
  chmod 755 "$BIN_DST"
fi
/usr/bin/codesign --verify --strict "$BIN_DST"
/usr/bin/xattr -drs com.apple.quarantine "$BIN_DST"

changed=0
if [ -f "$PLIST_DST" ]; then
  if ! cmp -s "$PLIST_SRC" "$PLIST_DST"; then
    cat "$PLIST_SRC" > "$PLIST_DST"
    changed=1
  fi
  chown root:wheel "$PLIST_DST"
  chmod 644 "$PLIST_DST"
elif [ "$disabled" -eq 0 ]; then
  install -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST_DST"
fi
if [ -f "$PLIST_DST" ]; then
  cmp "$PLIST_SRC" "$PLIST_DST"
  /usr/bin/xattr -drs com.apple.quarantine "$PLIST_DST"
fi
if [ "$disabled" -eq 1 ]; then
  echo "[保留关闭] $LABEL"
  exit 0
fi

program_path() {
  sed -n 's/^[[:space:]]*program = //p' <<< "$1" | head -n 1
}

running() {
  local job
  job="$(launchctl print "$TARGET" 2>/dev/null)" || return 1
  [ "$(awk '$1 == "state" && $2 == "=" {print $3; exit}' <<< "$job")" = running ] &&
    [ "$(program_path "$job")" = "$BIN_DST" ]
}

if job="$(launchctl print "$TARGET" 2>/dev/null)"; then
  if [ "$changed" -eq 1 ] || [ "$(program_path "$job")" != "$BIN_DST" ]; then
    launchctl bootout "$TARGET"
  else
    launchctl kickstart -k "$TARGET"
  fi
fi
if ! launchctl print "$TARGET" >/dev/null 2>&1; then
  launchctl bootstrap system "$PLIST_DST" || echo "[检查启动状态] $TARGET" >&2
fi
for attempt in {1..15}; do
  if running; then
    sleep 0.2
    if running; then
      echo "[OK] elden-powerkey-sleep active ($TARGET)"
      exit 0
    fi
  fi
  sleep 0.2
done
echo "ERROR: 电源键服务未能启动，请检查 $TARGET 的启动日志" >&2
exit 1
