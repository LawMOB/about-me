#pragma once
#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdbool.h>

#define MW_TITLEBAR_H       32.0
#define MW_MIN_WINDOW_W    120.0
// Keep the title controls usable without imposing a 128pt content height on video.
#define MW_MIN_WINDOW_H    (MW_TITLEBAR_H + 72.0)

// Lock Screen and Notification Center share the same cover sheet. Face ID can
// unlock before the user dismisses it; keep that particular sheet private.
typedef enum {
    MWInteractive, MWBehindPanel, MWLocked
} MWPresentation;

static inline MWPresentation MWPresentationForSurfaces(MWPresentation previous, bool locked,
                                                       bool coverSheet, bool controlCenter) {
    if (locked || (previous == MWLocked && coverSheet)) return MWLocked;
    return coverSheet || controlCenter ? MWBehindPanel : MWInteractive;
}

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

// Signed deltas point outwards. Blend by distance so a purely horizontal or
// vertical corner drag has the same response as dragging that edge alone.
static inline CGFloat MWCornerWidthDelta(CGFloat dx, CGFloat dy, CGFloat aspect) {
    CGFloat distance = fabs(dx) + fabs(dy);
    if (distance == 0) return 0;
    return (dx * fabs(dx) + aspect * dy * fabs(dy)) / distance;
}

// Fit or fill a scene with one uniform scale; fill crops overflow at the pinned top edge.
static inline CGFloat MWContentScale(CGSize content, CGSize viewport, bool fill) {
    if (content.width <= 0 || content.height <= 0 || viewport.width <= 0 || viewport.height <= 0) return 0;
    CGFloat x = viewport.width / content.width, y = viewport.height / content.height;
    return fill ? fmax(x, y) : fmin(x, y);
}

static inline CGPoint MWContentCenter(CGSize content, CGSize viewport, CGFloat scale, bool pinTop) {
    return CGPointMake(viewport.width / 2, pinTop ? content.height * scale / 2 : viewport.height / 2);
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
