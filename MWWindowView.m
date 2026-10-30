#import "MWWindowView.h"
#import "MWSceneHelper.h"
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
    if (r.size.width < 1 || r.size.height < 1) return NO;
    *out = r;
    return YES;
}

// ---- Scene settings helpers ------------------------------------------------------------------
// Everything that touches private scene settings goes through these (respondsToSelector + signature
// checks, so a missing / different selector on some iOS version is silently skipped, never fatal).
#define MW_WINDOWED_SAFE_AREA 1   // zero safe-area + hide status bar inside a (non full screen) window

static void MWSetFrameOnSettings(id settings, CGRect frame) {
    if (!settings || ![settings respondsToSelector:@selector(setFrame:)]) return;
    NSMethodSignature *sig = [settings methodSignatureForSelector:@selector(setFrame:)];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:@selector(setFrame:)];
    [inv setTarget:settings];
    [inv setArgument:&frame atIndex:2];
    [inv invoke];
}

static NSArray<NSString *> *MWInsetNames(void) {
    return @[@"safeAreaInsetsPortrait", @"safeAreaInsetsPortraitUpsideDown",
             @"safeAreaInsetsLandscapeLeft", @"safeAreaInsetsLandscapeRight"];
}

static SEL MWSetterFor(NSString *name) {
    NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[name substringToIndex:1] uppercaseString], [name substringFromIndex:1]];
    return NSSelectorFromString(setter);
}

static BOOL MWGetInsets(id obj, NSString *name, UIEdgeInsets *out) {
    SEL sel = NSSelectorFromString(name);
    if (!obj || ![obj respondsToSelector:sel]) return NO;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments != 2 || strncmp(sig.methodReturnType, "{UIEdgeInsets", 13) != 0) return NO;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel]; [inv setTarget:obj]; [inv invoke];
    UIEdgeInsets v; [inv getReturnValue:&v];
    *out = v;
    return YES;
}

static void MWSetInsets(id obj, NSString *name, UIEdgeInsets v) {
    SEL sel = MWSetterFor(name);
    if (!obj || ![obj respondsToSelector:sel]) return;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments != 3 || strncmp([sig getArgumentTypeAtIndex:2], "{UIEdgeInsets", 13) != 0) return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel]; [inv setTarget:obj]; [inv setArgument:&v atIndex:2]; [inv invoke];
}

static void MWSetBoolSetting(id obj, NSString *name, BOOL v) {
    SEL sel = MWSetterFor(name);
    if (!obj || ![obj respondsToSelector:sel]) return;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments != 3) return;
    char t = [sig getArgumentTypeAtIndex:2][0];
    if (t != 'B' && t != 'c') return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel]; [inv setTarget:obj]; [inv setArgument:&v atIndex:2]; [inv invoke];
}

// "Windowed" = the app sits inside a window below our title bar, so it must not reserve notch /
// home-indicator / status-bar space of its own (that is what looked like cropped or shifted content).
static void MWApplyWindowedInsets(id settings) {
#if MW_WINDOWED_SAFE_AREA
    for (NSString *n in MWInsetNames()) MWSetInsets(settings, n, UIEdgeInsetsZero);
    MWSetBoolSetting(settings, @"statusBarDisabled", YES);
#endif
}

