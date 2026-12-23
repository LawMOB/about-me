#import <UIKit/UIKit.h>
#import <notify.h>
#import "MWYouTube.h"

@interface YTWatchController : NSObject
- (void)showFullScreen;
- (void)showSmallScreen;
@end
@interface YTPlayerViewController : UIViewController
- (void)didPressToggleFullscreen;
- (id)activeVideoPlayerOverlay;
- (BOOL)isInlinePlaybackActive;
@end
@protocol MWPlayerOverlay <NSObject>
- (BOOL)isFullscreen;
@end

// Only this small target runs in YouTube. The host listens while a YouTube
// window exists. Send explicit states so repeated callbacks are harmless.
static NSUInteger MWWatchEvent;
static NSUInteger MWPlayerCheckEvent;
static void MWPublishFullscreen(BOOL fullscreen) {
    // A player transition can publish several intermediate layouts. Only send
    // the last state of a burst, without delaying ordinary taps noticeably.
    NSUInteger event = ++MWWatchEvent;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 32 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (event == MWWatchEvent) notify_post(fullscreen ? MW_YOUTUBE_ENTER : MW_YOUTUBE_EXIT);
    });
}

static void MWPublishFullscreenOrientation(UIInterfaceOrientation orientation) {
    if (!UIInterfaceOrientationIsLandscape(orientation)) return;
    NSUInteger event = ++MWWatchEvent;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 32 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (event == MWWatchEvent) {
            notify_post(orientation == UIInterfaceOrientationLandscapeLeft ? MW_YOUTUBE_ENTER_LEFT
                                                                          : MW_YOUTUBE_ENTER_RIGHT);
        }
    });
}

%group MWWatch
%hook YTWatchController
- (void)showFullScreen {
    %orig;
    MWPublishFullscreen(YES);
}
- (void)showSmallScreen {
    %orig;
    MWPublishFullscreen(NO);
}
%end
%end

// Some player versions toggle their own overlay without using the watch
// controller. Check the result of the action, ignoring feed previews and
// delayed results superseded by a newer watch event or button press.
static BOOL MWPlayerFullscreen(YTPlayerViewController *player, BOOL *value) {
    if (!player.viewIfLoaded.window || ![player respondsToSelector:@selector(activeVideoPlayerOverlay)]) return NO;
    if ([player respondsToSelector:@selector(isInlinePlaybackActive)] && [player isInlinePlaybackActive]) return NO;
    id<MWPlayerOverlay> overlay = [player activeVideoPlayerOverlay];
    if (![overlay respondsToSelector:@selector(isFullscreen)]) return NO;
    *value = [overlay isFullscreen];
    return YES;
}

%group MWPlayer
%hook YTPlayerViewController
- (void)didPressToggleFullscreen {
    BOOL before = NO;
    BOOL known = MWPlayerFullscreen(self, &before);
    NSUInteger event = ++MWPlayerCheckEvent;
    %orig;
    if (event != MWPlayerCheckEvent) return;
    __weak YTPlayerViewController *weakPlayer = self;
    __block BOOL publishedState = NO;
    void (^check)(void) = ^{
        BOOL after = NO;
        if (event == MWPlayerCheckEvent && !publishedState &&
            MWPlayerFullscreen(weakPlayer, &after) && (!known || before != after)) {
            publishedState = YES;
            MWPublishFullscreen(after);
        }
    };
    // A missing initial overlay may still report the old state on the next tick.
    if (known) {
        dispatch_async(dispatch_get_main_queue(), check);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), check);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        BOOL after = NO;
        if (event != MWPlayerCheckEvent || !MWPlayerFullscreen(weakPlayer, &after)) return;
        if (!publishedState && (!known || before != after)) {
            publishedState = YES;
            MWPublishFullscreen(after);
        }
        if (after) {
            UIWindowScene *scene = weakPlayer.viewIfLoaded.window.windowScene;
            MWPublishFullscreenOrientation(scene.interfaceOrientation);
        }
    });
}
%end
%end

static void MWInstallPlayerHooks(void) {
    static BOOL watchInstalled, playerInstalled;
    Class watch = NSClassFromString(@"YTWatchController");
    if (!watchInstalled && [watch instancesRespondToSelector:@selector(showFullScreen)] &&
        [watch instancesRespondToSelector:@selector(showSmallScreen)]) {
        %init(MWWatch);
        watchInstalled = YES;
    }
    Class player = NSClassFromString(@"YTPlayerViewController");
    if (!playerInstalled && [player instancesRespondToSelector:@selector(didPressToggleFullscreen)]) {
        %init(MWPlayer);
        playerInstalled = YES;
    }
}

%ctor {
    @autoreleasepool {
        if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:MW_YOUTUBE_BUNDLE]) return;
        MWInstallPlayerHooks();
        // The player framework may be loaded after the tweak constructor.
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
                MWInstallPlayerHooks();
            }];
    }
}
