#pragma once
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdbool.h>

#define MW_TITLEBAR_H      32.0
#define MW_MIN_WINDOW_W   260.0
#define MW_MIN_WINDOW_H   200.0

// Keep the same center when swapping the content axes. The title bar always
// stays on top and must not count toward the video's aspect ratio.
static inline CGRect MWOrientedFrame(CGRect frame, bool landscape) {
    CGFloat w = frame.size.width, h = frame.size.height - MW_TITLEBAR_H;
    if ((landscape && w > h) || (!landscape && h > w)) return frame;
    CGFloat width = landscape ? fmax(h, w * 1.35) : h;
    CGFloat height = (landscape ? w : fmax(w, h * 1.35)) + MW_TITLEBAR_H;
    return CGRectMake(CGRectGetMidX(frame) - width / 2, CGRectGetMidY(frame) - height / 2, width, height);
}

static inline CGRect MWFitFrame(CGRect frame, CGRect safe) {
    if (CGRectIsEmpty(safe) || CGRectIsEmpty(frame)) return frame;
    CGFloat contentH = fmax(1, frame.size.height - MW_TITLEBAR_H);
    CGFloat scale = fmin(1, fmin(safe.size.width / frame.size.width,
                                 (safe.size.height - MW_TITLEBAR_H) / contentH));
    CGFloat w = fmin(safe.size.width, fmax(MW_MIN_WINDOW_W, round(frame.size.width * scale)));
    CGFloat h = fmin(safe.size.height, fmax(MW_MIN_WINDOW_H, round(contentH * scale) + MW_TITLEBAR_H));
    CGFloat x = fmax(CGRectGetMinX(safe), fmin(CGRectGetMaxX(safe) - w, round(CGRectGetMidX(frame) - w / 2)));
    CGFloat y = fmax(CGRectGetMinY(safe), fmin(CGRectGetMaxY(safe) - h, round(CGRectGetMidY(frame) - h / 2)));
    return CGRectMake(x, y, w, h);
}