// Per-scene state, readable from any thread (the FBScene hook in Tweak.x is not guaranteed to run on main).
// sceneID -> { @"w", @"h", @"windowed" }. Written on the main thread only by MWWindowView.
static NSMutableDictionary<NSString *, NSDictionary *> *MWStateStore(void) {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static void MWStateSet(NSString *sceneID, CGSize size, BOOL windowed) {
    if (!sceneID.length) return;
    @synchronized (MWStateStore()) {
        MWStateStore()[sceneID] = @{ @"w": @(size.width), @"h": @(size.height), @"windowed": @(windowed) };
    }
}
static void MWStateClear(NSString *sceneID) {
    if (!sceneID.length) return;
    @synchronized (MWStateStore()) { [MWStateStore() removeObjectForKey:sceneID]; }
}
static BOOL MWStateGet(NSString *sceneID, CGSize *size, BOOL *windowed) {
    if (!sceneID.length) return NO;
    NSDictionary *e = nil;
    @synchronized (MWStateStore()) { e = MWStateStore()[sceneID]; }
    if (!e) return NO;
    *size = CGSizeMake([e[@"w"] doubleValue], [e[@"h"] doubleValue]);
    *windowed = [e[@"windowed"] boolValue];
    return YES;
}

// ---- Look & feel ---------------------------------------------------------------------------
#define MW_TITLEBAR_H       32.0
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
// Smallest window (chrome included). Chrome is laid out manually so nothing is ever clipped.
#define MW_MIN_WINDOW_W     260.0
#define MW_MIN_WINDOW_H     200.0
// Smallest size the *app* is ever asked to lay itself out in. Below this the app keeps this layout and
// the whole scene is scaled down uniformly (same idea as Stage Manager), so nothing is ever cut off.
#define MW_MIN_LOGICAL_W    320.0
#define MW_MIN_LOGICAL_H    320.0
// "iPad mode" (Settings): the app is laid out at least this big (regular size classes), then scaled.
#define MW_PAD_LOGICAL_W    768.0
#define MW_PAD_LOGICAL_H    768.0
// How long we wait for the app to acknowledge a new scene size before we trust it anyway.
#define MW_COMMIT_ACK_TIMEOUT   0.5
// After the ack the app still needs a moment to hand its new frame to the compositor.
#define MW_COMMIT_SETTLE_DELAY  0.10
// While dragging: at most one scene resize in flight, and only for changes of at least this many points.
#define MW_LIVE_MIN_DELTA       6.0
// Cover shown while a freshly opened app is still sizing itself (never longer than this).
#define MW_CURTAIN_MAX          3.0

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

@interface MWWindowView ()

@property (nonatomic, strong) UIView *chromeView;
@property (nonatomic, strong) UIVisualEffectView *titleBlur;
@property (nonatomic, strong) UIView *titleSeparator;
@property (nonatomic, copy) NSArray<MWResizeHandle *> *handles;

@property (nonatomic, readwrite) BOOL isMinimized;
@property (nonatomic, readwrite) BOOL isFullscreen;
@property (nonatomic) BOOL closing;

@property (nonatomic) BOOL responsive;          // scene follows window size (app relayouts)
@property (nonatomic) BOOL stretchToFill;       // scaled modes: YES = fill the window, NO = aspect-fit
@property (nonatomic) CGSize sceneSize;         // last size committed to the scene (app orientation space)
@property (nonatomic, strong) UIView *scaleView;   // plain wrapper that carries the scale transform (PullOver style)
@property (nonatomic) BOOL forcePad;           // "iPad mode": always the iPad-sized layout profile
@property (nonatomic) CGSize renderedSize;      // size the app's pixels really have right now (= last acknowledged scene size)
@property (nonatomic) NSUInteger commitSeq;     // id of the newest scene-size request
@property (nonatomic) NSUInteger ackedSeq;      // id of the newest request the app has answered
@property (nonatomic, strong) NSTimer *reassertTimer;
@property (nonatomic) BOOL commitInFlight;       // a scene resize has been sent and not yet answered
@property (nonatomic, strong) UIView *curtain;   // hides the app while it is still sizing itself after opening
@property (nonatomic) BOOL curtainDropped;
@property (nonatomic, copy) NSArray<NSValue *> *origInsets;   // device safe-area insets, restored for full screen
@property (nonatomic) BOOL liveResizing;
@property (nonatomic) BOOL commitScheduled;

@property (nonatomic) CGRect restoreFrame;      // frame before going full screen
@property (nonatomic) CGRect resizeStartFrame;
@property (nonatomic) CGPoint dragOffset;
@property (nonatomic) CGSize lastHostSize;

// cached scene info (avoids NSInvocation calls on every frame while resizing)
@property (nonatomic) BOOL sceneInfoValid;
@property (nonatomic) BOOL portraitLike;
@property (nonatomic) CGSize legacySceneSize;
@property (nonatomic) CGFloat titleTextWidth;

// keyboard host view of this app (lives in the shared keyboard window, so we must clean it up ourselves)
@property (nonatomic, strong) UIView *keyboardHostView;

// remembered position from a previous session
@property (nonatomic) BOOL hasSavedOrigin;
@property (nonatomic) CGPoint savedOrigin;

@end

@implementation MWWindowView

#pragma mark - Initialization

- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0, 100, 300, 500)];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.clipsToBounds = NO;                       // shadow + resize handles live outside the bounds
    self.isOpen = YES;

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

    // Title bar gestures: drag to move, double tap to toggle full screen
    UIPanGestureRecognizer *titlePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(titleBarPanAction:)];
    titlePan.maximumNumberOfTouches = 1;
    [titleBar addGestureRecognizer:titlePan];

    UITapGestureRecognizer *titleDoubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(titleBarDoubleTapAction:)];
    titleDoubleTap.numberOfTapsRequired = 2;
    [titleBar addGestureRecognizer:titleDoubleTap];

    // View hierarchy
    [titleBar addSubview:blur];
    [titleBar addSubview:sep];
    [titleBar addSubview:icon];
    [titleBar addSubview:label];
    [titleBar addSubview:self.closeButton];
    [titleBar addSubview:self.minButton];
    [titleBar addSubview:self.maxButton];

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
    self.iconView.image = MWIconForBundleID(identifier);

    // Curtain: the very first frames of a freshly opened app are not at the window size yet. Instead of
    // showing a small / half-sized app for a moment we show the app icon and fade it out once the app has
    // answered its first resize (or after MW_CURTAIN_MAX at the latest).
    UIView *curtain = [[UIView alloc] init];
    curtain.backgroundColor = [UIColor systemBackgroundColor];
    curtain.userInteractionEnabled = NO;
    UIImageView *cIcon = [[UIImageView alloc] initWithImage:self.iconView.image];
    cIcon.tag = 77;
    cIcon.contentMode = UIViewContentModeScaleAspectFill;
    cIcon.clipsToBounds = YES;
    cIcon.layer.cornerRadius = 56 * 0.225;
    cIcon.frame = CGRectMake(0, 0, 56, 56);
    [curtain addSubview:cIcon];
    self.curtain = curtain;
    __weak typeof(self) weakCurtainSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MW_CURTAIN_MAX * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakCurtainSelf mw_dropCurtain];
    });
    if (!self.responsive) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakCurtainSelf mw_dropCurtain];
        });
    }

    // PullOver-style: the scene container keeps a fixed full-screen frame and is never transformed.
    // A plain wrapper view (top-left anchored) carries bounds + scale, so the container can't react to it.
    CGSize full = [self mw_fullSceneSize];
    UIView *wrapper = [[UIView alloc] initWithFrame:CGRectMake(0, 0, full.width, full.height)];
    wrapper.layer.anchorPoint = CGPointZero;
    wrapper.layer.position = CGPointZero;
    self.scaleView = wrapper;
    [self.mainView addSubview:wrapper];
    contentView.transform = CGAffineTransformIdentity;
    contentView.frame = CGRectMake(0, 0, full.width, full.height);
    [wrapper addSubview:contentView];
    [self.mainView addSubview:self.curtain];

    self.frame = [self mw_initialFrame];
    return self;
}

