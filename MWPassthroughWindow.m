#import "MWPassthroughWindow.h"
#import "MWWindowView.h"
#import "MWDock.h"
#import "MWSidebar.h"

static MWPassthroughWindow *_sharedInstance = nil;
static NSMutableArray *_windowedIDs = nil;
static MWPassthroughWindow *_keyboardWindow = nil;
static BOOL _systemOverlaySuppressed = NO;
static BOOL _sharedWindowWasHidden = YES;
static BOOL _keyboardWindowWasHidden = YES;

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

static UIWindowScene *MWMainWindowScene(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]] || ((UIWindowScene *)s).screen != UIScreen.mainScreen) continue;
        scene = (UIWindowScene *)s;
        if (s.activationState == UISceneActivationStateForegroundActive) break;
    }
    return scene;
}

// SpringBoard can remain portrait on a phone while the device is sideways. Keep
// the UIWindow in its scene coordinate space and rotate only the host inside it.
static UIInterfaceOrientation MWPhoneOrientation(UIDeviceOrientation device, UIInterfaceOrientation fallback) {
    switch (device) {
        case UIDeviceOrientationPortrait: return UIInterfaceOrientationPortrait;
        case UIDeviceOrientationLandscapeLeft: return UIInterfaceOrientationLandscapeRight;
        case UIDeviceOrientationLandscapeRight: return UIInterfaceOrientationLandscapeLeft;
        default: return fallback; // face up/down and transient unknown readings
    }
}

static CGAffineTransform MWOrientationTransform(UIInterfaceOrientation orientation) {
    switch (orientation) {
        case UIInterfaceOrientationLandscapeRight: return CGAffineTransformMake(0, 1, -1, 0, 0, 0);
        case UIInterfaceOrientationLandscapeLeft:  return CGAffineTransformMake(0, -1, 1, 0, 0, 0);
        case UIInterfaceOrientationPortraitUpsideDown: return CGAffineTransformMakeScale(-1, -1);
        default: return CGAffineTransformIdentity;
    }
}

@implementation MWPassthroughWindow {
    MWPassthroughView *_rotatingHost;
    UIInterfaceOrientation _phoneOrientation;
}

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
    [instance mw_layoutPhoneHost];
    if (_systemOverlaySuppressed) {
        // A newly installed host is normally visible once SpringBoard finishes setup.
        _sharedWindowWasHidden = NO;
        instance.hidden = YES;
    }
}

+ (MWPassthroughWindow *)keyboardWindow {
    return _keyboardWindow;
}

+ (void)setKeyboardWindow:(MWPassthroughWindow *)window {
    _keyboardWindow = window;
    if (_systemOverlaySuppressed && window) {
        // Keyboard windows are created visible by the layer host. Restore that
        // baseline if creation races with the start of a system overlay.
        _keyboardWindowWasHidden = NO;
        window.hidden = YES;
    }
}

+ (BOOL)isSystemOverlaySuppressed {
    return _systemOverlaySuppressed;
}

+ (void)setSystemOverlaySuppressed:(BOOL)suppressed {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setSystemOverlaySuppressed:suppressed]; });
        return;
    }
    if (_systemOverlaySuppressed == suppressed) return;
    _systemOverlaySuppressed = suppressed;

    if (suppressed) {
        if (_sharedInstance) {
            _sharedWindowWasHidden = _sharedInstance.hidden;
            _sharedInstance.hidden = YES;
        }
        if (_keyboardWindow) {
            _keyboardWindowWasHidden = _keyboardWindow.hidden;
            _keyboardWindow.hidden = YES;
        }
    } else {
        if (_sharedInstance) _sharedInstance.hidden = _sharedWindowWasHidden;
        if (_keyboardWindow) _keyboardWindow.hidden = _keyboardWindowWasHidden;
    }
    [[MWSidebar sharedSidebar] systemOverlayVisibilityDidChange];
}

