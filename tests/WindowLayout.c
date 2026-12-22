#include <assert.h>
#include "../MWWindowLayout.h"

int main(void) {
    // Rotate only the content, keeping the title bar on top and the center fixed.
    CGRect portrait = CGRectMake(47, 56, 320, 568 + MW_TITLEBAR_H);
    CGRect landscape = MWOrientedFrame(portrait, true);
    assert(landscape.size.width == 568);
    assert(landscape.size.height == 320 + MW_TITLEBAR_H);
    assert(CGRectGetMidX(landscape) == CGRectGetMidX(portrait));
    assert(CGRectGetMidY(landscape) == CGRectGetMidY(portrait));
    assert(CGRectEqualToRect(MWOrientedFrame(landscape, true), landscape));
    assert(CGRectEqualToRect(MWOrientedFrame(landscape, false), portrait));

    // Square content still has to switch orientation when the button is tapped.
    CGRect square = CGRectMake(0, 0, 300, 300 + MW_TITLEBAR_H);
    CGRect wide = MWOrientedFrame(square, true);
    assert(wide.size.width > wide.size.height - MW_TITLEBAR_H);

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

    CGRect tiny = CGRectMake(10, 20, 190, 150);
    assert(CGRectEqualToRect(MWFitFrame(portrait, tiny), tiny));
    return 0;
}