- (void)setDisplayTitle:(NSString *)title {
    self.titleLabel.text = title ?: @"";
    self.titleTextWidth = ceil([self.titleLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, MW_TITLEBAR_H)].width);
    [self setNeedsLayout];
}

// Decides how the app follows the window size.
//  Responsive: the scene is resized to the window and the app relayouts. Only apps that really support
//              arbitrary sizes do this; others ignore it, which shows up as cropped content.
//  Stretch:    the whole screen is scaled to fill the window (no bars, never cropped).
//  Fit:        like stretch but uniform; black bars when the window has another shape than the screen.
// Auto = Responsive for multitasking-capable apps (same rule the original tweak used), Stretch otherwise.
// Settings -> "Window content mode" picks the global mode; the scalemode plist can override one app.
- (void)mw_resolveMode {
    // Same idea as PullOver Pro: the app ALWAYS lays out at the real full-screen size (the scene is never
    // resized) and the whole thing is scaled to the window. Result: full resolution, free resize, and
    // nothing can be cropped because the app never sees a smaller scene.
    //   0 = Stretch (fills the window), 1 = Fit (keeps the screen shape, bars if needed),
    //   2 = Responsive (experimental: resizes the scene, many apps crop -> off by default)
    NSInteger cm = [MWPrefs contentMode];

    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:SCALE_MODE_PLIST];
    id override = self.bundleIdentifier ? prefs[self.bundleIdentifier] : nil;

    (void)cm;
    BOOL responsive = override ? [override boolValue] : YES;  // default: Stage-Manager style (scene follows the window)
    BOOL stretch = YES;
    // iPad mode (Settings): the app is laid out like on an iPad (regular size classes, >= 768pt) at the
    // window's own shape, then scaled uniformly -> follows the window, no stretching, no cropping.
    self.forcePad = [MWPrefs padMode];
    if (self.forcePad) responsive = YES;

    self.responsive = responsive;
    self.stretchToFill = stretch;
    self.mainView.backgroundColor = (responsive || stretch) ? [UIColor systemBackgroundColor] : [UIColor blackColor];
}

// Full-screen size in the scene's orientation space (what the app is laid out at when we don't touch it)
- (CGSize)mw_fullSceneSize {
    CGSize screen = [UIScreen mainScreen].bounds.size;
    CGFloat shortSide = MIN(screen.width, screen.height), longSide = MAX(screen.width, screen.height);
    BOOL portrait = [self contentViewOrientation] <= 2;
    return portrait ? CGSizeMake(shortSide, longSide) : CGSizeMake(longSide, shortSide);
}

