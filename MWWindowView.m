#import "MWWindowView.h"
#import "MWSceneHelper.h"
#import "MWSceneGeometry.h"
#import "MWWindowLayout.h"
#import "MWYouTube.h"
#import <notify.h>
#import "MWBackgrounderManager.h"
#import "MWPassthroughWindow.h"
#import "MWDock.h"
#import "MWSidebar.h"
#import "MWPrefs.h"
#import <QuartzCore/QuartzCore.h>

// Per-app override (optional): { "<bundle id>" = true; }  -> responsive (scene is resized to the window)
//                              { "<bundle id>" = false; } -> scaled (stretch/fit, see Settings)
// Without an entry the global "Window content mode" from Settings decides (see MWPrefs.h).
#define SCALE_MODE_PLIST @"/var/mobile/Library/Preferences/com.ministage.scalemode.plist"
// Remembered window frame per app (so re-opening an app restores its size/position)
#define FRAMES_PLIST     @"/var/mobile/Library/Preferences/com.ministage.windowframes.plist"

static NSMutableDictionary *MWFrameStore(void) {
    static NSMutableDictionary *store = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [[NSDictionary dictionaryWithContentsOfFile:FRAMES_PLIST] mutableCopy] ?: [NSMutableDictionary dictionary];
    });
    return store;
}

static void MWSaveFrame(NSString *bundleID, CGRect frame) {
    if (!bundleID.length || ![MWPrefs rememberFrames]) return;
    MWFrameStore()[bundleID] = NSStringFromCGRect(frame);
    [MWFrameStore() writeToFile:FRAMES_PLIST atomically:YES];
}

static BOOL MWLoadFrame(NSString *bundleID, CGRect *out) {
    if (![MWPrefs rememberFrames]) return NO;
    NSString *s = bundleID ? MWFrameStore()[bundleID] : nil;
    if (![s isKindOfClass:[NSString class]]) return NO;
    CGRect r = CGRectFromString(s);
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y) || !isfinite(r.size.width) || !isfinite(r.size.height) ||
        r.size.width < 1 || r.size.height <= MW_TITLEBAR_H) return NO;
    *out = r;
    return YES;
}

// ---- Look & feel ---------------------------------------------------------------------------
#define MW_CORNER_RADIUS    12.0
#define MW_LIGHT_D          14.0     // traffic light diameter
#define MW_LIGHT_GAP        8.0
#define MW_LIGHT_LEFT       16.0
#define MW_ICON_SIZE        18.0
#define MW_ICON_TEXT_GAP    6.0
#define MW_SHADOW_OPACITY   0.40
#define MW_SHADOW_RADIUS    24.0
#define MW_SHADOW_OFFSET_Y  12.0

// ---- Sizing --------------------------------------------------------------------------------
// Smallest size the *app* is ever asked to lay itself out in. Below this the app is
// scaled down uniformly (not cropped), so buttons/tab bars never get cut off.
#define MW_MIN_LOGICAL_W    320.0
#define MW_MIN_LOGICAL_H    320.0
// Window square-ish or wider than tall ("PiP box" shape): the app is laid out like an iPad held in
// landscape (>= 1024 x 768 pt) and the whole thing is scaled down uniformly, so nothing is cropped.
// Hysteresis stops the layout from flapping between the two profiles around a square window.
#define MW_PAD_LOGICAL_W    1024.0
#define MW_PAD_LOGICAL_H    768.0
#define MW_PAD_ENTER_ASPECT 0.90     // window w/h above this (i.e. already square-ish) -> iPad landscape profile
#define MW_PAD_EXIT_ASPECT  0.75     // window w/h below this (clearly tall) -> back to the phone/portrait profile

// ---- Resize handles (invisible, touch friendly) ---------------------------------------------
#define MW_EDGE_OUT         12.0     // grab area outside the window
#define MW_EDGE_IN          4.0      // grab area inside the window
#define MW_CORNER_HANDLE    24.0   // reaches only 12pt into the window so app tab bars stay tappable

typedef NS_OPTIONS(NSUInteger, MWEdge) {
    MWEdgeNone   = 0,
    MWEdgeLeft   = 1 << 0,
    MWEdgeRight  = 1 << 1,
    MWEdgeTop    = 1 << 2,
    MWEdgeBottom = 1 << 3,
};

#pragma mark - Small helper views

@interface MWResizeHandle : UIView
@property (nonatomic) MWEdge edges;
@end
@implementation MWResizeHandle
@end

// Traffic light with an enlarged touch area (the dot itself stays small like macOS).
@interface MWTrafficLight : UIButton
@end
@implementation MWTrafficLight
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -4, -9), point);
}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.65 : 1.0;
}
@end

@interface MWTitleBarView : UIView
@property (nonatomic, weak) MWWindowView *owner;
@end
@implementation MWTitleBarView
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [self.owner mw_bringToFront];
}
@end

#pragma mark - Private state

@interface MWWindowView () <UIGestureRecognizerDelegate>

@property (nonatomic, strong) UIView *chromeView;
@property (nonatomic, strong) UIVisualEffectView *titleBlur;
@property (nonatomic, strong) UIView *titleSeparator;
@property (nonatomic, copy) NSArray<MWResizeHandle *> *handles;

@property (nonatomic, readwrite) BOOL isMinimized;
@property (nonatomic, readwrite) BOOL isFullscreen;
@property (nonatomic) BOOL closing;
@property (nonatomic) BOOL tornDown;
@property (nonatomic) BOOL hasSavedFrame;

@property (nonatomic) BOOL responsive;          // scene follows window size (app relayouts)
@property (nonatomic) BOOL stretchToFill;       // scaled modes: YES = fill the window, NO = aspect-fit
@property (nonatomic) CGSize sceneSize;         // last size committed to the scene (app orientation space)
@property (nonatomic) BOOL padProfile;          // currently using the iPad-landscape layout profile
@property (nonatomic) BOOL liveResizing;
@property (nonatomic) BOOL commitScheduled;

