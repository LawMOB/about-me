#pragma once
#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdbool.h>

#define MW_TITLEBAR_H       32.0
#define MW_MIN_WINDOW_W    120.0
#define MW_MIN_WINDOW_H    160.0

// The scene stays at the display's native point size. Only its host's axes swap.
static inline CGSize MWVisualSize(CGSize fixed, bool landscape) {
    return landscape ? CGSizeMake(fixed.height, fixed.width) : fixed;
}

// Swap the app area around its center, keeping the title bar horizontal.
static inline CGRect MWOrientedFrame(CGRect frame, bool landscape) {
    CGFloat w = frame.size.width, h = frame.size.height - MW_TITLEBAR_H;
    if ((w > h) == landscape || h <= 0) return frame;
    return CGRectMake(CGRectGetMidX(frame) - h / 2, CGRectGetMidY(frame) - (w + MW_TITLEBAR_H) / 2,
                      h, w + MW_TITLEBAR_H);
}

// Fit with one scale factor for both axes, even when a safe area is too small
// to satisfy the usual minimum size. The unconstrained frame is kept separately.
static inline CGRect MWFitFrame(CGRect frame, CGRect safe) {
    CGFloat h = frame.size.height - MW_TITLEBAR_H;
    if (CGRectIsEmpty(safe) || safe.size.height <= MW_TITLEBAR_H || CGRectIsEmpty(frame) || h <= 0) return frame;
    CGFloat minScale = fmax(MW_MIN_WINDOW_W / frame.size.width, (MW_MIN_WINDOW_H - MW_TITLEBAR_H) / h);
    CGFloat maxScale = fmin(safe.size.width / frame.size.width, (safe.size.height - MW_TITLEBAR_H) / h);
    CGFloat scale = fmin(maxScale, fmax(minScale, 1));
    CGFloat width = fmin(safe.size.width, round(frame.size.width * scale));
    CGFloat height = fmin(safe.size.height, MW_TITLEBAR_H + round(h * scale));
    CGFloat x = fmax(CGRectGetMinX(safe), fmin(CGRectGetMaxX(safe) - width, round(CGRectGetMidX(frame) - width / 2)));
    CGFloat y = fmax(CGRectGetMinY(safe), fmin(CGRectGetMaxY(safe) - height, round(CGRectGetMidY(frame) - height / 2)));
    return CGRectMake(x, y, width, height);
}
