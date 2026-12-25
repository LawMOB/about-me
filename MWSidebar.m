#import "MWSidebar.h"
#import "MWPrefs.h"
#import "MWDock.h"
#import "MWPassthroughWindow.h"
#import "MWWindowView.h"
#import <QuartzCore/QuartzCore.h>
#import "MWTouch.h"
#import "MWWindowLayout.h"

#define MWS_LOG(fmt, ...) NSLog(@"[MiniStage][Sidebar] " fmt, ##__VA_ARGS__)

// Base strip inside the safe area. In landscape the touch window also reaches
// out to the physical edge, but only at the height of this strip.
#define MW_ZONE_W        28.0
#define MW_ZONE_H        (MW_HANDLE_H + 30.0)

// Everything below follows the "Sidebar size" / "Line size" sliders in Settings
static inline CGFloat MWPS(CGFloat v) { return v * [MWPrefs sidebarScale]; }
#define MW_HANDLE_W      MAX(2.0, 5.0 * [MWPrefs sidebarLineScale])     // visible line
#define MW_HANDLE_H      MAX(20.0, 78.0 * [MWPrefs sidebarLineScale])
#define MW_PANEL_W       MWPS(68.0)
#define MW_ITEM          MWPS(48.0)
#define MW_ITEM_GAP      MWPS(12.0)
#define MW_PANEL_PAD     MWPS(10.0)
#define MW_PANEL_MARGIN  8.0
#define MW_SECTION_GAP   MWPS(10.0)

// Small window that only covers the edge line. Because the window itself is only as big as the line,
// the system routes touches there to us (not to the app underneath).
@interface MWSidebarZoneWindow : UIWindow
@end
@implementation MWSidebarZoneWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if ([MWPassthroughWindow isSystemOverlaySuppressed]) return nil;
    return [super hitTest:point withEvent:event];
}
- (BOOL)_shouldCreateContextAsSecure { return YES; }     // see MWPassthroughWindow
@end

// The touch zone rotates with the host so both raw touches and the edge pan
// measure inward travel and release velocity along the same local axis.
@interface MWSidebarZone : UIView
@property (nonatomic) BOOL tracking;
@property (nonatomic) BOOL holdEnabled;
@property (nonatomic, assign) BOOL inwardIsPositive;     // YES when the sidebar is on the left edge
@property (nonatomic, copy) void (^onBegin)(void);
@property (nonatomic, copy) void (^onDrag)(CGFloat inward, BOOL ended, CGFloat velocity);
@end

@implementation MWSidebarZone {
    CGPoint _start;
    CGFloat _last, _velocity, _maxInward;
    NSTimeInterval _lastT;
    BOOL _active;
}
- (CGFloat)mw_inward:(UITouch *)t {
    CGFloat dx = [t locationInView:self].x - _start.x;
    return self.inwardIsPositive ? dx : -dx;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = [touches anyObject];
    _tracking = YES;
    _start = [t locationInView:self];
    _last = 0; _velocity = 0; _maxInward = 0; _active = NO;
    _lastT = t.timestamp;
    if (self.onBegin) self.onBegin();
}
- (void)mw_trackTouch:(UITouch *)t {
    if (!_tracking) return;
    CGFloat inward = [self mw_inward:t];
    NSTimeInterval dt = t.timestamp - _lastT;
    if (dt > 0.001) {
        CGFloat inst = (inward - _last) / dt;
        _velocity = _velocity * 0.6 + inst * 0.4;          // smoothed
        _lastT = t.timestamp;
    }
    _last = inward;
    _maxInward = MAX(_maxInward, inward);
    if (!_active && inward > (self.holdEnabled ? 8.0 : 3.0)) _active = YES;
    if (_active && self.onDrag) self.onDrag(MAX(0, inward), NO, _velocity);
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self mw_trackTouch:touches.anyObject];
}
- (void)mw_finish {
    if (!_tracking) return;
    _tracking = NO;
    if (!_active && _maxInward > 2.0) { _active = YES; if (self.onDrag) self.onDrag(MAX(0, _last), NO, _velocity); }
    if (_active) {
        _active = NO;
        if (self.onDrag) self.onDrag(MAX(0, _last), YES, _velocity);
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    // A short flick can finish between move events, especially at a screen edge.
    UITouch *touch = touches.anyObject;
    if (touch && [self mw_inward:touch] != _last) [self mw_trackTouch:touch];
    [self mw_finish];
}
// The system can cancel touches that start right on the screen edge: keep a drag that already started.
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self mw_finish]; }
@end

// Full-screen catcher behind the open panel: any touch outside the panel closes it.
@interface MWSidebarBackdrop : UIView
@property (nonatomic, copy) void (^onTouch)(void);
@end

@implementation MWSidebarBackdrop
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    MWS_LOG(@"backdrop touch -> close");
    if (self.onTouch) self.onTouch();
}
@end

// Animate each icon and its status dot together, regardless of how many apps are running.
@interface MWSidebarButton : UIButton
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, strong) UIView *dot;
@property (nonatomic) CGFloat rowOffset;   // signed distance from the handle in icon rows
@end

