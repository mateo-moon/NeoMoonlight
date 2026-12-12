// Standalone macOS test of the production XML parser and discovery worker.
// The small doubles below replace the app's Swift model, network and database.
#import <Foundation/Foundation.h>
#import "HttpManager.h"
#import "ServerInfoResponse.h"

enum { StateUnknown, StateOffline, StateOnline };
enum { PairStateUnknown, PairStateUnpaired, PairStatePaired };

@interface TemporaryHost : NSObject
@property NSString *uuid, *name, *mac, *currentGame, *connectionIssue;
@property NSString *activeAddress, *address, *localAddress, *ipv6Address, *externalAddress;
@property NSData *serverCert;
@property unsigned short httpsPort;
@property BOOL isNvidiaServerSoftware, updatePending;
@property int state, pairState, serverCodecModeSupport;
@end
@implementation TemporaryHost
@end

@implementation NSString (TrimForTests)
- (NSString *)trim {
    return [self stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
@end

// Loopback fixtures don't run the app's address normalization.
@interface Utils : NSObject
+ (NSString *)addressPortStringToAddress:(NSString *)endpoint;
+ (unsigned short)addressPortStringToPort:(NSString *)endpoint;
+ (NSString *)addressAndPortToAddressPortString:(NSString *)address port:(unsigned short)port;
@end
@implementation Utils
+ (NSString *)addressPortStringToAddress:(NSString *)endpoint { return endpoint; }
+ (unsigned short)addressPortStringToPort:(NSString *)endpoint { return 47989; }
+ (NSString *)addressAndPortToAddressPortString:(NSString *)address port:(unsigned short)port { return address; }
@end

static int writes;
@interface DataManager : NSObject
@end
@implementation DataManager
- (void)updateHost:(TemporaryHost *)host { writes++; }
@end

static NSMutableArray<ServerInfoResponse *> *replies;
@interface TestHTTP : NSObject
@end
@implementation TestHTTP
- (instancetype)initWithAddress:(NSString *)address httpsPort:(unsigned short)port serverCert:(NSData *)cert {
    return [super init];
}
- (ServerInfoResponse *)queryServerInfo:(BOOL)fastFail {
    NSCAssert(replies.count, @"Unexpected extra request");
    ServerInfoResponse *reply = replies.firstObject;
    [replies removeObjectAtIndex:0];
    return reply;
}
@end

#import "ServerInfoResponse.m"
#define HttpManager TestHTTP
#import "DiscoveryWorker.m"

static ServerInfoResponse *fixture(NSString *identifier, NSString *paired) {
    NSString *xml = [NSString stringWithFormat:
        @"<root status_code='200'><hostname>PC</hostname><uniqueid>%@</uniqueid>"
         "<LocalIP>127.0.0.1</LocalIP><PairStatus>%@</PairStatus></root>", identifier, paired];
    ServerInfoResponse *reply = [ServerInfoResponse new];
    [reply populateWithData:[xml dataUsingEncoding:NSUTF8StringEncoding]];
    return reply;
}

int main(void) {
    @autoreleasepool {
        TemporaryHost *candidate = [TemporaryHost new];
        candidate.localAddress = @"test.invalid";
        DiscoveryWorker *probe = [[DiscoveryWorker alloc] initWithHost:candidate uniqueId:@"test"];
        ServerInfoResponse *timeout = [ServerInfoResponse new];
        timeout.statusCode = NSURLErrorTimedOut;
        replies = [@[timeout, timeout] mutableCopy];
        [probe discoverHost];
        NSCAssert(candidate.state == StateOffline && !candidate.uuid.length && !writes, @"Failed discovery published an ID");

        replies = [@[timeout, fixture(@" A ", @"0")] mutableCopy];
        [probe discoverHost];
        NSCAssert([candidate.uuid isEqual:@"A"] && candidate.state == StateOnline && !writes, @"Retry wrote an unmerged record");
        NSCAssert(candidate.pairState == PairStateUnpaired, @"Unpaired discovery");

        TemporaryHost *saved = [TemporaryHost new];
        saved.uuid = @"A";
        saved.serverCert = [@"fixture" dataUsingEncoding:NSUTF8StringEncoding];
        [fixture(@"A", @"1") populateHost:saved];
        NSCAssert(saved.pairState == PairStatePaired, @"Valid paired status");
        ServerInfoResponse *rejected = [ServerInfoResponse new];
        rejected.statusCode = 401;
        ServerInfoResponse *untrusted = [ServerInfoResponse new];
        untrusted.statusCode = NSURLErrorServerCertificateUntrusted;
        for (ServerInfoResponse *reply in @[timeout, rejected, untrusted, fixture(@"B", @"0"),
                                            fixture(@" ", @"0"), fixture(@"A", @"invalid")]) {
            NSCAssert([reply connectionIssueForHost:saved].length, @"Expected a connection issue");
            [reply populateHost:saved];
            NSCAssert([saved.uuid isEqual:@"A"] && saved.pairState == PairStatePaired, @"Damaged saved host");
        }
        [fixture(@"A", @"0") populateHost:saved];
        NSCAssert(saved.pairState == PairStateUnpaired, @"A confirmed unpaired response should still work");
        puts("PASS discovery retry, stable PC identity and pairing status");
    }
}
