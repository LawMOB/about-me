#import "MWSidebar.h"
#import "MWPrefs.h"
#import "MWDock.h"
#import "MWPassthroughWindow.h"
#import <QuartzCore/QuartzCore.h>

// Invisible touch areas (edge zone + backdrop). A fully transparent view is not routed to us while an app is in
// front, so it has to count as "opaque" for hit testing without drawing anything:
//  1. preferred: CALayer's hitTestsAsOpaque flag, the view stays 100 % clear (alpha 0);
//  2. fallback (flag missing on this iOS): an alpha of MW_TOUCH_ALPHA, below 1/255 so nothing is drawn.
// Set MW_HIT_TEST_OPAQUE to 0 to always use the fallback (if the edge swipe stops working with the flag).
#define MW_HIT_TEST_OPAQUE 1
#define MW_TOUCH_ALPHA 0.004

static void MWMakeTouchable(UIView *v) {
    v.backgroundColor = [UIColor clearColor];
#if MW_HIT_TEST_OPAQUE
    if ([v.layer respondsToSelector:NSSelectorFromString(@"setHitTestsAsOpaque:")]) {
        @try {
            [v.layer setValue:@YES forKey:@"hitTestsAsOpaque"];
            return;
        } @catch (NSException *e) {}
    }
#endif
    v.backgroundColor = [UIColor colorWithWhite:0 alpha:MW_TOUCH_ALPHA];
}

#define MWS_LOG(fmt, ...) NSLog(@"[MiniStage][Sidebar] " fmt, ##__VA_ARGS__)

// Touch area on the screen edge (bigger than the visible line so it is easy to grab; not scaled)
// The touch zone hugs the visible line (small padding only) - swiping next to the line does nothing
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
- (BOOL)_shouldCreateContextAsSecure { return YES; }     // see MWPassthroughWindow
@end

// Edge zone: swipe inwards to open (no tap). Points are reported in the host's coordinate space,
// so it also works when the host window is rotated.
@interface MWSidebarZone : UIView
@property (nonatomic, assign) BOOL inwardIsPositive;     // YES when the sidebar is on the left edge
@property (nonatomic, copy) void (^onSwipe)(void);
@property (nonatomic, copy) CGPoint (^hostPoint)(UITouch *touch);
@end

@implementation MWSidebarZone {
    CGPoint _start;
    CGFloat _maxInward;
    BOOL _fired;
}
- (CGPoint)mw_point:(UITouch *)t { return self.hostPoint ? self.hostPoint(t) : [t locationInView:nil]; }
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _start = [self mw_point:[touches anyObject]];
    _maxInward = 0;
    _fired = NO;
    MWS_LOG(@"zone touchesBegan at %@", NSStringFromCGPoint(_start));
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_fired) return;
    CGFloat dx = [self mw_point:[touches anyObject]].x - _start.x;
    CGFloat inward = self.inwardIsPositive ? dx : -dx;
    _maxInward = MAX(_maxInward, inward);
    if (inward > 5.0) {
        _fired = YES;
        if (self.onSwipe) self.onSwipe();
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_fired) return;
    if (_maxInward > 3.0) { _fired = YES; if (self.onSwipe) self.onSwipe(); }
}
// The system can cancel touches that start right on the screen edge: keep a swipe that already started.
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    MWS_LOG(@"zone touchesCancelled (maxInward %.1f)", _maxInward);
    if (_fired) return;
    if (_maxInward > 2.0) { _fired = YES; if (self.onSwipe) self.onSwipe(); }
}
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

@interface MWSidebarButton : UIButton
@property (nonatomic, copy) NSString *bundleID;
@end

@implementation MWSidebarButton
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.transform = highlighted ? CGAffineTransformMakeScale(0.9, 0.9) : CGAffineTransformIdentity;
}
@end

@implementation MWSidebar {
    MWSidebarBackdrop *_backdrop;      // catches touches outside the panel while it is open
    MWSidebarZone *_zone;              // invisible touch area on the edge
    UIScreenEdgePanGestureRecognizer *_edgePan;   // system-sanctioned edge swipe (works through the edge gesture gate)
    UIView *_handle;                   // the visible line
    MWSidebarZoneWindow *_zoneWindow;  // tiny window that owns the edge zone
    UIVisualEffectView *_panel;
    UIScrollView *_scroll;
    BOOL _opened;
    CGFloat _panelHeight;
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
    _zone.onSwipe = ^{ [weakSelf openAnimated:YES]; };
    _zone.hostPoint = ^CGPoint(UITouch *t) { return [weakSelf mw_hostPointForTouch:t]; };
    _zone.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    _edgePan = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(mw_edgePan:)];
    _edgePan.edges = UIRectEdgeRight;
    _edgePan.delaysTouchesBegan = NO;
    [_zone addGestureRecognizer:_edgePan];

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
    UIWindowScene *scene = nil;
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)sc; break; }
    }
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
    _zoneWindow.hidden = NO;
}

