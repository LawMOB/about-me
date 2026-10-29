#import "MWDock.h"
#import "MWWindowView.h"
#import "MWPassthroughWindow.h"
#import <QuartzCore/QuartzCore.h>

#define MW_DOCK_ITEM    44.0
#define MW_DOCK_PAD     10.0
#define MW_DOCK_GAP     10.0
#define MW_DOCK_RADIUS  24.0
#define MW_DOCK_MARGIN  10.0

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

#pragma mark - Dock item

@interface MWDockItem : UIButton
@property (nonatomic, weak) MWWindowView *targetWindow;
@end

@implementation MWDockItem
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.transform = highlighted ? CGAffineTransformMakeScale(0.9, 0.9) : CGAffineTransformIdentity;
}
@end

#pragma mark - Dock

@implementation MWDock {
    UIVisualEffectView *_blur;
    NSMutableArray<MWDockItem *> *_items;
}

+ (instancetype)sharedDock {
    static MWDock *dock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dock = [[self alloc] initWithFrame:CGRectZero]; });
    return dock;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    _items = [NSMutableArray array];
    self.hidden = YES;
    self.alpha = 0;
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                            UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin;

    self.layer.shadowColor = [UIColor blackColor].CGColor;
    self.layer.shadowOpacity = 0.30;
    self.layer.shadowRadius = 18;
    self.layer.shadowOffset = CGSizeMake(0, 6);

    _blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
    _blur.clipsToBounds = YES;
    _blur.layer.cornerRadius = MW_DOCK_RADIUS;
    _blur.layer.cornerCurve = kCACornerCurveContinuous;
    _blur.layer.borderWidth = 0.5;
    _blur.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
    [self addSubview:_blur];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _blur.frame = self.bounds;
    MWSetShadowPath(self.layer, [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:MW_DOCK_RADIUS]);
}

#pragma mark Geometry

- (void)mw_attachIfNeeded {
    UIView *host = [MWPassthroughWindow hostView];
    if (host && self.superview != host) [host addSubview:self];
}

- (CGRect)mw_targetFrameForCount:(NSUInteger)count {
    UIView *host = self.superview;
    CGSize hs = host.bounds.size;
    CGFloat w = MW_DOCK_PAD * 2 + count * MW_DOCK_ITEM + (count > 0 ? (count - 1) * MW_DOCK_GAP : 0);
    CGFloat h = MW_DOCK_ITEM + MW_DOCK_PAD * 2;
    CGFloat bottom = host.safeAreaInsets.bottom;
    // never wider than the host
    w = MIN(w, hs.width - 2 * MW_DOCK_MARGIN);
    return CGRectMake(round((hs.width - w) / 2.0), hs.height - bottom - h - MW_DOCK_MARGIN, w, h);
}

- (CGRect)mw_frameForItemAtIndex:(NSUInteger)index {
    return CGRectMake(MW_DOCK_PAD + index * (MW_DOCK_ITEM + MW_DOCK_GAP), MW_DOCK_PAD, MW_DOCK_ITEM, MW_DOCK_ITEM);
}

- (MWDockItem *)mw_itemForWindow:(MWWindowView *)window {
    for (MWDockItem *item in _items) {
        if (item.targetWindow == window) return item;
    }
    return nil;
}

- (CGPoint)centerForWindow:(MWWindowView *)window {
    MWDockItem *item = [self mw_itemForWindow:window];
    NSUInteger idx = item ? [_items indexOfObject:item] : _items.count;
    CGRect df = [self mw_targetFrameForCount:MAX(_items.count, (NSUInteger)1)];
    CGRect ir = [self mw_frameForItemAtIndex:idx];
    return CGPointMake(df.origin.x + CGRectGetMidX(ir), df.origin.y + CGRectGetMidY(ir));
}

#pragma mark Items

- (CGPoint)addWindow:(MWWindowView *)window {
    [self mw_attachIfNeeded];
    if (!self.superview) return window.center;
    if ([self mw_itemForWindow:window]) return [self centerForWindow:window];

    MWDockItem *item = [MWDockItem buttonWithType:UIButtonTypeCustom];
    item.targetWindow = window;
    item.frame = [self mw_frameForItemAtIndex:_items.count];
    item.clipsToBounds = YES;
    item.layer.cornerRadius = MW_DOCK_ITEM * 0.225;
    item.layer.cornerCurve = kCACornerCurveContinuous;
    item.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
    item.contentVerticalAlignment = UIControlContentVerticalAlignmentFill;
    item.imageView.contentMode = UIViewContentModeScaleAspectFit;
    [item setImage:MWIconForBundleID(window.bundleIdentifier) forState:UIControlStateNormal];
    item.accessibilityLabel = window.titleLabel.text;
    [item addTarget:self action:@selector(itemTapped:) forControlEvents:UIControlEventTouchUpInside];

    item.alpha = 0;
    item.transform = CGAffineTransformMakeScale(0.5, 0.5);
    [_items addObject:item];
    [self addSubview:item];

    [self mw_relayoutAnimated:YES];
    [self raise];
    return [self centerForWindow:window];
}

- (void)removeWindow:(MWWindowView *)window {
    MWDockItem *item = [self mw_itemForWindow:window];
    if (!item) return;
    [_items removeObject:item];
    [UIView animateWithDuration:0.2 animations:^{
        item.alpha = 0;
        item.transform = CGAffineTransformMakeScale(0.5, 0.5);
    } completion:^(BOOL finished) {
        [item removeFromSuperview];
    }];
    [self mw_relayoutAnimated:YES];
}

- (void)itemTapped:(MWDockItem *)item {
    MWWindowView *window = item.targetWindow;
    if (window) [window restoreAnimated:YES];
}

- (void)mw_relayoutAnimated:(BOOL)animated {
    if (!self.superview) return;
    NSUInteger count = _items.count;

    if (count == 0) {
        if (self.hidden) return;
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:(animated ? 0.25 : 0) animations:^{
            weakSelf.alpha = 0;
        } completion:^(BOOL finished) {
            MWDock *s = weakSelf;
            if (s && s->_items.count == 0) s.hidden = YES;
        }];
        return;
    }

    CGRect target = [self mw_targetFrameForCount:count];
    if (self.hidden) {
        self.hidden = NO;
        self.alpha = 0;
        self.frame = target;
        [self layoutIfNeeded];
        [_items enumerateObjectsUsingBlock:^(MWDockItem *it, NSUInteger i, BOOL *stop) {
            if (it.alpha > 0) it.frame = [self mw_frameForItemAtIndex:i];
        }];
    }

    __weak typeof(self) weakSelf = self;
    void (^apply)(void) = ^{
        MWDock *s = weakSelf;
        if (!s) return;
        s.alpha = 1;
        s.frame = target;
        [s layoutIfNeeded];
        [s->_items enumerateObjectsUsingBlock:^(MWDockItem *it, NSUInteger i, BOOL *stop) {
            it.transform = CGAffineTransformIdentity;
            it.alpha = 1;
            it.frame = [s mw_frameForItemAtIndex:i];
        }];
    };

    if (animated) {
        [UIView animateWithDuration:0.4 delay:0
             usingSpringWithDamping:0.8 initialSpringVelocity:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)raise {
    UIView *host = self.superview;
    if (host && host.subviews.lastObject != self) [host bringSubviewToFront:self];
}

- (void)hostBoundsDidChange {
    if (self.hidden || !self.superview) return;
    [self mw_relayoutAnimated:NO];
}

@end
