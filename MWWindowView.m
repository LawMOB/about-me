#import "MWWindowView.h"
#import "MWSceneHelper.h"
#import "MWBackgrounderManager.h"
#import "MWPassthroughWindow.h"
#import "MWDock.h"
#import "MWSidebar.h"
#import "MWPrefs.h"
#import <QuartzCore/QuartzCore.h>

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

// ---- Look & feel ---------------------------------------------------------------------------
#define MW_TITLEBAR_H       32.0
// Window corner radius: set by the slider in Settings, cached because layout asks for it all the time.
static CGFloat MWRadiusCache = -1;
static CGFloat MWCornerRadiusValue(void) {
    if (MWRadiusCache < 0) MWRadiusCache = [MWPrefs windowCornerRadius];
    return MWRadiusCache;
}
#define MW_CORNER_RADIUS    MWCornerRadiusValue()
#define MW_LIGHT_D          14.0     // traffic light diameter
#define MW_LIGHT_GAP        8.0
#define MW_LIGHT_LEFT       16.0
#define MW_ICON_SIZE        18.0
#define MW_ICON_TEXT_GAP    6.0
#define MW_SHADOW_OPACITY   0.40
#define MW_SHADOW_RADIUS    24.0
#define MW_SHADOW_OFFSET_Y  12.0

// ---- Sizing --------------------------------------------------------------------------------
// The app always runs at the real screen size and the whole screen is scaled uniformly to fit the window
// ("Fit"). The window keeps the screen's shape when resized, so there are no bars and nothing is cropped.
// Smallest window (chrome included); the title bar degrades gracefully when it gets narrow.
#define MW_MIN_WINDOW_W     120.0
#define MW_MIN_WINDOW_H     160.0
// PullOver Pro sizing: the app always runs at the real screen size and the whole screen is shown scaled down
// by (screen width - MW_WINDOW_SIDE_MARGIN) / screen width. The app is never resized, so nothing is cropped
// and nothing is stretched.
#define MW_WINDOW_SIDE_MARGIN 50.0
// The app needs a moment to re-layout after a scene size change; until then the old size stays on screen.
#define MW_SCENE_SWITCH_DELAY 0.30
#define MW_CURTAIN_MAX        3.5
// If the app never answers a scene size request, trust it after this long.
#define MW_SCENE_FALLBACK     2.5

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

@property (nonatomic, strong) UIView *scaleView;   // plain wrapper that carries the scale transform (PullOver style)
@property (nonatomic) CGFloat contentAspect;    // width / height of the scaled screen (window content keeps this shape)
@property (nonatomic) BOOL liveResizing;

@property (nonatomic) CGRect restoreFrame;      // frame before going full screen
@property (nonatomic) CGRect resizeStartFrame;
@property (nonatomic) CGPoint dragOffset;
@property (nonatomic) CGSize lastHostSize;

// cached scene info (avoids NSInvocation calls on every frame while resizing)
@property (nonatomic) BOOL sceneInfoValid;
@property (nonatomic) BOOL portraitLike;
@property (nonatomic) CGSize sceneSize;         // scene size we asked the app for
@property (nonatomic) CGSize shownSceneSize;    // scene size the pixels on screen really have (follows sceneSize after a delay)
@property (nonatomic) NSUInteger sceneToken;
@property (nonatomic, strong) NSTimer *reassertTimer;
@property (nonatomic, strong) UIView *curtain;
@property (nonatomic) BOOL curtainDropped;
@property (nonatomic) BOOL appPaused;
@property (nonatomic, copy) NSArray *hostedLayers;   // layers the current host views were made for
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

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(mw_cornerPrefChanged)
                                                 name:MWPrefsDidChangeNotification object:nil];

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
    self.iconView.image = MWIconForBundleID(identifier);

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

    // Curtain: a freshly opened app is not at the window size yet. Show its icon for a moment instead of
    // a half-sized app, then fade it out.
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
    [self.mainView addSubview:curtain];
    __weak typeof(self) weakCurtainSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MW_CURTAIN_MAX * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakCurtainSelf mw_dropCurtain];
    });

    self.frame = [self mw_initialFrame];
    return self;
}

- (void)setDisplayTitle:(NSString *)title {
    self.titleLabel.text = title ?: @"";
    self.titleTextWidth = ceil([self.titleLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, MW_TITLEBAR_H)].width);
    [self setNeedsLayout];
}

