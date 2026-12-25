#import "MWSceneHelper.h"
#import "MWBackgrounderManager.h"
#import "MWPassthroughWindow.h"
#import "MWWindowView.h"
#import <signal.h>
#import <mach/mach.h>
#import <objc/message.h>

@interface FBSSystemService : NSObject
+ (instancetype)sharedService;
- (void)terminateApplication:(NSString *)bundleID forReason:(long long)reason andReport:(BOOL)report withDescription:(NSString *)description;
@end

@implementation MWSceneHelper

#pragma mark - Scene Manager Access

+ (id)_sceneManager {
    Class mainWS = NSClassFromString(@"SBMainWorkspace");
    if (mainWS && [mainWS respondsToSelector:@selector(sharedInstance)]) {
        id workspace = [mainWS sharedInstance];
        if (workspace && [workspace respondsToSelector:@selector(sceneManager)]) {
            id mgr = [workspace performSelector:@selector(sceneManager)];
            if (mgr) return mgr;
        }
    }
    Class fbMgr = NSClassFromString(@"FBSceneManager");
    if (fbMgr && [fbMgr respondsToSelector:@selector(sharedInstance)])
        return [fbMgr sharedInstance];
    return nil;
}

#pragma mark - Scene Lookup (multi-strategy)

// Match a bundle token in a scene identifier such as sceneID:com.app-default.
// Substring matching alone can accidentally select an extension or another app.
static BOOL mw_matchesScene(NSString *candidate, NSString *identifier) {
    if (![candidate isKindOfClass:NSString.class]) return NO;
    NSRange match = [candidate rangeOfString:identifier];
    if (match.location == NSNotFound) return NO;
    if (match.location > 0 && [candidate characterAtIndex:match.location - 1] != ':') return NO;
    if (NSMaxRange(match) == candidate.length) return YES;
    unichar separator = [candidate characterAtIndex:NSMaxRange(match)];
    return separator == ':' || separator == '-';
}

+ (FBScene *)getFBScene:(NSString *)identifier {
    if (!identifier.length) return nil;

    id manager = [self _sceneManager];
    if (!manager) return nil;

    for (NSString *ivarName in @[@"_scenesByID", @"_scenes"]) {
        id dict = MW_GetIvar(manager, [ivarName UTF8String]);
        if ([dict isKindOfClass:[NSDictionary class]]) {
            FBScene *scene = [self _findScene:identifier inDict:dict];
            if (scene) return scene;
        }
    }

    id workspace = MW_GetIvar(manager, "_workspace");
    if (workspace) {
        for (NSString *ivarName in @[@"_allScenesByID", @"_scenesByIdentifier", @"_scenesByID"]) {
            id dict = MW_GetIvar(workspace, [ivarName UTF8String]);
            if ([dict isKindOfClass:[NSDictionary class]]) {
                FBScene *scene = [self _findScene:identifier inDict:dict];
                if (scene) return scene;
            }
        }
    }

    for (NSString *ivarName in @[@"_persistentMapSceneIdentityToSceneHandle",
                                  @"_transientMapSceneIdentityToSceneHandle"]) {
        id map = MW_GetIvar(manager, [ivarName UTF8String]);
        if ([map respondsToSelector:@selector(allValues)]) {
            for (id handle in [map allValues]) {
                NSString *sid = nil;
                if ([handle respondsToSelector:@selector(sceneIdentifier)])
                    sid = [handle performSelector:@selector(sceneIdentifier)];
                if (mw_matchesScene(sid, identifier)) {
                    if ([handle respondsToSelector:@selector(scene)]) {
                        id scene = [handle scene];
                        if (scene) return scene;
                    }
                }
            }
        }
    }

    if ([manager respondsToSelector:@selector(allScenes)]) {
        for (id scene in [manager performSelector:@selector(allScenes)]) {
            if ([scene respondsToSelector:@selector(identifier)]) {
                NSString *sid = [scene identifier];
                if (mw_matchesScene(sid, identifier))
                    return scene;
            }
        }
    }

    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(object_getClass(manager), &count);
    for (unsigned int i = 0; i < count; i++) {
        const char *type = ivar_getTypeEncoding(ivars[i]);
        if (type && type[0] == '@') {
            id value = MW_GetIvar(manager, ivar_getName(ivars[i]));
            if ([value isKindOfClass:[NSDictionary class]]) {
                NSDictionary *dict = (NSDictionary *)value;
                for (NSString *key in dict) {
                    if (![key isKindOfClass:[NSString class]]) continue;
                    if (mw_matchesScene(key, identifier)) {
                        id candidate = dict[key];
                        if ([candidate respondsToSelector:@selector(layerManager)] &&
                            [candidate respondsToSelector:@selector(identifier)]) {
                            free(ivars);
                            return candidate;
                        }
                        if ([candidate respondsToSelector:@selector(scene)]) {
                            id scene = [candidate scene];
                            if (scene) { free(ivars); return scene; }
                        }
                    }
                }
            }
        }
    }
    if (ivars) free(ivars);

    Class sbSceneMgr = NSClassFromString(@"SBSceneManager");
    if (sbSceneMgr && [sbSceneMgr respondsToSelector:@selector(existingSceneHandleForSceneIdentity:)]) {
        Class identityProvider = NSClassFromString(@"SBSceneIdentityProvider");
        if (identityProvider && [identityProvider respondsToSelector:@selector(identityForIdentifier:)]) {
            id identity = [identityProvider performSelector:@selector(identityForIdentifier:) withObject:identifier];
            if (identity) {
                id handle = [sbSceneMgr performSelector:@selector(existingSceneHandleForSceneIdentity:) withObject:identity];
                if (handle && [handle respondsToSelector:@selector(scene)])
                    return [handle scene];
            }
        }
    }

    return nil;
}

