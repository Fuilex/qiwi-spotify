#import "SGDrawerMotion.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <math.h>

static CGFloat bounded(CGFloat x) {
    return MAX(0, MIN(1, x));
}

static CGFloat pullFraction(CGFloat distance, CGFloat width) {
    return bounded(distance / MAX(1, 0.74 * width));
}

static BOOL finishPull(CGFloat fraction, CGFloat velocity, CGFloat width) {
    // A turn back toward the drawer should cancel even a deep pull.
    CGFloat speed = velocity / MAX(1, width);
    if (speed < -0.75) return NO;
    return fraction >= 0.055 && fraction + MAX(-0.15, MIN(0.42, speed * 0.16)) >= 0.43;
}

static id gray(CGFloat level, CGFloat alpha) {
    return (__bridge id)[UIColor colorWithWhite:level / 255.0 alpha:alpha].CGColor;
}

// Fixed to the drawer, never to the list's scroll offset.
@interface SGDrawerSurface : UIView
@end

@implementation SGDrawerSurface {
    CAGradientLayer *_shade, *_glow;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.clipsToBounds = YES;
    self.backgroundColor = UIColor.blackColor;
    _shade = [CAGradientLayer layer];
    _shade.colors = @[gray(24,1), gray(19,1), gray(17,1), gray(13,1), gray(9,1), gray(3,1), gray(0,1)];
    _shade.locations = @[@0, @0.24, @0.395, @0.55, @0.71, @0.87, @1];
    _shade.startPoint = CGPointMake(0, 0.5);
    _shade.endPoint = CGPointMake(1, 0.5);
    [self.layer addSublayer:_shade];
    _glow = [CAGradientLayer layer];
    _glow.type = kCAGradientLayerRadial;
    _glow.startPoint = CGPointMake(0.5, 0.5);
    _glow.endPoint = CGPointMake(1, 1);
    _glow.colors = @[gray(255,0.055), gray(255,0.032), gray(255,0)];
    [self.layer addSublayer:_glow];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    CGFloat screen = self.window ? self.window.bounds.size.width : w;
    BOOL rtl = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _shade.frame = CGRectMake(rtl ? w - screen * 0.575 : 0, 0, screen * 0.575, h);
    _shade.startPoint = CGPointMake(rtl ? 1 : 0, 0.5);
    _shade.endPoint = CGPointMake(rtl ? 0 : 1, 0.5);
    _glow.frame = CGRectMake((rtl ? -0.24 : -0.04) * w, h * 0.725, 1.28 * w, 0.32 * h);
    [CATransaction commit];
}
@end

// Neutral full-width fills obscure the shared gradient. Leave artwork, compact
// badges, rounded account cards and selection feedback alone.
static void clearDrawerFill(UIView *view, CGFloat minWidth) {
    if (view.bounds.size.width < minWidth || view.layer.cornerRadius > 2 ||
        [view isKindOfClass:UIImageView.class] || [view isKindOfClass:UIControl.class]) return;
    CGFloat r,g,b,a;
    if ([view.backgroundColor getRed:&r green:&g blue:&b alpha:&a] && a > 0.45 &&
        MAX(r,MAX(g,b)) < 0.22 && MAX(r,MAX(g,b)) - MIN(r,MIN(g,b)) < 0.025) {
        view.backgroundColor = UIColor.clearColor;
        view.opaque = NO;
    }
}

static void styleDrawerList(UICollectionView *list, UIView *root) {
    CGFloat width = list.bounds.size.width * 0.72;
    if (width <= 0 || ![list isDescendantOfView:root]) return;
    [UIView performWithoutAnimation:^{
        for (UIView *node = list; node && node != root; node = node.superview)
            clearDrawerFill(node, width);
        if (![list.backgroundView isKindOfClass:SGDrawerSurface.class]) clearDrawerFill(list.backgroundView, width);
        for (UICollectionViewCell *cell in list.visibleCells) {
            if (cell.highlighted || cell.selected || cell.bounds.size.width < width) continue;
            clearDrawerFill(cell, width);
            clearDrawerFill(cell.backgroundView, width);
            clearDrawerFill(cell.contentView, width);
            for (UIView *child in cell.contentView.subviews) clearDrawerFill(child, width);
        }
    }];
}

