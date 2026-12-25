#import "MWHeaders.h"
#import "MWWindowView.h"
#import "MWPassthroughWindow.h"
#import "MWSceneHelper.h"
#import "MWBackgrounderManager.h"
#import "MWThemeManager.h"
#import "MWSidebar.h"
#import "MWPrefs.h"
#import <notify.h>
#import <objc/message.h>

#define MW_LOG(fmt, ...) NSLog(@"[MiniStage] " fmt, ##__VA_ARGS__)

// A single main-queue timer per launch, shared by sidebar, shortcut and switcher.
static NSMutableDictionary<NSString *, dispatch_source_t> *mw_pendingLaunches;
static void mw_finishLaunch(NSString *bundleID, BOOL opened);
static int mw_lockStateToken = -1;
static NSHashTable<UIWindow *> *mw_panelWindows;
static __weak UIViewController *mw_coverController;
static __weak UIViewController *mw_controlController;

static id mw_sharedController(NSString *name) {
    Class cls = NSClassFromString(name);
    SEL sel = @selector(sharedInstance);
    return [cls respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(cls, sel) : nil;
}

static BOOL mw_flag(id object, SEL selector) {
    return [object respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL mw_screenLocked(id manager) {
    uint64_t state = 0;
    BOOL known = mw_lockStateToken >= 0 && notify_get_state(mw_lockStateToken, &state) == NOTIFY_STATUS_OK;
    if (known && state) return YES;
    UIApplication *app = UIApplication.sharedApplication;
    SEL locked = NSSelectorFromString(@"isUILocked");
    if (mw_flag(manager, locked) || mw_flag(app, NSSelectorFromString(@"isLocked"))) return YES;
    // Don't expose the edge window while SpringBoard is still initializing.
    return !known && ![manager respondsToSelector:locked] && ![app respondsToSelector:NSSelectorFromString(@"isLocked")];
}

typedef NS_ENUM(NSUInteger, MWPanelKind) { MWNoPanel, MWCoverSheet, MWControlCenter };

static MWPanelKind mw_panelKind(UIWindow *window) {
    if (!window || window.screen != UIScreen.mainScreen || [window isKindOfClass:MWPassthroughWindow.class])
        return MWNoPanel;
    NSString *name = NSStringFromClass(window.class);
    Class rootClass = window.rootViewController.class;
    NSString *root = rootClass ? NSStringFromClass(rootClass) : nil;
    if ([name containsString:@"ControlCenter"] || [name hasPrefix:@"CCUI"] ||
        [root containsString:@"ControlCenter"] || [root hasPrefix:@"CCUI"]) return MWControlCenter;
    if ([name containsString:@"CoverSheet"] || [name containsString:@"NotificationCenter"] ||
        [name isEqualToString:@"SBLockScreenWindow"] || [root isEqualToString:@"CSCoverSheetViewController"])
        return MWCoverSheet;
    return MWNoPanel;
}

// Called on the main queue. Read every surface together: dismissing Control
// Center over the lock screen or Notification Center must not re-enable input.
static void mw_updateSystemOverlayVisibility(void) {
    if (!mw_panelWindows) return;
    id manager = mw_sharedController(@"SBLockScreenManager");
    BOOL locked = mw_screenLocked(manager);
    BOOL cover = mw_coverController != nil || mw_flag(manager, NSSelectorFromString(@"isLockScreenVisible")) ||
                 mw_flag(mw_sharedController(@"SBNotificationCenterController"), NSSelectorFromString(@"isVisible"));
    BOOL control = mw_controlController != nil ||
                   mw_flag(mw_sharedController(@"SBControlCenterController"), NSSelectorFromString(@"isVisible"));
    UIWindowLevel level = CGFLOAT_MAX;
    for (UIWindow *window in mw_panelWindows) {
        if (window.hidden) continue;
        MWPanelKind kind = mw_panelKind(window);
        if (kind == MWNoPanel) continue;
        if (kind == MWCoverSheet) cover = YES;
        if (kind == MWControlCenter) control = YES;
        level = MIN(level, window.windowLevel);
    }
    UIWindow *sheet = mw_coverController.viewIfLoaded.window;
    UIWindow *center = mw_controlController.viewIfLoaded.window;
    if (sheet) level = MIN(level, sheet.windowLevel);
    if (center) level = MIN(level, center.windowLevel);
    [MWPassthroughWindow setScreenLocked:locked coverSheet:cover controlCenter:control
                       belowWindowLevel:level];
    if ([MWPassthroughWindow isSystemOverlaySuppressed]) {
        for (NSString *bundleID in mw_pendingLaunches.allKeys) mw_finishLaunch(bundleID, NO);
    }
}

// Apply immediately on entry. Recheck after interactive transitions settle,
// including a pull that was cancelled or an unlock with the sheet still up.
static void mw_surfaceChanged(void) {
    if (!mw_panelWindows) return;
    mw_updateSystemOverlayVisibility();
    static NSUInteger generation;
    NSUInteger current = ++generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (current == generation) mw_updateSystemOverlayVisibility();
    });
}

static void mw_startSystemOverlayMonitoring(void) {
    mw_panelWindows = [NSHashTable weakObjectsHashTable];
    if (notify_register_dispatch("com.apple.springboard.lockstate", &mw_lockStateToken,
                                 dispatch_get_main_queue(), ^(int token) {
        mw_surfaceChanged();
    }) != NOTIFY_STATUS_OK) mw_lockStateToken = -1;

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSString *name in @[UIWindowDidBecomeVisibleNotification, UIWindowDidBecomeHiddenNotification]) {
        [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            UIWindow *window = note.object;
            if (window.hidden) {
                // UIKit can clear the root controller before announcing the hide.
                if (![mw_panelWindows containsObject:window]) return;
                [mw_panelWindows removeObject:window];
            } else {
                if (mw_panelKind(window) == MWNoPanel) return;
                [mw_panelWindows addObject:window];
            }
            mw_surfaceChanged();
        }];
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.hidden && mw_panelKind(window) != MWNoPanel) [mw_panelWindows addObject:window];
        }
    }
    mw_surfaceChanged();
}

