#import "MWSceneGeometry.h"

// The settings are private FrontBoard objects. Type the scalar/struct calls but
// check selector availability before using them on different system versions.
@protocol MWGeometrySettings <NSObject>
@property (nonatomic) CGRect frame;
@property (nonatomic) UIInterfaceOrientation interfaceOrientation;
@property (nonatomic) UIDeviceOrientation deviceOrientation;
@property (nonatomic, readonly) UIInterfaceOrientationMask supportedInterfaceOrientations;
@end

MWSceneGeometry MWReadGeometry(FBScene *scene) {
    MWSceneGeometry result = { .frame = UIScreen.mainScreen.fixedCoordinateSpace.bounds,
                               .orientation = UIInterfaceOrientationPortrait };
    @try {
        id<MWGeometrySettings> settings = [scene settings];
        if ([settings respondsToSelector:@selector(frame)] && !CGRectIsEmpty(settings.frame))
            result.frame = settings.frame;
        if ([settings respondsToSelector:@selector(interfaceOrientation)]) {
            UIInterfaceOrientation orientation = settings.interfaceOrientation;
            if (UIInterfaceOrientationIsPortrait(orientation) || UIInterfaceOrientationIsLandscape(orientation))
                result.orientation = orientation;
        }
        if ([settings respondsToSelector:@selector(deviceOrientation)]) result.device = settings.deviceOrientation;
    } @catch (NSException *exception) {
        NSLog(@"[MiniStage] Cannot read scene geometry: %@", exception);
    }
    return result;
}

BOOL MWApplyGeometry(FBScene *scene, MWSceneGeometry geometry, dispatch_block_t completion) {
    if (!scene || CGRectIsEmpty(geometry.frame)) return NO;
    @try {
        id current = [scene settings];
        id<MWGeometrySettings> settings = [current respondsToSelector:@selector(mutableCopyWithZone:)] ? [current mutableCopy] : nil;
        if (!settings && [scene respondsToSelector:@selector(mutableSettings)]) settings = [scene mutableSettings];
        if (![settings respondsToSelector:@selector(setFrame:)]) return NO;
        settings.frame = geometry.frame;
        if ([settings respondsToSelector:@selector(setInterfaceOrientation:)]) {
            settings.interfaceOrientation = geometry.orientation;
            if ([settings respondsToSelector:@selector(setDeviceOrientation:)])
                settings.deviceOrientation = geometry.device;
        } else if (MWReadGeometry(scene).orientation != geometry.orientation) {
            return NO;
        }
        if ([scene respondsToSelector:@selector(updateSettings:withTransitionContext:completion:)]) {
            dispatch_block_t answered = nil;
            if (completion) answered = ^{ dispatch_async(dispatch_get_main_queue(), completion); };
            [scene updateSettings:settings withTransitionContext:nil completion:answered];
        } else if ([scene respondsToSelector:@selector(updateSettings:withTransitionContext:)]) {
            [scene updateSettings:settings withTransitionContext:nil];
            if (completion) dispatch_async(dispatch_get_main_queue(), completion);
        } else return NO;
        return YES;
    } @catch (NSException *exception) {
        NSLog(@"[MiniStage] Cannot update scene geometry: %@", exception);
        return NO;
    }
}

UIInterfaceOrientationMask MWClientOrientations(FBScene *scene) {
    @try {
        id<MWGeometrySettings> client = nil;
        if ([scene respondsToSelector:@selector(uiClientSettings)]) client = [scene uiClientSettings];
        if (![client respondsToSelector:@selector(supportedInterfaceOrientations)] &&
            [scene respondsToSelector:@selector(clientSettings)]) client = [scene clientSettings];
        if ([client respondsToSelector:@selector(supportedInterfaceOrientations)])
            return client.supportedInterfaceOrientations & UIInterfaceOrientationMaskAll;
    } @catch (NSException *exception) {
        NSLog(@"[MiniStage] Cannot read orientation mask: %@", exception);
    }
    return 0;
}

UIInterfaceOrientationMask MWDeclaredOrientations(NSString *bundleID) {
    Class controller = NSClassFromString(@"SBApplicationController");
    SBApplication *app = [[controller sharedInstance] applicationWithBundleIdentifier:bundleID];
    if (![app respondsToSelector:@selector(bundleURL)] || !app.bundleURL) return 0;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[app.bundleURL URLByAppendingPathComponent:@"Info.plist"]];
    BOOL pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    NSArray *entries = info[pad ? @"UISupportedInterfaceOrientations~ipad" : @"UISupportedInterfaceOrientations~iphone"]
                       ?: info[@"UISupportedInterfaceOrientations"];
    if (![entries isKindOfClass:NSArray.class]) return 0;
    UIInterfaceOrientationMask mask = 0;
    if ([entries containsObject:@"UIInterfaceOrientationPortrait"]) mask |= UIInterfaceOrientationMaskPortrait;
    if ([entries containsObject:@"UIInterfaceOrientationPortraitUpsideDown"]) mask |= UIInterfaceOrientationMaskPortraitUpsideDown;
    if ([entries containsObject:@"UIInterfaceOrientationLandscapeLeft"]) mask |= UIInterfaceOrientationMaskLandscapeLeft;
    if ([entries containsObject:@"UIInterfaceOrientationLandscapeRight"]) mask |= UIInterfaceOrientationMaskLandscapeRight;
    return mask;
}
