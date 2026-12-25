#include <assert.h>
#include "../MWWindowLayout.h"

int main(void) {
    // Notification Center and Control Center can overlap. Cancelling either
    // pull restores interaction only when both panels are gone.
    MWPresentation mode = MWPresentationForSurfaces(MWInteractive, false, false, true);
    assert(mode == MWBehindPanel);
    mode = MWPresentationForSurfaces(mode, false, true, true);
    assert(mode == MWBehindPanel);
    mode = MWPresentationForSurfaces(mode, false, true, false);
    assert(mode == MWBehindPanel);
    assert(MWPresentationForSurfaces(mode, false, false, false) == MWInteractive);

    // Lock during a pull, then authenticate without swiping away the lock screen.
    mode = MWPresentationForSurfaces(mode, true, true, true);
    assert(mode == MWLocked);
    mode = MWPresentationForSurfaces(mode, false, true, false);
    assert(mode == MWLocked);
    mode = MWPresentationForSurfaces(mode, false, false, true);
    assert(mode == MWBehindPanel);
    mode = MWPresentationForSurfaces(mode, false, false, false);
    assert(mode == MWInteractive);
    assert(MWPresentationForSurfaces(mode, true, false, false) == MWLocked);
    assert(MWPresentationForSurfaces(mode, false, true, false) == MWBehindPanel);

    // Dragging outside the usable area snaps to the highest/lowest setting.
    // A saved fraction stays relative to the usable track after rotation.
    CGRect track = MWSidebarTrack(CGRectMake(0, 44, 414, 818), 108);
    assert(CGRectGetMinY(track) == 118 && CGRectGetMaxY(track) == 788);
    assert(MWSidebarOffset(track, -100, 0.45) == 0);
    assert(MWSidebarOffset(track, 950, 0.45) == 1);
    CGFloat savedOffset = MWSidebarOffset(track, 285.5, 0.45);
    assert(savedOffset == 0.25);
    CGRect wideTrack = MWSidebarTrack(CGRectMake(44, 0, 808, 393), 108);
    assert(CGRectGetMinX(wideTrack) == 44 && CGRectGetMaxX(wideTrack) == 852);
    assert(CGRectGetMinY(wideTrack) + savedOffset * wideTrack.size.height == 135.25);
    assert(MWSidebarOffset(wideTrack, 135.25, 0.45) == savedOffset);
    CGRect shortTrack = MWSidebarTrack(CGRectMake(0, 0, 414, 85), 108);
    assert(MWSidebarOffset(shortTrack, 120, 0.45) == 0.45);

    // Rotate only the content, keeping the title bar on top and the center fixed.
    CGRect portrait = CGRectMake(47, 56, 320, 568 + MW_TITLEBAR_H);
    CGRect landscape = MWOrientedFrame(portrait, true);
    assert(landscape.size.width == 568);
    assert(landscape.size.height == 320 + MW_TITLEBAR_H);
    assert(CGRectGetMidX(landscape) == CGRectGetMidX(portrait));
    assert(CGRectGetMidY(landscape) == CGRectGetMidY(portrait));
    assert(CGRectEqualToRect(MWOrientedFrame(landscape, true), landscape));
    assert(CGRectEqualToRect(MWOrientedFrame(landscape, false), portrait));

    // A landscape request should swap axes exactly once, including on iPad.
    CGSize phone = CGSizeMake(414, 896);
    assert(CGSizeEqualToSize(MWVisualSize(phone, false), phone));
    assert(CGSizeEqualToSize(MWVisualSize(phone, true), CGSizeMake(896, 414)));
    assert(CGSizeEqualToSize(MWVisualSize(CGSizeMake(768, 1024), true), CGSizeMake(1024, 768)));

    // A straight swipe on a corner should shrink just as far as on an edge.
    assert(MWCornerWidthDelta(0, 0, 2) == 0);
    assert(MWCornerWidthDelta(-40, 0, 2) == -40);
    assert(MWCornerWidthDelta(0, -20, 2) == -40);
    assert(MWCornerWidthDelta(-40, -20, 2) == -40);
    assert(MWCornerWidthDelta(20, 40, 0.5) == 20);

    // Measure full-height content, including a tab bar pinned to the native
    // screen bottom. The app starts below the title and ends above the indicator.
    CGRect maximized = MWMaximizedFrame(CGRectMake(0, 0, 414, 896), 44, 34);
    assert(CGRectEqualToRect(maximized, CGRectMake(0, 44, 414, 818)));
    CGSize area = MWAppViewport(maximized.size);
    assert(CGSizeEqualToSize(area, CGSizeMake(414, 786)));
    CGSize scale = MWContentScale(phone, area, true);
    CGFloat top = CGRectGetMinY(maximized) + MW_TITLEBAR_H;
    assert(scale.width == 1 && top == 76);
    assert(fabs(top + phone.height * scale.height - 862) < 0.001);
    CGFloat tabCenter = top + (phone.height - 34 - 24.5) * scale.height;
    assert(tabCenter > top && tabCenter < 862);
    assert(fabs((tabCenter - top) / scale.height - 837.5) < 0.001);

    CGRect wide = MWMaximizedFrame(CGRectMake(0, 0, 896, 414), 0, 21);
    assert(CGRectGetMaxY(wide) == 393);
    CGSize wideArea = MWAppViewport(wide.size);
    assert(CGSizeEqualToSize(wideArea, CGSizeMake(896, 361)));
    CGSize wideScale = MWContentScale(MWVisualSize(phone, true), wideArea, true);
    assert(wideScale.width == 1);
    assert(fabs(MW_TITLEBAR_H + phone.width * wideScale.height - 393) < 0.001);
    assert(CGRectGetMaxY(MWMaximizedFrame(CGRectMake(0, 0, 375, 667), 20, 0)) == 667);
    CGSize fit = MWContentScale(phone, area, false);
    assert(fit.width == fit.height && fit.height < 1);

    // YouTube's player-triggered rotation from portrait needs the opposite
    // landscape side. Preserve a manual landscape and honor one-sided players.
    assert(MWPlayerLandscapeRight(false, false, true, true));
    assert(!MWPlayerLandscapeRight(true, false, true, true));
    assert(!MWPlayerLandscapeRight(false, true, true, true));
    assert(MWPlayerLandscapeRight(true, true, true, true));
    assert(!MWPlayerLandscapeRight(false, false, true, false));
    assert(MWPlayerLandscapeRight(true, false, false, true));

    // A 16:9 video in portrait should fit the screen, within half a point of rounding.
    CGRect screen = CGRectMake(0, 44, 414, 818);
    CGRect video = MWFitFrame(CGRectMake(0, -50, 640, 360 + MW_TITLEBAR_H), screen);
    assert(CGRectContainsRect(screen, video));
    assert(video.size.width == screen.size.width);
    assert(fabs(video.size.height - MW_TITLEBAR_H - video.size.width * 9 / 16) <= 0.5);

    // After device rotation, keep a window saved near the bottom clear of the notch.
    CGRect rotated = CGRectMake(44, 0, 808, 393);
    CGRect saved = CGRectMake(0, 750, 320, 640);
    CGRect fitted = MWFitFrame(saved, rotated);
    assert(CGRectContainsRect(rotated, fitted));
    assert(fitted.size.width >= MW_MIN_WINDOW_W);
    assert(CGRectEqualToRect(MWFitFrame(fitted, rotated), fitted));

    // A compact landscape window can shrink below the previous 277pt limit
    // on a 414x896 screen, but must fit its title controls again in portrait.
    CGRect compact = MWFitFrame(CGRectMake(44, 0, 112, 51.75 + MW_TITLEBAR_H), rotated);
    assert(compact.size.width >= MW_MIN_WINDOW_W && compact.size.width <= 180);
    assert(compact.size.height >= MW_MIN_WINDOW_H);
    assert(CGRectContainsRect(rotated, compact));
    assert(CGRectEqualToRect(compact, MWFitFrame(compact, rotated)));
    CGRect upright = MWFitFrame(MWOrientedFrame(compact, false), screen);
    assert(upright.size.width >= MW_MIN_WINDOW_W);
    assert(CGRectContainsRect(screen, upright));

    CGRect tiny = CGRectMake(10, 20, 190, 150);
    CGRect small = MWFitFrame(portrait, tiny);
    assert(CGRectContainsRect(tiny, small));
    assert(fabs((small.size.height - MW_TITLEBAR_H) * 320 / 568 - small.size.width) <= 0.5);

    // Repeated fullscreen notifications must not toggle back or shrink the saved window.
    CGRect original = CGRectMake(25, 63, 364, 788 + MW_TITLEBAR_H);
    CGRect movie = MWOrientedFrame(original, true);
    assert(CGRectEqualToRect(movie, MWOrientedFrame(movie, true)));
    assert(CGRectContainsRect(screen, MWFitFrame(movie, screen)));
    assert(CGRectContainsRect(rotated, MWFitFrame(movie, rotated)));
    assert(CGRectEqualToRect(original, MWOrientedFrame(movie, false)));
    return 0;
}