static void mw_recordMRU(NSString *bundleID);

// Helper: find appLayout by walking superview chain
static id mw_findAppLayout(UIView *view) {
    UIView *current = view;
    while (current) {
        if ([current respondsToSelector:@selector(appLayout)]) {
            id layout = [(id)current appLayout];
            if (layout) return layout;
        }
        current = current.superview;
    }
    return nil;
}

// Helper: get bundle ID from SBAppLayout
static NSString *mw_bundleIDFromLayout(id appLayout) {
    if (!appLayout) return nil;

    // Try allItems first (iOS 17+)
    if ([appLayout respondsToSelector:@selector(allItems)]) {
        NSArray *items = [appLayout allItems];
        for (id item in items) {
            if ([item respondsToSelector:@selector(bundleIdentifier)]) {
                NSString *bid = [item bundleIdentifier];
                if (bid) return bid;
            }
        }
    }

    // Try centerItem
    if ([appLayout respondsToSelector:@selector(centerItem)]) {
        id item = [appLayout centerItem];
        if ([item respondsToSelector:@selector(bundleIdentifier)])
            return [item bundleIdentifier];
    }

    // Fallback: rolesToLayoutItemsMap (iOS 13-16)
    id map = nil;
    if ([appLayout respondsToSelector:@selector(rolesToLayoutItemsMap)])
        map = [appLayout rolesToLayoutItemsMap];
    if (!map) map = MW_GetIvar(appLayout, "_rolesToLayoutItemsMap");
    if (map) {
        NSArray *values = [map allValues];
        if ([values count] > 0) {
            id item = values[0];
            if ([item respondsToSelector:@selector(bundleIdentifier)])
                return [item bundleIdentifier];
        }
    }
    return nil;
}