- (CGRect)mw_initialFrame {
    CGRect cv = [self contentViewFrame];
    BOOL portraitLike = [self contentViewOrientation] <= 2;
    CGFloat bw = portraitLike ? cv.size.width : cv.size.height;
    CGFloat bh = portraitLike ? cv.size.height : cv.size.width;
    if (bw < 1 || bh < 1) { bw = 390; bh = 844; }

    // Re-opening an app: restore the size (and position) it had last time
    CGRect saved;
    if (MWLoadFrame(self.bundleIdentifier, &saved)) {
        CGFloat sw = MAX(saved.size.width, MW_MIN_WINDOW_W);
        CGFloat sh = MAX(saved.size.height, MW_MIN_WINDOW_H);
        self.hasSavedOrigin = YES;
        self.savedOrigin = saved.origin;
        return CGRectMake(saved.origin.x, saved.origin.y, sw, sh);
    }

    BOOL pad = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad;
    CGFloat w = round(bw * (pad ? 0.6 : 0.8));
    CGFloat h = round(w * bh / bw) + MW_TITLEBAR_H;

    CGSize screen = [UIScreen mainScreen].bounds.size;
    CGFloat maxH = MAX(screen.width, screen.height) - 140.0;
    if (maxH > 0 && h > maxH) {
        CGFloat f = maxH / h;
        w = round(w * f);
        h = round(h * f);
    }
    return CGRectMake(0, 100, MAX(w, MW_MIN_WINDOW_W), MAX(h, MW_MIN_WINDOW_H));
}

#pragma mark - Content View Geometry

- (NSUInteger)contentViewOrientation {
    if (!self.scene) return 1;
    @try {
        if ([self.scene respondsToSelector:@selector(settings)]) {
            id settings = [self.scene settings];
            if ([settings respondsToSelector:@selector(interfaceOrientation)]) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:
                    [settings methodSignatureForSelector:@selector(interfaceOrientation)]];
                [inv setSelector:@selector(interfaceOrientation)];
                [inv setTarget:settings];
                [inv invoke];
                NSInteger val = 0;
                [inv getReturnValue:&val];
                return (NSUInteger)val;
            }
        }
    } @catch (NSException *e) {}
    return 1;
}

- (CGRect)contentViewFrame {
    if (!self.scene) return [UIScreen mainScreen].bounds;
    @try {
        if ([self.scene respondsToSelector:@selector(settings)]) {
            id settings = [self.scene settings];
            if ([settings respondsToSelector:@selector(frame)]) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:
                    [settings methodSignatureForSelector:@selector(frame)]];
                [inv setSelector:@selector(frame)];
                [inv setTarget:settings];
                [inv invoke];
                CGRect frame;
                [inv getReturnValue:&frame];
                if (frame.size.width > 0 && frame.size.height > 0) return frame;
            }
        }
    } @catch (NSException *e) {}
    return [UIScreen mainScreen].bounds;
}

- (void)updateContentViewFrame:(CGRect)frame {
    [self mw_pushSceneFrame:frame windowed:(self.responsive && !self.isFullscreen) completion:nil];
}

// Sends a new frame (+ windowed safe-area state) to the app's scene. `completion` runs when the app
// has answered the update (or immediately if the update could not be sent).
- (void)mw_pushSceneFrame:(CGRect)frame windowed:(BOOL)windowed completion:(void (^)(void))completion {
    if (!self.scene) { if (completion) completion(); return; }
    @try {
#if MW_WINDOWED_SAFE_AREA
        if (!self.origInsets) {
            id cur = [self.scene respondsToSelector:@selector(settings)] ? [self.scene settings] : nil;
            NSMutableArray *o = [NSMutableArray array];
            BOOL all = YES;
            for (NSString *n in MWInsetNames()) {
                UIEdgeInsets v;
                if (MWGetInsets(cur, n, &v)) [o addObject:[NSValue valueWithUIEdgeInsets:v]];
                else { all = NO; break; }
            }
            self.origInsets = all ? o : @[];
        }
#endif
        id ms = [self.scene respondsToSelector:@selector(mutableSettings)] ? [self.scene mutableSettings] : nil;
        if (!ms) { if (completion) completion(); return; }

        MWSetFrameOnSettings(ms, frame);
#if MW_WINDOWED_SAFE_AREA
        if (windowed) {
            MWApplyWindowedInsets(ms);
        } else {
            NSArray *names = MWInsetNames();
            if (self.origInsets.count == names.count)
                for (NSUInteger i = 0; i < names.count; i++)
                    MWSetInsets(ms, names[i], [self.origInsets[i] UIEdgeInsetsValue]);
            MWSetBoolSetting(ms, @"statusBarDisabled", NO);
        }
#endif
        void (^done)(void) = completion ? ^{ completion(); } : nil;
        if ([self.scene respondsToSelector:@selector(updateSettings:withTransitionContext:completion:)]) {
            [self.scene updateSettings:ms withTransitionContext:nil completion:done];
        } else if ([self.scene respondsToSelector:@selector(updateSettings:withTransitionContext:)]) {
            [self.scene updateSettings:ms withTransitionContext:nil];
            if (done) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), done);
        } else if (done) {
            done();
        }
    } @catch (NSException *e) {
        NSLog(@"[MiniStage] pushSceneFrame exception: %@", e);
        if (completion) completion();
    }
}