@property (nonatomic) CGRect normalFrame;  // preferred, before host constraints or maximization
@property (nonatomic) CGRect portraitFrame;
@property (nonatomic) CGRect resizeStartFrame;
@property (nonatomic) CGPoint dragOffset;
@property (nonatomic) CGRect lastSafeBounds;
@property (nonatomic) UIInterfaceOrientation lastHostOrientation;
@property (nonatomic) CGFloat titleTextWidth;
@property (nonatomic, strong) UIButton *rotateButton;
@property (nonatomic) MWSceneGeometry originalGeometry;
@property (nonatomic) UIInterfaceOrientation requestedOrientation;
@property (nonatomic) UIInterfaceOrientation layoutOrientation;
@property (nonatomic) UIInterfaceOrientationMask declaredMask;
@property (nonatomic) UIInterfaceOrientationMask supportedMask;
@property (nonatomic) BOOL observingScene;
@property (nonatomic) BOOL geometryChanged;
@property (nonatomic) BOOL videoFullscreen;
@property (nonatomic) CGRect videoReturnFrame;
@property (nonatomic) UIInterfaceOrientation videoReturnOrientation;
@property (nonatomic) int enterToken;
@property (nonatomic) int exitToken;

// keyboard host view of this app (lives in the shared keyboard window, so we must clean it up ourselves)
@property (nonatomic, strong) UIView *keyboardHostView;

- (void)mw_teardown;

@end

@implementation MWWindowView

#pragma mark - Initialization

- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0, 100, 300, 500)];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.clipsToBounds = NO;                       // shadow + resize handles live outside the bounds
    self.isOpen = YES;
    _enterToken = _exitToken = -1;

    // Shadow
    self.layer.shadowColor = [UIColor blackColor].CGColor;
    self.layer.shadowOpacity = MW_SHADOW_OPACITY;
    self.layer.shadowRadius = MW_SHADOW_RADIUS;
    self.layer.shadowOffset = CGSizeMake(0, MW_SHADOW_OFFSET_Y);

    // Chrome (rounded, clips content)
    UIView *chrome = [[UIView alloc] init];
    chrome.clipsToBounds = YES;
    chrome.layer.cornerRadius = MW_CORNER_RADIUS;
    chrome.layer.cornerCurve = kCACornerCurveContinuous;
    chrome.layer.borderWidth = 0.5;
    chrome.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.35].CGColor;
    self.chromeView = chrome;

    // Content container
    UIView *mainView = [[UIView alloc] init];
    mainView.backgroundColor = [UIColor blackColor];   // any letterbox area stays black
    mainView.clipsToBounds = YES;
    self.mainView = mainView;

    // Title bar
    MWTitleBarView *titleBar = [[MWTitleBarView alloc] init];
    titleBar.owner = self;
    titleBar.backgroundColor = [UIColor clearColor];
    self.titleBar = titleBar;

    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
    blur.userInteractionEnabled = NO;
    self.titleBlur = blur;

    UIView *sep = [[UIView alloc] init];
    sep.backgroundColor = [UIColor separatorColor];
    sep.userInteractionEnabled = NO;
    self.titleSeparator = sep;

    UIImageView *icon = [[UIImageView alloc] init];
    icon.contentMode = UIViewContentModeScaleAspectFill;
    icon.clipsToBounds = YES;
    icon.layer.cornerRadius = MW_ICON_SIZE * 0.225;
    icon.layer.cornerCurve = kCACornerCurveContinuous;
    icon.layer.borderWidth = 0.5;
    icon.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.3].CGColor;
    icon.userInteractionEnabled = NO;
    self.iconView = icon;

    UILabel *label = [[UILabel alloc] init];
    label.textColor = [UIColor labelColor];
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.userInteractionEnabled = NO;
    self.titleLabel = label;

    // Traffic lights (macOS colors)
    self.closeButton = [self mw_makeLightWithRed:255 green:95 blue:87 label:@"Close" action:@selector(closeButtonAction:)];
    self.minButton   = [self mw_makeLightWithRed:254 green:188 blue:46 label:@"Minimize" action:@selector(minButtonAction:)];
    self.maxButton   = [self mw_makeLightWithRed:40 green:200 blue:64 label:@"Full Screen" action:@selector(maxButtonAction:)];

    self.rotateButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.rotateButton.hidden = YES;
    self.rotateButton.accessibilityIdentifier = @"MiniStage.Rotate";
    [self.rotateButton addTarget:self action:@selector(mw_toggleOrientation) forControlEvents:UIControlEventTouchUpInside];

    // Title bar gestures: drag to move, double tap to toggle full screen
    UIPanGestureRecognizer *titlePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(titleBarPanAction:)];
    titlePan.maximumNumberOfTouches = 1;
    titlePan.delegate = self;
    [titleBar addGestureRecognizer:titlePan];

    UITapGestureRecognizer *titleDoubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(titleBarDoubleTapAction:)];
    titleDoubleTap.numberOfTapsRequired = 2;
    titleDoubleTap.delegate = self;
    [titleBar addGestureRecognizer:titleDoubleTap];

    // View hierarchy
    [titleBar addSubview:blur];
    [titleBar addSubview:sep];
    [titleBar addSubview:icon];
    [titleBar addSubview:label];
    [titleBar addSubview:self.closeButton];
    [titleBar addSubview:self.minButton];
    [titleBar addSubview:self.maxButton];
    [titleBar addSubview:self.rotateButton];

    [chrome addSubview:mainView];
    [chrome addSubview:titleBar];
    [self addSubview:chrome];

    // Resize handles sit above everything so they win hit-testing against the (remote) app content
    NSMutableArray *handles = [NSMutableArray array];
    MWEdge masks[8] = {
        MWEdgeLeft, MWEdgeRight, MWEdgeTop, MWEdgeBottom,
        MWEdgeLeft | MWEdgeTop, MWEdgeRight | MWEdgeTop,
        MWEdgeLeft | MWEdgeBottom, MWEdgeRight | MWEdgeBottom
    };
    for (int i = 0; i < 8; i++) {
        MWResizeHandle *h = [[MWResizeHandle alloc] init];
        h.edges = masks[i];
        h.backgroundColor = [UIColor clearColor];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(resizePanAction:)];
        pan.maximumNumberOfTouches = 1;
        [h addGestureRecognizer:pan];
        [self addSubview:h];
        [handles addObject:h];
    }
    self.handles = handles;

    return self;
}

