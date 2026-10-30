#import <mach/mach.h>
#import <sys/signal.h>
#import <objc/message.h>
#import "MWHeaders.h"
#import "MWWindowView.h"
#import "MWPassthroughWindow.h"
#import "MWSceneHelper.h"
#import "MWBackgrounderManager.h"
#import "MWThemeManager.h"
#import "MWSidebar.h"
#import "MWPrefs.h"

#define SCALE_MODE_PLIST @"/var/mobile/Library/Preferences/com.ministage.scalemode.plist"
#define MW_LOG(fmt, ...) NSLog(@"[MiniStage] " fmt, ##__VA_ARGS__)

// Static retention for RBSAssertions — prevents ARC from releasing them
static NSMutableDictionary *_activeAssertions = nil;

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

// Helper: create a windowed view from a bundle ID
static void mw_createWindowForApp(NSString *bundleID, NSString *sceneID) {
    if (!bundleID) return;
    MW_LOG(@"Creating window for %@ (scene: %@)", bundleID, sceneID);
    mw_recordMRU(bundleID);

    [[MWBackgrounderManager sharedInstance] setForegroundSceneID:(sceneID ?: bundleID) enabled:YES];
    [[MWBackgrounderManager sharedInstance] setForeground:bundleID enabled:YES];
    [MWSceneHelper wakeUpScene:bundleID];

    MWPassthroughWindow *hostWindow = [MWPassthroughWindow sharedInstance];
    if (!hostWindow) {
        MW_LOG(@"ERROR: No host window");
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        FBScene *scene = [MWSceneHelper getFBScene:bundleID];
        MW_LOG(@"Scene lookup result: %@", scene);
        if (!scene && sceneID) {
            scene = [MWSceneHelper getFBScene:sceneID];
            MW_LOG(@"Scene retry with sceneID: %@", scene);
        }
        if (!scene) {
            MW_LOG(@"ERROR: Could not find FBScene for %@", bundleID);
            return;
        }

        // Wake up scene AGAIN right before creating container
        [MWSceneHelper setSceneForeground:scene foreground:YES];

        UIView *contentView = nil;
        _UISceneLayerHostContainerView *container = mw_createSceneContainer(scene);
        MW_LOG(@"Container created: %@", container);

        if (container) {
            id containerScene = [container scene];
            if (containerScene && [containerScene respondsToSelector:@selector(layerManager)]) {
                id layerManager = [containerScene layerManager];
                NSArray *layers = [layerManager layers];
                MW_LOG(@"Scene layers count: %lu", (unsigned long)[layers count]);
                if ([layers count] > 0 && [container respondsToSelector:@selector(_createHostViewForLayer:)]) {
                    for (id layer in layers) {
                        UIView *hostView = [container _createHostViewForLayer:layer];
                        if (hostView) {
                            hostView.frame = container.frame;
                            [container addSubview:hostView];
                        }
                    }
                }
            }
            contentView = container;
        }

        if (!contentView) {
            contentView = [MWSceneHelper createLayerHostView:bundleID];
        }
        if (!contentView) {
            MW_LOG(@"ERROR: Could not create content view for %@", bundleID);
            return;
        }

        contentView.frame = [UIScreen mainScreen].bounds;

        MWWindowView *windowView = [[MWWindowView alloc] initWithContentView:contentView
                                                                  identifier:bundleID
                                                                       scene:scene];

        Class sbAppCtrl = NSClassFromString(@"SBApplicationController");
        SBApplication *app = [[sbAppCtrl sharedInstance] applicationWithBundleIdentifier:bundleID];
        [windowView setDisplayTitle:app.displayName ?: bundleID];

        UIView *targetView = [MWPassthroughWindow hostView] ?: (UIView *)hostWindow;
        [targetView addSubview:windowView];
        [windowView mw_presentAnimated];
        [MWPassthroughWindow addWindowedId:bundleID];

        // Start keep-alive timer
        [MWSceneHelper startKeepAliveForBundleID:bundleID];

        MW_LOG(@"Window created successfully for %@", bundleID);

        // Acquire RBSAssertion to prevent kernel-level process suspension
        @try {
            Class sbAppCtrl2 = NSClassFromString(@"SBApplicationController");
            SBApplication *theApp = [[sbAppCtrl2 sharedInstance] applicationWithBundleIdentifier:bundleID];
            int pid = 0;
            if ([theApp respondsToSelector:@selector(pid)]) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:
                    [theApp methodSignatureForSelector:@selector(pid)]];
                [inv setSelector:@selector(pid)]; [inv setTarget:theApp]; [inv invoke];
                [inv getReturnValue:&pid];
            }
            if (pid <= 0 && [theApp respondsToSelector:@selector(processState)]) {
                id ps = [theApp processState];
                if (ps && [ps respondsToSelector:@selector(pid)]) {
                    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:
                        [ps methodSignatureForSelector:@selector(pid)]];
                    [inv setSelector:@selector(pid)]; [inv setTarget:ps]; [inv invoke];
                    [inv getReturnValue:&pid];
                }
            }
            MW_LOG(@"App %@ PID: %d", bundleID, pid);

            if (pid > 0) {
                Class rbsTargetClass = NSClassFromString(@"RBSTarget");
                Class rbsLegacyAttrClass = NSClassFromString(@"RBSLegacyAttribute");
                Class rbsAssertionClass = NSClassFromString(@"RBSAssertion");

                if (rbsTargetClass && rbsLegacyAttrClass && rbsAssertionClass) {
                    id target = ((id (*)(id, SEL, int))objc_msgSend)(rbsTargetClass, @selector(targetWithPid:), pid);
                    NSUInteger flags = BKSProcessAssertionPreventTaskSuspend |
                                       BKSProcessAssertionPreventTaskThrottleDown |
                                       BKSProcessAssertionWantsForegroundResourcePriority |
                                       BKSProcessAssertionPreventThrottleDownUI;
                    id attr = ((id (*)(id, SEL, unsigned int, NSUInteger))objc_msgSend)(rbsLegacyAttrClass, @selector(attributeWithReason:flags:), BKSProcessAssertionReasonBackgroundUI, flags);
                    id assertion = [[rbsAssertionClass alloc] initWithExplanation:@"MiniStage keeping app alive"
                                                                                     target:target
                                                                                 attributes:@[attr]];
                    NSError *error = nil;
                    BOOL acquired = [assertion acquireWithError:&error];
                    if (acquired) {
                        windowView.processAssertion = assertion;
                        if (!_activeAssertions) _activeAssertions = [NSMutableDictionary new];
                        _activeAssertions[bundleID] = assertion;
                        MW_LOG(@"RBSAssertion acquired AND retained for PID %d: %@", pid, assertion);

                        // Resume the process using Mach task_resume
                        mach_port_t task = MACH_PORT_NULL;
                        kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
                        if (kr == KERN_SUCCESS && task != MACH_PORT_NULL) {
                            kr = task_resume(task);
                            MW_LOG(@"task_resume(%d) = %d", pid, kr);
                            mach_port_deallocate(mach_task_self(), task);
                        } else {
                            MW_LOG(@"task_for_pid(%d) failed: %d", pid, kr);
                            kill(pid, SIGCONT);
                            MW_LOG(@"Sent SIGCONT to %d", pid);
                        }
                    } else {
                        MW_LOG(@"RBSAssertion FAILED for PID %d: %@", pid, error);
                    }
                } else {
                    MW_LOG(@"RBS classes missing: target=%d attr=%d assertion=%d",
                           rbsTargetClass != nil, rbsLegacyAttrClass != nil, rbsAssertionClass != nil);
                }
            } else {
                MW_LOG(@"Could not get PID for %@", bundleID);
            }
        } @catch (NSException *e) {
            MW_LOG(@"RBSAssertion exception: %@", e);
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [windowView updateLayers];
            [windowView setNeedsLayout];
            [windowView layoutIfNeeded];
        });
    });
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