// touch (in the zone window) -> host coordinates
- (CGPoint)mw_hostPointForTouch:(UITouch *)t {
    UIWindow *zw = t.window ?: _zoneWindow;
    CGPoint screenPt = [zw convertPoint:[t locationInView:nil] toWindow:nil];
    UIWindow *hw = self.window;
    if (!hw) return screenPt;
    return [self convertPoint:[hw convertPoint:screenPt fromWindow:nil] fromView:nil];
}

// host rect -> zone window coordinates (works while the host window is rotated)
- (CGRect)mw_zoneWindowRectFromHostRect:(CGRect)r {
    CGRect inHostWindow = [self convertRect:r toView:nil];
    UIWindow *hw = self.window;
    return hw ? [hw convertRect:inHostWindow toWindow:nil] : inHostWindow;
}

- (void)raise {
    UIView *host = self.superview;
    if (host && host.subviews.lastObject != self) [host bringSubviewToFront:self];
}

- (void)hostBoundsDidChange {
    if (!self.superview) return;
    [self setNeedsLayout];
}

- (void)prefsChanged {
    [self reloadFromPrefs];
}

- (void)reloadFromPrefs {
    BOOL enabled = [MWPrefs sidebarEnabled];
    self.hidden = !enabled;
    _zoneWindow.hidden = !enabled || _opened;
    if (!enabled) [self closeAnimated:NO];
    else if (_opened) [self mw_rebuildItems];
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

#pragma mark - Layout

- (BOOL)mw_onLeft {
    return [MWPrefs sidebarSide] == 0;
}

- (CGRect)mw_zoneFrame {
    CGSize s = self.bounds.size;
    UIEdgeInsets in = self.safeAreaInsets;
    CGFloat top = in.top + 20.0;
    CGFloat free = MAX(0, s.height - in.top - in.bottom - 40.0 - MW_ZONE_H);
    CGFloat y = round(top + free * [MWPrefs sidebarOffset]);
    return CGRectMake([self mw_onLeft] ? 0 : s.width - MW_ZONE_W, y, MW_ZONE_W, MW_ZONE_H);
}

- (CGRect)mw_openPanelFrame {
    CGSize s = self.bounds.size;
    UIEdgeInsets in = self.safeAreaInsets;
    CGFloat minY = in.top + 10.0;
    CGFloat maxY = s.height - in.bottom - 10.0;
    CGFloat h = MIN(_panelHeight, MAX(0, maxY - minY));
    CGFloat midY = CGRectGetMidY([self mw_zoneFrame]);
    CGFloat y = MAX(minY, MIN(midY - h / 2.0, maxY - h));
    CGFloat x = [self mw_onLeft] ? MW_PANEL_MARGIN : s.width - MW_PANEL_W - MW_PANEL_MARGIN;
    return CGRectMake(round(x), round(y), MW_PANEL_W, round(h));
}

- (void)layoutSubviews {
    [super layoutSubviews];

    _backdrop.frame = self.bounds;
    CGRect zf = [self mw_zoneFrame];
    BOOL left = [self mw_onLeft];
    _zone.inwardIsPositive = left;
    UIRectEdge edge = left ? UIRectEdgeLeft : UIRectEdgeRight;
    if (_edgePan.edges != edge) _edgePan.edges = edge;

    if (_zoneWindow && self.window) {
        CGRect screenRect = [self mw_zoneWindowRectFromHostRect:zf];
        if (!CGRectEqualToRect(_zoneWindow.frame, screenRect)) _zoneWindow.frame = screenRect;
        _zone.frame = _zone.superview.bounds;

        CGFloat hw = MW_HANDLE_W, hh = MW_HANDLE_H;
        CGRect handleHost = CGRectMake(zf.origin.x + (left ? 2.0 : MW_ZONE_W - hw - 2.0),
                                       zf.origin.y + (MW_ZONE_H - hh) / 2.0, hw, hh);
        CGRect hs = [self mw_zoneWindowRectFromHostRect:handleHost];
        _handle.frame = [_zoneWindow convertRect:hs fromWindow:nil];
        _handle.layer.cornerRadius = MIN(_handle.bounds.size.width, _handle.bounds.size.height) / 2.0;
    }
    _panel.layer.cornerRadius = MWPS(24.0);

    if (_opened) {
        _panel.frame = [self mw_openPanelFrame];
        _scroll.frame = _panel.bounds;
    }
}

// Only the edge handle (and, while open, the panel / backdrop) take touches; everything else falls through.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.01) return nil;
    if (!_opened) return nil;      // the edge zone lives in its own small window
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}