// Called from the FBScene hook (any thread): whatever SpringBoard tries to push, our window's size wins.
+ (void)mw_applyStateToSettings:(id)settings forScene:(id)scene {
    if (!settings || !scene || ![scene respondsToSelector:@selector(identifier)]) return;
    CGSize size; BOOL windowed;
    if (!MWStateGet([scene identifier], &size, &windowed)) return;
    if (size.width < 1 || size.height < 1) return;
    MWSetFrameOnSettings(settings, CGRectMake(0, 0, size.width, size.height));
#if MW_WINDOWED_SAFE_AREA
    if (windowed) MWApplyWindowedInsets(settings);
#endif
}

// Safety net: if something still changed the scene size behind our back, put it back.
- (void)mw_reassertTick {
    if (!self.responsive || self.closing || !self.scene) return;
    CGSize want = self.sceneSize;
    if (want.width < 1 || want.height < 1) return;
    CGSize cur = [self contentViewFrame].size;
    if (fabs(cur.width - want.width) > 1.0 || fabs(cur.height - want.height) > 1.0) {
        NSLog(@"[MiniStage] scene size drifted (%@ -> wanted %@), re-applying", NSStringFromCGSize(cur), NSStringFromCGSize(want));
        self.renderedSize = cur;      // what the app is really showing right now
        [self mw_commitSceneSize];
        [self mw_layoutContentCommit:NO];
    }
}

// Commits self.sceneSize to the app. The view keeps showing the app at the size it has REALLY rendered
// (renderedSize) until the app answers, so there is never a black strip or a cropped frame in between.
- (void)mw_commitSceneSize {
    CGSize target = self.sceneSize;
    if (target.width < 1 || target.height < 1) return;
    BOOL windowed = !self.isFullscreen;
    MWStateSet([self.scene identifier], target, windowed);

    NSUInteger seq = ++self.commitSeq;
    self.commitInFlight = YES;
    NSLog(@"[MiniStage] commit #%lu %@ scene=%@ rendered=%@", (unsigned long)seq, self.bundleIdentifier,
          NSStringFromCGSize(target), NSStringFromCGSize(self.renderedSize));
    __weak typeof(self) weakSelf = self;
    __block BOOL answered = NO;
    void (^onAnswer)(void) = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (answered) return;
            answered = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MW_COMMIT_SETTLE_DELAY * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                MWWindowView *s = weakSelf;
                if (!s || seq < s.ackedSeq) return;
                s.ackedSeq = seq;
                s.renderedSize = target;
                if (seq == s.commitSeq) s.commitInFlight = NO;
                [s mw_layoutContentCommit:NO];
                NSLog(@"[MiniStage] answered #%lu %@ -> rendered=%@", (unsigned long)seq, s.bundleIdentifier, NSStringFromCGSize(target));
                // first answer: the app now has its real size, let the curtain go
                if (!s.curtainDropped) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{ [weakSelf mw_dropCurtain]; });
                }
                // something changed while we were waiting (window dragged on): catch up
                if (!s.closing) [s mw_layoutContentCommit:YES];
            });
        });
    };
    [self mw_pushSceneFrame:CGRectMake(0, 0, target.width, target.height) windowed:windowed completion:onAnswer];
    // If the app never answers, trust the request after a while.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MW_COMMIT_ACK_TIMEOUT * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), onAnswer);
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
    self.titleBar.frame = CGRectMake(0, 0, w, titleH);
    self.titleBlur.frame = self.titleBar.bounds;
    self.titleSeparator.frame = CGRectMake(0, titleH - px, w, px);
    // Full screen: the app gets the whole window and the (translucent) title bar floats over it,
    // so a full-screen window is a pixel-exact 1:1 of the screen (no black bars, nothing scaled).
    if (self.isFullscreen) {
        self.mainView.frame = b;
    } else {
        self.mainView.frame = CGRectMake(0, titleH, w, MAX(0, h - titleH));
    }

    self.curtain.frame = self.mainView.bounds;
    UIView *cIcon = [self.curtain viewWithTag:77];
    cIcon.center = CGPointMake(CGRectGetMidX(self.curtain.bounds), CGRectGetMidY(self.curtain.bounds));
    cIcon.hidden = MIN(self.curtain.bounds.size.width, self.curtain.bounds.size.height) < 90;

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

    self.closeButton.frame = CGRectMake(MW_LIGHT_LEFT, y, MW_LIGHT_D, MW_LIGHT_D);
    self.minButton.frame   = CGRectMake(MW_LIGHT_LEFT + (MW_LIGHT_D + MW_LIGHT_GAP), y, MW_LIGHT_D, MW_LIGHT_D);
    self.maxButton.frame   = CGRectMake(MW_LIGHT_LEFT + 2 * (MW_LIGHT_D + MW_LIGHT_GAP), y, MW_LIGHT_D, MW_LIGHT_D);

    // Space left for icon + title. Traffic lights always keep their place; the title degrades
    // gracefully (icon + title -> icon only -> nothing) instead of overlapping/clipping.
    CGFloat leftEdge = CGRectGetMaxX(self.maxButton.frame) + 14.0;
    CGFloat rightEdge = w - 14.0;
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