// Short-lived, non-interactive transition only. The real list stays in place
// for scrolling, links, VoiceOver and Spotify's own presentation controller.
@interface SGDrawerStage : UIView
- (instancetype)initWithWindow:(UIWindow *)window source:(UIView *)source front:(UIView *)front;
- (void)open;
- (void)close;
@end

@implementation SGDrawerStage {
    UIView *_source, *_front;
    UIVisualEffectView *_blur;
    CGFloat _travel;
}

- (instancetype)initWithWindow:(UIWindow *)window source:(UIView *)source front:(UIView *)front {
    if (!(self = [super initWithFrame:window.bounds])) return nil;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.clipsToBounds = YES;
    _source = source;
    _source.transform = CGAffineTransformIdentity;
    _source.alpha = 1;
    _source.frame = self.bounds;
    [self addSubview:_source];
    _blur = [[UIVisualEffectView alloc] initWithEffect:nil];
    _blur.frame = self.bounds;
    [self addSubview:_blur];
    if (front) {
        _front = front;
        front.frame = self.bounds;
        [self addSubview:front];
        _travel = MIN(96, self.bounds.size.width * 0.235);
        if (window.effectiveUserInterfaceLayoutDirection != UIUserInterfaceLayoutDirectionRightToLeft)
            _travel = -_travel;
        [self deepen];
    }
    [window addSubview:self];
    return self;
}

- (void)deepen {
    _source.transform = CGAffineTransformMakeScale(1.025, 1.025);
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        _blur.backgroundColor = [UIColor colorWithWhite:0 alpha:0.68];
    } else {
        _blur.effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark];
        _blur.backgroundColor = [UIColor colorWithWhite:0 alpha:0.26];
    }
}

- (void)clearEffect {
    _blur.effect = nil;
    _blur.backgroundColor = UIColor.clearColor;
}

- (void)open {
    UIViewAnimationOptions options = UIViewAnimationOptionOverrideInheritedDuration |
        UIViewAnimationOptionOverrideInheritedCurve | UIViewAnimationOptionAllowUserInteraction;
    [UIView animateWithDuration:0.115 delay:0 options:options | UIViewAnimationOptionCurveEaseOut animations:^{
        [self deepen];
    } completion:^(BOOL done) {
        if (!done || !self.superview) {
            [self removeFromSuperview];
            return;
        }
        [UIView animateWithDuration:0.21 delay:0 options:options | UIViewAnimationOptionCurveEaseOut animations:^{
            [self clearEffect];
        } completion:^(BOOL finished) {
            [self removeFromSuperview];
        }];
    }];
    [UIView animateWithDuration:0.195 delay:0.054 options:options | UIViewAnimationOptionCurveEaseInOut animations:^{
        self->_source.alpha = 0;
    } completion:nil];
}

- (void)close {
    _front.transform = CGAffineTransformMakeTranslation(_travel, 0);
    _front.alpha = 0;
    _source.transform = CGAffineTransformIdentity;
    [self clearEffect];
}
@end

// Attach to one drawer instance. A transition that belongs to Spotify always
// takes priority over our fallback pan.
static NSString *const SGDrawerEntranceKey = @"qiwi.drawer.entrance";
static char kDrawerMotionKey;
static char kDrawerSurfaceKey;

static UIViewController *drawerOwner(UIView *root) {
    for (UIResponder *node = root; node; node = node.nextResponder)
        if ([node isKindOfClass:UIViewController.class]) return (UIViewController *)node;
    return nil;
}

static UIViewController *drawerModal(UIView *root) {
    UIViewController *owner = drawerOwner(root);
    UIViewController *modal = owner.presentingViewController.presentedViewController;
    if (!modal || [modal isKindOfClass:UITabBarController.class] || modal.presentedViewController || !modal.viewIfLoaded ||
        ![root isDescendantOfView:modal.viewIfLoaded]) return nil;
    // Do not dismiss an enclosing app shell for an embedded drawer.
    for (UIViewController *node = owner; node != modal; node = node.parentViewController) {
        if (!node || [node isKindOfClass:UITabBarController.class]) return nil;
        if ([node.parentViewController isKindOfClass:UINavigationController.class] &&
            ((UINavigationController *)node.parentViewController).viewControllers.firstObject != node) return nil;
    }
    return modal;
}

@interface SGDrawerMotion : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *root;
@property (nonatomic, weak) UICollectionView *list;
@property (nonatomic) BOOL hiding;
@end

