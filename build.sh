#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"

# Tests build a separate copy so the installed app can keep running.
app="${CHANGXING_OUTPUT_DIR:-$PWD/dist}/常醒.app"
info="Resources/Info.plist"
plutil -lint "$info"
bundleID="$(plutil -extract CFBundleIdentifier raw "$info")"
minimum="$(plutil -extract LSMinimumSystemVersion raw "$info")"
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
flags=(-swift-version 5 -O -target "$(uname -m)-apple-macos$minimum"
       -module-cache-path "$PWD/.build/module-cache" -file-prefix-map "${PWD}=.")

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/module-cache
xcrun swiftc "${flags[@]}" \
    -framework AppKit -framework SwiftUI -framework IOKit -framework ServiceManagement \
    Sources/ScreenBlackout.swift Sources/AwakeModel.swift Sources/AwakeView.swift Sources/main.swift \
    -o "$app/Contents/MacOS/ChangXing"
xcrun swiftc "${flags[@]}" -framework IOKit Sources/LidHelper.swift \
    -o "$app/Contents/Resources/LidHelper"

cp "$info" "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - --identifier "$bundleID.helper" "$app/Contents/Resources/LidHelper"
codesign --force --sign - --identifier "$bundleID" "$app"
codesign --verify --deep --strict "$app"
print -r -- "已构建常醒$version"
