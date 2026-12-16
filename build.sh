#!/bin/sh
# Builds SimulatorWatch.app, installs it to ~/Applications, and relaunches it.
set -eu
cd "$(dirname "$0")"

APP=build/SimulatorWatch.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/"
# Compile the Icon Composer document into Assets.car (Liquid Glass) plus a small AppIcon.icns fallback.
xcrun actool Icon/AppIcon.icon --compile "$APP/Contents/Resources" --app-icon AppIcon \
	--platform macosx --target-device mac --minimum-deployment-target 14.0 \
	--output-partial-info-plist build/icon-info.plist >/dev/null
xcrun swiftc -parse-as-library -O -target arm64-apple-macos14.0 \
	Sources/SimulatorWatch.swift -o "$APP/Contents/MacOS/SimulatorWatch"
codesign --force --sign - "$APP"

pkill -x SimulatorWatch && sleep 1 || true
mkdir -p ~/Applications
rm -rf ~/Applications/SimulatorWatch.app
cp -R "$APP" ~/Applications/
open ~/Applications/SimulatorWatch.app
