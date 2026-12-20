#!/bin/sh
# Builds app/build/OpenDive.app: the menu-bar app with odax and odrun.py inside.
# Signs ad hoc unless SIGN_ID names a code-signing identity. An ad-hoc signature
# changes on every build, so macOS asks for Accessibility, Microphone and Speech
# Recognition again after a rebuild; a real identity keeps those grants.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --package-path daemon --product odax
swift build -c release --package-path daemon --product OpenDiveApp
APP=app/build/OpenDive.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp daemon/.build/release/OpenDiveApp "$APP/Contents/MacOS/OpenDive"
cp daemon/.build/release/odax agent/odrun.py agent/fleet.py "$APP/Contents/Resources/"
cp app/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign "${SIGN_ID:--}" "$APP/Contents/Resources/odax"
codesign --force --sign "${SIGN_ID:--}" "$APP"
echo "built $APP"
