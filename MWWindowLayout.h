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

// Converting between fixed and interface axes is the same swap in either direction.
static inline CGSize MWVisualSize(CGSize fixed, bool landscape) {
    return landscape ? CGSizeMake(fixed.height, fixed.width) : fixed;
}

// The sidebar offset is relative to the usable range of handle centers.
// This keeps both the line and its larger touch target clear of system UI.
static inline CGRect MWSidebarTrack(CGRect safe, CGFloat zoneHeight) {
    CGFloat height = fmax(0, safe.size.height);
    CGFloat inset = fmin(height / 2, zoneHeight / 2 + 20.0);
    return CGRectMake(safe.origin.x, safe.origin.y + inset, safe.size.width, height - 2 * inset);
}

static inline CGFloat MWSidebarOffset(CGRect track, CGFloat centerY, CGFloat previous) {
    if (track.size.height <= 0) return previous;
    return fmax(0, fmin(1, (centerY - track.origin.y) / track.size.height));
}

// Keep the complete bottom safe area free, even with a title bar above the app.
static inline CGRect MWMaximizedFrame(CGRect host, CGFloat top, CGFloat bottom) {
    return CGRectMake(host.origin.x, host.origin.y + top, host.size.width,
                      fmax(0, host.size.height - top - bottom));
}

static inline CGSize MWAppViewport(CGSize window) {
    return CGSizeMake(window.width, fmax(0, window.height - MW_TITLEBAR_H));
}

// The player starts its own turn when entering fullscreen from portrait.
// A window already rotated with the blue button needs no second turn.
static inline bool MWPlayerLandscapeRight(bool manualRight, bool alreadyLandscape,
                                         bool allowsLeft, bool allowsRight) {
    if (alreadyLandscape) return manualRight;
    if (allowsLeft != allowsRight) return allowsRight;
    return !manualRight;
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

// Never shorten a phone scene: apps can anchor their tab bar to the native
// display bottom even when a smaller scene frame is accepted. Map the complete
// scene onto the maximized viewport; floating windows keep a uniform scale.
static inline CGSize MWContentScale(CGSize content, CGSize viewport, bool maximized) {
    if (content.width <= 0 || content.height <= 0 || viewport.width <= 0 || viewport.height <= 0)
        return CGSizeMake(0, 0);
    CGFloat x = viewport.width / content.width, y = viewport.height / content.height;
    if (maximized) return CGSizeMake(x, y);
    CGFloat fit = fmin(x, y);
    return CGSizeMake(fit, fit);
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