// Full-screen size in the scene's orientation space (what the app is laid out at when we don't touch it)
- (CGSize)mw_fullSceneSize {
    CGSize screen = [UIScreen mainScreen].bounds.size;
    CGFloat shortSide = MIN(screen.width, screen.height), longSide = MAX(screen.width, screen.height);
    BOOL portrait = [self contentViewOrientation] <= 2;
    return portrait ? CGSizeMake(shortSide, longSide) : CGSizeMake(longSide, shortSide);
}

// The app keeps the real screen size in a window as well (PullOver Pro style, see MW_WINDOW_SIDE_MARGIN).
- (CGSize)mw_windowedSceneSize {
    return [self mw_fullSceneSize];
}

- (CGSize)mw_desiredSceneSize {
    return self.isFullscreen ? [self mw_fullSceneSize] : [self mw_windowedSceneSize];
}

// Shape (w / h) of the window content area when it is a normal window
- (CGFloat)mw_windowedAspect {
    CGSize w = [self mw_windowedSceneSize];
    BOOL pl = [self contentViewOrientation] <= 2;
    CGSize v = pl ? w : CGSizeMake(w.height, w.width);
    return v.width / MAX(1.0, v.height);
}

- (CGRect)mw_initialFrame {
    CGSize full = [self mw_fullSceneSize];
    BOOL portraitLike = [self contentViewOrientation] <= 2;
    CGFloat bw = portraitLike ? full.width : full.height;
    if (bw < 1) bw = 390;
    CGFloat A = [self mw_windowedAspect];
    if (A < 0.1) A = 0.5;

    // Re-opening an app: restore the size (and position) it had last time
    CGRect saved;
    if (MWLoadFrame(self.bundleIdentifier, &saved)) {
        // frames saved by older versions may not have this shape: keep the width, fix the height
        CGFloat sw = MAX(saved.size.width, MAX(MW_MIN_WINDOW_W, (MW_MIN_WINDOW_H - MW_TITLEBAR_H) * A));
        CGFloat sh = MW_TITLEBAR_H + round(sw / A);
        self.hasSavedOrigin = YES;
        self.savedOrigin = saved.origin;
        return CGRectMake(saved.origin.x, saved.origin.y, sw, sh);
    }

    BOOL pad = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad;
    // PullOver Pro: screen width minus a margin (iPad: 60 % of the screen)
    CGFloat w = pad ? round(bw * 0.6) : MAX(MW_MIN_WINDOW_W, bw - MW_WINDOW_SIDE_MARGIN);
    CGFloat h = MW_TITLEBAR_H + round(w / A);

    CGSize screen = [UIScreen mainScreen].bounds.size;
    CGFloat maxH = MAX(screen.width, screen.height) - 60.0;
    if (maxH > 0 && h > maxH) {
        CGFloat f = maxH / h;
        w = round(w * f);
    }
    w = MAX(w, MW_MIN_WINDOW_W);
    return CGRectMake(0, 100, w, MW_TITLEBAR_H + round(w / A));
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
    [self mw_pushSceneFrame:frame completion:nil];
}

// Sends a new scene frame to the app. `completion` (main thread) runs when the app has answered the update.
- (void)mw_pushSceneFrame:(CGRect)frame completion:(void (^)(void))completion {
    if (!self.scene) return;
    @try {
        id mutableSettings = nil;
        if ([self.scene respondsToSelector:@selector(mutableSettings)])
            mutableSettings = [self.scene mutableSettings];
        if (!mutableSettings) return;

        if ([mutableSettings respondsToSelector:@selector(setFrame:)]) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:
                [mutableSettings methodSignatureForSelector:@selector(setFrame:)]];
            [inv setSelector:@selector(setFrame:)];
            [inv setTarget:mutableSettings];
            [inv setArgument:&frame atIndex:2];
            [inv invoke];
        }

        if ([self.scene respondsToSelector:@selector(updateSettings:withTransitionContext:completion:)]) {
            void (^answered)(void) = completion ? ^{ dispatch_async(dispatch_get_main_queue(), completion); } : nil;
            [self.scene updateSettings:mutableSettings withTransitionContext:nil completion:answered];
        } else if ([self.scene respondsToSelector:@selector(updateSettings:withTransitionContext:)]) {
            [self.scene updateSettings:mutableSettings withTransitionContext:nil];
            if (completion) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), completion);
        }
    } @catch (NSException *e) {}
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

    // while the finger is down only the scale is refitted (cheap); everything else on release
    [self mw_layoutContentCommit:!self.liveResizing];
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

