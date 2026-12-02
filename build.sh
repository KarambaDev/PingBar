#!/bin/bash
# build.sh — idempotent build script for PingBar.app
# Rebuilds from scratch on every run.
set -euo pipefail

cd "$(dirname "$0")"

APP="PingBar.app"

# Clean previous build
rm -rf "$APP"

# Bundle structure
mkdir -p "$APP/Contents/MacOS"

# Info.plist
cp Info.plist "$APP/Contents/Info.plist"

# Module caches inside the workspace (system /var/folders cache is not writable here)
mkdir -p .build/swift-modules .build/clang-modules

# Compile.
# -disable-sandbox: the compiler's inner sandbox-exec conflicts with the outer
# session sandbox and breaks SwiftUI macro expansion (swift-plugin-server).
xcrun swiftc -O -disable-sandbox \
    -framework AppKit -framework SwiftUI \
    -module-cache-path .build/swift-modules \
    -Xcc -fmodules-cache-path=.build/clang-modules \
    PingBar.swift -o "$APP/Contents/MacOS/PingBar"

# Ad-hoc code signature
codesign --force --sign - "$APP"

echo "Build OK: $APP"
