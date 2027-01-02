#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build (and optionally install) the Swift telemetry card example plugin.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="${DIR}/swift-telemetry-card"
swiftc -O -target arm64-apple-macos15.0 "$DIR/main.swift" -o "$OUT"
codesign --force --sign - "$OUT"
echo "[OK] Built $OUT"

if [ "${1:-}" = "--install" ]; then
  if [ "$(plutil -extract id raw -o - "$DIR/manifest.json" | tr '[:upper:]' '[:lower:]')" = com.elden.example.swift-telemetry-card ]; then
    echo "请先将 manifest.json 中的示例 ID 改为自己的插件 ID。" >&2
    exit 1
  fi
  DEST="$HOME/Library/Application Support/Elden/Plugins/swift-telemetry-card"
  mkdir -p "$DEST"
  cp "$DIR/manifest.json" "$OUT" "$DEST/"
  chmod 755 "$DEST/swift-telemetry-card"
  echo "[OK] Installed to $DEST (approve in EldenToolbox -> 插件管理)"
fi