- (MWTrafficLight *)mw_makeLightWithRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b label:(NSString *)label action:(SEL)action {
    MWTrafficLight *btn = [MWTrafficLight buttonWithType:UIButtonTypeCustom];
    btn.backgroundColor = [UIColor colorWithRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:1.0];
    btn.layer.cornerRadius = MW_LIGHT_D / 2.0;
    btn.layer.borderWidth = 0.5;
    btn.layer.borderColor = [UIColor colorWithWhite:0 alpha:0.15].CGColor;
    btn.accessibilityLabel = label;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (instancetype)initWithContentView:(UIView *)contentView identifier:(NSString *)identifier scene:(FBScene *)scene {
    self = [self init];
    if (!self) return nil;

    self.bundleIdentifier = identifier;
    self.contentView = contentView;
    self.scene = scene;
    [self mw_resolveMode];
    self.originalGeometry = MWReadGeometry(scene);
    self.layoutOrientation = self.originalGeometry.orientation;
    self.declaredMask = MWDeclaredOrientations(identifier);
    [self mw_refreshOrientationSupport];
    if ([identifier isEqualToString:MW_YOUTUBE_BUNDLE]) {
        self.requestedOrientation = UIInterfaceOrientationPortrait;
        [self mw_updateRotateButton];
        [self mw_listenForVideoFullscreen];
    }
    if ([scene respondsToSelector:@selector(addObserver:)] && [scene respondsToSelector:@selector(removeObserver:)]) {
        @try {
            [scene addObserver:self];
            self.observingScene = YES;
        } @catch (NSException *exception) {
            NSLog(@"[MiniStage] Cannot observe scene settings: %@", exception);
        }
    }
    self.iconView.image = MWIconForBundleID(identifier);

    // Top-left anchored so bounds + transform fully describe the content geometry
    contentView.layer.anchorPoint = CGPointZero;
    contentView.layer.position = CGPointZero;
    [self.mainView addSubview:contentView];

    self.normalFrame = [self mw_initialFrame];
    self.frame = self.normalFrame;
    return self;
}

- (void)setDisplayTitle:(NSString *)title {
    self.titleLabel.text = title ?: @"";
    self.titleTextWidth = ceil([self.titleLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, MW_TITLEBAR_H)].width);
    [self setNeedsLayout];
}

// Auto uses responsive layout unless an app opts out via the per-app plist.
- (void)mw_resolveMode {
    MWWindowMode mode = [MWPrefs windowMode];
    id override = [NSDictionary dictionaryWithContentsOfFile:SCALE_MODE_PLIST][self.bundleIdentifier];
    BOOL responsive = override ? [override boolValue] : (mode == MWWindowModeAuto || mode == MWWindowModeResponsive);
    BOOL stretch = !responsive && mode == MWWindowModeStretch;
    self.responsive = responsive;
    self.stretchToFill = stretch;
    self.mainView.backgroundColor = (responsive || stretch) ? [UIColor systemBackgroundColor] : [UIColor blackColor];
}

- (CGRect)mw_initialFrame {
    CGRect frame;
    BOOL saved = MWLoadFrame(self.bundleIdentifier, &frame);
    self.hasSavedFrame = saved;
    if (!saved) {
        CGSize size = self.originalGeometry.frame.size;
        CGFloat scale = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? 0.6 : 0.8;
        CGFloat w = MAX(MW_MIN_WINDOW_W, round(size.width * scale));
        CGFloat h = MAX(MW_MIN_WINDOW_H, round(size.height * scale) + MW_TITLEBAR_H);
        frame = CGRectMake(0, 0, w, h);
        if (UIInterfaceOrientationIsLandscape(self.layoutOrientation)) frame = MWOrientedFrame(frame, true);
    }
    if (self.requestedOrientation == UIInterfaceOrientationPortrait) frame = MWOrientedFrame(frame, false);
    return frame;
}

#pragma mark - App orientation

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch {
    for (UIView *v = touch.view; v && v != self.titleBar; v = v.superview)
        if ([v isKindOfClass:UIControl.class]) return NO;
    return YES;
}

- (UIInterfaceOrientation)mw_landscapeOrientation {
    UIInterfaceOrientationMask mask = self.supportedMask;
    if (!(mask & UIInterfaceOrientationMaskLandscape)) mask = self.declaredMask;
    UIInterfaceOrientation host = [MWPassthroughWindow hostOrientation];
    if (UIInterfaceOrientationIsLandscape(host) && (mask & (1UL << host))) return host;
    return (mask & UIInterfaceOrientationMaskLandscapeLeft) ? UIInterfaceOrientationLandscapeLeft
                                                            : UIInterfaceOrientationLandscapeRight;
}

- (void)mw_updateRotateButton {
    BOOL landscape = UIInterfaceOrientationIsLandscape(self.requestedOrientation ?: self.layoutOrientation);
    self.rotateButton.hidden = !(self.supportedMask & UIInterfaceOrientationMaskLandscape);
    self.rotateButton.enabled = !self.videoFullscreen && (!landscape || (self.supportedMask & UIInterfaceOrientationMaskPortrait));
    NSString *symbol = landscape ? @"rectangle.portrait" : @"rectangle";
    [self.rotateButton setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    self.rotateButton.accessibilityLabel = landscape ? @"Switch to portrait" : @"Switch to landscape";
}

- (void)mw_refreshOrientationSupport {
    UIInterfaceOrientationMask live = MWClientOrientations(self.scene);
    UIInterfaceOrientationMask mask = live ?: self.declaredMask;
    if (live && self.declaredMask) mask &= self.declaredMask;
    if (mask == self.supportedMask) return;
    self.supportedMask = mask;
    if (self.superview && ![self.bundleIdentifier isEqualToString:MW_YOUTUBE_BUNDLE]) {
        // Some screens (e.g. an app's sign-in screen) only accept portrait.
        if (UIInterfaceOrientationIsLandscape(self.requestedOrientation) && !(mask & UIInterfaceOrientationMaskLandscape)
            && (mask & UIInterfaceOrientationMaskPortrait)) {
            [self mw_requestLandscape:NO];
        } else if (!self.requestedOrientation && UIInterfaceOrientationIsLandscape(self.lastHostOrientation)
                   && (mask & UIInterfaceOrientationMaskLandscape)) {
            [self mw_requestLandscape:YES];
        }
        [self mw_applyWindowGeometryAnimated:NO];
    }
    [self mw_updateRotateButton];
    [self setNeedsLayout];
}

// FBSceneObserver callbacks may run on a FrontBoard queue.
- (void)scene:(FBScene *)scene didUpdateClientSettingsWithDiff:(id)diff
        oldClientSettings:(id)oldSettings transitionContext:(id)context {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.closing || self.scene != scene) return;
        [self mw_refreshOrientationSupport];
    });
}

