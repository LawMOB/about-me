#import "MWHeaders.h"

// The floating dock was removed: minimized windows are restored from the edge sidebar.
// Only the shared helpers live here now.

UIImage *MWIconForBundleID(NSString *bundleID);

void MWSetShadowPath(CALayer *layer, UIBezierPath *path);