@implementation MWSidebarButton
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    // The button itself may still be settling from the swipe.
    if (UIAccessibilityIsReduceMotionEnabled()) {
        self.imageView.transform = CGAffineTransformIdentity;
        return;
    }
    [UIView animateWithDuration:(highlighted ? 0.08 : 0.24) delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.imageView.transform = highlighted ? CGAffineTransformMakeScale(0.90, 0.90) : CGAffineTransformIdentity;
    } completion:nil];
}
@end

@implementation MWSidebar {
    MWSidebarBackdrop *_backdrop;      // catches touches outside the panel while it is open
    MWSidebarZone *_zone;              // invisible touch area on the edge
    UIScreenEdgePanGestureRecognizer *_edgePan;   // system-sanctioned edge swipe (works through the edge gesture gate)
    UIView *_handle;                   // the visible line
    UILongPressGestureRecognizer *_hold;
    UIView *_movePreview;              // the touch window stays still until release
    CGPoint _moveStart, _moveFinger;
    CGRect _moveTrack;
    BOOL _moving;
    MWSidebarZoneWindow *_zoneWindow;  // tiny window that owns the edge zone
    UIVisualEffectView *_panel;
    UIScrollView *_scroll;
    NSArray<MWSidebarButton *> *_items;
    NSUInteger _motionID;              // an interrupted close cannot hide a newer panel
    BOOL _reduceMotion;
    CGRect _pullStart, _pullEnd;       // capture geometry once per gesture
    UIInterfaceOrientation _zoneOrientation;
    BOOL _opened;
    BOOL _dragging;                    // panel is being pulled out by a finger (not committed yet)
    BOOL _panDriving;                  // the edge pan recognizer drives the drag (only if the raw zone touches did not)
    BOOL _zoneDriving;                 // the raw zone touches drive the drag
    BOOL _morphing;                    // panel frame is being animated / driven by a finger: layout must not touch it
    CFTimeInterval _preparedAt;        // items were built for the coming drag
    CGFloat _panelHeight, _pullRadius;
    NSString *_tappedBundleID;
    CGRect _tappedFrame;
    CFTimeInterval _tappedAt;
}

+ (instancetype)sharedSidebar {
    static MWSidebar *sidebar = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sidebar = [[self alloc] initWithFrame:CGRectZero]; });
    return sidebar;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    __weak MWSidebar *weakSelf = self;

    _backdrop = [[MWSidebarBackdrop alloc] init];
    // Same reason as the zone: a clear backdrop does not catch taps over a foreground app.
    MWMakeTouchable(_backdrop);   // no dim, nothing drawn
    _backdrop.hidden = YES;
    _backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _backdrop.onTouch = ^{ [weakSelf closeAnimated:YES]; };
    [self addSubview:_backdrop];

    _zone = [[MWSidebarZone alloc] init];
    // Fully transparent pixels are not routed to us while an app is in front (touches fall through to
    // the app). A near-invisible fill makes the whole zone a real touch target.
    MWMakeTouchable(_zone);
    _zone.onBegin = ^{ [weakSelf mw_prepare]; };
    _zone.onDrag = ^(CGFloat inward, BOOL ended, CGFloat velocity) {
        MWSidebar *sb = weakSelf;
        if (!sb || sb->_moving || sb->_panDriving) return;                  // one source at a time, never both
        sb->_zoneDriving = !ended;
        if (ended) [sb mw_endDragInward:inward velocity:velocity];
        else [sb mw_dragTo:inward];
    };

    _edgePan = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(mw_edgePan:)];
    _edgePan.edges = UIRectEdgeRight;
    _edgePan.delaysTouchesBegan = NO;
    _edgePan.cancelsTouchesInView = NO;      // the zone keeps receiving the touches and drives the pull itself
    [_zone addGestureRecognizer:_edgePan];

    _hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(mw_hold:)];
    _hold.minimumPressDuration = 0.38;
    _hold.allowableMovement = 8.0;
    _hold.cancelsTouchesInView = NO;
    _hold.delaysTouchesBegan = NO;
    _hold.delaysTouchesEnded = NO;
    _hold.enabled = NO;
    [_zone addGestureRecognizer:_hold];

    _handle = [[UIView alloc] init];
    _handle.userInteractionEnabled = NO;
    _handle.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.6];
    _handle.layer.shadowColor = [UIColor blackColor].CGColor;
    _handle.layer.shadowOpacity = 0.15;
    _handle.layer.shadowRadius = 2;
    _handle.layer.shadowOffset = CGSizeZero;
    [_zone addSubview:_handle];

    // A plain, theme-aware fill instead of a blur: the blur has nothing to sample over a hosted app and
    // showed up as a black rectangle in light mode (and flashed dark while fading).
    _panel = [[UIVisualEffectView alloc] initWithEffect:nil];
    _panel.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithRed:0.17 green:0.17 blue:0.18 alpha:0.96]
            : [UIColor colorWithRed:0.97 green:0.97 blue:0.98 alpha:0.96];
    }];
    _panel.clipsToBounds = YES;
    _panel.layer.cornerRadius = 24;   // re-scaled in layoutSubviews
    _panel.layer.cornerCurve = kCACornerCurveContinuous;
    _panel.layer.borderWidth = 0.5;
    _panel.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.25].CGColor;
    _panel.hidden = YES;
    [self addSubview:_panel];

    _scroll = [[UIScrollView alloc] init];
    _scroll.showsVerticalScrollIndicator = NO;
    _scroll.alwaysBounceVertical = NO;
    _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [_panel.contentView addSubview:_scroll];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(prefsChanged)
                                                 name:MWPrefsDidChangeNotification object:nil];
    return self;
}

