#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
umask 077
swift build --product people-engine
swift build --product people-inbox
bin="$(swift build --show-bin-path)"
app="$PWD/.build/People Inbox.app"
mkdir -p "$app/Contents/MacOS"
for name in people-inbox people-engine; do
  cp "$bin/$name" "$app/Contents/MacOS/$name.next"
  mv "$app/Contents/MacOS/$name.next" "$app/Contents/MacOS/$name"
done
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.peoplekit.example.inbox</string>
<key>CFBundleName</key><string>People Inbox</string>
<key>CFBundleExecutable</key><string>people-inbox</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSAppleEventsUsageDescription</key><string>Send the text you confirm to the selected iMessage conversation in Messages.</string>
</dict></plist>
PLIST
codesign --force --sign - --timestamp=none "$app/Contents/MacOS/people-engine"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict "$app"
if [ "$#" = 1 ] && [ "$1" = "--build-only" ]; then exit 0; fi
exec "$app/Contents/MacOS/people-inbox" "$@"
