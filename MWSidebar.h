#import "MWHeaders.h"

// Implemented in Tweak.x
// Bundle ids of recently used apps, most recent first (SpringBoard's switcher list, falling back to
// apps recently opened in a window).
extern NSArray<NSString *> *MWRecentBundleIDs(NSUInteger limit);
// Opens the app in a floating window (launches it if needed; focuses/restores an existing window).
extern void MWOpenAppInWindow(NSString *bundleID);

// Edge sidebar (like the Xiaomi smart sidebar): a thin handle on the left/right screen edge.
// Swipe the handle inwards to get a panel with favorite and recent apps;
// tap an app to open it in a window.
@interface MWSidebar : UIView

+ (instancetype)sharedSidebar;

- (void)attachIfNeeded;       // add to the host view (call once SpringBoard finished launching)
- (void)reloadFromPrefs;      // enabled / side / position changed in Settings
- (void)raise;                // keep above windows and dock
- (void)hostBoundsDidChange;
- (void)systemOverlayVisibilityDidChange;
- (CGPoint)handleCenter;      // middle of the edge line (host coordinates): windows open from / minimize into it
- (CGSize)handleSize;
- (void)pulseHandle;          // small bump of the edge line (a window was minimized into the sidebar)
- (CGPoint)iconCenterForBundleID:(NSString *)bundleID;   // host coordinates of the app's sidebar icon
- (CGPoint)minimizeAnchor;     // host coordinates; minimized windows shrink toward / grow from here

@end