#pragma mark - Host

- (void)attachIfNeeded {
    UIView *host = [MWPassthroughWindow hostView];
    if (!host) return;
    if (self.superview != host) {
        self.frame = host.bounds;
        [host addSubview:self];
    }
    [self mw_ensureZoneWindow];
    [self reloadFromPrefs];
    [self raise];
}

- (void)mw_ensureZoneWindow {
    if (_zoneWindow) return;
    UIWindowScene *scene = self.window.windowScene;
    _zoneWindow = scene ? [[MWSidebarZoneWindow alloc] initWithWindowScene:scene]
                        : [[MWSidebarZoneWindow alloc] initWithFrame:CGRectZero];
    _zoneWindow.backgroundColor = [UIColor clearColor];
    _zoneWindow.windowLevel = UIWindowLevelAlert;            // just above the host window (Alert - 1)
    UIView *content = _zoneWindow;
    if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        UIViewController *vc = [[UIViewController alloc] init];
        vc.view.backgroundColor = [UIColor clearColor];
        _zoneWindow.rootViewController = vc;
        content = vc.view;
    }
    _zone.frame = content.bounds;
    [content addSubview:_zone];
    _zoneWindow.hidden = YES; // reloadFromPrefs reveals it after layout
}

- (void)raise {
    UIView *host = self.superview;
    if (host && host.subviews.lastObject != self) [host bringSubviewToFront:self];
}

- (void)hostBoundsDidChange {
    if (!self.superview) return;
    if (!CGRectEqualToRect(self.frame, self.superview.bounds)) {
        [self mw_cancelPull];
        self.frame = self.superview.bounds;
    }
    [self setNeedsLayout];
}

#pragma mark - Hold to reposition

- (CGRect)mw_moveTrack {
    CGRect safe = UIEdgeInsetsInsetRect(self.bounds, [MWPassthroughWindow hostSafeAreaInsets]);
    return MWSidebarTrack(safe, MW_ZONE_H);
}

- (void)mw_cancelMove {
    _moving = NO;
    [_movePreview removeFromSuperview];
    _movePreview = nil;
    _handle.hidden = NO;
    // Also disarm a hold that has not reached its recognition time yet.
    if (_hold.enabled && (_hold.state == UIGestureRecognizerStatePossible ||
                          _hold.state == UIGestureRecognizerStateBegan ||
                          _hold.state == UIGestureRecognizerStateChanged)) {
        _hold.enabled = NO;
        _hold.enabled = _zone.holdEnabled;
    }
}

- (void)mw_hold:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateCancelled || gesture.state == UIGestureRecognizerStateFailed ||
        self.hidden || [MWPassthroughWindow isSystemOverlaySuppressed]) {
        if (_moving) [self mw_cancelMove];
        return;
    }
    // This small window and the host have the same rotation. Only move a visual
    // copy while tracking: moving the window itself would change the touch origin.
    CGPoint finger = [gesture locationInView:_zone];
    if (gesture.state == UIGestureRecognizerStateBegan) {
        if (_opened || _dragging || _panDriving || _zoneDriving || !_zone.holdEnabled) return;
        _moving = YES;
        _zone.tracking = NO;
        _preparedAt = 0;
        _moveFinger = finger;
        _moveTrack = [self mw_moveTrack];
        CGRect handle = [self mw_handleRectInHost];
        _moveStart = CGPointMake(CGRectGetMidX(handle), CGRectGetMidY(handle));
        _handle.hidden = YES;
        [self raise];
        _movePreview = [[UIView alloc] initWithFrame:handle];
        _movePreview.userInteractionEnabled = NO;
        _movePreview.backgroundColor = UIColor.whiteColor;
        _movePreview.layer.cornerRadius = handle.size.width / 2;
        _movePreview.layer.shadowColor = UIColor.blackColor.CGColor;
        _movePreview.layer.shadowOpacity = 0.45;
        _movePreview.layer.shadowRadius = 4;
        _movePreview.layer.shadowOffset = CGSizeZero;
        _movePreview.transform = CGAffineTransformMakeScale(1.5, 1);
        [self addSubview:_movePreview];
        return;
    }
    if (!_moving) return;
    CGFloat x = _moveStart.x + finger.x - _moveFinger.x;
    CGFloat y = _moveStart.y + finger.y - _moveFinger.y;
    CGFloat inset = _movePreview.bounds.size.width / 2 + 2;
    x = MAX(CGRectGetMinX(_moveTrack) + inset, MIN(x, CGRectGetMaxX(_moveTrack) - inset));
    y = MAX(CGRectGetMinY(_moveTrack), MIN(y, CGRectGetMaxY(_moveTrack)));
    _movePreview.center = CGPointMake(x, y);
    if (gesture.state != UIGestureRecognizerStateEnded) return;

    CGFloat touchX = _moveStart.x + finger.x - _handle.center.x;
    BOOL left = touchX < CGRectGetMidX(self.bounds);
    CGFloat prior = [MWPrefs sidebarOffset];
    CGFloat offset = fabs(y - _moveStart.y) < 1 ? prior : MWSidebarOffset(_moveTrack, y, prior);
    [self mw_cancelMove];
    if (left == _zone.inwardIsPositive && offset == prior) return;
    [MWPrefs saveSidebarOnLeft:left offset:offset];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self pulseHandle];
}

