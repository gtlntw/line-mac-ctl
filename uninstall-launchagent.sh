#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$DIR/line-ctl"
LABEL="com.line-mac-ctl.daemon"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UID_NUM="$(id -u)"

launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true

if [[ -x "$BIN" ]]; then
  "$BIN" daemon-stop >/dev/null 2>&1 || true
fi

if [[ -f "$PLIST" ]]; then
  rm -f "$PLIST"
  echo "Removed $PLIST"
else
  echo "No plist found at $PLIST"
fi

echo "Unloaded $LABEL"
