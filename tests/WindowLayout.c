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

    // A landscape request should swap axes exactly once, including on iPad.
    CGSize phone = CGSizeMake(414, 896);
    assert(CGSizeEqualToSize(MWVisualSize(phone, false), phone));
    assert(CGSizeEqualToSize(MWVisualSize(phone, true), CGSizeMake(896, 414)));
    assert(CGSizeEqualToSize(MWVisualSize(CGSizeMake(768, 1024), true), CGSizeMake(1024, 768)));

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