@implementation SGDrawerMotion {
    UIPanGestureRecognizer *_pull;
    UIView *_outgoing;
    UIVisualEffectView *_edge;
    SGDrawerStage *_stage;
    UIViewPropertyAnimator *_animator;
    BOOL _committing;
}

- (BOOL)canAnimate {
    return _root.window && !UIAccessibilityIsReduceMotionEnabled() &&
        _root.traitCollection.horizontalSizeClass != UIUserInterfaceSizeClassRegular;
}

- (void)resetStage {
    if (_animator.state == UIViewAnimatingStateActive) [_animator stopAnimation:YES];
    _animator = nil;
    [_stage removeFromSuperview];
    _stage = nil;
    _committing = NO;
}

- (void)discardSnapshot {
    [self resetStage];
    _outgoing = nil;
    [_root.layer removeAnimationForKey:SGDrawerEntranceKey];
}

- (void)onInactive:(NSNotification *)note {
    [self discardSnapshot];
}

- (void)dealloc {
    [_edge removeFromSuperview];
    [_stage removeFromSuperview];
}

- (void)detach {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self discardSnapshot];
    [_edge removeFromSuperview];
    [_pull.view removeGestureRecognizer:_pull];
}

- (void)begin {
    UIView *root = _root;
    UIWindow *window = root.window;
    _pull = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan:)];
    _pull.maximumNumberOfTouches = 1;
    _pull.delegate = self;
    [root addGestureRecognizer:_pull];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(onInactive:)
        name:UIApplicationWillResignActiveNotification object:nil];
    if (![self canAnimate]) return;
    for (UIView *node = root; node; node = node.superview) {
        for (UIGestureRecognizer *gesture in node.gestureRecognizers) {
            if ([gesture isKindOfClass:UIPanGestureRecognizer.class] &&
                (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged)) return;
        }
    }
    _outgoing = [window snapshotViewAfterScreenUpdates:NO];
    if (_outgoing) {
        _stage = [[SGDrawerStage alloc] initWithWindow:window source:_outgoing front:nil];
        [_stage open];
    }
    CGFloat dx = MIN(90, CGRectGetWidth(root.bounds) * 0.22);
    if (root.effectiveUserInterfaceLayoutDirection != UIUserInterfaceLayoutDirectionRightToLeft) dx = -dx;
    CAKeyframeAnimation *travel = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    travel.values = @[@(dx), @(dx * 0.89), @(dx * 0.43), @(dx * 0.11), @(dx * 0.018), @0];
    travel.keyTimes = @[@0, @0.17, @0.39, @0.61, @0.82, @1];
    travel.calculationMode = kCAAnimationCubic;
    travel.additive = YES;
    travel.duration = 0.42;
    [root.layer addAnimation:travel forKey:SGDrawerEntranceKey];
}

// The exposed strip remains Spotify's original tap-to-dismiss target.
- (void)layoutEdge {
    UIView *root = _root;
    UIWindow *window = root.window;
    if (!window || _hiding) return;
    CGFloat width = window.bounds.size.width;
    UIView *host = root.superview;
    while (host && host != window && host.bounds.size.width < width - 1) host = host.superview;
    if (!host || host == window || root.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassRegular) {
        [_edge removeFromSuperview];
        return;
    }
    UIView *panelView = _list ?: root;
    CGFloat panel = panelView.bounds.size.width;
    CGFloat gap = width - panel;
    if (gap < 1 || gap > width * 0.28) {
        [_edge removeFromSuperview];
        return;
    }
    if (!_edge) {
        UIVisualEffect *effect = UIAccessibilityIsReduceTransparencyEnabled() ? nil :
            [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark];
        _edge = [[UIVisualEffectView alloc] initWithEffect:effect];
        _edge.userInteractionEnabled = NO;
        _edge.accessibilityElementsHidden = YES;
        _edge.contentView.backgroundColor = [UIColor colorWithWhite:0 alpha:(effect ? 0.88 : 1)];
    }
    if (_edge.superview != host) [host addSubview:_edge];
    BOOL rtl = root.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGRect frame = CGRectMake(rtl ? 0 : width - gap, 0, gap, host.bounds.size.height);
    if (!CGRectEqualToRect(_edge.frame, frame)) _edge.frame = frame;
}

