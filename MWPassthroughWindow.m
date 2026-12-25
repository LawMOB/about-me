#import "MWPassthroughWindow.h"
#import "MWWindowView.h"
#import "MWWindowLayout.h"
#import "MWDock.h"
#import "MWSidebar.h"

static MWPassthroughWindow *_sharedInstance = nil;
static NSMutableArray *_windowedIDs = nil;
static MWPassthroughWindow *_keyboardWindow = nil;
static __weak UIView *_keyboardView;
static MWPresentation _presentation = MWLocked; // start hidden until the initial lock check
static UIWindowLevel _panelLevel;

@implementation MWPassthroughView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *view = [super hitTest:point withEvent:event];
    return (view == self) ? nil : view;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self == _sharedInstance.rootViewController.viewIfLoaded) [MWPassthroughWindow notifyHostBoundsChanged];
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
    BOOL _observingDevice;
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
    instance.hidden = _presentation == MWLocked;
    instance.userInteractionEnabled = _presentation == MWInteractive;
    [instance mw_layoutPhoneHost];
}

+ (void)refreshFullscreenWindowLevel {
    UIWindow *window = _sharedInstance;
    if (!window) return;
    UIWindowLevel level = UIWindowLevelAlert - 1;
    if (_presentation != MWInteractive) {
        // Keep the scene attached, below even a panel with a custom level.
        level = MIN(UIWindowLevelNormal + 1, _panelLevel - 1);
    } else {
        for (UIView *view in [self hostView].subviews) {
            if (![view isKindOfClass:MWWindowView.class]) continue;
            MWWindowView *app = (MWWindowView *)view;
            if (app.isOpen && app.isFullscreen && !app.isMinimized) {
                level = UIWindowLevelStatusBar - 1;
                break;
            }
        }
    }
    if (window.windowLevel != level) window.windowLevel = level;
}

+ (BOOL)isSystemOverlaySuppressed {
    return _presentation != MWInteractive;
}

+ (void)setScreenLocked:(BOOL)locked coverSheet:(BOOL)cover controlCenter:(BOOL)control
       belowWindowLevel:(UIWindowLevel)level {
    MWPresentation next = MWPresentationForSurfaces(_presentation, locked, cover, control);
    if (next == _presentation && (next != MWBehindPanel || level == _panelLevel)) return;
    BOOL wasBlocked = [self isSystemOverlaySuppressed];
    _presentation = next;
    _panelLevel = level;
    BOOL blocked = [self isSystemOverlaySuppressed];
    _sharedInstance.userInteractionEnabled = !blocked;
    _keyboardWindow.userInteractionEnabled = !blocked;
    if (blocked) _keyboardWindow.hidden = YES;
    if (next == MWLocked) _sharedInstance.hidden = YES;
    [self refreshFullscreenWindowLevel];
    if (next != MWLocked) _sharedInstance.hidden = NO;
    if (blocked != wasBlocked) [[MWSidebar sharedSidebar] systemOverlayVisibilityDidChange];
    if (!blocked) {
        [_keyboardWindow mw_layoutPhoneHost];
        _keyboardWindow.hidden = !_keyboardView.superview;
    }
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
        _observingDevice = YES;
        _phoneOrientation = MWPhoneOrientation(device.orientation, scene.interfaceOrientation);
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(deviceOrientationDidChange:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (instancetype)initForKeyboard {
    UIWindowScene *scene = _sharedInstance.windowScene ?: MWMainWindowScene();
    if (scene) self = [super initWithWindowScene:scene];
    else self = [super initWithFrame:UIScreen.mainScreen.bounds];
    if (self) {
        self.frame = _sharedInstance.frame;
        self.backgroundColor = UIColor.clearColor;
        self.windowLevel = UIWindowLevelAlert + 1000;
        _rotatingHost = [[MWPassthroughView alloc] initWithFrame:self.bounds];
        [self addSubview:_rotatingHost];
    }
    return self;
}

+ (void)attachKeyboardView:(UIView *)view orientation:(UIInterfaceOrientation)orientation {
    if (!view) return;
    if (!_keyboardWindow) _keyboardWindow = [[self alloc] initForKeyboard];
    if (!_keyboardWindow) return;
    if (_keyboardView != view) [self detachKeyboardView:_keyboardView];
    _keyboardView = view;
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self updateKeyboardView:view orientation:orientation];
    [_keyboardWindow->_rotatingHost addSubview:view];
    _keyboardWindow.userInteractionEnabled = ![self isSystemOverlaySuppressed];
    _keyboardWindow.hidden = [self isSystemOverlaySuppressed];
}

+ (void)updateKeyboardView:(UIView *)view orientation:(UIInterfaceOrientation)orientation {
    // Only the currently mounted keyboard can change the shared window.
    if (!view || view != _keyboardView || !_keyboardWindow) return;
    UIInterfaceOrientation host = [self hostOrientation];
    _keyboardWindow->_phoneOrientation = UIInterfaceOrientationIsLandscape(host) ? host : (orientation ?: host);
    [_keyboardWindow mw_layoutPhoneHost];
}

+ (void)detachKeyboardView:(UIView *)view {
    if (!view) return;
    [view removeFromSuperview];
    if (view != _keyboardView) return;
    _keyboardView = nil;
    _keyboardWindow.hidden = YES;
}

// Same trick PullOver Pro uses: a secure context is routed touches ahead of the foreground app,
// so swipes on the sidebar line and taps on the backdrop never reach the app underneath.
- (BOOL)_shouldCreateContextAsSecure { return YES; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (_presentation != MWInteractive) return nil;
    UIView *view = [super hitTest:point withEvent:event];
    return (view == self) ? nil : view;
}

- (void)dealloc {
    if (_observingDevice) {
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
    if (self == _keyboardWindow) {
        UIView *keyboard = _keyboardView;
        if (keyboard && !CGRectEqualToRect(keyboard.frame, _rotatingHost.bounds)) {
            keyboard.frame = _rotatingHost.bounds;
            [keyboard setNeedsLayout];
        }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self mw_layoutPhoneHost];
    if (self == _sharedInstance) [MWPassthroughWindow notifyHostBoundsChanged];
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
+ (void)notifyUpdateLayersForManager:(id)manager {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self notifyUpdateLayersForManager:manager]; });
        return;
    }
    if (!manager || !_windowedIDs.count) return;
    static NSMutableSet *pending;
    if (!pending) pending = [NSMutableSet set];
    BOOL scheduled = pending.count != 0;
    [pending addObject:manager];
    if (scheduled) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        NSSet *changed = pending;
        pending = nil;
        for (UIView *view in [self hostView].subviews) {
            if (![view isKindOfClass:MWWindowView.class]) continue;
            MWWindowView *app = (MWWindowView *)view;
            if (app.isOpen && [app.scene respondsToSelector:@selector(layerManager)] &&
                [changed containsObject:app.scene.layerManager]) [app updateLayers];
        }
    });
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