static void mw_launchAndWindow(NSString *bundleID) {
    static NSMutableSet<NSString *> *pending = nil;
    if (!pending) pending = [NSMutableSet set];
    if ([pending containsObject:bundleID]) return;
    [pending addObject:bundleID];

    [(SpringBoard *)[UIApplication sharedApplication] launchApplicationWithIdentifier:bundleID suspended:YES];

    __block dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_walltime(NULL, 0), 0.3 * NSEC_PER_SEC, 0);
    __block int attempts = 0;
    dispatch_source_set_event_handler(timer, ^{
        attempts++;
        if (attempts > 20) {
            MW_LOG(@"Timed out waiting for scene for %@", bundleID);
            dispatch_source_cancel(timer);
            timer = nil;
            [pending removeObject:bundleID];
            return;
        }

        FBScene *scene = [MWSceneHelper getFBScene:bundleID];
        if (!scene) return;

        NSString *sceneID = nil;
        if ([scene respondsToSelector:@selector(identifier)])
            sceneID = [scene identifier];
        if (!sceneID) return;

        MW_LOG(@"Scene found: %@ for %@", sceneID, bundleID);
        dispatch_source_cancel(timer);
        timer = nil;
        [pending removeObject:bundleID];

        mw_createWindowForApp(bundleID, sceneID);
    });
    dispatch_resume(timer);
}

void MWOpenAppInWindow(NSString *bundleID) {
    if (!bundleID.length) return;

    MWWindowView *existing = [MWPassthroughWindow windowViewForBundleID:bundleID];
    if (existing) {
        if (existing.isMinimized) [existing restoreAnimated:YES];
        else [existing mw_bringToFront];
        return;
    }
    mw_launchAndWindow(bundleID);
}

// ============================================================
#pragma mark - SBApplication: Force Medusa capability
// ============================================================

