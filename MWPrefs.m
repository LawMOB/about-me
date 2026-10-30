#import "MWPrefs.h"

NSString *const MWPrefsDidChangeNotification = @"MWPrefsDidChangeNotification";

static CFStringRef const kMWDomain = CFSTR("com.ministage");

static id MWPrefValue(NSString *key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, kMWDomain);
    return v ? CFBridgingRelease(v) : nil;
}

static void MWPrefsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                           const void *object, CFDictionaryRef userInfo) {
    CFPreferencesAppSynchronize(kMWDomain);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:MWPrefsDidChangeNotification object:nil];
    });
}

@implementation MWPrefs

+ (void)start {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, MWPrefsChanged,
                                        CFSTR("com.ministage/prefschanged"), NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    });
}

+ (BOOL)sidebarEnabled {
    id v = MWPrefValue(@"sidebarEnabled");
    return v ? [v boolValue] : YES;
}

+ (NSInteger)sidebarSide {
    id v = MWPrefValue(@"sidebarSide");
    return v ? ([v integerValue] == 0 ? 0 : 1) : 1;
}

+ (CGFloat)sidebarOffset {
    id v = MWPrefValue(@"sidebarOffset");
    CGFloat f = v ? [v doubleValue] : 0.45;
    return MAX(0.0, MIN(1.0, f));
}

+ (CGFloat)sidebarScale {
    id v = MWPrefValue(@"sidebarScale");
    CGFloat f = v ? [v doubleValue] : 1.0;
    return MAX(0.5, MIN(1.0, f));
}

+ (CGFloat)sidebarLineScale {
    id v = MWPrefValue(@"sidebarLineScale");
    CGFloat f = v ? [v doubleValue] : 1.0;
    return MAX(0.3, MIN(1.0, f));
}

+ (NSInteger)sidebarSource {
    id v = MWPrefValue(@"sidebarSource");
    NSInteger i = v ? [v integerValue] : 2;   // default: Responsive
    return (i < 0 || i > 2) ? 2 : i;
}

+ (NSInteger)sidebarRecentCount {
    id v = MWPrefValue(@"sidebarRecentCount");
    NSInteger i = v ? [v integerValue] : 5;
    return MAX(1, MIN(10, i));
}

+ (NSArray<NSString *> *)favorites {
    id v = MWPrefValue(@"favorites");
    NSMutableArray *out = [NSMutableArray array];
    if ([v isKindOfClass:[NSArray class]]) {
        for (id o in (NSArray *)v) {
            if ([o isKindOfClass:[NSString class]] && [(NSString *)o length]) [out addObject:o];
        }
    }
    return out;
}

+ (MWWindowMode)windowMode {
    id v = MWPrefValue(@"windowMode");
    NSInteger i = v ? [v integerValue] : 0;
    return (i < 0 || i > 3) ? MWWindowModeAuto : (MWWindowMode)i;
}

+ (NSInteger)contentMode {
    id v = MWPrefValue(@"contentMode");
    NSInteger i = v ? [v integerValue] : 0;
    return (i < 0 || i > 2) ? 0 : i;
}

+ (BOOL)padMode {
    id v = MWPrefValue(@"padMode");
    return v ? [v boolValue] : NO;
}

+ (BOOL)rememberFrames {
    id v = MWPrefValue(@"rememberFrames");
    return v ? [v boolValue] : YES;
}

+ (BOOL)closeKillsApp {
    id v = MWPrefValue(@"closeKillsApp");
    return v ? [v boolValue] : YES;
}

@end