// Helper: get scene ID from SBAppLayout
static NSString *mw_sceneIDFromLayout(id appLayout) {
    if (!appLayout) return nil;

    if ([appLayout respondsToSelector:@selector(allItems)]) {
        NSArray *items = [appLayout allItems];
        for (id item in items) {
            if ([item respondsToSelector:@selector(uniqueIdentifier)]) {
                NSString *uid = [item uniqueIdentifier];
                if (uid) return uid;
            }
        }
    }

    if ([appLayout respondsToSelector:@selector(centerItem)]) {
        id item = [appLayout centerItem];
        if ([item respondsToSelector:@selector(uniqueIdentifier)])
            return [item uniqueIdentifier];
    }

    id map = nil;
    if ([appLayout respondsToSelector:@selector(rolesToLayoutItemsMap)])
        map = [appLayout rolesToLayoutItemsMap];
    if (!map) map = MW_GetIvar(appLayout, "_rolesToLayoutItemsMap");
    if (map) {
        NSArray *values = [map allValues];
        if ([values count] > 0) {
            id item = values[0];
            if ([item respondsToSelector:@selector(uniqueIdentifier)])
                return [item uniqueIdentifier];
        }
    }
    return nil;
}

// Helper: create _UISceneLayerHostContainerView across iOS versions
static _UISceneLayerHostContainerView *mw_createSceneContainer(FBScene *scene) {
    Class containerClass = NSClassFromString(@"_UISceneLayerHostContainerView");
    if (!containerClass) return nil;

    _UISceneLayerHostContainerView *container = nil;

    // iOS 26+: initWithScene:debugDescription:
    if ([containerClass instancesRespondToSelector:@selector(initWithScene:debugDescription:)]) {
        container = [[containerClass alloc] initWithScene:scene debugDescription:@"MiniStage"];
    }
    // iOS 15-18: initWithScene:
    else if ([containerClass instancesRespondToSelector:@selector(initWithScene:)]) {
        container = [[containerClass alloc] initWithScene:scene];
    }

    return container;
}

static BOOL mw_createWindowForApp(NSString *bundleID, FBScene *scene) {
    UIView *targetView = [MWPassthroughWindow hostView];
    if (!targetView || [MWPassthroughWindow isSystemOverlaySuppressed]) return NO;
    MWWindowView *windowView = nil;
    @try {
        UIView *contentView = mw_createSceneContainer(scene);
        if (!contentView) return NO;
        contentView.frame = [UIScreen mainScreen].bounds;
        windowView = [[MWWindowView alloc] initWithContentView:contentView identifier:bundleID scene:scene];
        if (!windowView) return NO;

        Class sbAppCtrl = NSClassFromString(@"SBApplicationController");
        SBApplication *app = [[sbAppCtrl sharedInstance] applicationWithBundleIdentifier:bundleID];
        [windowView setDisplayTitle:app.displayName ?: bundleID];
        [targetView addSubview:windowView];
        [MWSceneHelper setSceneForeground:scene foreground:YES];
        [windowView mw_presentAnimated];
        [windowView updateLayers];
        [MWPassthroughWindow addWindowedId:bundleID];
        // Use the same assertion path for a new window and for a restored window.
        windowView.processAssertion = [MWSceneHelper acquireKeepAliveAssertionForBundleID:bundleID];
        [MWSceneHelper startKeepAliveForBundleID:bundleID];
        mw_recordMRU(bundleID);
    } @catch (NSException *e) {
        MW_LOG(@"Could not create window for %@: %@", bundleID, e);
        [windowView mw_appDidExit];
        return NO;
    }

    // On cold launch the scene can exist before its first layers arrive.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (windowView.superview && windowView.isOpen && !windowView.contentView.subviews.count)
            [windowView updateLayers];
    });
    return YES;
}

// ============================================================
#pragma mark - Open in window + recents
// ============================================================

static NSMutableArray<NSString *> *_mruBundleIDs = nil;

static void mw_recordMRU(NSString *bundleID) {
    if (!bundleID.length) return;
    if (!_mruBundleIDs) _mruBundleIDs = [NSMutableArray array];
    [_mruBundleIDs removeObject:bundleID];
    [_mruBundleIDs insertObject:bundleID atIndex:0];
    while (_mruBundleIDs.count > 15) [_mruBundleIDs removeLastObject];
}