+ (FBScene *)_findScene:(NSString *)identifier inDict:(NSDictionary *)dict {
    if (!dict || ![dict count]) return nil;
    id scene = dict[identifier];
    if (scene) return scene;
    for (NSString *key in [dict allKeys]) {
        if (mw_matchesScene(key, identifier))
            return dict[key];
    }
    return nil;
}

#pragma mark - Layer Host View Creation

+ (UIView *)createLayerHostView:(NSString *)identifier {
    FBScene *scene = [self getFBScene:identifier];
    if (!scene) return nil;

    Class containerClass = NSClassFromString(@"_UISceneLayerHostContainerView");
    if (containerClass) {
        _UISceneLayerHostContainerView *container = nil;
        if ([containerClass instancesRespondToSelector:@selector(initWithScene:debugDescription:)])
            container = [[containerClass alloc] initWithScene:scene debugDescription:@"MiniStage"];
        else if ([containerClass instancesRespondToSelector:@selector(initWithScene:)])
            container = [[containerClass alloc] initWithScene:scene];
        if (container) {
            id containerScene = [container scene];
            if (containerScene && [containerScene respondsToSelector:@selector(layerManager)]) {
                id layerManager = [containerScene layerManager];
                NSArray *layers = [layerManager layers];
                for (id layer in layers) {
                    if ([container respondsToSelector:@selector(_createHostViewForLayer:)]) {
                        UIView *hostView = [container _createHostViewForLayer:layer];
                        if (hostView) {
                            hostView.frame = container.frame;
                            [container addSubview:hostView];
                        }
                    }
                }
            }
            container.frame = [UIScreen mainScreen].bounds;
            return container;
        }
    }

    return nil;
}

#pragma mark - Scene Foreground Management

+ (void)setSceneForeground:(FBScene *)scene foreground:(BOOL)fg {
    if (!scene) return;

    @try {
        if ([scene respondsToSelector:@selector(settings)]) {
            id settings = [scene settings];
            if ([settings respondsToSelector:@selector(isForeground)] && [settings isForeground] == fg) return;
            if ([settings respondsToSelector:@selector(mutableCopy)]) {
                id mutableSettings = [settings mutableCopy];
                if ([mutableSettings respondsToSelector:@selector(setForeground:)]) {
                    [mutableSettings setForeground:fg];
                    if ([scene respondsToSelector:@selector(updateSettings:withTransitionContext:)])
                        [scene updateSettings:mutableSettings withTransitionContext:nil];
                    else if ([scene respondsToSelector:@selector(updateSettings:withTransitionContext:completion:)])
                        [scene updateSettings:mutableSettings withTransitionContext:nil completion:nil];
                    return;
                }
            }
        }

        id mutableSettings = MW_GetIvar(scene, "_mutableSettings");
        if (mutableSettings) {
            MW_SetIvarBool(mutableSettings, "_foreground", fg);
            if ([scene respondsToSelector:@selector(updateSettings:withTransitionContext:completion:)])
                [scene updateSettings:mutableSettings withTransitionContext:nil completion:nil];
        }
    } @catch (NSException *e) {
        NSLog(@"[MiniStage] setSceneForeground exception: %@", e);
    }
}

