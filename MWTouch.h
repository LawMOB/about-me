#pragma once
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

// The compositor may pass fully transparent areas to the app underneath.
// Keep the sidebar and resize margins touchable even outside visible pixels.
static inline void MWMakeTouchable(UIView *view) {
    view.backgroundColor = UIColor.clearColor;
    if ([view.layer respondsToSelector:NSSelectorFromString(@"setHitTestsAsOpaque:")]) {
        @try {
            [view.layer setValue:@YES forKey:@"hitTestsAsOpaque"];
            return;
        } @catch (NSException *exception) {}
    }
    view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.004];
}
