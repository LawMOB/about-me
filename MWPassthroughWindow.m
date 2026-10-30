#import "MWPassthroughWindow.h"
#import "MWWindowView.h"
#import "MWDock.h"
#import "MWSidebar.h"

static MWPassthroughWindow *_sharedInstance = nil;
static NSMutableArray *_windowedIDs = nil;
static MWPassthroughWindow *_keyboardWindow = nil;

@implementation MWPassthroughView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *view = [super hitTest:point withEvent:event];
    return (view == self) ? nil : view;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [MWPassthroughWindow notifyHostBoundsChanged];
}

@end

@implementation MWPassthroughWindow

+ (void)initialize {
    if (self == [MWPassthroughWindow class]) {
        _windowedIDs = [NSMutableArray array];
    }
}

+ (instancetype)sharedInstance {
    return _sharedInstance;
}

+ (void)setSharedInstance:(MWPassthroughWindow *)instance {
    _sharedInstance = instance;
}

+ (MWPassthroughWindow *)keyboardWindow {
    return _keyboardWindow;
}

+ (void)setKeyboardWindow:(MWPassthroughWindow *)window {
    _keyboardWindow = window;
}

- (instancetype)init {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            scene = (UIWindowScene *)s;
            break;
        }
    }

    if (scene) {
        self = [super initWithWindowScene:scene];
    } else {
        self = [super initWithFrame:[UIScreen mainScreen].bounds];
    }

    if (self) {
        if ([UIDevice currentDevice].userInterfaceIdiom != UIUserInterfaceIdiomPad) {
            [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(deviceOrientationDidChange:)
                                                         name:UIDeviceOrientationDidChangeNotification
                                                       object:nil];
        }
    }
    return self;
}

- (instancetype)initWithNoRotation {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            scene = (UIWindowScene *)s;
            break;
        }
    }

    if (scene) {
        self = [super initWithWindowScene:scene];
    } else {
        self = [super initWithFrame:[UIScreen mainScreen].bounds];
    }

    if (self) {
        if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) {
            UIInterfaceOrientation orientation = UIInterfaceOrientationPortrait;
            if (@available(iOS 13.0, *)) {
                UIWindowScene *ws = self.windowScene;
                if (ws) orientation = ws.interfaceOrientation;
            }

            CGFloat angle = 0;
            switch (orientation) {
                case UIInterfaceOrientationPortrait: angle = 0; break;
                case UIInterfaceOrientationLandscapeRight: angle = 270 * M_PI / 180.0; break;
                case UIInterfaceOrientationLandscapeLeft: angle = 90 * M_PI / 180.0; break;
                default: break;
            }
            self.transform = CGAffineTransformMakeRotation(angle);
            self.frame = [UIScreen mainScreen].bounds;
        }
    }
    return self;
}

// Same trick PullOver Pro uses: a secure context is routed touches ahead of the foreground app,
// so swipes on the sidebar line and taps on the backdrop never reach the app underneath.
- (BOOL)_shouldCreateContextAsSecure { return YES; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *view = [super hitTest:point withEvent:event];
    return (view == self) ? nil : view;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [MWPassthroughWindow notifyHostBoundsChanged];
}

- (void)deviceOrientationDidChange:(NSNotification *)notification {
    UIDevice *device = notification.object;
    UIDeviceOrientation orientation = device.orientation;

    CGFloat angle = 0;
    switch (orientation) {
        case UIDeviceOrientationPortrait: angle = 0; break;
        case UIDeviceOrientationLandscapeRight: angle = 90 * M_PI / 180.0; break;
        case UIDeviceOrientationLandscapeLeft: angle = 270 * M_PI / 180.0; break;
        default: return;
    }

    [UIView animateWithDuration:0.3 delay:0 options:0 animations:^{
        self.transform = CGAffineTransformMakeRotation(angle);
        self.frame = [UIScreen mainScreen].bounds;
    } completion:nil];
}

+ (BOOL)isWindowed:(NSString *)bundleID {
    if (!bundleID) return NO;
    for (NSString *wid in _windowedIDs) {
        if ([wid isEqualToString:bundleID]) return YES;
    }
    return NO;
}

+ (void)addWindowedId:(NSString *)bundleID {
    if (bundleID && ![_windowedIDs containsObject:bundleID])
        [_windowedIDs addObject:bundleID];
}

+ (void)removeWindowedId:(NSString *)bundleID {
    if (bundleID)
        [_windowedIDs removeObject:bundleID];
}

+ (UIView *)hostView {
    MWPassthroughWindow *window = [self sharedInstance];
    if (!window) return nil;
    if (window.rootViewController)
        return window.rootViewController.view ?: (UIView *)window;
    return (UIView *)window;
}

// Called from the FBSceneLayerManager _setLayers: hook, i.e. while FrontBoard / the scene container are
// still in the middle of their own update. Rebuilding host views right there (and several times in a
// row, e.g. when the keyboard opens/closes) tears views down underneath the container, so defer to the
// next run loop turn and coalesce bursts into a single rebuild.
+ (void)notifyUpdateLayers {
    static BOOL pending = NO;                       // main thread only

    void (^schedule)(void) = ^{
        if (pending) return;
        pending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            pending = NO;
            UIView *rootView = [MWPassthroughWindow hostView];
            if (!rootView) return;
            for (UIView *subview in [rootView.subviews copy]) {
                if ([subview isKindOfClass:[MWWindowView class]]) {
                    [(MWWindowView *)subview updateLayers];
                }
            }
        });
    };

    if ([NSThread isMainThread]) schedule();
    else dispatch_async(dispatch_get_main_queue(), schedule);
}

+ (MWWindowView *)windowViewForBundleID:(NSString *)bundleID {
    UIView *rootView = [self hostView];
    if (!rootView || !bundleID) return nil;
    for (UIView *subview in rootView.subviews) {
        if ([subview isKindOfClass:[MWWindowView class]] &&
            [[(MWWindowView *)subview bundleIdentifier] isEqualToString:bundleID]) {
            return (MWWindowView *)subview;
        }
    }
    return nil;
}

+ (MWWindowView *)windowViewForScene:(id)scene {
    UIView *rootView = [self hostView];
    if (!rootView || !scene) return nil;
    NSString *sid = [scene respondsToSelector:@selector(identifier)] ? [scene identifier] : nil;
    for (UIView *subview in rootView.subviews) {
        if (![subview isKindOfClass:[MWWindowView class]]) continue;
        MWWindowView *w = (MWWindowView *)subview;
        if (w.scene == scene) return w;
        if (sid.length && w.bundleIdentifier.length && [sid containsString:w.bundleIdentifier]) return w;
    }
    return nil;
}

+ (NSArray<NSString *> *)minimizedBundleIDs {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    UIView *rootView = [self hostView];
    for (UIView *subview in [rootView.subviews copy]) {
        if (![subview isKindOfClass:[MWWindowView class]]) continue;
        MWWindowView *w = (MWWindowView *)subview;
        if (w.isMinimized && w.bundleIdentifier.length && ![out containsObject:w.bundleIdentifier])
            [out addObject:w.bundleIdentifier];
    }
    return out;
}

+ (void)notifyHostBoundsChanged {
    UIView *rootView = [self hostView];
    if (!rootView) return;

    for (UIView *subview in [rootView.subviews copy]) {
        if ([subview isKindOfClass:[MWWindowView class]]) {
            [(MWWindowView *)subview mw_hostBoundsDidChange];
        }
    }
    [[MWSidebar sharedSidebar] hostBoundsDidChange];
}

@end