// Fits the hosted app into mainView. Never crops, never leaves bars.
//  responsive: the scene is asked to be the size of the window (floor: MW_MIN_LOGICAL_*; below that the app
//              keeps the floor layout and the scene is scaled down). Until the app has answered, the pixels it
//              already rendered are stretched over the window, so the window is always completely filled.
//  legacy:     scene untouched (full screen), stretched / fitted into the window.
// `commit == NO` only re-fits the transform (cheap, used every frame while the finger is down).
- (void)mw_layoutContentCommit:(BOOL)commit {
    UIView *cv = self.contentView;
    if (!cv) return;

    CGSize area = self.mainView.bounds.size;
    if (area.width < 1 || area.height < 1) return;

    if (commit || !self.sceneInfoValid) {
        self.portraitLike = [self contentViewOrientation] <= 2;
        if (!self.responsive) {
            CGSize full = [self mw_fullSceneSize];
            self.legacySceneSize = full;
            CGSize cur = [self contentViewFrame].size;
            if (!self.sceneInfoValid && (fabs(cur.width - full.width) > 1.0 || fabs(cur.height - full.height) > 1.0))
                [self updateContentViewFrame:CGRectMake(0, 0, full.width, full.height)];
        } else if (!self.sceneInfoValid) {
            // what the app is showing before we touched anything
            self.renderedSize = [self contentViewFrame].size;
            if (self.reassertTimer == nil) {
                __weak typeof(self) weakSelf = self;
                self.reassertTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
                    MWWindowView *s = weakSelf;
                    if (!s) { [t invalidate]; return; }
                    [s mw_reassertTick];
                }];
            }
        }
        self.sceneInfoValid = YES;
    }
    BOOL portraitLike = self.portraitLike;
    CGSize sceneSize;

    if (self.responsive) {
        if (commit || self.sceneSize.width < 1 || self.sceneSize.height < 1) {
            // Scene size = window size. Only when the window is smaller than the floor the app keeps the floor
            // layout and everything is scaled down by `s`; the shape of the scene always equals the window's.
            CGFloat minW = self.forcePad ? MW_PAD_LOGICAL_W : MW_MIN_LOGICAL_W;
            CGFloat minH = self.forcePad ? MW_PAD_LOGICAL_H : MW_MIN_LOGICAL_H;
            CGFloat s = MIN(1.0, MIN(area.width / minW, area.height / minH));
            CGSize visual = CGSizeMake(round(area.width / s), round(area.height / s));
            CGSize logical = portraitLike ? visual : CGSizeMake(visual.height, visual.width);
            CGFloat dw = fabs(logical.width - self.sceneSize.width);
            CGFloat dh = fabs(logical.height - self.sceneSize.height);
            BOOL first = self.sceneSize.width < 1 || self.sceneSize.height < 1;
            BOOL changed = dw > 0.5 || dh > 0.5;
            // While the finger is down: one resize in flight at a time and no tiny steps. The window itself
            // keeps following the finger every frame (stretch), the app catches up in bigger, clean steps.
            BOOL allowed = !self.liveResizing || first || (!self.commitInFlight && MAX(dw, dh) >= MW_LIVE_MIN_DELTA);
            if (changed && allowed) {
                self.sceneSize = logical;
                [self mw_commitSceneSize];
            }
        }
        BOOL haveRendered = self.renderedSize.width >= 1 && self.renderedSize.height >= 1;
        sceneSize = haveRendered ? self.renderedSize : self.sceneSize;
    } else {
        sceneSize = self.legacySceneSize;
    }

    CGSize viewSize = portraitLike ? sceneSize : CGSizeMake(sceneSize.height, sceneSize.width);
    if (viewSize.width < 1 || viewSize.height < 1) return;

    // Fill the window exactly (the scene already has the window's shape, so this is a uniform scale to
    // within rounding; while the app is still catching up it is a brief stretch instead of bars / cropping).
    CGFloat sx = area.width / viewSize.width;
    CGFloat sy = area.height / viewSize.height;
    CGPoint pos = CGPointZero;
    if (!self.responsive && !self.stretchToFill) {
        sx = sy = MIN(sx, sy);
        pos = CGPointMake((area.width - viewSize.width * sx) / 2.0, (area.height - viewSize.height * sy) / 2.0);
    }

    UIView *sv = self.scaleView ?: cv;
    if (!CGPointEqualToPoint(sv.layer.anchorPoint, CGPointZero)) sv.layer.anchorPoint = CGPointZero;
    if (!CGSizeEqualToSize(sv.bounds.size, viewSize) || !CGPointEqualToPoint(sv.bounds.origin, CGPointZero))
        sv.bounds = CGRectMake(0, 0, viewSize.width, viewSize.height);
    if (sv != cv && !CGSizeEqualToSize(cv.bounds.size, viewSize)) {
        cv.transform = CGAffineTransformIdentity;
        cv.frame = CGRectMake(0, 0, viewSize.width, viewSize.height);
        for (UIView *hv in cv.subviews) hv.frame = cv.bounds;
    }
    if (!CGPointEqualToPoint(sv.layer.position, pos)) sv.layer.position = pos;
    CGAffineTransform t = CGAffineTransformMakeScale(sx, sy);
    if (!CGAffineTransformEqualToTransform(sv.transform, t)) sv.transform = t;
}

