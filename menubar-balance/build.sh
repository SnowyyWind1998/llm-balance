#!/bin/bash
# Build LLM Balance.app from main.swift and install it to ~/Applications.
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/LLM Balance.app"
BIN="$APP/Contents/MacOS/LLM Balance"
SCRIPT="$SRC/../llm-balance/scripts/balance.py"

[ -f "$SCRIPT" ] || { echo "missing $SCRIPT" >&2; exit 1; }

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -o "$BIN" "$SRC/main.swift"
cp "$SCRIPT" "$APP/Contents/Resources/balance.py"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "built: $APP"