- (CGRect)mw_safeBounds {
    return UIEdgeInsetsInsetRect(self.superview.bounds, [MWPassthroughWindow hostSafeAreaInsets]);
}

- (void)mw_applyWindowGeometryAnimated:(BOOL)animated {
    if (!self.superview || self.isMinimized || self.closing) return;
    CGRect frame = self.isFullscreen ? self.superview.bounds : MWFitFrame(self.normalFrame, [self mw_safeBounds]);
    void (^changes)(void) = ^{
        self.frame = frame;
        self.chromeView.layer.cornerRadius = self.isFullscreen ? 0 : MW_CORNER_RADIUS;
        self.layer.shadowOpacity = self.isFullscreen ? 0 : MW_SHADOW_OPACITY;
        [self setNeedsLayout]; // orientation can change without a size change
        [self layoutIfNeeded];
    };
    if (animated) [self mw_animate:changes completion:nil];
    else changes();
}

- (void)mw_toggleOrientation {
    if (self.closing || self.isMinimized || self.videoFullscreen) return;
    [self mw_refreshOrientationSupport];
    if (self.rotateButton.hidden || !self.rotateButton.enabled) return;
    [self mw_bringToFront];
    BOOL landscape = UIInterfaceOrientationIsLandscape(self.requestedOrientation ?: self.layoutOrientation);
    [self mw_requestLandscape:!landscape];
    [self mw_applyWindowGeometryAnimated:YES];
}

- (void)mw_requestLandscape:(BOOL)landscape {
    if (landscape) {
        if (!UIInterfaceOrientationIsLandscape(self.requestedOrientation ?: self.layoutOrientation))
            self.portraitFrame = self.normalFrame;
        self.requestedOrientation = [self mw_landscapeOrientation];
        self.normalFrame = MWOrientedFrame(self.normalFrame, true);
    } else {
        self.requestedOrientation = UIInterfaceOrientationPortrait;
        CGRect frame = CGRectIsEmpty(self.portraitFrame) ? self.normalFrame : self.portraitFrame;
        self.normalFrame = MWOrientedFrame(frame, false);
        self.portraitFrame = CGRectZero;
    }
    [self mw_updateRotateButton];
}

- (void)mw_followHostOrientation {
    BOOL landscape = UIInterfaceOrientationIsLandscape(self.lastHostOrientation);
    // YouTube follows the video player and the manual button, not the sensor.
    if ([self.bundleIdentifier isEqualToString:MW_YOUTUBE_BUNDLE]) {
        if (UIInterfaceOrientationIsLandscape(self.requestedOrientation))
            self.requestedOrientation = [self mw_landscapeOrientation];
        return;
    }
    if (landscape && (self.supportedMask & UIInterfaceOrientationMaskLandscape)) {
        [self mw_requestLandscape:YES];
    } else if (!landscape && (self.supportedMask & UIInterfaceOrientationMaskPortrait) &&
               UIInterfaceOrientationIsLandscape(self.requestedOrientation ?: self.layoutOrientation)) {
        [self mw_requestLandscape:NO];
    }
}

#pragma mark - YouTube video transitions

- (void)mw_listenForVideoFullscreen {
    __weak typeof(self) weakSelf = self;
    if (notify_register_dispatch(MW_YOUTUBE_ENTER, &_enterToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf mw_videoFullscreenChanged:YES];
    }) != NOTIFY_STATUS_OK) _enterToken = -1;
    if (notify_register_dispatch(MW_YOUTUBE_EXIT, &_exitToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf mw_videoFullscreenChanged:NO];
    }) != NOTIFY_STATUS_OK) _exitToken = -1;
    // Don't enter a mode we can't leave if registration partially failed.
    if (_enterToken < 0 || _exitToken < 0) {
        [self mw_stopObserving];
        NSLog(@"[MiniStage] Could not subscribe to YouTube fullscreen events");
    }
}

- (void)mw_videoFullscreenChanged:(BOOL)fullscreen {
    if (self.closing || self.videoFullscreen == fullscreen || _enterToken < 0 || _exitToken < 0) return;
    if (fullscreen) {
        self.videoReturnFrame = self.normalFrame;
        self.videoReturnOrientation = self.requestedOrientation;
        self.requestedOrientation = [self mw_landscapeOrientation];
        self.normalFrame = MWOrientedFrame(self.normalFrame, true);
    } else {
        self.normalFrame = self.videoReturnFrame;
        self.requestedOrientation = self.videoReturnOrientation;
        self.videoReturnFrame = CGRectZero;
    }
    self.videoFullscreen = fullscreen;
    [self mw_updateRotateButton];
    [self mw_applyWindowGeometryAnimated:YES];
}

- (void)mw_stopObserving {
    if (_enterToken >= 0) notify_cancel(_enterToken);
    if (_exitToken >= 0) notify_cancel(_exitToken);
    _enterToken = _exitToken = -1;
    if (_observingScene) {
        _observingScene = NO;
        @try {
            [_scene removeObserver:self];
        } @catch (NSException *exception) {
            NSLog(@"[MiniStage] Cannot remove scene observer: %@", exception);
        }
    }
}

- (void)dealloc {
    [self mw_stopObserving];
}