// A rotation or system overlay can interrupt a swipe without delivering its
// last touch. Disarm both sources before the old touch coordinates go stale.
- (void)mw_cancelPull {
    if (_zone.tracking || _moving) [self mw_cancelMove];
    if (!_zone.tracking && !_panDriving && !_zoneDriving && !_dragging) return;
    _zone.tracking = NO;
    _panDriving = _zoneDriving = NO;
    _edgePan.enabled = NO;
    _edgePan.enabled = YES;
    if (!_dragging) return;
    _dragging = _morphing = NO;
    _panel.hidden = YES;
    _handle.alpha = 1;
}

- (void)systemOverlayVisibilityDidChange {
    [self reloadFromPrefs];
}

- (void)prefsChanged {
    [self reloadFromPrefs];
}

- (void)reloadFromPrefs {
    BOOL enabled = ![MWPassthroughWindow isSystemOverlaySuppressed] && [MWPrefs sidebarEnabled];
    if (_moving) [self mw_cancelMove];
    _zone.holdEnabled = enabled && [MWPrefs sidebarHoldToMove];
    _hold.enabled = _zone.holdEnabled;
    self.hidden = !enabled;
    _zoneWindow.userInteractionEnabled = enabled;
    if (!enabled) {
        // The line is a separate UIWindow. Cancel both touch sources and
        // discard any partly presented panel, even during its spring animation.
        _zoneWindow.hidden = YES;
        ++_motionID;
        _tappedBundleID = nil;
        [self mw_cancelPull];
        _opened = _morphing = NO;
        _preparedAt = 0;
        _panel.hidden = _backdrop.hidden = YES;
        [_panel.layer removeAllAnimations];
        [_scroll.layer removeAllAnimations];
        [_backdrop.layer removeAllAnimations];
        [_handle.layer removeAllAnimations];
        _handle.transform = CGAffineTransformIdentity;
        _handle.alpha = 1;
        return;
    }
    if (_opened) [self mw_rebuildItems];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    _zoneWindow.hidden = _opened;
}

#pragma mark - Layout

- (BOOL)mw_onLeft {
    return [MWPrefs sidebarSide] == 0;
}

- (CGRect)mw_zoneFrame {
    CGRect safe = UIEdgeInsetsInsetRect(self.bounds, [MWPassthroughWindow hostSafeAreaInsets]);
    CGFloat height = MIN(MW_ZONE_H, MAX(0, safe.size.height));
    CGRect track = MWSidebarTrack(safe, height);
    CGFloat y = round(track.origin.y + track.size.height * [MWPrefs sidebarOffset] - height / 2.0);
    CGFloat x = [self mw_onLeft] ? CGRectGetMinX(track) : CGRectGetMaxX(track) - MW_ZONE_W;
    return CGRectMake(x, y, MW_ZONE_W, height);
}

- (CGRect)mw_openPanelFrame {
    CGSize s = self.bounds.size;
    UIEdgeInsets in = [MWPassthroughWindow hostSafeAreaInsets];
    CGFloat minY = in.top + 10.0;
    CGFloat maxY = s.height - in.bottom - 10.0;
    CGFloat h = MIN(_panelHeight, MAX(0, maxY - minY));
    CGFloat midY = CGRectGetMidY([self mw_zoneFrame]);
    CGFloat y = MAX(minY, MIN(midY - h / 2.0, maxY - h));
    CGFloat x = [self mw_onLeft] ? in.left + MW_PANEL_MARGIN : s.width - in.right - MW_PANEL_W - MW_PANEL_MARGIN;
    return CGRectMake(round(x), round(y), MW_PANEL_W, round(h));
}

