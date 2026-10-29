#import "MWHeaders.h"

@class MWWindowView;

UIImage *MWIconForBundleID(NSString *bundleID);

void MWSetShadowPath(CALayer *layer, UIBezierPath *path);

@interface MWDock : UIView

+ (instancetype)sharedDock;

- (CGPoint)addWindow:(MWWindowView *)window;
- (void)removeWindow:(MWWindowView *)window;
- (CGPoint)centerForWindow:(MWWindowView *)window;

- (void)raise;
- (void)hostBoundsDidChange;

@end