NSArray<NSString *> *MWRecentBundleIDs(NSUInteger limit) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];

    @try {
        Class swCls = NSClassFromString(@"SBMainSwitcherViewController");
        id switcher = (swCls && [swCls respondsToSelector:@selector(sharedInstance)]) ? [swCls sharedInstance] : nil;
        id layouts = nil;
        if (switcher) {
            for (NSString *name in @[@"recentAppLayouts", @"_recentAppLayouts"]) {
                SEL sel = NSSelectorFromString(name);
                if ([switcher respondsToSelector:sel]) {
                    layouts = [switcher valueForKey:name];
                    break;
                }
            }
            if (!layouts) layouts = MW_GetIvar(switcher, "_recentAppLayouts");
        }
        if ([layouts isKindOfClass:[NSArray class]]) {
            for (id layout in (NSArray *)layouts) {
                NSString *bid = mw_bundleIDFromLayout(layout);
                if (bid.length && ![out containsObject:bid]) [out addObject:bid];
                if (out.count >= limit) return out;
            }
        }
    } @catch (NSException *e) {
        MW_LOG(@"MWRecentBundleIDs exception: %@", e);
    }

    for (NSString *bid in _mruBundleIDs) {
        if (![out containsObject:bid]) [out addObject:bid];
        if (out.count >= limit) break;
    }
    return out;
}

static void mw_finishLaunch(NSString *bundleID, BOOL opened) {
    dispatch_source_t timer = mw_pendingLaunches[bundleID];
    if (!timer) return;
    dispatch_source_cancel(timer);
    [mw_pendingLaunches removeObjectForKey:bundleID];
    if (!opened) [[MWBackgrounderManager sharedInstance] setForeground:bundleID enabled:NO];
}

static void mw_openWindow(NSString *bundleID, NSString *sceneID, BOOL launch) {
    if (!bundleID.length || [bundleID isEqualToString:@"com.apple.springboard"]) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ mw_openWindow(bundleID, sceneID, launch); });
        return;
    }
    mw_updateSystemOverlayVisibility();
    if ([MWPassthroughWindow isSystemOverlaySuppressed] || mw_pendingLaunches[bundleID]) return;
    MWWindowView *existing = [MWPassthroughWindow windowViewForBundleID:bundleID];
    if (existing) {
        if (existing.isMinimized) [existing restoreAnimated:YES];
        else [existing mw_bringToFront];
        return;
    }
    if (![MWPassthroughWindow hostView]) return;

    MWBackgrounderManager *mgr = [MWBackgrounderManager sharedInstance];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) return;
    mw_pendingLaunches[bundleID] = timer;
    [mgr setForeground:bundleID enabled:YES];
    [mgr setForegroundSceneID:sceneID forBundleID:bundleID];
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), 300 * NSEC_PER_MSEC, 0);
    __block int attempts = 0;
    dispatch_source_set_event_handler(timer, ^{
        if ([MWPassthroughWindow isSystemOverlaySuppressed]) { mw_finishLaunch(bundleID, NO); return; }
        @try {
            FBScene *scene = sceneID.length ? [MWSceneHelper getFBScene:sceneID] : nil;
            if (!scene) scene = [MWSceneHelper getFBScene:bundleID];
            if (![scene respondsToSelector:@selector(identifier)] || !scene.identifier.length) {
                if (++attempts < 20) return;
                MW_LOG(@"Timed out waiting for scene for %@", bundleID);
            } else {
                [mgr setForegroundSceneID:scene.identifier forBundleID:bundleID];
                if (mw_createWindowForApp(bundleID, scene)) {
                    mw_finishLaunch(bundleID, YES);
                    return;
                }
            }
        } @catch (NSException *e) {
            MW_LOG(@"Launch failed for %@: %@", bundleID, e);
        }
        mw_finishLaunch(bundleID, NO);
    });
    dispatch_resume(timer);
    if (launch) {
        @try {
            [(SpringBoard *)UIApplication.sharedApplication launchApplicationWithIdentifier:bundleID suspended:YES];
        } @catch (NSException *e) {
            MW_LOG(@"Could not launch %@: %@", bundleID, e);
            mw_finishLaunch(bundleID, NO);
        }
    }
}