- (instancetype)init {
    UIWindowScene *scene = MWMainWindowScene();

    if (scene) {
        self = [super initWithWindowScene:scene];
    } else {
        self = [super initWithFrame:[UIScreen mainScreen].bounds];
    }

    if (self && UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        _rotatingHost = [[MWPassthroughView alloc] initWithFrame:self.bounds];
        [self addSubview:_rotatingHost];
        UIDevice *device = UIDevice.currentDevice;
        [device beginGeneratingDeviceOrientationNotifications];
        _phoneOrientation = MWPhoneOrientation(device.orientation, scene.interfaceOrientation);
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(deviceOrientationDidChange:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (instancetype)initWithNoRotation {
    UIWindowScene *scene = _sharedInstance.windowScene ?: MWMainWindowScene();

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

- (void)dealloc {
    if (_rotatingHost) {
        [[NSNotificationCenter defaultCenter] removeObserver:self];
        [UIDevice.currentDevice endGeneratingDeviceOrientationNotifications];
    }
}

- (void)mw_layoutPhoneHost {
    if (!_rotatingHost) return;
    UIInterfaceOrientation base = self.windowScene.interfaceOrientation;
    UIInterfaceOrientation target = _phoneOrientation ?: base;
    // Compensate for any rotation UIKit already applied to this scene.
    CGAffineTransform rotation = CGAffineTransformConcat(MWOrientationTransform(target),
                                                       CGAffineTransformInvert(MWOrientationTransform(base)));
    CGSize size = self.bounds.size;
    if (rotation.b != 0) size = CGSizeMake(size.height, size.width);
    _rotatingHost.bounds = (CGRect){ CGPointZero, size };
    _rotatingHost.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    _rotatingHost.transform = rotation;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self != _sharedInstance) return; // exclude the keyboard window
    [self mw_layoutPhoneHost];
    [MWPassthroughWindow notifyHostBoundsChanged];
}

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    if (self == _sharedInstance) [self setNeedsLayout];
}

- (void)deviceOrientationDidChange:(NSNotification *)notification {
    UIInterfaceOrientation next = MWPhoneOrientation(UIDevice.currentDevice.orientation, _phoneOrientation);
    if (next == _phoneOrientation) return;
    _phoneOrientation = next;
    [UIView animateWithDuration:0.25 delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        [self mw_layoutPhoneHost];
        // A direct landscape-left to landscape-right change preserves the bounds
        // but moves the separate sidebar window to the opposite physical edge.
        [MWPassthroughWindow notifyHostBoundsChanged];
        [self->_rotatingHost layoutIfNeeded];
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
    return window->_rotatingHost ?: window.rootViewController.view ?: (UIView *)window;
}

+ (UIInterfaceOrientation)hostOrientation {
    MWPassthroughWindow *window = [self sharedInstance];
    if (window && window->_phoneOrientation) return window->_phoneOrientation;
    return window.windowScene.interfaceOrientation ?: UIInterfaceOrientationPortrait;
}

+ (UIEdgeInsets)hostSafeAreaInsets {
    MWPassthroughWindow *window = [self sharedInstance];
    UIView *host = [self hostView];
    if (!window || !window->_rotatingHost) return host.safeAreaInsets;
    // Rotate the usable rect along with the content, including the notch.
    CGRect safe = [window convertRect:UIEdgeInsetsInsetRect(window.bounds, window.safeAreaInsets) toView:host];
    return UIEdgeInsetsMake(MAX(0, CGRectGetMinY(safe)), MAX(0, CGRectGetMinX(safe)),
                            MAX(0, CGRectGetMaxY(host.bounds) - CGRectGetMaxY(safe)),
                            MAX(0, CGRectGetMaxX(host.bounds) - CGRectGetMaxX(safe)));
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
        if (sid.length && [w.scene respondsToSelector:@selector(identifier)] && [sid isEqualToString:w.scene.identifier]) return w;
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