#pragma mark - Layout

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.isFullscreen) return [super pointInside:point withEvent:event];
    // include the outer resize margin
    return CGRectContainsPoint(CGRectInset(self.bounds, -MW_EDGE_OUT, -MW_EDGE_OUT), point);
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect b = self.bounds;
    CGFloat w = b.size.width;
    CGFloat h = b.size.height;
    CGFloat px = 1.0 / MAX([UIScreen mainScreen].scale, 1.0);

    self.chromeView.frame = b;

    CGFloat titleH = MIN(MW_TITLEBAR_H, h);
    CGFloat titleY = self.isFullscreen ? [MWPassthroughWindow hostSafeAreaInsets].top : 0;
    self.titleBar.frame = CGRectMake(0, titleY, w, titleH);
    self.titleBlur.frame = self.titleBar.bounds;
    self.titleSeparator.frame = CGRectMake(0, titleH - px, w, px);
    // In full screen the title bar floats above the app.
    if (self.isFullscreen) {
        self.mainView.frame = b;
    } else {
        self.mainView.frame = CGRectMake(0, titleH, w, MAX(0, h - titleH));
    }

    [self mw_layoutTitleBarItems];
    [self mw_layoutHandles];

    MWSetShadowPath(self.layer, [UIBezierPath bezierPathWithRoundedRect:b
                                                           cornerRadius:self.isFullscreen ? 0 : MW_CORNER_RADIUS]);

    if (self.liveResizing) {
        // Smooth: only stretch the existing content while the finger is down, commit the real
        // scene size at a throttled rate.
        [self mw_layoutContentCommit:NO];
        if (self.responsive) [self mw_scheduleCommit];   // legacy mode never touches the scene size
    } else {
        [self mw_layoutContentCommit:YES];
    }
}

- (void)mw_layoutTitleBarItems {
    CGFloat w = self.bounds.size.width;
    CGFloat y = floor((MW_TITLEBAR_H - MW_LIGHT_D) / 2.0);

    UIEdgeInsets insets = self.isFullscreen ? [MWPassthroughWindow hostSafeAreaInsets] : UIEdgeInsetsZero;
    CGFloat left = insets.left + MW_LIGHT_LEFT;
    self.closeButton.frame = CGRectMake(left, y, MW_LIGHT_D, MW_LIGHT_D);
    self.minButton.frame   = CGRectMake(left + (MW_LIGHT_D + MW_LIGHT_GAP), y, MW_LIGHT_D, MW_LIGHT_D);
    self.maxButton.frame   = CGRectMake(left + 2 * (MW_LIGHT_D + MW_LIGHT_GAP), y, MW_LIGHT_D, MW_LIGHT_D);
    self.rotateButton.frame = CGRectMake(w - insets.right - 52, 0, 44, MW_TITLEBAR_H);

    CGFloat leftEdge = CGRectGetMaxX(self.maxButton.frame) + 14.0;
    CGFloat rightEdge = self.rotateButton.hidden ? w - insets.right - 14.0 : CGRectGetMinX(self.rotateButton.frame) - 4;
    CGFloat avail = rightEdge - leftEdge;

    CGFloat iconY = floor((MW_TITLEBAR_H - MW_ICON_SIZE) / 2.0);
    CGFloat textH = ceil(self.titleLabel.font.lineHeight);
    CGFloat textY = floor((MW_TITLEBAR_H - textH) / 2.0);

    if (avail < MW_ICON_SIZE) {
        self.iconView.hidden = YES;
        self.titleLabel.hidden = YES;
        return;
    }

    BOOL showText = avail >= (MW_ICON_SIZE + MW_ICON_TEXT_GAP + 36.0) && self.titleLabel.text.length > 0;
    self.iconView.hidden = NO;
    self.titleLabel.hidden = !showText;

    if (!showText) {
        self.iconView.frame = CGRectMake(floor(leftEdge + (avail - MW_ICON_SIZE) / 2.0), iconY, MW_ICON_SIZE, MW_ICON_SIZE);
        return;
    }

    CGFloat textW = self.titleTextWidth;
    CGFloat tw = MIN(textW, avail - MW_ICON_SIZE - MW_ICON_TEXT_GAP);
    CGFloat groupW = MW_ICON_SIZE + MW_ICON_TEXT_GAP + tw;
    CGFloat x = floor((w - groupW) / 2.0);                       // prefer true center
    x = MAX(leftEdge, MIN(x, rightEdge - groupW));               // but never over the buttons

    self.iconView.frame = CGRectMake(x, iconY, MW_ICON_SIZE, MW_ICON_SIZE);
    self.titleLabel.frame = CGRectMake(x + MW_ICON_SIZE + MW_ICON_TEXT_GAP, textY, tw, textH);
}

- (void)mw_layoutHandles {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat o = MW_EDGE_OUT, i = MW_EDGE_IN, c = MW_CORNER_HANDLE;
    CGFloat cornerReach = c - o;   // how far a corner handle reaches into the window

    for (MWResizeHandle *hd in self.handles) {
        hd.hidden = self.isFullscreen;
        switch (hd.edges) {
            case MWEdgeLeft:
                hd.frame = CGRectMake(-o, cornerReach, o + i, MAX(0, h - 2 * cornerReach)); break;
            case MWEdgeRight:
                hd.frame = CGRectMake(w - i, cornerReach, o + i, MAX(0, h - 2 * cornerReach)); break;
            case MWEdgeTop:
                hd.frame = CGRectMake(cornerReach, -o, MAX(0, w - 2 * cornerReach), o + i); break;
            case MWEdgeBottom:
                hd.frame = CGRectMake(cornerReach, h - i, MAX(0, w - 2 * cornerReach), o + i); break;
            case (MWEdgeLeft | MWEdgeTop):
                hd.frame = CGRectMake(-o, -o, c, c); break;
            case (MWEdgeRight | MWEdgeTop):
                hd.frame = CGRectMake(w - cornerReach, -o, c, c); break;
            case (MWEdgeLeft | MWEdgeBottom):
                hd.frame = CGRectMake(-o, h - cornerReach, c, c); break;
            case (MWEdgeRight | MWEdgeBottom):
                hd.frame = CGRectMake(w - cornerReach, h - cornerReach, c, c); break;
            default: break;
        }
    }
}

#pragma mark - Content layout (responsive)

