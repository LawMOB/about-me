#import "MWHeaders.h"

typedef struct {
    CGRect frame;
    UIInterfaceOrientation orientation;
    UIDeviceOrientation device;
} MWSceneGeometry;

MWSceneGeometry MWReadGeometry(FBScene *scene);
BOOL MWApplyGeometry(FBScene *scene, MWSceneGeometry geometry, dispatch_block_t completion);
UIInterfaceOrientationMask MWDeclaredOrientations(NSString *bundleID);
UIInterfaceOrientationMask MWClientOrientations(FBScene *scene);
