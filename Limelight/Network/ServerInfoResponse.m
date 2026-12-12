//
//  ServerInfoResponse.m
//  Moonlight
//
//  Created by Diego Waxemberg on 2/1/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "ServerInfoResponse.h"
#import "Moonlight-Swift.h"
#import <libxml2/libxml/xmlreader.h>

@implementation ServerInfoResponse
@synthesize data, statusCode, statusMessage;

- (void) populateWithData:(NSData *)xml {
    self.data = xml;
    [super parseData];
}

- (NSString *)serverIdentifier {
    return [[self getStringTag:TAG_UNIQUE_ID] trim];
}

- (NSString *)connectionIssueForHost:(TemporaryHost *)host {
    if (self.statusCode == NSURLErrorServerCertificateUntrusted ||
        self.statusCode == NSURLErrorServerCertificateHasUnknownRoot ||
        self.statusCode == NSURLErrorServerCertificateHasBadDate) {
        return @"Could not verify the PC certificate. Check the PC and address before pairing again.";
    }
    if (self.statusCode == 401 || self.statusCode == NSURLErrorClientCertificateRejected) {
        return @"The PC rejected this client. Check the device entry on the PC and refresh its status.";
    }
    if (![self isStatusOk]) {
        return self.statusMessage ?: @"Could not connect to the PC.";
    }
    NSString *identifier = self.serverIdentifier;
    if (!identifier.length) {
        return @"The PC did not return a computer ID.";
    }
    if (host.uuid.length && ![host.uuid isEqualToString:identifier]) {
        return @"A different PC answered at this address. Check the saved address.";
    }
    NSString *status = [self getStringTag:TAG_PAIR_STATUS];
    if (![status isEqualToString:@"0"] && ![status isEqualToString:@"1"]) {
        return @"The PC did not return a valid pairing status.";
    }
    return nil;
}

- (void) populateHost:(TemporaryHost*)host {
    if ([self connectionIssueForHost:host]) return;
    host.connectionIssue = nil;
    NSString *hostnameFromResponse = [[self getStringTag:TAG_HOSTNAME] trim];

    // Check if hostnameFromResponse is valid (not nil and not empty after trimming)
    if (hostnameFromResponse != nil && ![hostnameFromResponse isEqualToString:@""]) {
        host.name = hostnameFromResponse; // Use hostname from response if valid
    } else {
        //Log(LOG_I, "ServerInfoResponse: populateHost - Hostname from ServerInfoResponse is missing or empty. Using existing host.name: %@", host.name);
        // Fallback: Keep the existing host.name (which should be from MDNS discovery)
        // Or, if you want a generic fallback name if even host.name is empty:
        host.name = @"Unnamed Host";
    }

    if (!host.uuid.length) {
        host.uuid = self.serverIdentifier;
    }
    host.mac = [[self getStringTag:TAG_MAC_ADDRESS] trim];
    host.currentGame = [[self getStringTag:TAG_CURRENT_GAME] trim];

    NSInteger httpsPort;
    if ([self getIntTag:TAG_HTTPS_PORT value:&httpsPort]) {
        host.httpsPort = (unsigned short)httpsPort;
    }
    else {
        // Use the default if it's not specified
        host.httpsPort = 47984;
    }

    // We might get an IPv4 loopback address if we're using GS IPv6 Forwarder
    NSString *lanAddr = [[self getStringTag:TAG_LOCAL_IP] trim];
    if (![lanAddr hasPrefix:@"127."]) {
        unsigned short localPort;

        // If we reached this host through this port, store our port there
        if (host.activeAddress && [lanAddr isEqualToString:[Utils addressPortStringToAddress:host.activeAddress]]) {
            localPort = [Utils addressPortStringToPort:host.activeAddress];
        }
        else if (host.localAddress) {
            // If there's an existing local address, use the port from that
            localPort = [Utils addressPortStringToPort:host.localAddress];
        }
        else {
            // If all else fails, use 47989
            localPort = 47989;
        }

        host.localAddress = [Utils addressAndPortToAddressPortString:lanAddr port:localPort];
    }

    // This is a Sunshine extension for WAN port remapping
    NSInteger externalHttpPort;
    if (![self getIntTag:TAG_EXTERNAL_PORT value:&externalHttpPort]) {
        // Use our active port if it's not specified
        if (host.activeAddress) {
            externalHttpPort = [Utils addressPortStringToPort:host.activeAddress];
        }
        else {
            // Otherwise use the default
            externalHttpPort = 47989;
        }
    }

    // Modern GFE versions don't actually give us a WAN address anymore
    // so we leave the one that we populated from mDNS discovery via STUN.
    NSString *wanAddr = [[self getStringTag:TAG_EXTERNAL_IP] trim];
    if (wanAddr) {
        host.externalAddress = [Utils addressAndPortToAddressPortString:wanAddr port:externalHttpPort];
    }
    else if (host.externalAddress) {
        // If we have an external address (via STUN) already, we still need to populate the port
        host.externalAddress = [Utils addressAndPortToAddressPortString:[Utils addressPortStringToAddress:host.externalAddress] port:externalHttpPort];
    }

    NSString *state = [[self getStringTag:TAG_STATE] trim];
    if (![state hasSuffix:@"_SERVER_BUSY"]) {
        // GFE 2.8 started keeping currentgame set to the last game played. As a result, it no longer
        // has the semantics that its name would indicate. To contain the effects of this change as much
        // as possible, we'll force the current game to zero if the server isn't in a streaming session.
        host.currentGame = @"0";
    }

    // GFE uses the Mjolnir codename in their state enum values
    host.isNvidiaServerSoftware = [state containsString:@"MJOLNIR"];

    host.pairState = host.serverCert.length && [[self getStringTag:TAG_PAIR_STATUS] isEqualToString:@"1"]
        ? PairStatePaired : PairStateUnpaired;

    NSString *serverCodecModeString = [self getStringTag:@"ServerCodecModeSupport"];
    if (serverCodecModeString != nil) {
        host.serverCodecModeSupport = [[serverCodecModeString trim] intValue];
    }
}

@end
