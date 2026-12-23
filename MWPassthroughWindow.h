#import "MWHeaders.h"

@class MWWindowView;

@interface MWPassthroughView : UIView
@end

@interface MWPassthroughWindow : UIWindow

@property (nonatomic) NSInteger initOrientation;

+ (instancetype)sharedInstance;
+ (void)setSharedInstance:(MWPassthroughWindow *)instance;
+ (MWPassthroughWindow *)keyboardWindow;
+ (void)setKeyboardWindow:(MWPassthroughWindow *)window;
+ (BOOL)isSystemOverlaySuppressed;
+ (void)setSystemOverlaySuppressed:(BOOL)suppressed;
+ (BOOL)isWindowed:(NSString *)bundleID;
+ (void)addWindowedId:(NSString *)bundleID;
+ (void)removeWindowedId:(NSString *)bundleID;
+ (void)notifyUpdateLayers;

+ (UIView *)hostView;
+ (UIInterfaceOrientation)hostOrientation;
+ (UIEdgeInsets)hostSafeAreaInsets;
+ (MWWindowView *)windowViewForBundleID:(NSString *)bundleID;
+ (MWWindowView *)windowViewForScene:(id)scene;
+ (void)notifyHostBoundsChanged;
+ (NSArray<NSString *> *)minimizedBundleIDs;   // apps whose window is currently minimized

- (instancetype)initWithNoRotation;

@end