void MWOpenAppInWindow(NSString *bundleID) {
    mw_openWindow(bundleID, nil, YES);
}

// ============================================================
#pragma mark - SpringBoard: Setup passthrough window on launch
// ============================================================

%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;

    MW_LOG(@"SpringBoard launched, setting up MiniStage");
    [MWThemeManager sharedInstance];

    MWPassthroughWindow *window = [[MWPassthroughWindow alloc] init];
    window.frame = [UIScreen mainScreen].bounds;
    window.backgroundColor = [UIColor clearColor];
    window.clipsToBounds = YES;

    if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        UIViewController *vc = [[UIViewController alloc] init];
        window.rootViewController = vc;
        MWPassthroughView *ptView = [[MWPassthroughView alloc] init];
        vc.view = ptView;
        vc.view.backgroundColor = [UIColor clearColor];
    }

    window.windowLevel = UIWindowLevelAlert - 1;
    [MWPassthroughWindow setSharedInstance:window];
    MW_LOG(@"Passthrough window created");

    [MWPrefs start];
    [[MWSidebar sharedSidebar] attachIfNeeded];
    mw_startSystemOverlayMonitoring();
}
%end

// Interactive pulls don't necessarily use presentAnimated:completion:. UIKit
// also reports a cancelled gesture through the appearance lifecycle.
%hook CSCoverSheetViewController
- (void)viewWillAppear:(BOOL)animated {
    mw_coverController = (UIViewController *)self;
    mw_surfaceChanged();
    %orig;
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    mw_coverController = (UIViewController *)self;
    mw_surfaceChanged();
}
- (void)viewDidDisappear:(BOOL)animated {
    UIWindow *window = ((UIViewController *)self).viewIfLoaded.window;
    %orig;
    if (mw_coverController == (UIViewController *)self) mw_coverController = nil;
    if (window) [mw_panelWindows removeObject:window];
    mw_surfaceChanged();
}
%end

%hook CCUIModularControlCenterOverlayViewController
- (void)viewWillAppear:(BOOL)animated {
    mw_controlController = (UIViewController *)self;
    mw_surfaceChanged();
    %orig;
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    mw_controlController = (UIViewController *)self;
    mw_surfaceChanged();
}
- (void)viewDidDisappear:(BOOL)animated {
    UIWindow *window = ((UIViewController *)self).viewIfLoaded.window;
    %orig;
    if (mw_controlController == (UIViewController *)self) mw_controlController = nil;
    if (window) [mw_panelWindows removeObject:window];
    mw_surfaceChanged();
}
%end

// ============================================================
#pragma mark - SBAppLayout: Add helper accessors
// ============================================================

%hook SBAppLayout
%new
- (NSString *)mw_bundleIdentifier {
    return mw_bundleIDFromLayout(self);
}

%new
- (NSString *)mw_sceneIdentifier {
    return mw_sceneIDFromLayout(self);
}

%new
- (id)rolesToLayoutItemsMap {
    return MW_GetIvar(self, "_rolesToLayoutItemsMap");
}
%end

// ============================================================
#pragma mark - App Switcher: Long press to window
// ============================================================

%hook SBFluidSwitcherItemContainer
- (id)initWithFrame:(CGRect)frame {
    id orig = %orig;
    if (orig) {
        UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc]
            initWithTarget:orig action:@selector(mw_longPressAction:)];
        [(UIView *)orig addGestureRecognizer:longPress];
    }
    return orig;
}