+ (void)wakeUpScene:(NSString *)identifier {
    FBScene *scene = [self getFBScene:identifier];
    [self setSceneForeground:scene foreground:YES];
}

+ (void)sleepScene:(NSString *)identifier {
    FBScene *scene = [self getFBScene:identifier];
    [self setSceneForeground:scene foreground:NO];
}

#pragma mark - App process

static int mw_pidForApp(id app) {
    if (!app) return 0;
    int pid = 0;
    @try {
        if ([app respondsToSelector:@selector(pid)]) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[app methodSignatureForSelector:@selector(pid)]];
            [inv setSelector:@selector(pid)]; [inv setTarget:app]; [inv invoke];
            [inv getReturnValue:&pid];
        }
        if (pid <= 0 && [app respondsToSelector:@selector(processState)]) {
            id ps = [app processState];
            if (ps && [ps respondsToSelector:@selector(pid)]) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[ps methodSignatureForSelector:@selector(pid)]];
                [inv setSelector:@selector(pid)]; [inv setTarget:ps]; [inv invoke];
                [inv getReturnValue:&pid];
            }
        }
    } @catch (NSException *e) {}
    return pid;
}

+ (void)terminateApp:(NSString *)bundleID {
    if (!bundleID.length || [bundleID isEqualToString:@"com.apple.springboard"]) return;
    // Closing is delayed. A new window may already exist or be launching.
    if ([[MWBackgrounderManager sharedInstance] isForeground:bundleID] ||
        [MWPassthroughWindow windowViewForBundleID:bundleID]) return;

    // never kill the app the user is looking at right now
    @try {
        SEL frontSel = NSSelectorFromString(@"_accessibilityFrontMostApplication");
        UIApplication *sb = [UIApplication sharedApplication];
        if ([sb respondsToSelector:frontSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id front = [sb performSelector:frontSel];
#pragma clang diagnostic pop
            if (front && [[front valueForKey:@"bundleIdentifier"] isEqualToString:bundleID]) return;
        }
    } @catch (NSException *e) { return; }

    @try {
        Class svc = NSClassFromString(@"FBSSystemService");
        if (svc && [svc respondsToSelector:@selector(sharedService)]) {
            [[svc sharedService] terminateApplication:bundleID forReason:1 andReport:NO withDescription:@"MiniStage window closed"];
        }
    } @catch (NSException *e) {
        NSLog(@"[MiniStage] terminateApplication exception: %@", e);
    }
}

#pragma mark - Keep-alive timer (Aerial approach)

static NSMutableDictionary *_keepAliveTimers = nil;

+ (void)startKeepAliveForBundleID:(NSString *)bundleID {
    if (!bundleID) return;
    if (!_keepAliveTimers) _keepAliveTimers = [NSMutableDictionary new];

    [self stopKeepAliveForBundleID:bundleID];

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) return;
    dispatch_source_set_timer(timer, dispatch_walltime(NULL, 0), 1.0 * NSEC_PER_SEC, 0.1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        MWWindowView *window = [MWPassthroughWindow windowViewForBundleID:bundleID];
        if (!window.scene) {
            [self stopKeepAliveForBundleID:bundleID];
            return;
        }
        [window mw_maintainScene];
    });
    dispatch_resume(timer);
    _keepAliveTimers[bundleID] = timer;
    NSLog(@"[MiniStage] Keep-alive timer started for %@", bundleID);
}