#pragma mark - Content layout (Fit)

// Fits the hosted app into mainView: the whole scene is scaled uniformly and centered. The window has the
// scene's shape, so there are no bars and nothing is cropped.
//  windowed:    scene = real screen size as well (PullOver Pro style: the window only scales it)
//  full screen: scene = real screen size
// The scene size is sent to the app once per change; until the app has re-laid out (MW_SCENE_SWITCH_DELAY)
// the pixels already on screen keep their old size mapping, so there is no cropped / half-filled frame.
// `commit == NO` only refits the transform (cheap, used every frame while the finger is down).
- (void)mw_layoutContentCommit:(BOOL)commit {
    UIView *cv = self.contentView;
    if (!cv) return;

    CGSize area = self.mainView.bounds.size;
    if (area.width < 1 || area.height < 1) return;

    // Scene info is cached while resizing: reading it goes through NSInvocation and is slow.
    if (commit || !self.sceneInfoValid) {
        BOOL wasPortrait = self.portraitLike;
        BOOL hadInfo = self.sceneInfoValid;
        self.portraitLike = [self contentViewOrientation] <= 2;
        self.contentAspect = [self mw_windowedAspect];

        CGSize want = [self mw_desiredSceneSize];
        BOOL first = !hadInfo;
        if (first || fabs(want.width - self.sceneSize.width) > 0.5 || fabs(want.height - self.sceneSize.height) > 0.5) {
            [self mw_applySceneSize:want first:first];
        }
        self.sceneInfoValid = YES;

        if (hadInfo && wasPortrait != self.portraitLike) {          // screen rotated: window takes the new shape
            __weak typeof(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf mw_conformToScreenShape]; });
        }
    }

    CGSize sceneSize = (self.shownSceneSize.width >= 1 && self.shownSceneSize.height >= 1) ? self.shownSceneSize : self.sceneSize;
    BOOL portraitLike = self.portraitLike;
    // contentView lives in the window's (screen) orientation space
    CGSize viewSize = portraitLike ? sceneSize : CGSizeMake(sceneSize.height, sceneSize.width);
    if (viewSize.width < 1 || viewSize.height < 1) return;

    CGFloat sc = MIN(area.width / viewSize.width, area.height / viewSize.height);
    CGPoint pos = CGPointMake(round((area.width - viewSize.width * sc) / 2.0),
                              round((area.height - viewSize.height * sc) / 2.0));

    // The wrapper carries the geometry; the scene container itself is only (re)sized when the scene size changes.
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
    CGAffineTransform t = CGAffineTransformMakeScale(sc, sc);
    if (!CGAffineTransformEqualToTransform(sv.transform, t)) sv.transform = t;

}