- (void)mw_dropCurtain {
    if (self.curtainDropped) return;
    self.curtainDropped = YES;
    UIView *c = self.curtain;
    [UIView animateWithDuration:0.22 animations:^{ c.alpha = 0; } completion:^(BOOL f) {
        [c removeFromSuperview];
    }];
    if (self.curtain == c) self.curtain = nil;
}

- (void)mw_scheduleCommit {
    if (self.commitScheduled) return;
    self.commitScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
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

    for (UIView *sub in [[self.contentView subviews] copy]) {
        [sub removeFromSuperview];
    }
    // The keyboard host view of the previous layer set is stale now (keyboard closed or replaced).
    // Leaving it behind in the shared keyboard window keeps a dead layer host alive.
    if (self.keyboardHostView) {
        [self.keyboardHostView removeFromSuperview];
        self.keyboardHostView = nil;
    }

    if (![self.scene respondsToSelector:@selector(layerManager)]) return;
    id layerManager = [self.scene layerManager];
    NSArray *layers = [[layerManager layers] copy];       // snapshot: the manager may mutate while we iterate
    if (!layers) return;
    if (![self.contentView respondsToSelector:@selector(_createHostViewForLayer:)]) return;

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
    CGSize hs = host.bounds.size;
    CGSize s = self.bounds.size;
    CGFloat top = host.safeAreaInsets.top;
    CGFloat step = (CGFloat)(idx % 6);

    CGFloat x = round((hs.width - s.width) / 2.0) + (step - 2.0) * 26.0;
    CGFloat y = top + 36.0 + step * 26.0;
    x = MAX(0, MIN(x, hs.width - s.width));
    y = MAX(top, MIN(y, hs.height - s.height - 20.0));
    self.frame = CGRectMake(x, y, s.width, s.height);
    if (self.hasSavedOrigin) {                       // same place as last time (kept on screen)
        self.frame = CGRectMake(self.savedOrigin.x, self.savedOrigin.y, s.width, s.height);
        self.center = [self mw_clampedCenter:self.center];
    }
    self.lastHostSize = hs;
    [self layoutIfNeeded];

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

- (void)didMoveToSuperview {
    [super didMoveToSuperview];
    if (self.superview) self.lastHostSize = self.superview.bounds.size;
}

#pragma mark - Host changes (rotation etc.)

- (CGRect)mw_fullscreenFrame {
    return self.superview.bounds;
}

- (CGPoint)mw_clampedCenter:(CGPoint)center {
    UIView *host = self.superview;
    if (!host) return center;
    CGSize s = self.bounds.size;
    CGSize hs = host.bounds.size;
    CGFloat top = host.safeAreaInsets.top;
    CGFloat keep = 96.0;                                        // always keep this much reachable

    CGFloat ox = center.x - s.width / 2.0;
    CGFloat oy = center.y - s.height / 2.0;
    ox = MAX(keep - s.width, MIN(ox, hs.width - keep));
    oy = MAX(top, MIN(oy, hs.height - MW_TITLEBAR_H - 6.0));
    return CGPointMake(ox + s.width / 2.0, oy + s.height / 2.0);
}

- (void)mw_saveFrame {
    if (!self.bundleIdentifier || self.closing) return;
    CGRect f = self.isFullscreen ? self.restoreFrame : self.frame;
    if (f.size.width < MW_MIN_WINDOW_W || f.size.height < MW_MIN_WINDOW_H) return;
    MWSaveFrame(self.bundleIdentifier, f);
}

- (void)mw_hostBoundsDidChange {
    UIView *host = self.superview;
    if (!host || self.closing) return;

    CGSize hs = host.bounds.size;
    if (CGSizeEqualToSize(hs, self.lastHostSize)) return;
    BOOL first = CGSizeEqualToSize(self.lastHostSize, CGSizeZero);
    self.lastHostSize = hs;
    if (first || self.isMinimized) return;

    if (self.isFullscreen) {
        self.frame = [self mw_fullscreenFrame];
    } else {
        self.center = [self mw_clampedCenter:self.center];
    }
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
    UIView *host = self.superview;
    CGRect hb = host.bounds;
    CGFloat safeTop = host.safeAreaInsets.top;

    CGFloat left = CGRectGetMinX(start), right = CGRectGetMaxX(start);
    CGFloat top = CGRectGetMinY(start), bottom = CGRectGetMaxY(start);

    if (edges & MWEdgeLeft)   left   += t.x;
    if (edges & MWEdgeRight)  right  += t.x;
    if (edges & MWEdgeTop)    top    += t.y;
    if (edges & MWEdgeBottom) bottom += t.y;

    // stay inside the screen
    if (edges & MWEdgeLeft)   left   = MAX(left, CGRectGetMinX(hb));
    if (edges & MWEdgeRight)  right  = MIN(right, CGRectGetMaxX(hb));
    if (edges & MWEdgeTop)    top    = MAX(top, CGRectGetMinY(hb) + safeTop);
    if (edges & MWEdgeBottom) bottom = MIN(bottom, CGRectGetMaxY(hb));

    // minimum size: the edge being dragged stops, the opposite edge stays put
    if (right - left < MW_MIN_WINDOW_W) {
        if (edges & MWEdgeLeft) left = right - MW_MIN_WINDOW_W; else right = left + MW_MIN_WINDOW_W;
    }
    if (bottom - top < MW_MIN_WINDOW_H) {
        if (edges & MWEdgeTop) top = bottom - MW_MIN_WINDOW_H; else bottom = top + MW_MIN_WINDOW_H;
    }

    return CGRectMake(left, top, right - left, bottom - top);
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

    CGRect target;
    CGFloat radius;
    CGFloat shadow;

    self.sceneSize = CGSizeZero;     // force a new commit: windowed <-> full screen changes the safe-area state
    if (!self.isFullscreen) {
        self.restoreFrame = self.frame;
        self.isFullscreen = YES;
        target = [self mw_fullscreenFrame];
        radius = 0;
        shadow = 0;
    } else {
        self.isFullscreen = NO;
        CGRect rf = self.restoreFrame;
        if (rf.size.width < MW_MIN_WINDOW_W || rf.size.height < MW_MIN_WINDOW_H) rf = [self mw_initialFrame];
        target = rf;
        radius = MW_CORNER_RADIUS;
        shadow = MW_SHADOW_OPACITY;
        MWSaveFrame(self.bundleIdentifier, rf);
    }

    void (^changes)(void) = ^{
        self.frame = target;
        self.chromeView.layer.cornerRadius = radius;
        self.layer.shadowOpacity = shadow;
        [self layoutIfNeeded];      // runs layout inside the animation -> chrome, content & shadow animate together
    };

    if (animated) {
        [self mw_animate:changes completion:nil];
    } else {
        changes();
    }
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

    self.hidden = NO;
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
    [self mw_saveFrame];                             // remember size/position for the next "Open in Window"
    self.closing = YES;
    self.userInteractionEnabled = NO;

    [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.alpha = 0;
        self.transform = CGAffineTransformMakeScale(0.92, 0.92);
    } completion:^(BOOL finished) {
        [self mw_teardown];
    }];
}

