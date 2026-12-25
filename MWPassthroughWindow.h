#import "MWHeaders.h"

@class MWWindowView;

@interface MWPassthroughView : UIView
@end

@interface MWPassthroughWindow : UIWindow

@property (nonatomic) NSInteger initOrientation;

+ (instancetype)sharedInstance;
+ (void)setSharedInstance:(MWPassthroughWindow *)instance;
+ (void)attachKeyboardView:(UIView *)view orientation:(UIInterfaceOrientation)orientation;
+ (void)updateKeyboardView:(UIView *)view orientation:(UIInterfaceOrientation)orientation;
+ (void)detachKeyboardView:(UIView *)view;
+ (void)refreshFullscreenWindowLevel;
+ (BOOL)isSystemOverlaySuppressed;
+ (void)setScreenLocked:(BOOL)locked coverSheet:(BOOL)cover controlCenter:(BOOL)control
       belowWindowLevel:(UIWindowLevel)level;
+ (BOOL)isWindowed:(NSString *)bundleID;
+ (void)addWindowedId:(NSString *)bundleID;
+ (void)removeWindowedId:(NSString *)bundleID;
+ (void)notifyUpdateLayersForManager:(id)manager;

+ (UIView *)hostView;
+ (UIInterfaceOrientation)hostOrientation;
+ (UIEdgeInsets)hostSafeAreaInsets;
+ (MWWindowView *)windowViewForBundleID:(NSString *)bundleID;
+ (MWWindowView *)windowViewForScene:(id)scene;
+ (void)notifyHostBoundsChanged;
+ (NSArray<NSString *> *)minimizedBundleIDs;   // apps whose window is currently minimized

@end