// Fits the hosted app into mainView. Never crops.
//  responsive: scene frame = window content size (never smaller than MW_MIN_LOGICAL_*; below that the
//              app lays out at the minimum and is scaled down uniformly).
//  stretch:    scene frame untouched; whole screen scaled to fill the window (no bars, never cropped).
//  fit:        scene frame untouched; whole screen scaled uniformly, centered (black bars if needed).
// `commit == NO` only re-fits the transform (cheap, used every frame while the finger is down).
- (void)mw_layoutContentCommit:(BOOL)commit {
    UIView *cv = self.contentView;
    if (!cv) return;

    CGSize area = self.mainView.bounds.size;
    if (area.width < 1 || area.height < 1) return;

    // A scene's frame uses fixed display coordinates. The host view's bounds
    // use the app's interface coordinates, so only swap axes at this boundary.
    if (self.closing || !self.scene || self.isMinimized) return;
    if (commit || CGSizeEqualToSize(self.sceneSize, CGSizeZero)) {
        MWSceneGeometry current = MWReadGeometry(self.scene);
        MWSceneGeometry next = current;
        if (self.requestedOrientation) {
            next.orientation = self.requestedOrientation;
            next.device = (UIDeviceOrientation)next.orientation;
        }
        if (self.responsive) {
            BOOL landscape = UIInterfaceOrientationIsLandscape(next.orientation);
            CGSize size = area;
            // A maximized or freely resized window may have the opposite aspect.
            // Fit the requested orientation inside it without squashing the app.
            if (self.requestedOrientation) {
                self.padProfile = NO;
                if (landscape && size.width <= size.height) size.height = size.width * 9.0 / 16.0;
                if (!landscape && size.height <= size.width) size.width = size.height * 9.0 / 16.0;
            } else {
                CGFloat aspect = size.width / size.height;
                if (aspect >= MW_PAD_ENTER_ASPECT) self.padProfile = YES;
                else if (aspect <= MW_PAD_EXIT_ASPECT) self.padProfile = NO;
            }
            CGFloat minW = self.padProfile ? MW_PAD_LOGICAL_W : MW_MIN_LOGICAL_W;
            CGFloat minH = self.padProfile ? MW_PAD_LOGICAL_H : MW_MIN_LOGICAL_H;
            CGFloat scale = MIN(1.0, MIN(size.width / minW, size.height / minH));
            CGFloat w = round(size.width / scale), h = round(size.height / scale);
            next.frame = landscape ? CGRectMake(0, 0, h, w) : CGRectMake(0, 0, w, h);
        }
        if (!CGRectEqualToRect(next.frame, current.frame) || next.orientation != current.orientation ||
            (self.requestedOrientation && current.device && next.device != current.device)) {
            if (MWApplyGeometry(self.scene, next)) {
                self.geometryChanged = YES;
            } else {
                NSLog(@"[MiniStage] Failed to apply scene geometry for %@", self.bundleIdentifier);
                next = current;
            }
        }
        self.sceneSize = next.frame.size;
        if (self.layoutOrientation != next.orientation) {
            self.layoutOrientation = next.orientation;
            [self mw_updateRotateButton];
        }
    }
    CGSize viewSize = self.sceneSize;
    if (UIInterfaceOrientationIsLandscape(self.layoutOrientation))
        viewSize = CGSizeMake(viewSize.height, viewSize.width);
    if (viewSize.width < 1 || viewSize.height < 1) return;

    CGFloat sx, sy;
    CGPoint pos = CGPointZero;
    if ((self.liveResizing && self.responsive) || self.stretchToFill) {
        // Finger down: stretch the previous frame so the drag stays smooth until the next commit
        sx = area.width / viewSize.width;
        sy = area.height / viewSize.height;
    } else {
        sx = sy = MIN(area.width / viewSize.width, area.height / viewSize.height);
        pos = CGPointMake((area.width - viewSize.width * sx) / 2.0, (area.height - viewSize.height * sy) / 2.0);
    }

    // Only touch the layer when something changed: setting bounds makes the scene container
    // re-layout its remote host views, which is what makes resizing stutter.
    if (!CGPointEqualToPoint(cv.layer.anchorPoint, CGPointZero)) cv.layer.anchorPoint = CGPointZero;
    if (!CGSizeEqualToSize(cv.bounds.size, viewSize) || !CGPointEqualToPoint(cv.bounds.origin, CGPointZero))
        cv.bounds = CGRectMake(0, 0, viewSize.width, viewSize.height);
    if (!CGPointEqualToPoint(cv.layer.position, pos)) cv.layer.position = pos;
    CGAffineTransform t = CGAffineTransformMakeScale(sx, sy);
    if (!CGAffineTransformEqualToTransform(cv.transform, t)) cv.transform = t;
}

- (void)mw_scheduleCommit {
    if (self.commitScheduled) return;
    self.commitScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 70 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        MWWindowView *s = weakSelf;
        if (!s) return;
        s.commitScheduled = NO;
        if (s.liveResizing) [s mw_layoutContentCommit:YES];
    });
}

#pragma mark - Layer Updates

// Shared window that shows the keyboard layer of whichever windowed app is typing.
static MWPassthroughWindow *MWKeyboardWindow(void) {
    static MWPassthroughWindow *kbWindow = nil;
    if (!kbWindow) {
        kbWindow = [[MWPassthroughWindow alloc] initWithNoRotation];
        kbWindow.frame = [UIScreen mainScreen].bounds;
        kbWindow.backgroundColor = [UIColor clearColor];
        kbWindow.windowLevel = UIWindowLevelAlert + 1000;
        kbWindow.hidden = NO;
    }
    return kbWindow;
}