%new
- (void)mw_longPressAction:(UIGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan || [MWPassthroughWindow isSystemOverlaySuppressed]) return;

    MW_LOG(@"Long press detected on SBFluidSwitcherItemContainer");

    id appLayout = nil;
    if ([self respondsToSelector:@selector(appLayout)])
        appLayout = [(id)self appLayout];
    if (!appLayout)
        appLayout = mw_findAppLayout((UIView *)self);

    MW_LOG(@"appLayout: %@", appLayout);
    if (!appLayout) return;

    NSString *bundleID = mw_bundleIDFromLayout(appLayout);
    NSString *sceneID = mw_sceneIDFromLayout(appLayout);
    MW_LOG(@"bundleID: %@, sceneID: %@", bundleID, sceneID);
    if (!bundleID) return;

    Class sbAppCtrl = NSClassFromString(@"SBApplicationController");
    SBApplication *app = [[sbAppCtrl sharedInstance] applicationWithBundleIdentifier:bundleID];
    id processState = [app processState];
    if (!processState || ![processState isRunning]) {
        MW_LOG(@"App not running: %@", bundleID);
        return;
    }

    mw_openWindow(bundleID, sceneID, NO);

    Class mainSwitcher = NSClassFromString(@"SBMainSwitcherViewController");
    if (mainSwitcher) {
        id switcher = [mainSwitcher sharedInstance];
        Class appLayoutClass = NSClassFromString(@"SBAppLayout");
        if ([switcher respondsToSelector:@selector(_dismissSwitcherNoninteractivelyToAppLayout:dismissFloatingSwitcher:animated:)] &&
            [appLayoutClass respondsToSelector:@selector(homeScreenAppLayout)]) {
            [switcher _dismissSwitcherNoninteractivelyToAppLayout:[appLayoutClass homeScreenAppLayout]
                                          dismissFloatingSwitcher:YES animated:YES];
        }
    }
}
%end

%hook SBAppSwitcherPageView
- (id)initWithFrame:(CGRect)frame {
    id orig = %orig;
    if (orig) {
        UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc]
            initWithTarget:orig action:@selector(mw_longPressAction:)];
        [(UIView *)orig addGestureRecognizer:longPress];
    }
    return orig;
}

%new
- (void)mw_longPressAction:(UIGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan || [MWPassthroughWindow isSystemOverlaySuppressed]) return;

    MW_LOG(@"Long press detected on SBAppSwitcherPageView");

    id appLayout = mw_findAppLayout((UIView *)self);
    MW_LOG(@"appLayout from superview walk: %@", appLayout);
    if (!appLayout) return;

    NSString *bundleID = mw_bundleIDFromLayout(appLayout);
    NSString *sceneID = mw_sceneIDFromLayout(appLayout);
    MW_LOG(@"bundleID: %@, sceneID: %@", bundleID, sceneID);
    if (!bundleID) return;

    Class sbAppCtrl = NSClassFromString(@"SBApplicationController");
    SBApplication *app = [[sbAppCtrl sharedInstance] applicationWithBundleIdentifier:bundleID];
    id processState = [app processState];
    if (!processState || ![processState isRunning]) return;

    mw_openWindow(bundleID, sceneID, NO);

    Class mainSwitcher = NSClassFromString(@"SBMainSwitcherViewController");
    if (mainSwitcher) {
        id switcher = [mainSwitcher sharedInstance];
        Class appLayoutClass = NSClassFromString(@"SBAppLayout");
        if ([switcher respondsToSelector:@selector(_dismissSwitcherNoninteractivelyToAppLayout:dismissFloatingSwitcher:animated:)] &&
            [appLayoutClass respondsToSelector:@selector(homeScreenAppLayout)]) {
            [switcher _dismissSwitcherNoninteractivelyToAppLayout:[appLayoutClass homeScreenAppLayout]
                                          dismissFloatingSwitcher:YES animated:YES];
        }
    }
}
%end

// ============================================================
#pragma mark - FBScene: Force foreground
// ============================================================

