#import "MWWindowView.h"
#import "MWSceneHelper.h"
#import "MWSceneGeometry.h"
#import "MWWindowLayout.h"
#import "MWTouch.h"
#import "MWYouTube.h"
#import <notify.h>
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
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y) || !isfinite(r.size.width) || !isfinite(r.size.height) ||
        r.size.width < 1 || r.size.height <= MW_TITLEBAR_H) return NO;
    *out = r;
    return YES;
}

// ---- Look & feel ---------------------------------------------------------------------------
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
// Floating windows scale the native display; maximizing resizes the scene to the app area.
// Leave a margin on each side of a newly opened window.
#define MW_WINDOW_SIDE_MARGIN 50.0
#define MW_CURTAIN_MAX 3.5

// Reserve extra space outside the window for a finger starting off the edge.
#define MW_EDGE_OUT         16.0
#define MW_EDGE_IN           6.0
#define MW_CORNER_HANDLE    44.0

typedef NS_OPTIONS(NSUInteger, MWEdge) {
    MWEdgeNone   = 0,
    MWEdgeLeft   = 1 << 0,
    MWEdgeRight  = 1 << 1,
    MWEdgeTop    = 1 << 2,
    MWEdgeBottom = 1 << 3,
};

#pragma mark - Small helper views

@interface MWResizeHandle : UIView
@property (nonatomic, readonly) MWEdge edges;
- (instancetype)initWithEdges:(MWEdge)edges;
- (void)updateGrip;
@end

@implementation MWResizeHandle
+ (Class)layerClass { return CAShapeLayer.class; }

- (instancetype)initWithEdges:(MWEdge)edges {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _edges = edges;
    MWMakeTouchable(self);
    if ((edges & (MWEdgeLeft | MWEdgeRight)) && (edges & (MWEdgeTop | MWEdgeBottom))) {
        CAShapeLayer *line = (CAShapeLayer *)self.layer;
        line.fillColor = NULL;
        line.strokeColor = UIColor.whiteColor.CGColor;
        line.lineWidth = 3.0;
        line.lineCap = kCALineCapRound;
        line.shadowColor = UIColor.blackColor.CGColor;
        line.shadowOpacity = 0.48;
        line.shadowRadius = 1.5;
        line.shadowOffset = CGSizeMake(0, 0.5);
        [self updateGrip];
    }
    return self;
}

- (void)updateGrip {
    CAShapeLayer *line = (CAShapeLayer *)self.layer;
    if (!line.strokeColor) return;
    if (_edges & MWEdgeTop) { line.path = NULL; line.strokeColor = UIColor.clearColor.CGColor; return; }
    line.strokeColor = UIColor.whiteColor.CGColor;
    // Draw the lower left grip once per radius change and mirror it for the other corners.
    CGFloat inset = MW_EDGE_OUT + 3.5, tip = MW_CORNER_HANDLE - 2.0;
    CGFloat radius = MIN(tip - inset, MAX(9.0, MW_CORNER_RADIUS - 3.5));
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(tip, inset)];
    [path addLineToPoint:CGPointMake(inset + radius, inset)];
    [path addArcWithCenter:CGPointMake(inset + radius, inset + radius) radius:radius
                startAngle:-M_PI_2 endAngle:-M_PI clockwise:NO];
    [path addLineToPoint:CGPointMake(inset, tip)];
    BOOL right = (_edges & MWEdgeRight) != 0, bottom = (_edges & MWEdgeBottom) != 0;
    [path applyTransform:CGAffineTransformMake(right ? -1 : 1, 0, 0, bottom ? -1 : 1,
                                              right ? MW_CORNER_HANDLE : 0, bottom ? MW_CORNER_HANDLE : 0)];
    line.path = path.CGPath;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (![super pointInside:point withEvent:event]) return NO;
    if (!((CAShapeLayer *)self.layer).strokeColor) return YES;
    // Keep the inside of the bend available to title buttons and app controls.
    CGFloat x = (_edges & MWEdgeRight ? CGRectGetMaxX(self.bounds) - point.x : point.x) - MW_EDGE_OUT;
    CGFloat y = (_edges & MWEdgeBottom ? CGRectGetMaxY(self.bounds) - point.y : point.y) - MW_EDGE_OUT;
    return x <= 14.0 || y <= (_edges & MWEdgeTop ? 9.0 : 14.0);
}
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
@property (nonatomic) BOOL isYouTube;

