//
//  XPCClient.m
//  AltStore
//
//  Created by s s on 2025/7/20.
//  Copyright © 2025 SideStore. All rights reserved.
//
#include "XPCServer.h"
#include "../LiveContainer/utils.h"
#include "../LiveContainer/LCSharedUtils.h"
@import UIKit;

@interface SideStoreClient(Swift)
- (void)performRefreshForRealWithIdentifier:(NSString*)identifier
                            mangledTypeName:(NSString*)mangledTypeName
                                     server:(id <RefreshServer> _Nonnull)server;

@end

static LiveProcessSideStoreHandler* handler = nil;
void installSideStoreHooks(void);

@protocol LCQuietGuestAPI
+ (void)runRoute:(NSString *)route port:(NSInteger)port host:(NSString *)host write:(BOOL)write
        deadline:(double)deadline reply:(void (^)(NSString *, NSInteger, NSInteger))reply;
@end

@implementation SideStoreClient

+ (SideStoreClient*)shared {
    static SideStoreClient* sharedClient = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedClient = [SideStoreClient new];
    });

    return sharedClient;
}

+ (void)load {
    if(!NSUserDefaults.isSideStore) return;
    
    installSideStoreHooks();
    
    if(!NSUserDefaults.isLiveProcess) return;
    
    handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    installSideStoreNotificationHooks();
    handler.connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RefreshClient)];
    handler.connection.exportedObject = SideStoreClient.shared;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidFinishLaunching:)
                                                 name:UIApplicationDidFinishLaunchingNotification
                                               object:nil];
}

// Implement the callback method
+ (void)appDidFinishLaunching:(NSNotification *)notification {
    NSDictionary *launchOptions = notification.userInfo;
    [handler.server finishedLaunching];
}

- (void)quietRoute:(NSString *)route port:(NSInteger)port host:(NSString *)host write:(BOOL)write
          deadline:(double)deadline reply:(void (^)(NSString *, NSInteger, NSInteger))reply {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class<LCQuietGuestAPI> service = (Class<LCQuietGuestAPI>)NSClassFromString(@"LCQuietGuest");
        const char *hostPID = getenv("LC_QUIET_PID");
        if (!handler || !getenv("LC_QUIET_LIVEPROCESS_V1") ||
            !hostPID || handler.connection.processIdentifier != atoi(hostPID) ||
            (write && !getenv("LC_QUIET_WRITE")) ||
            ![(Class)service respondsToSelector:@selector(runRoute:port:host:write:deadline:reply:)]) {
            reply(@"unsupported",0,0);
            return;
        }
        [service runRoute:route port:port host:host write:write deadline:deadline reply:reply];
    });
}

- (void) relaunchLC {
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}

- (void)refreshAllAppsWithIdentifier:(NSString*)identifier mangledTypeName:(NSString *)mangledTypeName {
    if(!handler || getenv("LC_QUIET_LIVEPROCESS_V1")) {
        return;
    }
    [self performRefreshForRealWithIdentifier:identifier mangledTypeName:mangledTypeName server:handler.server];
}

@end
