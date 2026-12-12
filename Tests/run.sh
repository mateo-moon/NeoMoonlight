#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

xcrun swiftc "Moonlight Vision/VideoColor.swift" Tests/VideoColorTests.swift -o "$work/color"
"$work/color"

# Use the test doubles declared in HostStateTests.m instead of importing UIKit.
touch "$work/Moonlight-Swift.h" "$work/DataManager.h" "$work/Utils.h"
xcrun clang -fobjc-arc -framework Foundation -I"$work" -ILimelight/Network \
    -I"$(xcrun --sdk macosx --show-sdk-path)/usr/include/libxml2" -lxml2 \
    -include Foundation/Foundation.h '-DLog(...)=' \
    Limelight/Network/HttpResponse.m Tests/HostStateTests.m -o "$work/hosts"
"$work/hosts"