- (void)mw_edgePan:(UIScreenEdgePanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged)
        [self openAnimated:YES];
}

// Where a minimized window shrinks to / grows from (the sidebar handle; bottom of the screen if it is off).
- (CGPoint)minimizeAnchor {
    UIView *host = self.superview;
    if (!host) return CGPointZero;
    if (self.hidden) return CGPointMake(CGRectGetMidX(host.bounds), host.bounds.size.height + 40.0);
    CGRect z = [self mw_zoneFrame];
    return CGPointMake(CGRectGetMidX(z) + ([self mw_onLeft] ? -16.0 : 16.0), CGRectGetMidY(z));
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
    if (source != 1) {
        for (NSString *bid in [MWPassthroughWindow minimizedBundleIDs]) {
            if ([favs containsObject:bid]) continue;
            [recents addObject:bid];
            minimizedCount++;
        }
    }
    if (source != 1) {
        for (NSString *bid in MWRecentBundleIDs((NSUInteger)[MWPrefs sidebarRecentCount] + favs.count + minimizedCount)) {
            if ([bid isEqualToString:@"com.apple.springboard"] || [favs containsObject:bid] || [recents containsObject:bid]) continue;
            if ((NSInteger)recents.count >= MAX([MWPrefs sidebarRecentCount], (NSInteger)minimizedCount)) break;
            [recents addObject:bid];
        }
    }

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
    _panelHeight = contentH;
}

#pragma mark - Open / close

- (void)openAnimated:(BOOL)animated {
    if (_opened || self.hidden) return;
    [self mw_rebuildItems];
    if (_panelHeight < 1) return;                           // nothing to show

    _opened = YES;
    MWS_LOG(@"open");
    _zoneWindow.hidden = YES;
    _backdrop.alpha = 0;
    _backdrop.hidden = NO;
    _panel.hidden = NO;
    [self raise];
    [self setNeedsLayout];
    [self layoutIfNeeded];

    // The panel slides in from the edge while growing from a smaller size; the app icons then pop in one after
    // another. Spring animations (with a little velocity) make it feel alive instead of mechanical.
    CGFloat dx = ([self mw_onLeft] ? -1.0 : 1.0) * (MW_PANEL_W + 24.0);
    _panel.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.88, 0.88), CGAffineTransformMakeTranslation(dx * 0.9, 0));
    _panel.alpha = 0;

    NSMutableArray<UIView *> *items = [NSMutableArray array];
    for (UIView *v in _scroll.subviews) {
        if ([v isKindOfClass:[MWSidebarButton class]]) {
            v.alpha = 0;
            v.transform = CGAffineTransformMakeScale(0.5, 0.5);
            [items addObject:v];
        }
    }

    void (^show)(void) = ^{
        self->_backdrop.alpha = 1;
        self->_panel.transform = CGAffineTransformIdentity;
    };
    if (animated) {
        [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                         animations:^{ self->_panel.alpha = 1; } completion:nil];
        [UIView animateWithDuration:0.6 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.9
                            options:UIViewAnimationOptionAllowUserInteraction animations:show completion:nil];
        [items enumerateObjectsUsingBlock:^(UIView *v, NSUInteger i, BOOL *stop) {
            [UIView animateWithDuration:0.5 delay:0.07 + 0.035 * MIN(i, 10) usingSpringWithDamping:0.7 initialSpringVelocity:0.8
                                options:UIViewAnimationOptionAllowUserInteraction animations:^{
                v.alpha = 1;
                v.transform = CGAffineTransformIdentity;
            } completion:nil];
        }];
    } else {
        show();
        _panel.alpha = 1;
        for (UIView *v in items) { v.alpha = 1; v.transform = CGAffineTransformIdentity; }
    }
}

- (void)closeAnimated:(BOOL)animated {
    if (!_opened) return;
    _opened = NO;
    MWS_LOG(@"close");
    _zoneWindow.hidden = ![MWPrefs sidebarEnabled];

    CGFloat dx = ([self mw_onLeft] ? -1.0 : 1.0) * (MW_PANEL_W + 24.0);
    void (^hide)(void) = ^{
        self->_backdrop.alpha = 0;
        self->_panel.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.9, 0.9), CGAffineTransformMakeTranslation(dx * 0.9, 0));
        self->_panel.alpha = 0;
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        if (!self->_opened) {
            self->_backdrop.hidden = YES;
            self->_panel.hidden = YES;
            self->_panel.transform = CGAffineTransformIdentity;
        }
    };
    if (animated) {
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:hide completion:done];
    } else {
        hide();
        done(YES);
    }
}

#pragma mark - Actions

- (void)appTapped:(MWSidebarButton *)button {
    NSString *bid = button.bundleID;
    [self closeAnimated:YES];
    if (bid.length) MWOpenAppInWindow(bid);
}

@end
