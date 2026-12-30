#!/bin/bash
# Build and install LogiOsd.app into ~/Applications, then (re)load its LaunchAgent.
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/LogiOsd.app"
AGENT="$HOME/Library/LaunchAgents/com.sakana.LogiOsd.plist"
UID_=$(id -u)

mkdir -p "$HOME/Applications"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$SRC/LogiOsd/Info.plist" "$APP/Contents/Info.plist"
swiftc -swift-version 5 -O "$SRC/LogiOsd/main.swift" -o "$APP/Contents/MacOS/LogiOsd"
codesign --force --sign - --identifier com.sakana.LogiOsd "$APP"

cat > "$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.sakana.LogiOsd</string>
	<key>ProgramArguments</key>
	<array>
		<string>$APP/Contents/MacOS/LogiOsd</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>StandardOutPath</key>
	<string>$HOME/Library/Logs/LogiOsd.out.log</string>
	<key>StandardErrorPath</key>
	<string>$HOME/Library/Logs/LogiOsd.err.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$UID_/com.sakana.LogiOsd" 2>/dev/null || true
sleep 1
launchctl enable "gui/$UID_/com.sakana.LogiOsd" 2>/dev/null || true
for i in 1 2 3 4 5; do
	if launchctl bootstrap "gui/$UID_" "$AGENT" 2>/dev/null; then break; fi
	sleep 1
done
launchctl print "gui/$UID_/com.sakana.LogiOsd" >/dev/null 2>&1 || { echo "failed to load agent" >&2; exit 1; }
echo "installed: $APP"