+ (void)stopKeepAliveForBundleID:(NSString *)bundleID {
    if (!bundleID || !_keepAliveTimers) return;
    dispatch_source_t timer = _keepAliveTimers[bundleID];
    if (timer) {
        dispatch_source_cancel(timer);
        [_keepAliveTimers removeObjectForKey:bundleID];
        NSLog(@"[MiniStage] Keep-alive timer stopped for %@", bundleID);
    }
}

#pragma mark - Music apps / process assertion

// Music apps (category "Music" in their Info.plist, plus a few well known ones) are not paused when minimized.
+ (BOOL)isMusicApp:(NSString *)bundleID {
    if (!bundleID.length) return NO;
    static NSMutableDictionary *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    @synchronized (cache) {
        NSNumber *c = cache[bundleID];
        if (c) return c.boolValue;
    }

    NSSet *known = [NSSet setWithObjects:@"com.apple.Music", @"com.apple.podcasts", @"com.spotify.client",
                    @"com.google.ios.youtubemusic", @"com.soundcloud.TouchApp", @"com.apple.Radio", nil];
    BOOL result = [known containsObject:bundleID];
    if (!result) {
        @try {
            Class proxyClass = NSClassFromString(@"LSApplicationProxy");
            id proxy = proxyClass ? ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, NSSelectorFromString(@"applicationProxyForIdentifier:"), bundleID) : nil;
            NSURL *url = proxy ? [proxy valueForKey:@"bundleURL"] : nil;
            NSDictionary *info = url ? [NSDictionary dictionaryWithContentsOfURL:[url URLByAppendingPathComponent:@"Info.plist"]] : nil;
            NSString *cat = [info[@"LSApplicationCategoryType"] description];
            result = [[cat lowercaseString] containsString:@"music"];
        } @catch (NSException *e) {}
    }
    @synchronized (cache) { cache[bundleID] = @(result); }
    NSLog(@"[MiniStage] %@ is %@music app", bundleID, result ? @"" : @"not a ");
    return result;
}

+ (id)acquireKeepAliveAssertionForBundleID:(NSString *)bundleID {
    @try {
        Class ctrl = NSClassFromString(@"SBApplicationController");
        id app = ctrl ? [[ctrl sharedInstance] applicationWithBundleIdentifier:bundleID] : nil;
        int pid = mw_pidForApp(app);
        if (pid <= 0) return nil;

        Class rbsTargetClass = NSClassFromString(@"RBSTarget");
        Class rbsLegacyAttrClass = NSClassFromString(@"RBSLegacyAttribute");
        Class rbsAssertionClass = NSClassFromString(@"RBSAssertion");
        if (!rbsTargetClass || !rbsLegacyAttrClass || !rbsAssertionClass) return nil;

        id target = ((id (*)(id, SEL, int))objc_msgSend)(rbsTargetClass, @selector(targetWithPid:), pid);
        NSUInteger flags = BKSProcessAssertionPreventTaskSuspend |
                           BKSProcessAssertionPreventTaskThrottleDown |
                           BKSProcessAssertionWantsForegroundResourcePriority |
                           BKSProcessAssertionPreventThrottleDownUI;
        id attr = ((id (*)(id, SEL, unsigned int, NSUInteger))objc_msgSend)(rbsLegacyAttrClass, @selector(attributeWithReason:flags:), BKSProcessAssertionReasonBackgroundUI, flags);
        id assertion = [[rbsAssertionClass alloc] initWithExplanation:@"MiniStage keeping app alive" target:target attributes:@[attr]];
        NSError *error = nil;
        if (![assertion acquireWithError:&error]) {
            NSLog(@"[MiniStage] RBSAssertion FAILED for PID %d: %@", pid, error);
            return nil;
        }
        mach_port_t task = MACH_PORT_NULL;
        if (task_for_pid(mach_task_self(), pid, &task) == KERN_SUCCESS && task != MACH_PORT_NULL) {
            task_resume(task);
            mach_port_deallocate(mach_task_self(), task);
        } else {
            kill(pid, SIGCONT);
        }
        return assertion;
    } @catch (NSException *e) {
        NSLog(@"[MiniStage] acquireKeepAliveAssertion exception: %@", e);
    }
    return nil;
}

@end