%hook SBApplication
- (BOOL)isMedusaCapable {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:SCALE_MODE_PLIST];
    if (prefs) {
        NSString *bid = self.bundleIdentifier;
        id val = prefs[bid];
        if (val) return [val boolValue];
    }
    return %orig;
}
%end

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

    mw_createWindowForApp(bundleID, sceneID);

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

    mw_createWindowForApp(bundleID, sceneID);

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
    MWBackgrounderManager *mgr = [MWBackgrounderManager sharedInstance];
    if ([mgr shouldKeepForeground:self]) {
        @try {
            id mutableSettings = [settings mutableCopy];
            if (mutableSettings) {
                if ([mutableSettings respondsToSelector:@selector(setForeground:)])
                    [mutableSettings setForeground:YES];

                // Keep the app laid out at the window size: SpringBoard re-sends its own full-screen
                // frame on many transitions, which would leave the window cropped / with a black strip.
                MWWindowView *win = [NSThread isMainThread] ? [MWPassthroughWindow windowViewForScene:self] : nil;
                if (win && [mutableSettings respondsToSelector:@selector(setFrame:)]) {
                    NSUInteger orient = 1;
                    if ([mutableSettings respondsToSelector:@selector(interfaceOrientation)])
                        orient = (NSUInteger)((NSInteger (*)(id, SEL))objc_msgSend)(mutableSettings, @selector(interfaceOrientation));
                    CGRect f;
                    if ([win mw_enforcedSceneFrameForOrientation:orient frame:&f])
                        ((void (*)(id, SEL, CGRect))objc_msgSend)(mutableSettings, @selector(setFrame:), f);
                }
                %orig(mutableSettings, ctx, completion);
                return;
            }
        } @catch (NSException *e) {}
    }
    %orig;
}
%end


// ============================================================
#pragma mark - UIMutableApplicationSceneSettings
// ============================================================

%hook UIMutableApplicationSceneSettings
- (void)setDeactivationReasons:(unsigned long long)reasons {
    if (reasons != 0) {
        MWBackgrounderManager *mgr = [MWBackgrounderManager sharedInstance];

        NSString *identifier = nil;
        for (NSString *name in @[@"_identifier", @"_sceneIdentifier", @"_bundleIdentifier"]) {
            identifier = MW_GetIvar(self, [name UTF8String]);
            if (identifier) break;
        }
        if (!identifier && [self respondsToSelector:@selector(identifier)])
            identifier = [(id)self identifier];

        if (identifier) {
            for (NSString *bid in mgr.foregroundBundleIDs) {
                if ([identifier containsString:bid]) {
                    %orig(0);
                    return;
                }
            }
            for (NSString *sid in mgr.foregroundSceneIDs) {
                if ([sid isEqualToString:identifier]) {
                    %orig(0);
                    return;
                }
            }
        } else if ([mgr.foregroundBundleIDs count] > 0) {
            %orig(0);
            return;
        }
    }
    %orig;
}
%end

// ============================================================
#pragma mark - SBApplication: Clean up on exit
// ============================================================

%hook SBApplication
- (void)_didExitWithContext:(id)ctx {
    MWBackgrounderManager *mgr = [MWBackgrounderManager sharedInstance];
    if ([self respondsToSelector:@selector(bundleIdentifier)]) {
        NSString *bid = [self bundleIdentifier];
        if (bid) {
            [mgr setForeground:bid enabled:NO];
            [MWPassthroughWindow removeWindowedId:bid];
            id assertion = _activeAssertions[bid];
            if (assertion && [assertion respondsToSelector:@selector(invalidate)])
                [assertion invalidate];
            [_activeAssertions removeObjectForKey:bid];
        }
    }
    %orig;
}
%end

// ============================================================
#pragma mark - _UISceneHostingActivationStateHostComponent
// ============================================================

%hook _UISceneHostingActivationStateHostComponent
- (void)setForeground:(BOOL)fg {
    if (!fg) {
        MWBackgrounderManager *mgr = [MWBackgrounderManager sharedInstance];
        if ([mgr.foregroundBundleIDs count] > 0 || [mgr.foregroundSceneIDs count] > 0) {
            @try {
                id hostScene = nil;
                if ([self respondsToSelector:@selector(hostScene)])
                    hostScene = [self hostScene];

                NSString *sceneId = nil;
                if (hostScene) {
                    if ([hostScene respondsToSelector:@selector(persistentIdentifier)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                        sceneId = [hostScene performSelector:@selector(persistentIdentifier)];
#pragma clang diagnostic pop
                    }
                }

                if (sceneId) {
                    for (NSString *bid in mgr.foregroundBundleIDs) {
                        if ([sceneId containsString:bid]) {
                            %orig(YES);
                            return;
                        }
                    }
                    for (NSString *sid in mgr.foregroundSceneIDs) {
                        if ([sceneId containsString:sid]) {
                            %orig(YES);
                            return;
                        }
                    }
                }
            } @catch (NSException *e) {}
        }
    }
    %orig;
}
%end

// ============================================================
#pragma mark - FBSceneLayerManager
// ============================================================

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
        _activeAssertions = [NSMutableDictionary new];
        [MWBackgrounderManager sharedInstance];
        MW_LOG(@"Loaded (iOS %@)", [[UIDevice currentDevice] systemVersion]);
        %init;
    }
}
