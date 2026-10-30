#import "MWHeaders.h"

// How the app inside a window follows the window size
typedef NS_ENUM(NSInteger, MWWindowMode) {
    MWWindowModeAuto       = 0,   // responsive for apps that support it, stretch for the rest
    MWWindowModeResponsive = 1,   // scene is resized to the window (app relayouts)
    MWWindowModeStretch    = 2,   // whole screen scaled to fill the window (no bars, no cropping)
    MWWindowModeFit        = 3,   // whole screen scaled uniformly, black bars if the shape differs
};

extern NSString *const MWPrefsDidChangeNotification;

// Settings live in the "com.ministage" preference domain (edited by the Settings bundle).
@interface MWPrefs : NSObject

+ (void)start;                         // listen for changes made in Settings

+ (BOOL)sidebarEnabled;                // default YES
+ (NSInteger)sidebarSide;              // 0 = left, 1 = right (default)
+ (CGFloat)sidebarOffset;              // vertical position 0...1 (default 0.45)
+ (CGFloat)sidebarScale;               // panel / icon size 0.5...1 (default 1)
+ (CGFloat)sidebarLineScale;           // edge line size 0.3...1 (default 1)
+ (NSInteger)sidebarSource;            // 0 = favorites + recent, 1 = favorites, 2 = recent
+ (NSInteger)sidebarRecentCount;       // default 5
+ (NSArray<NSString *> *)favorites;

+ (MWWindowMode)windowMode;           // legacy, no longer used
+ (NSInteger)contentMode;             // 0 = Stretch (default), 1 = Fit, 2 = Responsive (experimental)
+ (BOOL)padMode;                      // iPad-sized layout that follows the window (default NO)
+ (BOOL)rememberFrames;                // default YES
+ (BOOL)closeKillsApp;                 // quit the app when its window is closed (default YES)

@end