// Sends the scene size to the app. The on-screen mapping only moves to the new size once the app has ANSWERED
// the update (+ a short settle). Until then the pixels already on screen keep their old size, fitted uniformly:
// worst case a few side bars, never a cropped or stretched app. (An app that ignores the size change simply
// stays like that.)
- (void)mw_applySceneSize:(CGSize)want first:(BOOL)first {
    self.sceneSize = want;
    NSUInteger token = ++self.sceneToken;
    if (first || self.shownSceneSize.width < 1) self.shownSceneSize = [self contentViewFrame].size;   // what the app shows right now
    if (fabs(self.shownSceneSize.width - want.width) < 1.0 && fabs(self.shownSceneSize.height - want.height) < 1.0) {
        // the app already has the real screen size (the normal case): nothing to wait for
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self mw_dropCurtain]; });
        if (!self.reassertTimer) {
            __weak typeof(self) weakSelf0 = self;
            self.reassertTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
                MWWindowView *w = weakSelf0;
                if (!w) { [t invalidate]; return; }
                [w mw_reassertSceneSize];
            }];
        }
        return;
    }
    NSLog(@"[MiniStage] scene size %@ -> %@ (%@), waiting for the app", NSStringFromCGSize(self.shownSceneSize),
          NSStringFromCGSize(want), self.bundleIdentifier);

    if (!self.reassertTimer) {
        __weak typeof(self) weakSelf = self;
        self.reassertTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
            MWWindowView *w = weakSelf;
            if (!w) { [t invalidate]; return; }
            [w mw_reassertSceneSize];
        }];
    }

    // Moves the on-screen mapping to the new size (once per request).
    __weak typeof(self) weakSelf = self;
    __block BOOL switched = NO;
    void (^switchNow)(NSString *) = ^(NSString *why) {
        MWWindowView *w = weakSelf;
        if (!w || switched || token != w.sceneToken || w.closing) return;
        switched = YES;
        NSLog(@"[MiniStage] showing %@ at scene size %@ (%@)", w.bundleIdentifier, NSStringFromCGSize(want), why);
        w.shownSceneSize = want;
        [w mw_layoutContentCommit:NO];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf mw_dropCurtain]; });
    };
    __block BOOL answered = NO;
    void (^send)(void) = ^{
        MWWindowView *w = weakSelf;
        if (!w || token != w.sceneToken || w.closing) return;
        [w mw_pushSceneFrame:CGRectMake(0, 0, want.width, want.height) completion:^{
            if (answered) return;
            answered = YES;
            // the app has the new size: give it a moment to draw
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MW_SCENE_SWITCH_DELAY * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ switchNow(@"app answered"); });
        }];
    };
    send();
    // A freshly launched / sleeping app may drop the first update: ask again.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (!answered) send(); });
    // No answer at all: assume the app has taken the size (it normally has by now).
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MW_SCENE_FALLBACK * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ switchNow(@"no answer, assuming"); });
}

// If SpringBoard (or the app) put the scene back to another size behind our back, ask again.
- (void)mw_reassertSceneSize {
    if (self.closing || !self.scene || self.sceneSize.width < 1) return;
    CGSize cur = [self contentViewFrame].size;
    if (fabs(cur.width - self.sceneSize.width) > 1.0 || fabs(cur.height - self.sceneSize.height) > 1.0) {
        NSLog(@"[MiniStage] scene size drifted to %@ (wanted %@), re-applying", NSStringFromCGSize(cur), NSStringFromCGSize(self.sceneSize));
        self.shownSceneSize = cur;
        [self mw_applySceneSize:self.sceneSize first:NO];
    }
}

- (void)mw_dropCurtain {
    if (self.curtainDropped) return;
    self.curtainDropped = YES;
    UIView *c = self.curtain;
    self.curtain = nil;
    [UIView animateWithDuration:0.22 animations:^{ c.alpha = 0; } completion:^(BOOL f) { [c removeFromSuperview]; }];
}

// width / height of the window's content area (the screen's shape)
- (CGFloat)mw_contentAspect {
    if (self.contentAspect > 0.05) return self.contentAspect;
    return [self mw_windowedAspect];
}

// After a rotation the screen has another shape: give the window that shape too (same width if it fits).
- (void)mw_conformToScreenShape {
    UIView *host = self.superview;
    if (!host || self.closing || self.isFullscreen || self.isMinimized) return;
    CGFloat A = [self mw_contentAspect];
    CGFloat top = host.safeAreaInsets.top;
    CGFloat maxW = MIN(host.bounds.size.width, (host.bounds.size.height - top - MW_TITLEBAR_H) * A);
    CGFloat w = MAX(MW_MIN_WINDOW_W, MIN(self.bounds.size.width, maxW));
    CGFloat h = MW_TITLEBAR_H + round(w / A);
    if (fabs(self.bounds.size.width - w) < 0.5 && fabs(self.bounds.size.height - h) < 0.5) return;
    CGPoint o = self.frame.origin;
    self.frame = CGRectMake(o.x, o.y, w, h);
    self.center = [self mw_clampedCenter:self.center];
    [self mw_saveFrame];
}

// FrontBoard returns the layers as an NSOrderedSet on newer iOS (and as an NSArray on older ones).
static NSArray *MWLayerArray(id collection) {
    if (!collection) return nil;
    if ([collection isKindOfClass:[NSArray class]]) return [collection copy];
    if ([collection respondsToSelector:@selector(array)]) return [[collection array] copy];
    if ([collection respondsToSelector:@selector(allObjects)]) return [[collection allObjects] copy];
    return nil;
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
    NSArray *layers = MWLayerArray([layerManager layers]);   // snapshot: the manager may mutate while we iterate
    if (!layers) return;
    if (![self.contentView respondsToSelector:@selector(_createHostViewForLayer:)]) return;
    self.hostedLayers = layers;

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

    // Opens out of the middle of the sidebar line (see mw_flyToPlace:). The quick fade hides the very first,
    // razor-thin frames.
    self.alpha = 0;
    self.transform = CGAffineTransformIdentity;
    [self mw_flyToPlace:YES completion:^{ [self mw_clearFlyAnimations]; }];
    [UIView animateWithDuration:0.14 delay:0.02 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ self.alpha = 1; } completion:nil];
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