- (SGDrawerStage *)closingStage {
    UIWindow *window = _root.window;
    if (![self canAnimate]) return nil;
    [_stage removeFromSuperview];
    [_root.layer removeAnimationForKey:SGDrawerEntranceKey];
    // Prefer a fresh frame, e.g. after changing tracks while the menu was open.
    UIView *screen = drawerModal(_root).presentingViewController.viewIfLoaded;
    UIView *source = nil;
    if (screen.window == window && ![_root isDescendantOfView:screen] &&
        CGSizeEqualToSize(screen.bounds.size, window.bounds.size)) {
        source = [screen snapshotViewAfterScreenUpdates:NO];
    }
    if (!source && CGSizeEqualToSize(_outgoing.bounds.size, window.bounds.size)) source = _outgoing;
    if (!source) return nil;
    UIView *front = [window snapshotViewAfterScreenUpdates:NO];
    if (!front) return nil;
    [source.layer removeAllAnimations];
    _stage = [[SGDrawerStage alloc] initWithWindow:window source:source front:front];
    return _stage;
}

- (void)willHide:(UIViewController *)owner {
    _hiding = YES;
    if (_committing) return;
    id<UIViewControllerTransitionCoordinator> transition = owner.transitionCoordinator;
    BOOL closing = owner.isBeingDismissed || drawerModal(_root).isBeingDismissed || transition.isInteractive;
    [self resetStage];
    if (!closing) {
        [_edge removeFromSuperview];
        return;
    }
    SGDrawerStage *stage = transition ? [self closingStage] : nil;
    if (!stage) return;
    // UIKit scrubs this block in both directions and reverses it on cancel.
    __weak typeof(self) weakSelf = self;
    BOOL scheduled = [transition animateAlongsideTransitionInView:stage animation:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        [stage close];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        [stage removeFromSuperview];
        SGDrawerMotion *motion = weakSelf;
        if (!motion || motion->_stage != stage) return;
        motion->_stage = nil;
        if (ctx.isCancelled) {
            motion.hiding = NO;
            [motion layoutEdge];
        }
    }];
    if (!scheduled) {
        [stage removeFromSuperview];
        _stage = nil;
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch {
    if (_hiding || _committing || _animator || _stage.superview || ![self canAnimate]) return NO;
    for (UIView *node = touch.view; node && node != _root; node = node.superview) {
        if ([node isKindOfClass:UISlider.class] || [node isKindOfClass:UITextField.class]) return NO;
        if (![node isKindOfClass:UIScrollView.class]) continue;
        UIScrollView *scroll = (UIScrollView *)node;
        if (scroll.scrollEnabled && (scroll.alwaysBounceHorizontal ||
            scroll.contentSize.width > scroll.bounds.size.width + 2)) return NO;
    }
    return YES;
}

- (CGFloat)sign {
    return _root.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft ? 1 : -1;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    CGPoint v = [_pull velocityInView:_root.window];
    return v.x * self.sign > fabs(v.y) * 1.25 && drawerModal(_root) != nil;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)pan:(UIPanGestureRecognizer *)pan {
    if (_hiding || _committing || !_root.window) return;
    CGFloat width = _root.bounds.size.width;
    if (pan.state == UIGestureRecognizerStateChanged) {
        if (!_animator) {
            // Wait until changed so a native dismissal has first refusal.
            UIViewController *modal = drawerModal(_root);
            if (!modal || modal.isBeingDismissed || modal.transitionCoordinator.isInteractive) return;
            SGDrawerStage *stage = [self closingStage];
            if (!stage) return;
            _animator = [[UIViewPropertyAnimator alloc] initWithDuration:0.36 curve:UIViewAnimationCurveEaseOut
                animations:^{ [stage close]; }];
            _animator.scrubsLinearly = YES;
            [_animator pauseAnimation];
        }
        _animator.fractionComplete = pullFraction([pan translationInView:_root.window].x * self.sign, width);
        return;
    }
    if (!_animator) return;
    if (pan.state != UIGestureRecognizerStateEnded && pan.state != UIGestureRecognizerStateCancelled &&
        pan.state != UIGestureRecognizerStateFailed) return;
    UIViewController *modal = drawerModal(_root);
    CGFloat velocity = [pan velocityInView:_root.window].x * self.sign;
    CGFloat p = _animator.fractionComplete;
    BOOL commit = pan.state == UIGestureRecognizerStateEnded && modal && !modal.isBeingDismissed &&
        finishPull(p, velocity, width);
    _committing = commit;
    _animator.reversed = !commit;
    SGDrawerStage *stage = _stage;
    __weak typeof(self) weakSelf = self;
    [_animator addCompletion:^(UIViewAnimatingPosition position) {
        SGDrawerMotion *motion = weakSelf;
        if (!motion || motion->_stage != stage) return;
        motion->_animator = nil;
        if (!commit || !motion.hiding) [motion resetStage];
    }];
    CGFloat remaining = commit ? 1 - p : p;
    CGFloat speed = MAX(0, commit ? velocity : -velocity) / MAX(1, width * 0.74 * remaining);
    UISpringTimingParameters *spring = [[UISpringTimingParameters alloc] initWithDampingRatio:0.94
        initialVelocity:CGVectorMake(MIN(4, speed), 0)];
    [_animator continueAnimationWithTimingParameters:spring durationFactor:MAX(0.52, remaining)];
    if (commit) {
        [modal.presentingViewController dismissViewControllerAnimated:YES completion:^{
            [stage removeFromSuperview];
        }];
    }
}
@end

void SGDrawerAttach(UIView *root, UICollectionView *list) {
    UIWindow *window = root.window;
    if (!window || window.hidden || root.hidden || window.bounds.size.width < 1 ||
        root.bounds.size.width < window.bounds.size.width * 0.55) return;
    SGDrawerMotion *motion = objc_getAssociatedObject(root, &kDrawerMotionKey);
    if (!motion) {
        motion = [SGDrawerMotion new];
        motion.root = root;
        objc_setAssociatedObject(root, &kDrawerMotionKey, motion, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [motion begin];
    }
    if (motion.hiding) return;
    if (list) {
        // The list can enter the window before its owning controller is known.
        if (list != root && objc_getAssociatedObject(list, &kDrawerMotionKey)) SGDrawerDidHide(list);
        motion.list = list;
    }
    SGDrawerSurface *surface = objc_getAssociatedObject(root, &kDrawerSurfaceKey);
    if (!surface) {
        surface = [[SGDrawerSurface alloc] initWithFrame:root.bounds];
        objc_setAssociatedObject(root, &kDrawerSurfaceKey, surface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if ([root isKindOfClass:UICollectionView.class]) {
        UICollectionView *grid = (UICollectionView *)root;
        if (!grid.backgroundView) grid.backgroundView = surface;
        else if (grid.backgroundView != surface && surface.superview != grid.backgroundView) {
            UIView *host = grid.backgroundView;
            if ([host isKindOfClass:UIVisualEffectView.class]) host = ((UIVisualEffectView *)host).contentView;
            if (surface.superview != host) {
                surface.frame = host.bounds;
                [host insertSubview:surface atIndex:0];
            }
        }
    } else {
        UIView *host = [root isKindOfClass:UIVisualEffectView.class] ? ((UIVisualEffectView *)root).contentView : root;
        if (surface.superview != host) [host insertSubview:surface atIndex:0];
    }
    if (list) {
        // A separate Spotify background may be inserted after viewDidLoad.
        // Keep the gradient immediately below the list's top-level wrapper.
        UIView *wrapper = list;
        while (wrapper && wrapper != root && wrapper.superview != root) wrapper = wrapper.superview;
        if (wrapper && wrapper != root && surface.superview == root) {
            NSArray *layers = root.subviews;
            if ([layers indexOfObjectIdenticalTo:surface] + 1 != [layers indexOfObjectIdenticalTo:wrapper])
                [root insertSubview:surface belowSubview:wrapper];
        }
        styleDrawerList(list, root);
    }
    [motion layoutEdge];
}

void SGDrawerWillHide(UIViewController *owner) {
    SGDrawerMotion *motion = objc_getAssociatedObject(owner.viewIfLoaded, &kDrawerMotionKey);
    [motion willHide:owner];
}

void SGDrawerDidShow(UIView *root) {
    SGDrawerMotion *motion = objc_getAssociatedObject(root, &kDrawerMotionKey);
    motion.hiding = NO;
    [motion layoutEdge];
}

void SGDrawerDidHide(UIView *root) {
    SGDrawerMotion *motion = objc_getAssociatedObject(root, &kDrawerMotionKey);
    if (!motion) return;
    [motion detach];
    objc_setAssociatedObject(root, &kDrawerMotionKey, nil, OBJC_ASSOCIATION_ASSIGN);
}
