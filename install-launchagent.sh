#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$DIR/line-ctl"
LABEL="com.line-mac-ctl.daemon"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST="$LAUNCH_AGENTS_DIR/$LABEL.plist"
CACHE_DIR="$HOME/.cache/line-mac-ctl"
UID_NUM="$(id -u)"

if [[ ! -x "$BIN" ]]; then
  echo "Binary not found at $BIN — building..."
  "$DIR/build.sh"
fi

mkdir -p "$LAUNCH_AGENTS_DIR" "$CACHE_DIR"
chmod 700 "$CACHE_DIR"

# Stop any standalone session daemon listening on the socket first.
"$BIN" daemon-stop >/dev/null 2>&1 || true

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN</string>
    <string>daemon</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>StandardOutPath</key>
  <string>$CACHE_DIR/daemon.log</string>
  <key>StandardErrorPath</key>
  <string>$CACHE_DIR/daemon.err.log</string>
</dict>
</plist>
EOF

plutil -lint "$PLIST"

# Unload any prior version cleanly before bootstrapping the updated plist.
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST"

echo "Installed and loaded $LABEL at $PLIST"