// Resizing = scaling: whichever edge / corner is dragged, the window keeps the screen's shape and the
// opposite edge (or corner) stays where it is.
- (CGRect)mw_frameByResizing:(CGRect)start edges:(MWEdge)edges translation:(CGPoint)t {
    UIView *host = self.superview;
    CGRect hb = host.bounds;
    CGFloat safeTop = host.safeAreaInsets.top;
    CGFloat th = MW_TITLEBAR_H;
    CGFloat A = [self mw_contentAspect];

    CGFloat dw = start.size.width, dh = start.size.height;
    if (edges & MWEdgeLeft)   dw -= t.x;
    if (edges & MWEdgeRight)  dw += t.x;
    if (edges & MWEdgeTop)    dh -= t.y;
    if (edges & MWEdgeBottom) dh += t.y;

    BOOL horiz = (edges & (MWEdgeLeft | MWEdgeRight)) != 0;
    BOOL vert  = (edges & (MWEdgeTop | MWEdgeBottom)) != 0;
    CGFloat wFromW = dw;
    CGFloat wFromH = (dh - th) * A;
    CGFloat newW = (horiz && vert) ? (wFromW + wFromH) / 2.0 : (horiz ? wFromW : wFromH);

    CGFloat minW = MAX(MW_MIN_WINDOW_W, (MW_MIN_WINDOW_H - th) * A);
    CGFloat availW = (edges & MWEdgeLeft) ? CGRectGetMaxX(start) - CGRectGetMinX(hb)
                                          : CGRectGetMaxX(hb) - CGRectGetMinX(start);
    CGFloat availH = (edges & MWEdgeTop) ? CGRectGetMaxY(start) - (CGRectGetMinY(hb) + safeTop)
                                         : CGRectGetMaxY(hb) - CGRectGetMinY(start);
    CGFloat maxW = MAX(minW, MIN(availW, (availH - th) * A));
    newW = round(MAX(minW, MIN(newW, maxW)));
    CGFloat newH = th + round(newW / A);

    CGFloat left = (edges & MWEdgeLeft) ? CGRectGetMaxX(start) - newW : CGRectGetMinX(start);
    CGFloat top  = (edges & MWEdgeTop)  ? CGRectGetMaxY(start) - newH : CGRectGetMinY(start);
    return CGRectMake(left, top, newW, newH);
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
            // Scales the window (screen shape is kept), see mw_frameByResizing:.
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

- (void)mw_cornerPrefChanged {
    MWRadiusCache = -1;
    if (self.isFullscreen) return;
    self.chromeView.layer.cornerRadius = MW_CORNER_RADIUS;
    [self setNeedsLayout];      // shadow path follows the radius
}

- (void)maxButtonAction:(id)sender {
    [self toggleFullscreenAnimated:YES];
}

- (void)toggleFullscreenAnimated:(BOOL)animated {
    if (self.isMinimized || self.closing || !self.superview) return;
    [self mw_bringToFront];

    CGRect target;
    CGFloat radius;
    CGFloat shadow;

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

// ---- Window <-> sidebar line ---------------------------------------------------------------------
// A window opens out of the middle of the sidebar line and minimizes back into it. The window starts as a thin
// capsule exactly on the line; its top and bottom stretch away from the middle first (height), then it widens
// (width) while the centre travels to its place - each on its own spring / timing, which is what makes it look
// like the line unfolds into the window. Done with layer animations so width and height can move separately.

static CASpringAnimation *MWSpringAnim(NSString *keyPath, id from, id to, CGFloat stiffness, CGFloat damping, CFTimeInterval delay) {
    CASpringAnimation *a = [CASpringAnimation animationWithKeyPath:keyPath];
    a.fromValue = from;
    a.toValue = to;
    a.mass = 1.0;
    a.stiffness = stiffness;
    a.damping = damping;
    a.initialVelocity = 0;
    a.duration = a.settlingDuration;
    a.beginTime = CACurrentMediaTime() + delay;
    a.fillMode = kCAFillModeBoth;
    return a;
}

static CABasicAnimation *MWEaseAnim(NSString *keyPath, id from, id to, CFTimeInterval duration, CFTimeInterval delay) {
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:keyPath];
    a.fromValue = from;
    a.toValue = to;
    a.duration = duration;
    a.beginTime = CACurrentMediaTime() + delay;
    a.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.45 :0.0 :0.2 :1.0];
    a.fillMode = kCAFillModeBoth;
    a.removedOnCompletion = NO;
    return a;
}