- (void)layoutSubviews {
    [super layoutSubviews];

    _backdrop.frame = self.bounds;
    CGRect zf = [self mw_zoneFrame];
    BOOL left = [self mw_onLeft];
    if (_zoneWindow && self.window && !CGRectIsEmpty(zf)) {
        // Keep the line and panel clear of the notch. Only the hit window spans
        // the gap to the edge, so a swipe starting outside the line reaches us.
        CGRect hit = zf;
        CGFloat width = self.bounds.size.width;
        if (width > self.bounds.size.height) {
            CGFloat reach = left ? CGRectGetMaxX(zf) : width - CGRectGetMinX(zf);
            hit.size.width = MIN(width, MAX(36.0, reach));
            hit.origin.x = left ? 0 : width - hit.size.width;
        }
        id<UICoordinateSpace> space = self.window.windowScene.coordinateSpace ?: self.window.screen.coordinateSpace;
        CGRect screenRect = [self convertRect:hit toCoordinateSpace:space];
        CGAffineTransform rotation = self.superview.transform;
        UIInterfaceOrientation orientation = [MWPassthroughWindow hostOrientation];
        if (_zoneOrientation != orientation || _zone.inwardIsPositive != left ||
            (_moving && !CGRectEqualToRect(_moveTrack, [self mw_moveTrack])) ||
            !CGSizeEqualToSize(_zone.bounds.size, hit.size) ||
            !CGAffineTransformEqualToTransform(_zone.transform, rotation)) {
            [self mw_cancelPull];
            _tappedBundleID = nil;
            // Settle an interrupted release in the new host coordinates immediately.
            if (_morphing) {
                ++_motionID;
                _morphing = NO;
                [_panel.layer removeAllAnimations];
                [_scroll.layer removeAllAnimations];
                [_handle.layer removeAllAnimations];
                _panel.hidden = !_opened;
                _handle.alpha = 1;
            }
        }
        _zoneOrientation = orientation;
        _zone.inwardIsPositive = left;
        if (!CGRectEqualToRect(_zoneWindow.frame, screenRect)) _zoneWindow.frame = screenRect;
        [_zoneWindow layoutIfNeeded];
        _zone.bounds = (CGRect){ CGPointZero, hit.size };
        _zone.center = CGPointMake(CGRectGetMidX(_zone.superview.bounds), CGRectGetMidY(_zone.superview.bounds));
        _zone.transform = rotation;

        // The system gesture recognizer uses the screen's edge, even though the
        // raw touches delivered to the zone use its rotated local coordinates.
        CGPoint outward = CGPointApplyAffineTransform(CGPointMake(left ? -1 : 1, 0), rotation);
        UIRectEdge edge = fabs(outward.x) > fabs(outward.y)
            ? (outward.x < 0 ? UIRectEdgeLeft : UIRectEdgeRight)
            : (outward.y < 0 ? UIRectEdgeTop : UIRectEdgeBottom);
        if (_edgePan.edges != edge) _edgePan.edges = edge;

        CGRect handle = CGRectOffset([self mw_handleRectInZone:zf], zf.origin.x - hit.origin.x, 0);
        // A pulse may still be scaling the handle; frame is undefined under a transform.
        _handle.bounds = (CGRect){ CGPointZero, handle.size };
        _handle.center = CGPointMake(CGRectGetMidX(handle), CGRectGetMidY(handle));
        _handle.layer.cornerRadius = MIN(handle.size.width, handle.size.height) / 2.0;
    }
    if (!_morphing) _panel.layer.cornerRadius = MWPS(24.0);

    if (_opened && !_morphing) {
        _panel.frame = [self mw_openPanelFrame];
        _scroll.frame = _panel.bounds;
    }
}

// Use the same handle geometry for hit testing, panel morphing and window animations.
- (CGRect)mw_handleRectInZone:(CGRect)zone {
    CGFloat w = MW_HANDLE_W, h = MIN(MW_HANDLE_H, zone.size.height);
    return CGRectMake([self mw_onLeft] ? 2.0 : zone.size.width - w - 2.0,
                      (zone.size.height - h) / 2.0, w, h);
}

- (CGRect)mw_handleRectInHost {
    CGRect zone = [self mw_zoneFrame];
    return CGRectOffset([self mw_handleRectInZone:zone], zone.origin.x, zone.origin.y);
}

- (CGRect)minimizeRect {
    if (!self.hidden && self.superview) return [self mw_handleRectInHost];
    CGRect host = self.superview.bounds;
    return CGRectMake(CGRectGetMidX(host), CGRectGetMaxY(host) + 40, 0, 0);
}

// A launch can finish after the panel has collapsed. Never rebuild an invisible
// list for a launch from the switcher or home screen.
- (CGRect)launchRectForBundleID:(NSString *)bundleID {
    if ([_tappedBundleID isEqualToString:bundleID]) {
        _tappedBundleID = nil;
        if (!self.hidden && CACurrentMediaTime() - _tappedAt < 4.0 && !CGRectIsEmpty(_tappedFrame))
            return _tappedFrame;
    }
    return [self minimizeRect];
}

// Only the edge handle (and, while open, the panel / backdrop) take touches; everything else falls through.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.01 || [MWPassthroughWindow isSystemOverlaySuppressed]) return nil;
    if (!_opened) return nil;      // the edge zone lives in its own small window
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}

- (void)mw_edgePan:(UIScreenEdgePanGestureRecognizer *)g {
    if (self.hidden || [MWPassthroughWindow isSystemOverlaySuppressed] || _zoneDriving || _moving) return;                // the raw touches already drive the pull
    BOOL left = _zone.inwardIsPositive;
    CGFloat tx = [g translationInView:g.view].x;
    CGFloat vx = [g velocityInView:g.view].x;
    CGFloat inward = MAX(0, left ? tx : -tx);
    CGFloat inwardV = left ? vx : -vx;
    switch (g.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            _panDriving = YES;
            [self mw_dragTo:inward];
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            if (_panDriving) { _panDriving = NO; [self mw_endDragInward:inward velocity:inwardV]; }
            break;
        default: break;
    }
}

#pragma mark - Items

- (NSArray<NSString *> *)mw_installedOnly:(NSArray<NSString *> *)ids {
    Class ctrl = NSClassFromString(@"SBApplicationController");
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *bid in ids) {
        id app = ctrl ? [[ctrl sharedInstance] applicationWithBundleIdentifier:bid] : nil;
        if (app && ![out containsObject:bid]) [out addObject:bid];
    }
    return out;
}

