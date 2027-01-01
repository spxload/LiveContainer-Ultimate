#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface LCQuietIPC : NSObject
+ (void)start:(NSString *)route port:(NSInteger)port write:(BOOL)write
     deadline:(double)deadline completion:(void (^)(NSString *, NSInteger, NSInteger))completion
    NS_SWIFT_NAME(start(_:port:write:deadline:completion:));
+ (void)cancel;
@end
NS_ASSUME_NONNULL_END
