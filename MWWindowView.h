#import "MWHeaders.h"

@interface MWWindowView : UIView

@property (nonatomic, strong) UIView *mainView;
@property (nonatomic, strong) NSString *bundleIdentifier;
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UIView *titleBar;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) UIButton *minButton;
@property (nonatomic, strong) UIButton *maxButton;
@property (nonatomic) BOOL isOpen;
@property (nonatomic, readonly) BOOL isMinimized;
@property (nonatomic, readonly) BOOL isFullscreen;
@property (nonatomic, strong) FBScene *scene;
@property (nonatomic, strong) id foregroundAssertion;
@property (nonatomic, strong) id processAssertion;

- (instancetype)initWithContentView:(UIView *)contentView identifier:(NSString *)identifier scene:(FBScene *)scene;

- (void)setDisplayTitle:(NSString *)title;

- (void)updateContentViewFrame:(CGRect)frame;
+ (void)mw_applyStateToSettings:(id)settings forScene:(id)scene;   // used by the FBScene hook (any thread)
- (void)updateLayers;
- (NSUInteger)contentViewOrientation;
- (CGRect)contentViewFrame;

- (void)mw_presentAnimated;
- (void)mw_bringToFront;
- (void)mw_hostBoundsDidChange;
- (void)minimizeAnimated:(BOOL)animated;
- (void)restoreAnimated:(BOOL)animated;
- (void)toggleFullscreenAnimated:(BOOL)animated;

@end