- (void)mw_rebuildItems {
    for (UIView *v in [_scroll.subviews copy]) [v removeFromSuperview];

    NSInteger source = [MWPrefs sidebarSource];            // 0 both, 1 favorites, 2 recent
    NSArray<NSString *> *favs = (source == 2) ? @[] : [self mw_installedOnly:[MWPrefs favorites]];
    NSMutableArray<NSString *> *recents = [NSMutableArray array];
    // Minimized windows live here now (the dock was removed): always listed, never trimmed.
    NSUInteger minimizedCount = 0;
    for (NSString *bid in [MWPassthroughWindow minimizedBundleIDs]) {
        if ([favs containsObject:bid]) continue;
        [recents addObject:bid];
        minimizedCount++;
    }
    if (source != 1) {
        for (NSString *bid in MWRecentBundleIDs((NSUInteger)[MWPrefs sidebarRecentCount] + favs.count + minimizedCount)) {
            if ([bid isEqualToString:@"com.apple.springboard"] || [favs containsObject:bid] || [recents containsObject:bid]) continue;
            if ((NSInteger)recents.count >= MAX([MWPrefs sidebarRecentCount], (NSInteger)minimizedCount)) break;
            [recents addObject:bid];
        }
    }

    NSMutableArray<MWSidebarButton *> *items = [NSMutableArray array];
    __block CGFloat y = MW_PANEL_PAD;
    CGFloat x = (MW_PANEL_W - MW_ITEM) / 2.0;

    void (^addApps)(NSArray<NSString *> *) = ^(NSArray<NSString *> *ids) {
        for (NSString *bid in ids) {
            MWSidebarButton *b = [MWSidebarButton buttonWithType:UIButtonTypeCustom];
            b.bundleID = bid;
            b.frame = CGRectMake(x, y, MW_ITEM, MW_ITEM);
            b.clipsToBounds = YES;
            b.layer.cornerRadius = MW_ITEM * 0.225;
            b.layer.cornerCurve = kCACornerCurveContinuous;
            b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
            b.contentVerticalAlignment = UIControlContentVerticalAlignmentFill;
            b.imageView.contentMode = UIViewContentModeScaleAspectFit;
            [b setImage:MWIconForBundleID(bid) forState:UIControlStateNormal];
            [b addTarget:self action:@selector(appTapped:) forControlEvents:UIControlEventTouchUpInside];
            [_scroll addSubview:b];
            [items addObject:b];

            // Dot under the icon: this app still has a window (brighter) or a minimized one (dimmer)
            MWWindowView *existing = [MWPassthroughWindow windowViewForBundleID:bid];
            if (existing) {
                CGFloat d = 5.0;
                UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(x + (MW_ITEM - d) / 2.0, y + MW_ITEM + MAX(1.5, (MW_ITEM_GAP - d) / 2.0), d, d)];
                dot.layer.cornerRadius = d / 2.0;
                dot.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:existing.isMinimized ? 0.45 : 0.9];
                dot.userInteractionEnabled = NO;
                b.dot = dot;
                [_scroll addSubview:dot];
            }
            y += MW_ITEM + MW_ITEM_GAP;
        }
    };

    addApps(favs);
    if (favs.count && recents.count) {
        y += MW_SECTION_GAP / 2.0 - MW_ITEM_GAP / 2.0 + 2.0;
        UIView *line = [[UIView alloc] initWithFrame:CGRectMake(MWPS(16.0), y, MW_PANEL_W - MWPS(32.0), 1.0 / MAX([UIScreen mainScreen].scale, 1.0))];
        line.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.5];
        [_scroll addSubview:line];
        y += MW_SECTION_GAP;
    }
    addApps(recents);

    NSUInteger count = favs.count + recents.count;
    CGFloat contentH = count ? (y - MW_ITEM_GAP + MW_PANEL_PAD) : 0;
    _scroll.contentSize = CGSizeMake(MW_PANEL_W, contentH);
    _items = items;
    _panelHeight = contentH;
}

#pragma mark - Open / close (pull out, spring in)

// How far the finger has to travel for the panel to be fully out.
- (CGFloat)mw_travel { return _pullEnd.size.width + 24.0 + MW_PANEL_MARGIN; }

// Finger distance -> how far the panel has been pulled. 1:1 up to the open position, then it stretches
// against a rubber band (so pulling further feels elastic instead of hitting a wall).
- (CGFloat)mw_pullForFingerDistance:(CGFloat)d {
    CGFloat T = [self mw_travel];
    if (d <= T) return d;
    return T + 26.0 * (1.0 - exp(-(d - T) / 46.0));
}

// Builds the icons as soon as a finger lands on the edge, so the first frames of the pull are not spent on that.
- (void)mw_prepare {
    if (_opened || _dragging || _morphing || self.hidden) return;
    [self mw_rebuildItems];
    _preparedAt = CACurrentMediaTime();
}

// The nearest row leads, with the rows above and below fanning out from it.
static void MWRevealRow(MWSidebarButton *button, CGFloat progress, BOOL left) {
    CGFloat rest = 1.0 - progress;
    CGFloat size = button.bounds.size.width;
    CGFloat dx = (left ? -1.0 : 1.0) * size * 0.32 * rest;
    CGFloat dy = -MAX(-3.0, MIN(3.0, button.rowOffset)) * size * 0.16 * rest;
    CGFloat scale = 1.0 - 0.44 * rest;
    button.alpha = progress;
    button.transform = CGAffineTransformMake(scale, 0, 0, scale, dx, dy);
    UIView *dot = button.dot;
    if (dot) {
        dot.alpha = progress;
        dy -= (dot.center.y - button.center.y) * (1.0 - scale);
        dot.transform = CGAffineTransformMake(scale, 0, 0, scale, dx, dy);
    }
}