- (void)updateLayers {
    // All UIKit work on the main thread only (layer notifications can arrive from FrontBoard queues)
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateLayers]; });
        return;
    }
    if (!self.isOpen || self.closing) return;
    if (!self.scene) return;

    if (![self.scene respondsToSelector:@selector(layerManager)]) return;
    id layerManager = [self.scene layerManager];
    if (![layerManager respondsToSelector:@selector(layers)]) return;
    NSArray *layers = [[layerManager layers] copy];
    if (!layers.count || ![self.contentView respondsToSelector:@selector(_createHostViewForLayer:)]) return;
    for (UIView *sub in [[self.contentView subviews] copy]) {
        [sub removeFromSuperview];
    }
    // The keyboard host view of the previous layer set is stale now (keyboard closed or replaced).
    // Leaving it behind in the shared keyboard window keeps a dead layer host alive.
    if (self.keyboardHostView) {
        [self.keyboardHostView removeFromSuperview];
        self.keyboardHostView = nil;
    }

    for (id layer in layers) {
        UIView *hostView = nil;
        @try {
            hostView = [(id)self.contentView _createHostViewForLayer:layer];
        } @catch (NSException *e) {
            NSLog(@"[MiniStage] _createHostViewForLayer failed: %@", e);
        }
        if (!hostView) continue;

        NSString *className = NSStringFromClass([hostView class]);

        if ([className isEqualToString:@"_UIExternalSceneLayerHostView"]) {
            MWPassthroughWindow *kbWindow = MWKeyboardWindow();
            for (UIView *sub in [kbWindow.subviews copy]) {
                [sub removeFromSuperview];
            }
            // UIKit asserts inside -[_UISceneKeyboardProxyLayerForwardingPresentationScene
            // presentationView:didMoveToWindow:] if the keyboard presentation view lands in a window
            // while its proxy scene is mid-update (seen when the keyboard layer is being detached).
            // That exception used to take SpringBoard down (safe mode), so never let it escape.
            @try {
                [kbWindow addSubview:hostView];
                self.keyboardHostView = hostView;
            } @catch (NSException *e) {
                NSLog(@"[MiniStage] keyboard host view rejected: %@", e);
                [hostView removeFromSuperview];
            }
        } else {
            // bounds (not frame): contentView carries a scale transform
            hostView.frame = self.contentView.bounds;
            hostView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [self.contentView addSubview:hostView];
        }
    }
    [self mw_layoutContentCommit:!self.liveResizing];
}

#pragma mark - Z-order

- (void)mw_bringToFront {
    UIView *host = self.superview;
    if (!host) return;
    [host bringSubviewToFront:self];
    [[MWSidebar sharedSidebar] raise];
}

#pragma mark - Presentation

- (void)mw_presentAnimated {
    UIView *host = self.superview;
    if (!host) return;

    // Cascade new windows so they don't stack exactly on top of each other
    NSUInteger idx = 0;
    for (UIView *v in host.subviews) {
        if (v != self && [v isKindOfClass:[MWWindowView class]]) idx++;
    }
    self.lastSafeBounds = [self mw_safeBounds];
    self.lastHostOrientation = [MWPassthroughWindow hostOrientation];
    if (!self.hasSavedFrame) {
        CGFloat step = (CGFloat)(idx % 6);
        CGRect frame = self.normalFrame;
        frame.origin.x = CGRectGetMidX(self.lastSafeBounds) - frame.size.width / 2 + step * 18;
        frame.origin.y = CGRectGetMinY(self.lastSafeBounds) + 36 + step * 26;
        self.normalFrame = frame;
    }
    [self mw_followHostOrientation];
    [self mw_applyWindowGeometryAnimated:NO];

    [self mw_bringToFront];

    self.alpha = 0;
    self.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.alpha = 1;
        self.transform = CGAffineTransformIdentity;
    } completion:nil];
}

#pragma mark - Host changes (rotation etc.)

- (CGPoint)mw_clampedCenter:(CGPoint)center {
    CGRect frame = self.bounds;
    frame.origin = CGPointMake(center.x - frame.size.width / 2, center.y - frame.size.height / 2);
    CGRect clamped = MWFitFrame(frame, [self mw_safeBounds]);
    return CGPointMake(CGRectGetMidX(clamped), CGRectGetMidY(clamped));
}

- (void)mw_saveFrame {
    if (self.closing || self.isFullscreen || self.isMinimized) return;
    self.normalFrame = self.frame;
    if (!self.videoFullscreen) MWSaveFrame(self.bundleIdentifier, self.normalFrame);
}

- (void)mw_hostBoundsDidChange {
    if (!self.superview || self.closing) return;
    CGRect safe = [self mw_safeBounds];
    UIInterfaceOrientation orientation = [MWPassthroughWindow hostOrientation];
    if (CGRectEqualToRect(safe, self.lastSafeBounds) && orientation == self.lastHostOrientation) return;
    self.lastSafeBounds = safe;
    if (orientation != self.lastHostOrientation) {
        self.lastHostOrientation = orientation;
        [self mw_followHostOrientation];
    }
    [self mw_applyWindowGeometryAnimated:NO];
}

#pragma mark - Title bar: move & full screen

- (void)titleBarPanAction:(UIPanGestureRecognizer *)gesture {
    if (self.isFullscreen || self.closing || !self.superview) return;

    CGPoint loc = [gesture locationInView:self.superview];
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            CGPoint c = self.center;
            self.dragOffset = CGPointMake(loc.x - c.x, loc.y - c.y);
            [self mw_bringToFront];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            CGPoint c = CGPointMake(loc.x - self.dragOffset.x, loc.y - self.dragOffset.y);
            self.center = [self mw_clampedCenter:c];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
            [self mw_saveFrame];
            break;
        default: break;
    }
}

- (void)titleBarDoubleTapAction:(UITapGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateRecognized) [self toggleFullscreenAnimated:YES];
}

#pragma mark - Resize (8 handles)

- (CGRect)mw_frameByResizing:(CGRect)start edges:(MWEdge)edges translation:(CGPoint)t {
    CGRect hb = [self mw_safeBounds];

    CGFloat left = CGRectGetMinX(start), right = CGRectGetMaxX(start);
    CGFloat top = CGRectGetMinY(start), bottom = CGRectGetMaxY(start);

    if (edges & MWEdgeLeft)   left   += t.x;
    if (edges & MWEdgeRight)  right  += t.x;
    if (edges & MWEdgeTop)    top    += t.y;
    if (edges & MWEdgeBottom) bottom += t.y;

    // stay inside the screen
    if (edges & MWEdgeLeft)   left   = MAX(left, CGRectGetMinX(hb));
    if (edges & MWEdgeRight)  right  = MIN(right, CGRectGetMaxX(hb));
    if (edges & MWEdgeTop)    top    = MAX(top, CGRectGetMinY(hb));
    if (edges & MWEdgeBottom) bottom = MIN(bottom, CGRectGetMaxY(hb));

    // minimum size: the edge being dragged stops, the opposite edge stays put
    if (right - left < MW_MIN_WINDOW_W) {
        if (edges & MWEdgeLeft) left = right - MW_MIN_WINDOW_W; else right = left + MW_MIN_WINDOW_W;
    }
    if (bottom - top < MW_MIN_WINDOW_H) {
        if (edges & MWEdgeTop) top = bottom - MW_MIN_WINDOW_H; else bottom = top + MW_MIN_WINDOW_H;
    }

    return MWFitFrame(CGRectMake(left, top, right - left, bottom - top), hb);
}

