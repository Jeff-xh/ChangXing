#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"

if (( $# > 1 )) || [[ $# == 1 && "$1" != "--screen" ]]; then
    print -u2 "用法  ./test.sh [--screen]"
    exit 2
fi

out="$PWD/.build/tests"
CHANGXING_OUTPUT_DIR="$out" ./build.sh
app="$out/常醒.app/Contents"
"$app/MacOS/ChangXing" --self-test
"$app/Resources/LidHelper" --self-test

minimum="$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)"
flags=(-swift-version 5 -target "$(uname -m)-apple-macos$minimum"
       -parse-as-library -module-cache-path "$PWD/.build/module-cache")
xcrun swiftc "${flags[@]}" Sources/ScreenBlackout.swift Tests/BlackoutTests.swift \
    -o "$out/BlackoutTests"
"$out/BlackoutTests"

# Compile the interactive check in every run. Only display panels when explicitly requested.
xcrun swiftc "${flags[@]}" Sources/ScreenBlackout.swift Sources/AwakeModel.swift \
    Tests/ManualBlackoutTests.swift -o "$out/ManualBlackoutTests"
if [[ "${1:-}" == "--screen" ]]; then
    print "即将短暂显示全屏黑色窗口，请保持接电和解锁。"
    "$out/ManualBlackoutTests"
fi
print '测试通过。'
