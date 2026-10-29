#import "MWHeaders.h"

@interface MWPassthroughView : UIView
@end

@interface MWPassthroughWindow : UIWindow

@property (nonatomic) NSInteger initOrientation;

+ (instancetype)sharedInstance;
+ (void)setSharedInstance:(MWPassthroughWindow *)instance;
+ (BOOL)isWindowed:(NSString *)bundleID;
+ (void)addWindowedId:(NSString *)bundleID;
+ (void)removeWindowedId:(NSString *)bundleID;
+ (void)notifyUpdateLayers;

+ (UIView *)hostView;
+ (void)notifyHostBoundsChanged;

- (instancetype)initWithNoRotation;

@end