- (void)resizePanAction:(UIPanGestureRecognizer *)gesture {
    if (self.isFullscreen || self.closing || !self.superview) return;
    MWResizeHandle *handle = (MWResizeHandle *)gesture.view;

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            self.resizeStartFrame = self.frame;
            self.liveResizing = YES;
            [self mw_bringToFront];
            break;

        case UIGestureRecognizerStateChanged: {
            CGPoint t = [gesture translationInView:self.superview];
            // Free resize for every app. Content is never cropped: responsive apps relayout,
            // the others are aspect-fit (see mw_layoutContentCommit:).
            self.frame = [self mw_frameByResizing:self.resizeStartFrame edges:handle.edges translation:t];
            break;
        }

        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            if (self.liveResizing) {
                self.liveResizing = NO;
                [self mw_layoutContentCommit:YES];
                [self mw_saveFrame];
            }
            break;

        default: break;
    }
}

#pragma mark - Animations

- (void)mw_animate:(void (^)(void))animations completion:(void (^)(BOOL))completion {
    [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:animations completion:completion];
}

#pragma mark - Full screen (green button)

- (void)maxButtonAction:(id)sender {
    [self toggleFullscreenAnimated:YES];
}

- (void)toggleFullscreenAnimated:(BOOL)animated {
    if (self.isMinimized || self.closing || !self.superview) return;
    [self mw_bringToFront];

    self.isFullscreen = !self.isFullscreen;
    [self mw_applyWindowGeometryAnimated:animated];
}

#pragma mark - Minimize (yellow button): shrink toward the sidebar (restore from the sidebar)

- (void)minButtonAction:(id)sender {
    [self minimizeAnimated:YES];
}

- (CGAffineTransform)mw_dockTransformToward:(CGPoint)target {
    CGPoint c = self.center;
    return CGAffineTransformConcat(CGAffineTransformMakeScale(0.25, 0.25),
                                   CGAffineTransformMakeTranslation(target.x - c.x, target.y - c.y));
}

- (void)minimizeAnimated:(BOOL)animated {
    if (self.isMinimized || self.closing || !self.superview) return;

    self.isMinimized = YES;
    self.isOpen = NO;

    CGPoint target = [[MWSidebar sharedSidebar] minimizeAnchor];   // no dock icon any more
    CGAffineTransform t = [self mw_dockTransformToward:target];

    void (^finish)(BOOL) = ^(BOOL finished) {
        if (!self.isMinimized) return;           // restored while animating
        self.hidden = YES;
        self.transform = CGAffineTransformIdentity;
        self.alpha = 1;
    };

    if (animated) {
        [UIView animateWithDuration:0.35 delay:0
                            options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.alpha = 0;
            self.transform = t;
        } completion:finish];
    } else {
        self.alpha = 0;
        finish(YES);
    }
}

- (void)restoreAnimated:(BOOL)animated {
    if (!self.isMinimized || self.closing) return;

    CGPoint from = [[MWSidebar sharedSidebar] minimizeAnchor];

    self.isMinimized = NO;
    self.isOpen = YES;

    self.transform = CGAffineTransformIdentity;
    self.hidden = NO;
    [self mw_applyWindowGeometryAnimated:NO];
    [self mw_bringToFront];
    [self updateLayers];                        // layers were not tracked while hidden

    if (animated) {
        self.alpha = 0;
        self.transform = [self mw_dockTransformToward:from];
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self.alpha = 1;
            self.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        self.alpha = 1;
        self.transform = CGAffineTransformIdentity;
    }
}

#pragma mark - Close (red button)

- (void)closeButtonAction:(id)sender {
    if (self.closing) return;
    MWSaveFrame(self.bundleIdentifier, self.videoFullscreen ? self.videoReturnFrame : self.normalFrame);
    self.closing = YES;
    self.userInteractionEnabled = NO;

    [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.alpha = 0;
        self.transform = CGAffineTransformMakeScale(0.92, 0.92);
    } completion:^(BOOL finished) {
        [self mw_teardown];
    }];
}

- (void)mw_appDidExit {
    self.closing = YES;
    [self mw_stopObserving];
    self.scene = nil;
    [self mw_teardown];
}

- (void)mw_teardown {
    if (self.tornDown) return;
    self.tornDown = YES;
    self.isOpen = NO;
    [self mw_stopObserving];
    // Release assertions
    if (self.foregroundAssertion) {
        if ([self.foregroundAssertion respondsToSelector:@selector(invalidate)])
            [self.foregroundAssertion invalidate];
        self.foregroundAssertion = nil;
    }
    if (self.processAssertion) {
        if ([self.processAssertion respondsToSelector:@selector(invalidate)])
            [self.processAssertion invalidate];
        self.processAssertion = nil;
    }

    [MWSceneHelper stopKeepAliveForBundleID:self.bundleIdentifier];
    if (self.scene && self.geometryChanged) MWApplyGeometry(self.scene, self.originalGeometry);
    [[MWBackgrounderManager sharedInstance] setForeground:self.bundleIdentifier enabled:NO];
    if (self.scene) [MWSceneHelper setSceneForeground:self.scene foreground:NO];
    [MWPassthroughWindow removeWindowedId:self.bundleIdentifier];

    [self.keyboardHostView removeFromSuperview];
    self.keyboardHostView = nil;

    // Invalidate the container to prevent dealloc crash
    if ([self.contentView respondsToSelector:@selector(invalidate)]) {
        @try {
            [(id)self.contentView invalidate];
        } @catch (NSException *exception) {
            NSLog(@"[MiniStage] Scene container already invalid: %@", exception);
        }
    }

    [self.contentView removeFromSuperview];
    [self removeFromSuperview];

    // Closing the window = closing the app, otherwise YouTube / TikTok / Instagram keep playing audio
    // in the background.
    if (self.scene && [MWPrefs closeKillsApp] && ![MWPassthroughWindow windowViewForBundleID:self.bundleIdentifier]) {
        NSString *bid = [self.bundleIdentifier copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [MWSceneHelper terminateApp:bid];
        });
    }
}

@end