- (void)mw_teardown {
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
    // Note: static assertion dict cleaned up by Tweak.x _didExitWithContext hook

    // Stop keep-alive timer
    [MWSceneHelper stopKeepAliveForBundleID:self.bundleIdentifier];

    [self.reassertTimer invalidate];
    self.reassertTimer = nil;

    // Responsive mode changed the app's scene size: give it back the full screen size
    // (self.closing is already YES, so the FBScene hook no longer forces our window size).
    NSString *stateSceneID = [self.scene identifier];
    MWStateClear(stateSceneID);
    if (self.responsive) {
        CGSize full = [self mw_fullSceneSize];
        [self mw_pushSceneFrame:CGRectMake(0, 0, full.width, full.height) windowed:NO completion:nil];
    }

    // Stop forcing the app to stay "foreground". The bundle id has to be released too, otherwise the
    // FBScene / deactivation hooks in Tweak.x keep the scene alive after the window is gone.
    NSString *sceneID = [self.scene identifier];
    if (sceneID) [[MWBackgrounderManager sharedInstance] setForegroundSceneID:sceneID enabled:NO];
    [[MWBackgrounderManager sharedInstance] setForeground:self.bundleIdentifier enabled:NO];
    [MWSceneHelper sleepScene:self.bundleIdentifier];
    [MWPassthroughWindow removeWindowedId:self.bundleIdentifier];

    [self.keyboardHostView removeFromSuperview];
    self.keyboardHostView = nil;

    // Invalidate the container to prevent dealloc crash
    if ([self.contentView respondsToSelector:@selector(invalidate)]) {
        [(id)self.contentView invalidate];
    }

    [self.contentView removeFromSuperview];
    [self removeFromSuperview];

    // Closing the window = closing the app, otherwise YouTube / TikTok / Instagram keep playing audio
    // in the background.
    if ([MWPrefs closeKillsApp] && ![MWPassthroughWindow windowViewForBundleID:self.bundleIdentifier]) {
        NSString *bid = [self.bundleIdentifier copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [MWSceneHelper terminateApp:bid];
        });
    }
}

@end