// toPlace == YES: line -> window (open / restore).  NO: window -> line (minimize).
- (void)mw_flyToPlace:(BOOL)toPlace completion:(void (^)(void))completion {
    MWSidebar *sb = [MWSidebar sharedSidebar];
    CGPoint line = [sb handleCenter];
    CGSize ls = [sb handleSize];
    CGPoint place = self.center;
    CGSize ws = self.bounds.size;
    CGFloat sx0 = MAX(0.004, ls.width / MAX(ws.width, 1.0));
    CGFloat sy0 = MAX(0.02, ls.height / MAX(ws.height, 1.0));

    CALayer *L = self.layer;
    [L removeAllAnimations];
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{ if (completion) completion(); }];
    if (toPlace) {
        [L addAnimation:MWSpringAnim(@"transform.scale.y", @(sy0), @1.0, 200, 24, 0.0) forKey:@"mw.sy"];
        [L addAnimation:MWSpringAnim(@"transform.scale.x", @(sx0), @1.0, 150, 21, 0.07) forKey:@"mw.sx"];
        [L addAnimation:MWSpringAnim(@"position", [NSValue valueWithCGPoint:line], [NSValue valueWithCGPoint:place], 170, 22, 0.0) forKey:@"mw.pos"];
    } else {
        // width collapses first, then the top and bottom curl back into the line
        [L addAnimation:MWEaseAnim(@"transform.scale.x", @1.0, @(sx0), 0.30, 0.0) forKey:@"mw.sx"];
        [L addAnimation:MWEaseAnim(@"transform.scale.y", @1.0, @(sy0), 0.36, 0.10) forKey:@"mw.sy"];
        [L addAnimation:MWEaseAnim(@"position", [NSValue valueWithCGPoint:place], [NSValue valueWithCGPoint:line], 0.46, 0.0) forKey:@"mw.pos"];
    }
    [CATransaction commit];
}

- (void)mw_clearFlyAnimations {
    [self.layer removeAnimationForKey:@"mw.sx"];
    [self.layer removeAnimationForKey:@"mw.sy"];
    [self.layer removeAnimationForKey:@"mw.pos"];
}

// Minimized = paused: the app is sent to the background and its process may sleep, like on a real device.
// Music apps are the exception, they keep playing. (Restoring wakes the app up again.)
- (void)mw_setAppPaused:(BOOL)paused {
    @try {
        [self mw_setAppPausedUnsafe:paused];
    } @catch (NSException *e) {
        NSLog(@"[MiniStage] pause/resume failed: %@", e);
    }
}

- (void)mw_setAppPausedUnsafe:(BOOL)paused {
    NSString *bid = self.bundleIdentifier;
    if (!bid.length || self.closing || paused == self.appPaused) return;
    if (paused && [MWSceneHelper isMusicApp:bid]) return;
    self.appPaused = paused;

    MWBackgrounderManager *mgr = [MWBackgrounderManager sharedInstance];
    NSString *sceneID = [self.scene identifier];
    if (paused) {
        [MWSceneHelper stopKeepAliveForBundleID:bid];
        if (sceneID) [mgr setForegroundSceneID:sceneID enabled:NO];
        [mgr setForeground:bid enabled:NO];
        [MWSceneHelper sleepScene:bid];
        for (id a in @[self.foregroundAssertion ?: [NSNull null], self.processAssertion ?: [NSNull null]]) {
            if (a != [NSNull null] && [a respondsToSelector:@selector(invalidate)]) [a invalidate];
        }
        self.foregroundAssertion = nil;
        self.processAssertion = nil;
        NSLog(@"[MiniStage] paused %@", bid);
    } else {
        if (sceneID) [mgr setForegroundSceneID:sceneID enabled:YES];
        [mgr setForeground:bid enabled:YES];
        [MWSceneHelper wakeUpScene:bid];
        self.processAssertion = [MWSceneHelper acquireKeepAliveAssertionForBundleID:bid];
        [MWSceneHelper startKeepAliveForBundleID:bid];
        NSLog(@"[MiniStage] resumed %@", bid);
    }
}

