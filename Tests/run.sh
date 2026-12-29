#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

xcrun swiftc "Moonlight Vision/VideoColor.swift" Tests/VideoColorTests.swift Tests/ReferenceHDRTests.swift -o "$work/color"
"$work/color"

xcrun swiftc -target "$(uname -m)-apple-macos15.0" "Moonlight Vision/VideoColor.swift" \
    "Moonlight Vision/HDRVideoOutput.swift" "Moonlight Vision/HDRTestChart.swift" \
    "Moonlight Vision/AppleVideoGlow.swift" "Moonlight Vision/Reactive1ChromosphereReach.swift" \
    Tests/HDRComparisonTests.swift Tests/AppleVideoGlowTests.swift -o "$work/hdr-comparison"
"$work/hdr-comparison"

xcrun swiftc -target "$(uname -m)-apple-macos15.0" "Moonlight Vision/VideoPipeline.swift" \
    "Moonlight Vision/VideoColor.swift" "Moonlight Vision/AV1Parser.swift" \
    Tests/VideoPipelineTests.swift -o "$work/video-pipeline"
"$work/video-pipeline"

# Compile the production formatters without linking the UIKit application.
sed -n '/^- (NSString\*) getStatsOverlayText/,$p' Limelight/Stream/StreamManager.m > "$work/StreamStats.inc"
xcrun clang -fobjc-arc -framework Foundation -I"$work" -ILimelight/Stream \
    -Imoonlight-common/moonlight-common-c/src Tests/StreamStatsTests.m -o "$work/video-stats"
"$work/video-stats"

# Use the test doubles declared in HostStateTests.m instead of importing UIKit.
touch "$work/Moonlight-Swift.h" "$work/DataManager.h" "$work/Utils.h"
xcrun clang -fobjc-arc -framework Foundation -I"$work" -ILimelight/Network \
    -I"$(xcrun --sdk macosx --show-sdk-path)/usr/include/libxml2" -lxml2 \
    -include Foundation/Foundation.h '-DLog(...)=' \
    Limelight/Network/HttpResponse.m Tests/HostStateTests.m -o "$work/hosts"
"$work/hosts"

run_video_fec_tests() {
    common=moonlight-common/moonlight-common-c
    xcrun clang -std=gnu99 "$@" -I"$common/src" -I"$common/enet/include" \
        -I"$common/reedsolomon" "$common/src/RtpVideoQueue.c" "$common/reedsolomon/rs.c" \
        Tests/VideoFecTests.c -o "$work/fec"
    "$work/fec"
}
run_video_fec_tests -O0 -DLC_DEBUG
run_video_fec_tests -Os -DNDEBUG
