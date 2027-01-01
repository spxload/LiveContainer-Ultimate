#import "LCQuietIPC.h"
#import "../../LiveContainer/FoundationPrivate.h"
#import "../../SideStoreSupport/XPCServer.h"
#import <UIKit/UIKit.h>
#import "../../LiveContainer/LCSharedUtils.h"
#include <unistd.h>

// A fresh, private listener per wake. Never reuse the interactive RefreshAll
// client, its completion handler, or its notification forwarding.
@interface LCQuietIPC () <RefreshServer, NSXPCListenerDelegate>
@property(nonatomic,strong) NSXPCListener *listener;
@property(nonatomic,strong) NSXPCConnection *channel;
@property(nonatomic,strong) NSExtension *plugin;
@property(nonatomic,copy) void (^done)(NSString *, NSInteger, NSInteger);
@property(nonatomic,copy) NSString *route;
@property(nonatomic) BOOL write, ready, sent;
@property(nonatomic) NSInteger port;
@property(nonatomic) double deadline;
@property(nonatomic) int pid;
@property(nonatomic,strong) NSUserDefaults *group;
@property(nonatomic,copy) NSString *ticketKey;
@end

@implementation LCQuietIPC
static LCQuietIPC *pending;
+ (void)start:(NSString *)route port:(NSInteger)port write:(BOOL)write
     deadline:(double)deadline completion:(void (^)(NSString *, NSInteger, NSInteger))completion {
    NSAssert(NSThread.isMainThread, @"Run on main thread");
    if (pending) { completion(@"busy",0,0); return; }
    NSBundle *host = NSBundle.mainBundle;
    NSURL *url = [host.builtInPlugInsURL URLByAppendingPathComponent:@"LiveProcess.appex"];
    NSString *identifier = url ? [NSBundle bundleWithURL:url].bundleIdentifier : nil;
    NSURL *home = [[[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                     inDomains:NSUserDomainMask] firstObject] URLByAppendingPathComponent:@"SideStore"];
    NSNumber *directory = nil, *link = nil;
    [home getResourceValue:&directory forKey:NSURLIsDirectoryKey error:nil];
    [home getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:nil];
    if (!identifier.length || !directory.boolValue || !link || link.boolValue ||
        ![host.infoDictionary[@"LCQuietLabV1"] isEqual:@YES] ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
        completion(@"inactive",0,0); return;
    }
    NSData *bookmark = [home bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:nil
                                      relativeToURL:nil error:nil];
    NSExtension *plugin = [NSExtension extensionWithIdentifier:identifier error:nil];
    double seconds = deadline - NSProcessInfo.processInfo.systemUptime;
    if (!bookmark || !plugin || seconds < 5 || seconds > 25) { completion(@"unavailable",0,0); return; }
    LCQuietIPC *request = [LCQuietIPC new];
    pending = request;
    request.plugin = plugin;
    request.done = completion;
    request.route = route;
    request.port = port;
    request.write = write;
    request.deadline = deadline;
    request.listener = [NSXPCListener anonymousListener];
    request.listener.delegate = request;
    [request.listener resume];
    __weak LCQuietIPC *weak = request;
    void (^failed)(NSUUID *) = ^(NSUUID *uuid) { [weak fail]; };
    [plugin setRequestInterruptionBlock:failed];
    [plugin setRequestCancellationBlock:^(NSUUID *uuid, NSError *error) { [weak fail]; }];
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{@"selected":@"builtinSideStore", @"bookmarks":@[bookmark],
                      @"endpoint":request.listener.endpoint, @"quietV1":@YES};
    // Keep the request scoped to this host and a single extension launch.
    // A missing shared container can run diagnostics, never authorize writes.
    NSString *groupID = LCSharedUtils.appGroupID;
    if (groupID.length && ![groupID isEqual:@"Unknown"] &&
        [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupID]) {
        request.group = [[NSUserDefaults alloc] initWithSuiteName:groupID];
        request.ticketKey = [NSString stringWithFormat:@"LCQuietTicket.%d",getpid()];
        NSString *ticket = NSUUID.UUID.UUIDString;
        NSMutableDictionary *fields = item.userInfo.mutableCopy;
        fields[@"ticket"] = ticket;
        item.userInfo = fields;
        [request.group setObject:@{@"id":ticket, @"deadline":@(deadline), @"write":@(write)}
                           forKey:request.ticketKey];
        [request.group synchronize];
    }
    if (write && !request.group) {
        [request finishState:@"noGroup" confirmed:0 total:0];
        return;
    }
    [plugin beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCQuietIPC *active = weak;
            if (!active || pending != active) return;
            active.pid = uuid ? [active.plugin pidForRequestIdentifier:uuid] : 0;
            if (active.pid <= 0) [active fail];
            else [active sendIfReady];
        });
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(seconds*NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [weak fail]; });
}
+ (void)cancel { [pending finishState:@"interrupted" confirmed:0 total:0]; }
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    @synchronized (self) {
        if (_channel || listener != _listener) return NO;
        _channel = connection;
    }
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RefreshServer)];
    connection.exportedObject = self;
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RefreshClient)];
    __weak LCQuietIPC *weak = self;
    connection.interruptionHandler = ^{ [weak fail]; };
    connection.invalidationHandler = ^{ [weak fail]; };
    [connection resume];
    return YES;
}
- (void)finishedLaunching { dispatch_async(dispatch_get_main_queue(), ^{ self.ready=YES; [self sendIfReady]; }); }
- (void)sendIfReady {
    if (!self.ready || self.sent || !self.pid || pending != self) return;
    if (self.channel.processIdentifier != self.pid ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateBackground ||
        self.deadline - NSProcessInfo.processInfo.systemUptime < 4) { [self fail]; return; }
    self.sent = YES;
    __weak LCQuietIPC *weak = self;
    id<RefreshClient> proxy = [self.channel remoteObjectProxyWithErrorHandler:^(NSError *error){ [weak fail]; }];
    [proxy quietRoute:self.route port:self.port host:NSBundle.mainBundle.bundleIdentifier
                write:self.write deadline:self.deadline reply:^(NSString *state, NSInteger count, NSInteger total) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weak finishState:state confirmed:count total:total]; });
    }];
}
- (void)fail {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self finishState:self.sent && self.write ? @"unconfirmed" : @"unavailable" confirmed:0 total:0];
    });
}
- (void)finishState:(NSString *)state confirmed:(NSInteger)count total:(NSInteger)total {
    if (pending != self) return;
    void (^done)(NSString *,NSInteger,NSInteger) = self.done;
    if (self.ticketKey) [self.group removeObjectForKey:self.ticketKey];
    self.done = nil;
    pending = nil;
    @synchronized (self) {
        [_listener invalidate]; _listener = nil;
        [_channel invalidate]; _channel = nil;
    }
    self.plugin = nil;
    if (done) done(state ?: @"unconfirmed",count,total);
}
- (void)updateProgress:(double)value {}
- (void)finish:(NSString *)error { [self fail]; }
- (void)onConnection:(NSXPCConnection *)connection {}
- (void)addNotificationRequest:(UNNotificationRequest *)request {}
- (void)removePendingNotificationRequestsWithIdentifiers:(NSArray *)identifiers {}
@end
