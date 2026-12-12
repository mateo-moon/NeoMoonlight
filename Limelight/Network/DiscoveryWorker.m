//
//  DiscoveryWorker.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "DiscoveryWorker.h"
#import "Utils.h"
#import "HttpManager.h"
#import "ServerInfoResponse.h"
#import "DataManager.h"
#import "Moonlight-Swift.h"

@implementation DiscoveryWorker {
    TemporaryHost* _host;
    NSString* _uniqueId;
}

static const float POLL_RATE = 2.0f; // Poll every 2 seconds

- (id) initWithHost:(TemporaryHost*)host uniqueId:(NSString*)uniqueId {
    self = [super init];
    _host = host;
    _uniqueId = uniqueId;
    
    // Log when a DiscoveryWorker is created and the host UUID
    Log(LOG_I, @"DiscoveryWorker: Created for host: %@, UUID: %@", _host.name, _host.uuid);

    
    return self;
}

- (TemporaryHost*) getHost {
    return _host;
}

- (void)main {
    while (!self.cancelled) {
        [self discoverHost];
        if (!self.cancelled) {
            [NSThread sleepForTimeInterval:POLL_RATE];
        }
    }
}

- (NSArray*) getHostAddressList {
    NSMutableArray *array = [[NSMutableArray alloc] initWithCapacity:3];

    if (_host.localAddress != nil) {
        [array addObject:_host.localAddress];
    }
    if (_host.address != nil) {
        [array addObject:_host.address];
    }
    if (_host.externalAddress != nil) {
        [array addObject:_host.externalAddress];
    }
    if (_host.ipv6Address != nil) {
        [array addObject:_host.ipv6Address];
    }
    
    // Remove duplicate addresses from the list.
    // This is done using an array rather than a set
    // to preserve insertion order of addresses.
    for (int i = 0; i < [array count]; i++) {
        NSString *addr1 = [array objectAtIndex:i];
        
        for (int j = 1; j < [array count]; j++) {
            if (i == j) {
                continue;
            }
            
            NSString *addr2 = [array objectAtIndex:j];
            
            if ([addr1 isEqualToString:addr2]) {
                // Remove the last address
                [array removeObjectAtIndex:j];
                
                // Begin searching again from the start
                i = -1;
                break;
            }
        }
    }
    
    return array;
}

- (void) discoverHost {
    BOOL resolving = !_host.uuid.length;
    NSData *certificate = _host.serverCert;
    NSArray *addresses = [self getHostAddressList];
    ServerInfoResponse *reply = nil;
    NSString *activeAddress = nil;
    NSString *issue = nil;

    // Retry an initial timeout without publishing an unresolved host.
    for (int attempt = 0; attempt < 2 && !reply; attempt++) {
        for (NSString *address in addresses) {
            if (self.cancelled) return;
            HttpManager *manager = [[HttpManager alloc] initWithAddress:address
                                                              httpsPort:0
                                                             serverCert:certificate];
            ServerInfoResponse *response = [manager queryServerInfo:YES];
            NSString *error = [response connectionIssueForHost:_host];
            if (error) {
                if (!issue) issue = error;
                continue;
            }
            reply = response;
            activeAddress = address;
            break;
        }
    }

    if (self.cancelled) return;
    if (resolving) {
        // This object belongs only to the mDNS probe. A saved host with the
        // returned ID may already have a certificate and a verified state.
        if (reply) {
            _host.activeAddress = activeAddress;
            [reply populateHost:_host];
        }
        _host.state = reply ? StateOnline : StateOffline;
        return;
    }

    // Only the canonical worker may update a published host. A pause, removal
    // or completed pairing invalidates replies that were already in flight.
    dispatch_async(dispatch_get_main_queue(), ^{
        TemporaryHost *host = self->_host;
        NSData *currentCert = host.serverCert;
        if (self.cancelled || host.updatePending ||
            (currentCert != certificate && ![currentCert isEqualToData:certificate])) return;
        if (reply) {
            host.activeAddress = activeAddress;
            [reply populateHost:host];
            host.state = StateOnline;
            [[[DataManager alloc] init] updateHost:host];
        } else {
            host.connectionIssue = issue;
            host.state = StateOffline;
        }
    });
}

@end
