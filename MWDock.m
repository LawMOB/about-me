#import "MWDock.h"
#import "MWWindowView.h"
#import "MWPassthroughWindow.h"
#import <QuartzCore/QuartzCore.h>


#pragma mark - Helpers

UIImage *MWIconForBundleID(NSString *bundleID) {
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });

    NSString *key = bundleID ?: @"";
    UIImage *cached = cache[key];
    if (cached) return cached;

    UIImage *img = nil;
    if (bundleID.length && [UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]) {
        @try {
            img = [UIImage _applicationIconImageForBundleIdentifier:bundleID
                                                             format:2
                                                              scale:[UIScreen mainScreen].scale];
        } @catch (NSException *e) {}
    }
    if (img) {
        cache[key] = img;
        return img;
    }

    // Placeholder (not cached, so a real icon is picked up on the next call)
    CGFloat size = 60;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(size, size), NO, [UIScreen mainScreen].scale);
    UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size, size) cornerRadius:size * 0.225];
    [[UIColor colorWithWhite:0.55 alpha:1.0] setFill];
    [bg fill];
    NSString *letter = bundleID.length ? [[bundleID.pathExtension.length ? bundleID.pathExtension : bundleID substringToIndex:1] uppercaseString] : @"?";
    NSDictionary *attrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:30 weight:UIFontWeightSemibold],
                             NSForegroundColorAttributeName: [UIColor whiteColor] };
    CGSize ts = [letter sizeWithAttributes:attrs];
    [letter drawAtPoint:CGPointMake((size - ts.width) / 2, (size - ts.height) / 2) withAttributes:attrs];
    UIImage *placeholder = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return placeholder;
}

void MWSetShadowPath(CALayer *layer, UIBezierPath *path) {
    if (!layer || !path) return;
    CGPathRef newPath = path.CGPath;
    CGPathRef oldPath = layer.shadowPath;
    if (oldPath && CGPathEqualToPath(oldPath, newPath)) return;

    CAAnimation *ref = [layer animationForKey:@"bounds.size"]
                    ?: [layer animationForKey:@"bounds"]
                    ?: [layer animationForKey:@"position"];
    if (ref && oldPath) {
        CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"shadowPath"];
        anim.fromValue = (__bridge id)oldPath;
        anim.toValue = (__bridge id)newPath;
        anim.duration = ref.duration > 0 ? ref.duration : 0.3;
        anim.timingFunction = ref.timingFunction ?: [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [layer addAnimation:anim forKey:@"mw.shadowPath"];
    }
    layer.shadowPath = newPath;
}