// The edge line itself is pulled out: it follows the finger, stretches and grows into the panel (width, height,
// corner radius and position all morph from the line to the panel). Icons pop in near the end of the pull.
- (void)mw_applyPull:(CGFloat)pull {
    CGFloat T = [self mw_travel];
    CGFloat p = MAX(0, MIN(1, pull / T));
    CGFloat over = MAX(0, pull - T);
    CGRect H = _pullStart, F = _pullEnd;
    BOOL left = _zone.inwardIsPositive;

    if (_reduceMotion) {
        _panel.alpha = MIN(1.0, p * 2.0);
        _handle.alpha = 1.0 - _panel.alpha;
        return;
    }
    CGFloat q = MIN(1.0, p / 0.86);
    CGFloat e = 1.0 - (1.0 - q) * (1.0 - q);                 // fast at first: the line reacts immediately
    CGFloat w = H.size.width + (F.size.width - H.size.width) * e + over * 0.8;
    CGFloat h = H.size.height + (F.size.height - H.size.height) * e;
    CGFloat cy = CGRectGetMidY(H) + (CGRectGetMidY(F) - CGRectGetMidY(H)) * e;
    CGFloat x = left ? (H.origin.x + (F.origin.x - H.origin.x) * e)
                     : (CGRectGetMaxX(H) + (CGRectGetMaxX(F) - CGRectGetMaxX(H)) * e) - w;

    _panel.frame = CGRectMake(x, cy - h / 2.0, w, h);
    CGFloat r0 = H.size.width / 2.0, r1 = _pullRadius;
    _panel.layer.cornerRadius = MIN(MIN(w, h) / 2.0, r0 + (r1 - r0) * e);
    _scroll.frame = CGRectMake((w - F.size.width) / 2.0, (h - F.size.height) / 2.0, F.size.width, F.size.height);

    CGFloat cross = MIN(1.0, p * 4.0);                       // line -> panel crossfade
    _panel.alpha = cross;
    _handle.alpha = 1.0 - cross;

    for (MWSidebarButton *item in _items) {
        CGFloat phase = 0.05 * MIN(5.0, fabs(item.rowOffset));
        CGFloat t = MAX(0.0, MIN(1.0, (p - 0.22 - phase) / 0.53));
        MWRevealRow(item, t * t * (3.0 - 2.0 * t), left);
    }
}

- (BOOL)mw_beginDrag {
    if (_opened || _dragging || _moving || self.hidden || [MWPassthroughWindow isSystemOverlaySuppressed]) return NO;
    if (CACurrentMediaTime() - _preparedAt > 3.0) [self mw_rebuildItems];
    _preparedAt = 0;
    if (_panelHeight < 1) return NO;                        // nothing to show
    ++_motionID;
    _reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    _dragging = YES;
    _morphing = YES;
    MWS_LOG(@"drag begin");
    _backdrop.hidden = YES;
    _panel.hidden = NO;
    // A second swipe can interrupt the previous snap-back immediately.
    [_panel.layer removeAllAnimations];
    [_scroll.layer removeAllAnimations];
    [_handle.layer removeAllAnimations];
    [_backdrop.layer removeAllAnimations];
    _scroll.alpha = 1;
    _panel.transform = CGAffineTransformIdentity;
    [self raise];
    [self layoutIfNeeded];
    if (!_dragging) return NO;
    _pullStart = [self mw_handleRectInHost];
    _pullEnd = [self mw_openPanelFrame];
    _pullRadius = MWPS(24.0);
    _scroll.frame = (CGRect){ CGPointZero, _pullEnd.size };
    CGFloat origin = CGRectGetMidY(_pullStart) - _pullEnd.origin.y + _scroll.contentOffset.y;
    CGFloat pitch = MW_ITEM + MW_ITEM_GAP;
    for (MWSidebarButton *item in _items) item.rowOffset = (item.center.y - origin) / pitch;
    if (_reduceMotion) {
        _panel.frame = _pullEnd;
        _panel.layer.cornerRadius = _pullRadius;
    }
    [self mw_applyPull:0];
    return YES;
}

- (void)mw_dragTo:(CGFloat)inward {
    if (!_dragging && ![self mw_beginDrag]) return;
    [self mw_applyPull:[self mw_pullForFingerDistance:inward]];
}