@property (nonatomic, strong) UIView *scaleView;   // plain wrapper that carries the scale transform (PullOver style)
@property (nonatomic, weak) UIPanGestureRecognizer *activeResize;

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
@property (nonatomic) CGSize layoutSceneSize;   // fixed display coordinates, paired with layoutOrientation
@property (nonatomic) CGSize declinedSceneSize; // avoid retrying a rejected fullscreen size on each tick
@property (nonatomic) UIInterfaceOrientationMask declaredMask;
@property (nonatomic) UIInterfaceOrientationMask supportedMask;
@property (nonatomic) BOOL observingScene;
@property (nonatomic) BOOL geometryChanged;
@property (nonatomic) BOOL videoFullscreen;
@property (nonatomic) CGRect videoReturnFrame;
@property (nonatomic) UIInterfaceOrientation videoReturnOrientation;
@property (nonatomic) int enterToken;
@property (nonatomic) int exitToken;

@property (nonatomic) NSUInteger sceneToken;
@property (nonatomic) BOOL scenePending;
@property (nonatomic) BOOL hasSavedFrame;
@property (nonatomic, strong) UIView *curtain;
@property (nonatomic) BOOL curtainDropped;
@property (nonatomic) BOOL appPaused;
@property (nonatomic, copy) NSArray *hostedLayers;   // layers the current host views were made for

// keyboard host view of this app (lives in the shared keyboard window, so we must clean it up ourselves)
@property (nonatomic, strong) UIView *keyboardHostView;

- (void)mw_teardown;
- (void)mw_listenForVideoFullscreen;
- (void)mw_videoFullscreenChanged:(BOOL)fullscreen;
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
        MWResizeHandle *h = [[MWResizeHandle alloc] initWithEdges:masks[i]];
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
    self.originalGeometry = MWReadGeometry(scene);
    self.layoutOrientation = self.originalGeometry.orientation;
    self.layoutSceneSize = self.originalGeometry.frame.size;
    self.declaredMask = MWDeclaredOrientations(identifier);
    self.isYouTube = [identifier isEqualToString:MW_YOUTUBE_BUNDLE];
    if (self.isYouTube) {
        // YouTube briefly reports portrait-only while its browse controller loads.
        // The player and the manual button share a stable capability for this window.
        UIInterfaceOrientationMask sides = self.declaredMask & UIInterfaceOrientationMaskLandscape;
        self.supportedMask = UIInterfaceOrientationMaskPortrait | (sides ?: UIInterfaceOrientationMaskLandscape);
        self.requestedOrientation = UIInterfaceOrientationPortrait;
        [self mw_updateRotateButton];
        [self mw_listenForVideoFullscreen];
    } else {
        [self mw_refreshOrientationSupport];
    }
    if (!self.isYouTube && [scene respondsToSelector:@selector(addObserver:)] && [scene respondsToSelector:@selector(removeObserver:)]) {
        @try {
            [scene addObserver:self];
            self.observingScene = YES;
        } @catch (NSException *exception) {
            NSLog(@"[MiniStage] Cannot observe scene settings: %@", exception);
        }
    }
    self.iconView.image = MWIconForBundleID(identifier);

    // Keep transforms off the remote scene container. Its wrapper carries the scale.
    CGSize full = [self mw_visualSceneSize];
    UIView *wrapper = [[UIView alloc] initWithFrame:CGRectMake(0, 0, full.width, full.height)];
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

    self.normalFrame = [self mw_initialFrame];
    self.frame = self.normalFrame;
    return self;
}

- (void)setDisplayTitle:(NSString *)title {
    self.titleLabel.text = title ?: @"";
    self.titleTextWidth = ceil([self.titleLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, MW_TITLEBAR_H)].width);
    [self setNeedsLayout];
}

