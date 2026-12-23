#import "MWHeaders.h"

@interface MWBackgrounderManager : NSObject

+ (instancetype)sharedInstance;
- (void)setForeground:(NSString *)bundleID enabled:(BOOL)enabled;
- (BOOL)isForeground:(NSString *)bundleID;
- (void)setForegroundSceneID:(NSString *)sceneID forBundleID:(NSString *)bundleID;
- (BOOL)isForegroundScene:(NSString *)sceneID;
- (BOOL)shouldKeepForeground:(FBScene *)scene;

@end
