#import "MWHeaders.h"

extern NSString *const MWPrefsDidChangeNotification;

// Settings live in the "com.ministage" preference domain (edited by the Settings bundle).
@interface MWPrefs : NSObject

+ (void)start;                         // listen for changes made in Settings

+ (BOOL)sidebarEnabled;                // default YES
+ (BOOL)sidebarHoldToMove;             // default NO, swipe still opens the panel
+ (void)saveSidebarOnLeft:(BOOL)left offset:(CGFloat)offset;
+ (NSInteger)sidebarSide;              // 0 = left, 1 = right (default)
+ (CGFloat)sidebarOffset;              // vertical position 0...1 (default 0.45)
+ (CGFloat)sidebarScale;               // panel / icon size 0.5...1 (default 1)
+ (CGFloat)sidebarLineScale;           // edge line size 0.3...1 (default 1)
+ (NSInteger)sidebarSource;            // 0 = favorites + recent, 1 = favorites, 2 = recent
+ (NSInteger)sidebarRecentCount;       // default 5
+ (NSArray<NSString *> *)favorites;

+ (CGFloat)windowCornerRadius;         // window corner radius 0...50 (default 28)
+ (BOOL)rememberFrames;                // default YES
+ (BOOL)closeKillsApp;                 // quit the app when its window is closed (default YES)

@end