- (CGSize)mw_visualSceneSize {
    UIInterfaceOrientation orientation = self.requestedOrientation ?: self.layoutOrientation;
    return MWVisualSize(UIScreen.mainScreen.fixedCoordinateSpace.bounds.size,
                        UIInterfaceOrientationIsLandscape(orientation));
}

- (CGFloat)mw_contentAspect {
    CGSize size = [self mw_visualSceneSize];
    return size.width / MAX(1.0, size.height);
}

- (CGRect)mw_initialFrame {
    CGSize screen = UIScreen.mainScreen.fixedCoordinateSpace.bounds.size;
    BOOL pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    CGFloat width = pad ? round(screen.width * 0.6) : screen.width - MW_WINDOW_SIDE_MARGIN;
    CGRect saved = CGRectZero;
    self.hasSavedFrame = MWLoadFrame(self.bundleIdentifier, &saved);
    if (self.hasSavedFrame) {
        // Persist scaling independently of the orientation the window closed in.
        width = MIN(saved.size.width, saved.size.height - MW_TITLEBAR_H);
    }
    // A saved landscape window's short side can be smaller than the title bar's
    // minimum width. MWFitFrame applies that limit after choosing the orientation.
    width = MAX(width, MW_MIN_WINDOW_H - MW_TITLEBAR_H);
    CGFloat height = round(width * screen.height / MAX(screen.width, 1));
    BOOL landscape = UIInterfaceOrientationIsLandscape(self.requestedOrientation ?: self.layoutOrientation);
    CGSize size = MWVisualSize(CGSizeMake(width, height), landscape);
    return CGRectMake(saved.origin.x, saved.origin.y, size.width, size.height + MW_TITLEBAR_H);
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

- (UIInterfaceOrientation)mw_playerLandscapeOrientation {
    UIInterfaceOrientation manual = [self mw_landscapeOrientation];
    // The player can restrict the side while fullscreen. Keep this separate
    // from the stable mask used to show the blue button on the browse screen.
    UIInterfaceOrientationMask sides = MWClientOrientations(self.scene) & UIInterfaceOrientationMaskLandscape;
    if (!sides) sides = self.supportedMask & UIInterfaceOrientationMaskLandscape;
    BOOL right = MWPlayerLandscapeRight(manual == UIInterfaceOrientationLandscapeRight,
                                        UIInterfaceOrientationIsLandscape(self.videoReturnOrientation),
                                        (sides & UIInterfaceOrientationMaskLandscapeLeft) != 0,
                                        (sides & UIInterfaceOrientationMaskLandscapeRight) != 0);
    return right ? UIInterfaceOrientationLandscapeRight : UIInterfaceOrientationLandscapeLeft;
}

- (void)mw_updateRotateButton {
    BOOL landscape = UIInterfaceOrientationIsLandscape(self.requestedOrientation ?: self.layoutOrientation);
    self.rotateButton.hidden = self.isFullscreen || !(self.supportedMask & UIInterfaceOrientationMaskLandscape);
    self.rotateButton.enabled = !self.videoFullscreen && (!landscape || (self.supportedMask & UIInterfaceOrientationMaskPortrait));
    NSString *symbol = landscape ? @"rectangle.portrait" : @"rectangle";
    [self.rotateButton setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    self.rotateButton.accessibilityLabel = landscape ? @"Switch to portrait" : @"Switch to landscape";
}

- (void)mw_refreshOrientationSupport {
    if (self.isYouTube) return;
    UIInterfaceOrientationMask live = MWClientOrientations(self.scene);
    UIInterfaceOrientationMask mask = live ?: self.declaredMask;
    if (live && self.declaredMask) mask &= self.declaredMask;
    if (mask == self.supportedMask) return;
    self.supportedMask = mask;
    if (self.superview) {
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
    // The gesture's original anchor no longer applies after rotation or maximization.
    self.activeResize = nil;
    BOOL rotating = self.requestedOrientation && self.requestedOrientation != self.layoutOrientation;
    UIEdgeInsets insets = [MWPassthroughWindow hostSafeAreaInsets];
    CGRect safeBounds = UIEdgeInsetsInsetRect(self.superview.bounds, insets);
    CGRect frame = self.isFullscreen ? MWMaximizedFrame(self.superview.bounds, insets.top, insets.bottom)
                                     : MWFitFrame(self.normalFrame, safeBounds);
    // Commit the destination, never the previous frame or a transient animation size.
    [self mw_syncSceneGeometryForViewport:MWAppViewport(frame.size)];
    [MWPassthroughWindow updateKeyboardView:self.keyboardHostView orientation:self.layoutOrientation];
    void (^changes)(void) = ^{
        self.frame = frame;
        self.chromeView.layer.cornerRadius = self.isFullscreen ? 0 : MW_CORNER_RADIUS;
        self.layer.shadowOpacity = self.isFullscreen ? 0 : MW_SHADOW_OPACITY;
        [self setNeedsLayout]; // orientation can change without a size change
        [self layoutIfNeeded];
    };
    if (!animated || UIAccessibilityIsReduceMotionEnabled()) {
        changes();
    } else if (rotating) {
        // Let the player render its new layout while the chrome changes shape.
        // Interruption starts from the visible frame instead of bouncing past it.
        [UIView animateWithDuration:0.32 delay:0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:changes completion:nil];
    } else {
        [self mw_animate:changes completion:nil];
    }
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
    if (self.isYouTube) {
        if (self.videoFullscreen) self.requestedOrientation = [self mw_playerLandscapeOrientation];
        else if (UIInterfaceOrientationIsLandscape(self.requestedOrientation))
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
    if (self.closing || _enterToken < 0 || _exitToken < 0 || fullscreen == self.videoFullscreen) return;
    if (fullscreen) {
        self.videoReturnFrame = self.normalFrame;
        self.videoReturnOrientation = self.requestedOrientation;
        self.requestedOrientation = [self mw_playerLandscapeOrientation];
        self.normalFrame = MWOrientedFrame(self.videoReturnFrame, true);
    } else {
        self.normalFrame = self.videoReturnFrame;
        self.requestedOrientation = UIInterfaceOrientationIsLandscape(self.videoReturnOrientation)
            ? [self mw_landscapeOrientation] : self.videoReturnOrientation;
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
    self.titleBar.frame = CGRectMake(0, 0, w, titleH);
    self.titleBlur.frame = self.titleBar.bounds;
    self.titleSeparator.frame = CGRectMake(0, titleH - px, w, px);
    self.mainView.frame = (CGRect){ CGPointMake(0, titleH), MWAppViewport(b.size) };

    self.curtain.frame = self.mainView.bounds;
    UIView *cIcon = [self.curtain viewWithTag:77];
    cIcon.center = CGPointMake(CGRectGetMidX(self.curtain.bounds), CGRectGetMidY(self.curtain.bounds));
    cIcon.hidden = MIN(self.curtain.bounds.size.width, self.curtain.bounds.size.height) < 90;

    [self mw_layoutTitleBarItems];
    [self mw_layoutHandles];

    MWSetShadowPath(self.layer, [UIBezierPath bezierPathWithRoundedRect:b
                                                           cornerRadius:self.isFullscreen ? 0 : MW_CORNER_RADIUS]);

    [self mw_layoutContent];
}

- (void)mw_layoutTitleBarItems {
    CGFloat w = self.bounds.size.width;
    CGFloat y = floor((MW_TITLEBAR_H - MW_LIGHT_D) / 2.0);

    CGFloat left = MW_LIGHT_LEFT;
    self.closeButton.frame = CGRectMake(left, y, MW_LIGHT_D, MW_LIGHT_D);
    self.minButton.frame   = CGRectMake(left + (MW_LIGHT_D + MW_LIGHT_GAP), y, MW_LIGHT_D, MW_LIGHT_D);
    self.maxButton.frame   = CGRectMake(left + 2 * (MW_LIGHT_D + MW_LIGHT_GAP), y, MW_LIGHT_D, MW_LIGHT_D);
    CGFloat rotateRight = w - 8;
    CGFloat rotateWidth = MIN(44, MAX(0, rotateRight - CGRectGetMaxX(self.maxButton.frame) - 6));
    self.rotateButton.frame = CGRectMake(rotateRight - rotateWidth, 0, rotateWidth, MW_TITLEBAR_H);

    CGFloat leftEdge = CGRectGetMaxX(self.maxButton.frame) + 14.0;
    CGFloat rightEdge = self.rotateButton.hidden ? w - 14.0 : CGRectGetMinX(self.rotateButton.frame) - 4;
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

#pragma mark - Content layout

// Animate the wrapper, never the remote layer bounds.
- (void)mw_layoutContent {
    UIView *wrapper = self.scaleView;
    CGSize area = self.mainView.bounds.size;
    if (!wrapper || area.width < 1 || area.height < 1 || self.closing) return;
    CGSize size = MWVisualSize(self.layoutSceneSize, UIInterfaceOrientationIsLandscape(self.layoutOrientation));
    if (size.width < 1 || size.height < 1) return;
    if (!CGSizeEqualToSize(wrapper.bounds.size, size) || !CGSizeEqualToSize(self.contentView.bounds.size, size)) {
        // Start from the visible window when a second transition interrupts the first.
        CALayer *visible = self.mainView.layer.presentationLayer;
        CGSize from = visible ? visible.bounds.size : area;
        if (from.width < 1 || from.height < 1) from = area;
        CGSize initialScale = MWContentScale(size, from, self.isFullscreen);
        [UIView performWithoutAnimation:^{
            [wrapper.layer removeAnimationForKey:@"transform"];
            wrapper.transform = CGAffineTransformMakeScale(initialScale.width, initialScale.height);
            wrapper.bounds = (CGRect){ CGPointZero, size };
            self.contentView.frame = wrapper.bounds;
            for (UIView *host in self.contentView.subviews) host.frame = self.contentView.bounds;
        }];
    }
    CGSize scale = MWContentScale(size, area, self.isFullscreen);
    wrapper.center = CGPointMake(area.width / 2, area.height / 2);
    wrapper.transform = CGAffineTransformMakeScale(scale.width, scale.height);
}

- (void)mw_useSceneGeometry:(MWSceneGeometry)geometry {
    if (self.layoutOrientation == geometry.orientation && CGSizeEqualToSize(self.layoutSceneSize, geometry.frame.size)) return;
    self.layoutOrientation = geometry.orientation;
    self.layoutSceneSize = geometry.frame.size;
    [self setNeedsLayout];
}

// Resize the scene only at mode/orientation boundaries. Dragging a floating
// window still scales its wrapper without a FrontBoard transaction per frame.
- (void)mw_syncSceneGeometryForViewport:(CGSize)viewport {
    if (!self.scene || self.closing || self.isMinimized) return;
    MWSceneGeometry current = MWReadGeometry(self.scene);
    MWSceneGeometry next = current;
    next.orientation = self.requestedOrientation ?: self.layoutOrientation;
    if (self.requestedOrientation) next.device = (UIDeviceOrientation)next.orientation;
    CGRect display = UIScreen.mainScreen.fixedCoordinateSpace.bounds;
    CGSize target = MWTargetSceneSize(display.size, viewport, self.isFullscreen,
                                      UIInterfaceOrientationIsLandscape(next.orientation));
    next.frame = (CGRect){ display.origin, target };
    if (!self.isFullscreen || !CGSizeEqualToSize(target, self.declinedSceneSize)) {
        self.declinedSceneSize = CGSizeZero;
    } else {
        next.frame = current.frame;
    }
    // Two quick presses of green change size without changing orientation.
    if (self.scenePending && self.layoutOrientation == next.orientation &&
        CGSizeEqualToSize(self.layoutSceneSize, next.frame.size)) return;

    BOOL deviceMismatch = self.videoFullscreen && UIDeviceOrientationIsLandscape(current.device) &&
                          next.device != current.device;
    if (!self.scenePending && next.orientation == current.orientation && !deviceMismatch &&
        CGRectEqualToRect(next.frame, current.frame)) {
        [self mw_useSceneGeometry:current];
        return;
    }

    NSUInteger token = ++self.sceneToken;
    self.scenePending = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_block_t settled = ^{
        MWWindowView *w = weakSelf;
        if (!w || token != w.sceneToken || !w.scenePending || w.closing) return;
        w.scenePending = NO;
        if (w.isFullscreen && !w.isMinimized) {
            // Some apps retain a fixed render size. Use the accepted bounds
            // for touch mapping and scaling, without a retry loop every second.
            MWSceneGeometry actual = MWReadGeometry(w.scene);
            if (!CGSizeEqualToSize(actual.frame.size, next.frame.size)) {
                w.declinedSceneSize = target;
                [w mw_useSceneGeometry:actual];
            }
        }
        [MWPassthroughWindow updateKeyboardView:w.keyboardHostView orientation:w.layoutOrientation];
        if (w.isOpen && w.contentView.subviews.count) [w mw_dropCurtain];
    };
    if (MWApplyGeometry(self.scene, next, settled)) {
        self.geometryChanged = YES;
        [self mw_useSceneGeometry:next];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 750 * NSEC_PER_MSEC), dispatch_get_main_queue(), settled);
    } else {
        self.scenePending = NO;
        if (self.isFullscreen) self.declinedSceneSize = target;
        [self mw_useSceneGeometry:current];
        NSLog(@"[MiniStage] Scene update failed for %@", self.bundleIdentifier);
    }
}

// Reuse the keep-alive tick; a second timer per scene just wakes SpringBoard.
- (void)mw_maintainScene {
    if (self.closing || !self.scene || [MWPassthroughWindow isSystemOverlaySuppressed]) return;
    if (self.isOpen && !self.scenePending) [self mw_syncSceneGeometryForViewport:self.mainView.bounds.size];
    if (!self.scenePending) [MWSceneHelper setSceneForeground:self.scene foreground:YES];
}

- (void)mw_dropCurtain {
    if (self.curtainDropped) return;
    self.curtainDropped = YES;
    UIView *c = self.curtain;
    self.curtain = nil;
    [UIView animateWithDuration:0.22 animations:^{ c.alpha = 0; } completion:^(BOOL f) { [c removeFromSuperview]; }];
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

- (void)mw_detachKeyboard {
    if (!self.keyboardHostView) return;
    [MWPassthroughWindow detachKeyboardView:self.keyboardHostView];
    self.keyboardHostView = nil;
    self.hostedLayers = nil;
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
    id manager = [self.scene layerManager];
    if (![manager respondsToSelector:@selector(layers)]) return;
    NSArray *layers = MWLayerArray([manager layers]);
    if (!layers.count) { [self mw_detachKeyboard]; return; }
    if (![self.contentView respondsToSelector:@selector(_createHostViewForLayer:)]) return;
    // YouTube can publish the same layer list repeatedly while rotating. Rebuilding
    // those hosts briefly blanks the video and can break the touch mapping.
    if (self.contentView.subviews.count && [layers isEqualToArray:self.hostedLayers]) {
        [MWPassthroughWindow updateKeyboardView:self.keyboardHostView orientation:self.layoutOrientation];
        return;
    }

    for (UIView *sub in [[self.contentView subviews] copy]) {
        [sub removeFromSuperview];
    }
    [self mw_detachKeyboard];
    self.hostedLayers = nil;
    BOOL complete = YES;
    for (id layer in layers) {
        UIView *hostView = nil;
        @try {
            hostView = [(id)self.contentView _createHostViewForLayer:layer];
        } @catch (NSException *e) {
            NSLog(@"[MiniStage] _createHostViewForLayer failed: %@", e);
        }
        if (!hostView) { complete = NO; continue; }

        if ([hostView isKindOfClass:NSClassFromString(@"_UIKeyboardLayerHostView")] ||
            [hostView isKindOfClass:NSClassFromString(@"_UIExternalSceneLayerHostView")]) {
            // UIKit asserts inside -[_UISceneKeyboardProxyLayerForwardingPresentationScene
            // presentationView:didMoveToWindow:] if the keyboard presentation view lands in a window
            // while its proxy scene is mid-update (seen when the keyboard layer is being detached).
            // That exception used to take SpringBoard down (safe mode), so never let it escape.
            @try {
                [MWPassthroughWindow attachKeyboardView:hostView orientation:self.layoutOrientation];
                self.keyboardHostView = hostView;
            } @catch (NSException *e) {
                NSLog(@"[MiniStage] keyboard host view rejected: %@", e);
                [MWPassthroughWindow detachKeyboardView:hostView];
                complete = NO;
            }
        } else {
            // Only the wrapper carries a scale transform.
            hostView.frame = self.contentView.bounds;
            [self.contentView addSubview:hostView];
        }
    }
    if (complete) self.hostedLayers = layers;
    [self mw_layoutContent];
    if (!self.curtainDropped && !self.scenePending && self.contentView.subviews.count) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (!self.closing && !self.scenePending) [self mw_dropCurtain];
        });
    }
}

#pragma mark - Z-order

- (void)mw_bringToFront {
    UIView *host = self.superview;
    if (!host || [MWPassthroughWindow isSystemOverlaySuppressed]) return;
    [host bringSubviewToFront:self];
    // Another window may have replaced this keyboard while its layer list stayed unchanged.
    if (self.keyboardHostView && !self.keyboardHostView.superview) {
        [self mw_detachKeyboard];
        [self updateLayers];
    }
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

    // Opens out of the middle of the sidebar line (see mw_flyToPlace:). The quick fade hides the very first,
    // razor-thin frames.
    self.alpha = 0;
    self.transform = CGAffineTransformIdentity;
    [self mw_flyToPlace:YES completion:^{ [self mw_clearFlyAnimations]; }];
    [UIView animateWithDuration:0.14 delay:0.02 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ self.alpha = 1; } completion:nil];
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

// Resizing = scaling: whichever edge / corner is dragged, the window keeps the screen's shape and the
// opposite edge (or corner) stays where it is.
- (CGRect)mw_frameByResizing:(CGRect)start edges:(MWEdge)edges translation:(CGPoint)t {
    CGRect hb = [self mw_safeBounds];
    CGFloat th = MW_TITLEBAR_H;
    CGFloat A = [self mw_contentAspect];

    BOOL horiz = (edges & (MWEdgeLeft | MWEdgeRight)) != 0;
    BOOL vert = (edges & (MWEdgeTop | MWEdgeBottom)) != 0;
    CGFloat dx = (edges & MWEdgeLeft) ? -t.x : t.x;
    CGFloat dy = (edges & MWEdgeTop) ? -t.y : t.y;
    CGFloat delta = (horiz && vert) ? MWCornerWidthDelta(dx, dy, A) : (horiz ? dx : dy * A);
    CGFloat newW = start.size.width + delta;

    CGFloat minW = MAX(MW_MIN_WINDOW_W, (MW_MIN_WINDOW_H - th) * A);
    CGFloat availW = (edges & MWEdgeLeft) ? CGRectGetMaxX(start) - CGRectGetMinX(hb)
                                          : CGRectGetMaxX(hb) - CGRectGetMinX(start);
    CGFloat availH = (edges & MWEdgeTop) ? CGRectGetMaxY(start) - CGRectGetMinY(hb)
                                         : CGRectGetMaxY(hb) - CGRectGetMinY(start);
    CGFloat maxW = MAX(minW, MIN(availW, (availH - th) * A));
    newW = round(MAX(minW, MIN(newW, maxW)));
    // Rounding width up on a tall window can send the opposite corner past
    // the safe area by a point. Keep the last whole width that still fits.
    if (th + round(newW / A) > availH) newW = MAX(round(minW), floor(maxW));
    CGFloat newH = th + round(newW / A);

    CGFloat left = (edges & MWEdgeLeft) ? CGRectGetMaxX(start) - newW : CGRectGetMinX(start);
    CGFloat top  = (edges & MWEdgeTop)  ? CGRectGetMaxY(start) - newH : CGRectGetMinY(start);
    return MWFitFrame(CGRectMake(left, top, newW, newH), hb);
}

- (void)resizePanAction:(UIPanGestureRecognizer *)gesture {
    UIGestureRecognizerState state = gesture.state;
    if (state == UIGestureRecognizerStateBegan) {
        if (self.activeResize || self.isFullscreen || self.isMinimized || self.closing || !self.superview) return;
        self.resizeStartFrame = self.frame;
        self.activeResize = gesture;
        [self mw_bringToFront];
    }
    if (self.activeResize != gesture) return;
    if (self.closing || !self.superview) {
        self.activeResize = nil;
        return;
    }
    // A short pull may have no Changed event between recognition and release.
    if (state == UIGestureRecognizerStateBegan || state == UIGestureRecognizerStateChanged ||
        state == UIGestureRecognizerStateEnded) {
        MWResizeHandle *handle = (MWResizeHandle *)gesture.view;
        CGPoint t = [gesture translationInView:self.superview];
        self.frame = [self mw_frameByResizing:self.resizeStartFrame edges:handle.edges translation:t];
    }
    if (state == UIGestureRecognizerStateEnded || state == UIGestureRecognizerStateCancelled ||
        state == UIGestureRecognizerStateFailed) {
        self.activeResize = nil;
        [self layoutIfNeeded];
        [self mw_saveFrame];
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
    for (MWResizeHandle *handle in self.handles) [handle updateGrip];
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

    self.isFullscreen = !self.isFullscreen;
    [self mw_updateRotateButton];
    [MWPassthroughWindow refreshFullscreenWindowLevel];
    [self mw_applyWindowGeometryAnimated:animated];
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
        [mgr setForeground:bid enabled:NO];
        [MWSceneHelper setSceneForeground:self.scene foreground:NO];
        for (id a in @[self.foregroundAssertion ?: [NSNull null], self.processAssertion ?: [NSNull null]]) {
            if (a != [NSNull null] && [a respondsToSelector:@selector(invalidate)]) [a invalidate];
        }
        self.foregroundAssertion = nil;
        self.processAssertion = nil;
        NSLog(@"[MiniStage] paused %@", bid);
    } else {
        [mgr setForeground:bid enabled:YES];
        [mgr setForegroundSceneID:sceneID forBundleID:bid];
        [MWSceneHelper setSceneForeground:self.scene foreground:YES];
        self.processAssertion = [MWSceneHelper acquireKeepAliveAssertionForBundleID:bid];
        [MWSceneHelper startKeepAliveForBundleID:bid];
        NSLog(@"[MiniStage] resumed %@", bid);
    }
}

- (void)minimizeAnimated:(BOOL)animated {
    if (self.isMinimized || self.closing || !self.superview) return;

    self.activeResize = nil;
    self.isMinimized = YES;
    [self mw_detachKeyboard];
    [MWPassthroughWindow refreshFullscreenWindowLevel];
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

- (void)restoreAnimated:(BOOL)animated {
    if (!self.isMinimized || self.closing || [MWPassthroughWindow isSystemOverlaySuppressed]) return;

    [self mw_clearFlyAnimations];
    self.isMinimized = NO;
    self.isOpen = YES;
    [MWPassthroughWindow refreshFullscreenWindowLevel];
    [self mw_setAppPaused:NO];
    [self mw_applyWindowGeometryAnimated:NO];

    self.hidden = NO;
    [self mw_bringToFront];
    [self updateLayers];

    void (^settle)(BOOL) = ^(BOOL finished) {
        // never leave a leftover scale / offset behind: touches are mapped through this transform
        self.transform = CGAffineTransformIdentity;
        self.alpha = 1;
        [self setNeedsLayout];
        [self layoutIfNeeded];
        [self mw_layoutContent];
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
    MWSaveFrame(self.bundleIdentifier, self.videoFullscreen ? self.videoReturnFrame : self.normalFrame);
    self.closing = YES;
    [self mw_detachKeyboard];
    self.userInteractionEnabled = NO;

    // Closes by shrinking and sinking a little while fading out (ease in-out so it neither jerks nor lingers).
    [UIView animateWithDuration:0.30 delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.alpha = 0;
        self.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.82, 0.82), CGAffineTransformMakeTranslation(0, 20));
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
    if (self.scene && self.geometryChanged) MWApplyGeometry(self.scene, self.originalGeometry, nil);
    [[MWBackgrounderManager sharedInstance] setForeground:self.bundleIdentifier enabled:NO];
    if (self.scene) [MWSceneHelper setSceneForeground:self.scene foreground:NO];
    [MWPassthroughWindow removeWindowedId:self.bundleIdentifier];

    [self mw_detachKeyboard];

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
    [MWPassthroughWindow refreshFullscreenWindowLevel];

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
