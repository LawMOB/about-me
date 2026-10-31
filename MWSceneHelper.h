#import "MWHeaders.h"

@interface MWSceneHelper : NSObject

+ (FBScene *)getFBScene:(NSString *)identifier;
+ (UIView *)createLayerHostView:(NSString *)identifier;
+ (void)wakeUpScene:(NSString *)identifier;
+ (void)sleepScene:(NSString *)identifier;
+ (void)startKeepAliveForBundleID:(NSString *)bundleID;
+ (void)stopKeepAliveForBundleID:(NSString *)bundleID;
+ (void)terminateApp:(NSString *)bundleID;   // quit the app process (stops its audio / video)
+ (void)setSceneForeground:(FBScene *)scene foreground:(BOOL)fg;
+ (BOOL)isMusicApp:(NSString *)bundleID;                     // music apps keep playing when their window is minimized
+ (id)acquireKeepAliveAssertionForBundleID:(NSString *)bundleID;   // keeps the process running (and resumes it); invalidate to let it sleep

@end
