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
static int mw_lockStateToken = -1;
static NSUInteger mw_overlayRefreshToken = 0;
static BOOL mw_overlayRefreshPending = NO;
static BOOL mw_systemSurfaceTransitioning = NO;

static BOOL mw_controllerVisible(NSString *className) {
    Class cls = NSClassFromString(className);
    SEL sharedSelector = @selector(sharedInstance);
    if (!cls || ![cls respondsToSelector:sharedSelector]) return NO;
    id controller = ((id (*)(id, SEL))objc_msgSend)(cls, sharedSelector);
    SEL visibleSelector = @selector(isVisible);
    if (!controller || ![controller respondsToSelector:visibleSelector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(controller, visibleSelector);
}

static BOOL mw_screenLocked(void) {
    Class cls = NSClassFromString(@"SBLockScreenManager");
    SEL sharedSelector = @selector(sharedInstance);
    if (!cls || ![cls respondsToSelector:sharedSelector]) return NO;
    id manager = ((id (*)(id, SEL))objc_msgSend)(cls, sharedSelector);
    SEL lockedSelector = @selector(isUILocked);
    if (!manager || ![manager respondsToSelector:lockedSelector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(manager, lockedSelector);
}

static void mw_updateSystemOverlayVisibility(void) {
    BOOL visible = mw_systemSurfaceTransitioning || mw_screenLocked() ||
                   mw_controllerVisible(@"SBControlCenterController") ||
                   mw_controllerVisible(@"SBNotificationCenterController");
    [MWPassthroughWindow setSystemOverlaySuppressed:visible];
}

static void mw_scheduleSystemOverlayRefresh(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ mw_scheduleSystemOverlayRefresh(); });
        return;
    }
    NSUInteger token = ++mw_overlayRefreshToken;
    if (mw_overlayRefreshPending) return;
    mw_overlayRefreshPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        mw_overlayRefreshPending = NO;
        if (token != mw_overlayRefreshToken) {
            mw_scheduleSystemOverlayRefresh();
            return;
        }
        mw_updateSystemOverlayVisibility();
    });
}

static void mw_startSystemOverlayMonitoring(void) {
    if (mw_lockStateToken < 0) {
        notify_register_dispatch("com.apple.springboard.lockstate", &mw_lockStateToken,
                                 dispatch_get_main_queue(), ^(int token) {
            mw_scheduleSystemOverlayRefresh();
        });
    }
    // Read the current state synchronously at SpringBoard startup so an already
    // locked device never briefly exposes MiniStage while the debounce is pending.
    mw_updateSystemOverlayVisibility();
    mw_scheduleSystemOverlayRefresh();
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
    if (!targetView) return NO;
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
    if (!bundleID.length || [bundleID isEqualToString:@"com.apple.springboard"] || mw_screenLocked()) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ mw_openWindow(bundleID, sceneID, launch); });
        return;
    }
    if (mw_pendingLaunches[bundleID]) return;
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
    window.hidden = NO;
    MW_LOG(@"Passthrough window created");

    [MWPrefs start];
    [[MWSidebar sharedSidebar] attachIfNeeded];
    mw_startSystemOverlayMonitoring();
}
%end

// Keep MiniStage windows out of system surfaces and restore them after transition.
// Query the controller's final visibility after its animation has started.
%hook SBControlCenterController
- (void)presentAnimated:(BOOL)animated completion:(id)completion {
    mw_systemSurfaceTransitioning = YES;
    [MWPassthroughWindow setSystemOverlaySuppressed:YES];
    %orig;
    mw_scheduleSystemOverlayRefresh();
}

- (void)dismissAnimated:(BOOL)animated completion:(id)completion {
    %orig;
    mw_systemSurfaceTransitioning = NO;
    mw_scheduleSystemOverlayRefresh();
}
%end

%hook SBNotificationCenterController
- (void)presentAnimated:(BOOL)animated completion:(id)completion {
    mw_systemSurfaceTransitioning = YES;
    [MWPassthroughWindow setSystemOverlaySuppressed:YES];
    %orig;
    mw_scheduleSystemOverlayRefresh();
}

- (void)dismissAnimated:(BOOL)animated completion:(id)completion {
    %orig;
    mw_systemSurfaceTransitioning = NO;
    mw_scheduleSystemOverlayRefresh();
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
    if (gesture.state != UIGestureRecognizerStateBegan) return;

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
    if (gesture.state != UIGestureRecognizerStateBegan) return;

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
    [MWPassthroughWindow notifyUpdateLayers];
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