- (void)mw_finishOpenAnimated:(BOOL)animated velocity:(CGFloat)velocity {
    _dragging = NO;
    _opened = YES;
    NSUInteger motion = ++_motionID;
    _zoneWindow.hidden = YES;
    _backdrop.hidden = NO;
    _backdrop.alpha = 1;
    CGRect frame = [self mw_openPanelFrame];
    UIViewAnimationOptions options = UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState;
    void (^expand)(void) = ^{
        self->_panel.frame = frame;
        self->_panel.alpha = 1;
        self->_panel.layer.cornerRadius = MWPS(24.0);
        self->_scroll.frame = (CGRect){ CGPointZero, frame.size };
    };
    void (^settled)(BOOL) = ^(BOOL finished) {
        if (motion != self->_motionID || !self->_opened) return;
        self->_morphing = NO;
        self->_panel.frame = [self mw_openPanelFrame];
        self->_scroll.frame = self->_panel.bounds;
    };
    if (!animated || _reduceMotion) {
        for (MWSidebarButton *item in _items) MWRevealRow(item, 1, NO);
        [UIView animateWithDuration:(animated ? 0.14 : 0) delay:0 options:options animations:expand completion:settled];
        return;
    }

    [UIView animateWithDuration:0.48 delay:0 usingSpringWithDamping:0.79 initialSpringVelocity:velocity
                        options:options animations:expand completion:settled];
    for (MWSidebarButton *item in _items) {
        if (item.alpha >= 1.0) continue;
        // Cap the delay on tall lists; a long pull already revealed most of the rows.
        NSTimeInterval delay = 0.018 * MIN(5.0, fabs(item.rowOffset)) * (1.0 - item.alpha);
        [UIView animateWithDuration:0.39 delay:delay usingSpringWithDamping:0.68 initialSpringVelocity:velocity * 0.4
                            options:options animations:^{ MWRevealRow(item, 1, NO); } completion:nil];
    }
}

- (void)mw_endDragInward:(CGFloat)inward velocity:(CGFloat)velocity {
    if (!_dragging) return;
    CGFloat T = [self mw_travel];
    CGFloat pull = [self mw_pullForFingerDistance:inward];
    BOOL landscape = self.bounds.size.width > self.bounds.size.height;
    BOOL open = landscape ? (pull >= T * 0.20 || (pull >= 6.0 && velocity > 260.0))
                          : (pull >= T * 0.30 || velocity > 350.0);
    if (!open) { [self closeAnimated:YES]; return; }
    CGFloat springV = pull < T ? MAX(0.0, MIN(6.0, velocity / MAX(40.0, T - pull))) : 0;
    [self mw_finishOpenAnimated:YES velocity:springV];
}

- (void)openAnimated:(BOOL)animated {
    if (_opened || self.hidden) return;
    if (!_dragging && ![self mw_beginDrag]) return;
    [self mw_finishOpenAnimated:animated velocity:2.0];
}

- (void)closeAnimated:(BOOL)animated {
    if (!_opened && !_dragging) return;
    BOOL cancelled = _dragging;
    NSUInteger motion = ++_motionID;
    _opened = _dragging = NO;
    _morphing = YES;
    _backdrop.hidden = YES;
    if (!cancelled) _handle.alpha = 0;
    _zoneWindow.hidden = ![MWPrefs sidebarEnabled] || [MWPassthroughWindow isSystemOverlaySuppressed];

    CGRect handle = [self mw_handleRectInHost];
    BOOL fadeOnly = _reduceMotion || UIAccessibilityIsReduceMotionEnabled();
    UIViewAnimationOptions options = UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState;
    void (^hide)(void) = ^{
        if (!fadeOnly) {
            self->_panel.frame = handle;
            self->_panel.layer.cornerRadius = handle.size.width / 2.0;
            self->_scroll.center = CGPointMake(handle.size.width / 2.0, handle.size.height / 2.0);
        }
        self->_panel.alpha = 0;
        self->_handle.alpha = 1;
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        if (motion != self->_motionID) return;
        self->_panel.hidden = YES;
        self->_morphing = NO;
    };
    if (!animated || fadeOnly) {
        [UIView animateWithDuration:(animated ? 0.13 : 0) delay:0 options:options animations:hide completion:done];
        return;
    }
    [UIView animateWithDuration:0.13 delay:0 options:options | UIViewAnimationOptionCurveEaseOut
                     animations:^{ self->_scroll.alpha = 0; } completion:nil];
    [UIView animateWithDuration:(cancelled ? 0.27 : 0.32) delay:0 usingSpringWithDamping:0.89 initialSpringVelocity:1.2
                        options:options animations:hide completion:done];
}

// A small compression and rebound at landing, without moving the hit area.
- (void)pulseHandle {
    if (self.hidden || _opened || _morphing || _moving || _zoneWindow.hidden ||
        [MWPassthroughWindow isSystemOverlaySuppressed] || UIAccessibilityIsReduceMotionEnabled()) return;
    CAKeyframeAnimation *pulse = [CAKeyframeAnimation animationWithKeyPath:@"transform"];
    NSValue *rest = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    pulse.values = @[rest, [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.75, 0.88, 1)],
                     [NSValue valueWithCATransform3D:CATransform3DMakeScale(0.94, 1.06, 1)], rest];
    pulse.keyTimes = @[@0, @0.23, @0.55, @1];
    pulse.calculationMode = kCAAnimationCubic;
    pulse.duration = 0.32;
    [_handle.layer addAnimation:pulse forKey:@"mw.landing"];
}

#pragma mark - Actions

- (void)appTapped:(MWSidebarButton *)button {
    if (self.hidden || !_opened || [MWPassthroughWindow isSystemOverlaySuppressed]) return;
    NSString *bid = button.bundleID;
    _tappedBundleID = bid;
    _tappedAt = CACurrentMediaTime();
    CALayer *icon = button.layer.presentationLayer;
    CALayer *host = self.layer.presentationLayer;
    _tappedFrame = icon && host ? [icon convertRect:icon.bounds toLayer:host]
                                : [button convertRect:button.bounds toView:self];
    [self closeAnimated:YES];
    if (bid.length) MWOpenAppInWindow(bid);
}

@end