- (void)minimizeAnimated:(BOOL)animated {
    if (self.isMinimized || self.closing || !self.superview) return;

    self.isMinimized = YES;
    self.isOpen = NO;
    [self mw_setAppPaused:YES];

    // Folds back into the middle of the sidebar line (see mw_flyToPlace:), fading out only at the very end.
    void (^finish)(void) = ^{
        if (!self.isMinimized) return;           // restored while animating
        [self mw_clearFlyAnimations];
        self.hidden = YES;
        self.transform = CGAffineTransformIdentity;
        self.alpha = 1;
    };

    if (animated) {
        [self mw_flyToPlace:NO completion:finish];
        [UIView animateWithDuration:0.12 delay:0.34 options:UIViewAnimationOptionCurveEaseIn animations:^{ self.alpha = 0; } completion:nil];
    } else {
        self.alpha = 0;
        finish();
    }
}

// The host views made before minimizing are still good if the app's layers did not change. Rebuilding them
// anyway leaves the scene container with views it no longer tracks, and touches stop reaching the app.
- (void)mw_refreshLayersIfNeeded {
    BOOL same = NO;
    @try {
        NSArray *layers = nil;
        if ([self.scene respondsToSelector:@selector(layerManager)])
            layers = MWLayerArray([[self.scene layerManager] layers]);
        same = layers.count > 0 && self.hostedLayers.count == layers.count &&
               [layers isEqualToArray:self.hostedLayers] && self.contentView.subviews.count > 0;
    } @catch (NSException *e) {
        NSLog(@"[MiniStage] layer compare failed: %@", e);
        same = NO;
    }
    NSLog(@"[MiniStage] restore %@: layers %@", self.bundleIdentifier, same ? @"unchanged, kept" : @"changed, rebuilt");
    if (!same) [self updateLayers];
}

- (void)restoreAnimated:(BOOL)animated {
    if (!self.isMinimized || self.closing) return;

    [self mw_clearFlyAnimations];
    self.isMinimized = NO;
    self.isOpen = YES;
    [self mw_setAppPaused:NO];

    self.hidden = NO;
    [self mw_bringToFront];
    [self mw_refreshLayersIfNeeded];

    void (^settle)(BOOL) = ^(BOOL finished) {
        // never leave a leftover scale / offset behind: touches are mapped through this transform
        self.transform = CGAffineTransformIdentity;
        self.alpha = 1;
        [self setNeedsLayout];
        [self layoutIfNeeded];
        [self mw_layoutContentCommit:YES];
    };

    if (animated) {
        self.alpha = 0;
        self.transform = CGAffineTransformIdentity;
        [self mw_flyToPlace:YES completion:^{ [self mw_clearFlyAnimations]; settle(YES); }];
        [UIView animateWithDuration:0.14 delay:0.02 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                         animations:^{ self.alpha = 1; } completion:nil];
    } else {
        settle(YES);
    }
}

#pragma mark - Close (red button)

- (void)closeButtonAction:(id)sender {
    if (self.closing) return;
    [self mw_saveFrame];                             // remember size/position for the next "Open in Window"
    self.closing = YES;
    self.userInteractionEnabled = NO;

    // Closes by shrinking and sinking a little while fading out (ease in-out so it neither jerks nor lingers).
    [UIView animateWithDuration:0.30 delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.alpha = 0;
        self.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.82, 0.82), CGAffineTransformMakeTranslation(0, 20));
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

    [self.reassertTimer invalidate];
    self.reassertTimer = nil;
    // The app goes back to the real screen size (it may be reopened normally later)
    CGSize fullSize = [self mw_fullSceneSize];
    [self updateContentViewFrame:CGRectMake(0, 0, fullSize.width, fullSize.height)];

    // Stop keep-alive timer
    [MWSceneHelper stopKeepAliveForBundleID:self.bundleIdentifier];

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
