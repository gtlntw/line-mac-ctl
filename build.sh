#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
swiftc -swift-version 5 -parse-as-library -O \
  "$DIR/src/line-ctl.swift" \
  -framework Cocoa \
  -framework ApplicationServices \
  -framework ScreenCaptureKit \
  -framework Vision \
  -framework CoreGraphics \
  -o "$DIR/line-ctl"
