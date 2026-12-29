// Run the actual Objective-C overlay and bitrate methods against known inputs.
// No device, UIKit, host or network connection is needed.
#import <Foundation/Foundation.h>
#import "Connection.h"

static video_stats_t window;
static bool LiGetEstimatedRttInfoStub(uint32_t* rtt, uint32_t* variance) {
    return false;
}
#define LiGetEstimatedRttInfo LiGetEstimatedRttInfoStub

@interface SampleConnection : NSObject
@end
@implementation SampleConnection
- (BOOL)getVideoStats:(video_stats_t*)stats { *stats = window; return YES; }
- (NSString*)getActiveCodecName { return @"AV1 10-bit HDR"; }
- (double)streamUptimeSeconds { return 120; }
@end

@interface SampleStream : NSObject {
    SampleConnection* _connection;
    __weak id<AnyVideoDecoderRenderer> _statsRenderer;
}
@end
@implementation SampleStream
- (instancetype)init {
    if ((self = [super init])) { _connection = [SampleConnection new]; }
    return self;
}

// The extracted methods include the closing @end.
#include "StreamStats.inc"

int main(void) {
    @autoreleasepool {
        SampleStream* subject = [SampleStream new];
        assert(!subject.getStatsOverlayText && !subject.getBitrateCheckMetrics);
        window = (video_stats_t) {
            .startTime = 10, .endTime = 11, .width = 3840, .height = 2160,
            .frameRate = 60, .totalFrames = 60, .receivedFrames = 57,
            .networkDroppedFrames = 3
        };
        NSString* text = subject.getStatsOverlayText;
        assert([text containsString:@"3840x2160 @ 60"]);
        assert([text containsString:@"Source 60.00 FPS"]);
        assert([text containsString:@"received 57.00 FPS"]);
        assert([text containsString:@"gaps 5.00%"]);
        window.endTime = 12;
        assert([subject.getStatsOverlayText containsString:@"gaps 5.00%"]);
        NSDictionary* metrics = subject.getBitrateCheckMetrics;
        assert([metrics[@"dropsPerSecond"] doubleValue] == 1.5);
        assert([metrics[@"fps"] doubleValue] == 28.5);
        puts("PASS source and received FPS, frame gap percentage and bitrate assistant units");
    }
}
