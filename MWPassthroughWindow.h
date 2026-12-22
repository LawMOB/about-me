#import "MWHeaders.h"

@class MWWindowView;

@interface MWPassthroughView : UIView
@end

@interface MWPassthroughWindow : UIWindow

+ (instancetype)sharedInstance;
+ (void)setSharedInstance:(MWPassthroughWindow *)instance;
+ (BOOL)isWindowed:(NSString *)bundleID;
+ (void)addWindowedId:(NSString *)bundleID;
+ (void)removeWindowedId:(NSString *)bundleID;
+ (void)notifyUpdateLayers;

+ (UIView *)hostView;
+ (UIInterfaceOrientation)hostOrientation;
+ (UIEdgeInsets)hostSafeAreaInsets;
+ (MWWindowView *)windowViewForBundleID:(NSString *)bundleID;
+ (void)notifyHostBoundsChanged;
+ (NSArray<NSString *> *)minimizedBundleIDs;   // apps whose window is currently minimized

- (instancetype)initWithNoRotation;

@end