%hook FBScene
- (void)updateSettings:(id)settings withTransitionContext:(id)ctx completion:(id)completion {
    // At this point the owning scene is known. A mutable settings object by
    // itself can be anonymous, so never change deactivation for all apps.
    if ([[MWBackgrounderManager sharedInstance] shouldKeepForeground:self]) {
        @try {
            id copy = [settings mutableCopy];
            if ([copy respondsToSelector:@selector(setForeground:)]) [copy setForeground:YES];
            if ([copy respondsToSelector:@selector(setDeactivationReasons:)]) [copy setDeactivationReasons:0];
            if (copy) settings = copy;
        } @catch (NSException *e) {
            MW_LOG(@"Could not update foreground settings: %@", e);
        }
    }
    %orig(settings, ctx, completion);
}
%end

%hook SBApplication
- (void)_didExitWithContext:(id)ctx {
    NSString *bundleID = [self.bundleIdentifier copy];
    // A minimized non-music app can exit while it is no longer kept foreground.
    if (bundleID.length) {
        void (^cleanup)(void) = ^{
            mw_finishLaunch(bundleID, NO);
            [[MWPassthroughWindow windowViewForBundleID:bundleID] mw_appDidExit];
        };
        if ([NSThread isMainThread]) cleanup();
        else dispatch_async(dispatch_get_main_queue(), cleanup);
    }
    %orig;
}
%end

%hook _UISceneHostingActivationStateHostComponent
- (void)setForeground:(BOOL)fg {
    if (!fg && [self respondsToSelector:@selector(hostScene)]) {
        id scene = [self hostScene];
        if ([scene respondsToSelector:@selector(persistentIdentifier)]) {
            NSString *identifier = [scene performSelector:@selector(persistentIdentifier)];
            fg = [[MWBackgrounderManager sharedInstance] isForegroundScene:identifier];
        }
    }
    %orig(fg);
}
%end

%hook FBSceneLayerManager
- (void)_setLayers:(id)layers {
    %orig;
    [MWPassthroughWindow notifyUpdateLayersForManager:self];
}
%end

// ============================================================
#pragma mark - SBIconView: Context Menu shortcut
// ============================================================

%hook SBIconView
- (NSArray *)applicationShortcutItems {
    NSArray *orig = %orig;

    NSString *appID = nil;
    if ([self respondsToSelector:@selector(applicationBundleIdentifier)])
        appID = [self applicationBundleIdentifier];
    else if ([self respondsToSelector:@selector(applicationBundleIdentifierForShortcuts)])
        appID = [self applicationBundleIdentifierForShortcuts];

    if (!appID) return orig;

    Class shortcutClass = NSClassFromString(@"SBSApplicationShortcutItem");
    if (!shortcutClass) return orig;

    id item = [[shortcutClass alloc] init];
    if ([item respondsToSelector:@selector(setLocalizedTitle:)])
        [item performSelector:@selector(setLocalizedTitle:) withObject:@"Open in Window"];
    if ([item respondsToSelector:@selector(setBundleIdentifierToLaunch:)])
        [item performSelector:@selector(setBundleIdentifierToLaunch:) withObject:appID];
    if ([item respondsToSelector:@selector(setType:)])
        [item performSelector:@selector(setType:) withObject:@"com.ministage.openwindow"];

    if (!orig) return @[item];
    return [orig arrayByAddingObject:item];
}

+ (void)activateShortcut:(id)item withBundleIdentifier:(NSString *)bundleID forIconView:(id)iconView {
    NSString *type = nil;
    if ([item respondsToSelector:@selector(type)]) {
        type = [item performSelector:@selector(type)];
    }

    if (![type isEqualToString:@"com.ministage.openwindow"]) {
        %orig;
        return;
    }

    MW_LOG(@"Open in Window shortcut for %@", bundleID);
    MWOpenAppInWindow(bundleID);
}
%end

// ============================================================
#pragma mark - Constructor
// ============================================================

%ctor {
    @autoreleasepool {
        mw_pendingLaunches = [NSMutableDictionary dictionary];
        [MWBackgrounderManager sharedInstance];
        MW_LOG(@"Loaded (iOS %@)", [[UIDevice currentDevice] systemVersion]);
        %init;
    }
}
