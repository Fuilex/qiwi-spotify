#import "SGDrawerMotion.h"
#import "Core/SGMotionRate.h"
#import <QuartzCore/QuartzCore.h>
#import <CoreImage/CoreImage.h>
#import <objc/runtime.h>

// White stops over opaque black preserve the low-contrast ramp on OLED themes
// which replace solid dark grays. Keep the gradient fixed during scrolling.
static id drawerLight(CGFloat alpha) {
    return (__bridge id)[UIColor colorWithWhite:1 alpha:alpha].CGColor;
}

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
    _shade.colors = @[drawerLight(0.103), drawerLight(0.077), drawerLight(0.056),
                      drawerLight(0.031), drawerLight(0.009), drawerLight(0)];
    _shade.locations = @[@0, @0.24, @0.51, @0.74, @0.9, @1];
    [self.layer addSublayer:_shade];
    _glow = [CAGradientLayer layer];
    _glow.type = kCAGradientLayerRadial;
    _glow.startPoint = CGPointMake(0.5, 0.5);
    _glow.endPoint = CGPointMake(1, 1);
    _glow.colors = @[drawerLight(0.055), drawerLight(0.032), drawerLight(0)];
    [self.layer addSublayer:_glow];
    [self setNeedsLayout];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    BOOL rtl = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _shade.frame = self.bounds;
    _shade.startPoint = CGPointMake(rtl ? 1 : 0, 0.5);
    _shade.endPoint = CGPointMake(rtl ? 0.37 : 0.63, 0.5);
    _glow.frame = CGRectMake((rtl ? -0.24 : -0.04) * w, h * 0.725, 1.28 * w, 0.32 * h);
    [CATransaction commit];
}
@end

// The account group uses a rounded #252525 decoration outside the cells.
static BOOL isPanelFill(UIColor *color) {
    CGFloat r,g,b,a;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat white;
        return [color getWhite:&white alpha:&a] && a > 0.4 && white < 0.23;
    }
    CGFloat high = MAX(r,MAX(g,b));
    return a > 0.4 && high < 0.23 && high - MIN(r,MIN(g,b)) < 0.028;
}

static void clearPanel(UIView *view, CGFloat minWidth, NSUInteger depth) {
    if (!view || view.bounds.size.width < minWidth || view.bounds.size.height < 18 ||
        [view isKindOfClass:SGDrawerSurface.class] || [view isKindOfClass:UIImageView.class] ||
        [view isKindOfClass:UILabel.class] || [view isKindOfClass:UIVisualEffectView.class]) return;
    if ([view isKindOfClass:UICollectionViewCell.class]) {
        UICollectionViewCell *cell = (UICollectionViewCell *)view;
        if (cell.highlighted) return;
    }
    CGColorRef fill = view.layer.backgroundColor;
    if (isPanelFill(view.backgroundColor) || (fill && isPanelFill([UIColor colorWithCGColor:fill]))) {
        view.backgroundColor = UIColor.clearColor;
        view.layer.backgroundColor = NULL;
        view.opaque = NO;
    }
    for (CALayer *layer in view.layer.sublayers) {
        if (layer.delegate || !layer.backgroundColor || layer.bounds.size.width < minWidth ||
            layer.bounds.size.height < 18 || !isPanelFill([UIColor colorWithCGColor:layer.backgroundColor])) continue;
        layer.backgroundColor = NULL;
    }
    if (depth && ![view isKindOfClass:UIScrollView.class])
        for (UIView *child in view.subviews) clearPanel(child, minWidth, depth - 1);
}

static void styleList(UICollectionView *list, UIView *root) {
    // Limit this to the vertical drawer itself, not the friends carousel.
    if (list.showsVerticalScrollIndicator) list.showsVerticalScrollIndicator = NO;
    CGFloat width = list.bounds.size.width * 0.65;
    if (width <= 0 || ![list isDescendantOfView:root]) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        for (UIView *node = list; node && node != root; node = node.superview)
            clearPanel(node, width, 0);
        // Includes section decorations, which visibleCells omits. Small icons,
        // artwork, plan labels and horizontal carousels keep their own colors.
        for (UIView *child in list.subviews) clearPanel(child, width, 5);
    }];
    [CATransaction commit];
}

// Keep Spotify's own interactive drawer. The blur is a sibling *behind* its
// panel, so neither the text nor the account artwork is ever blurred.
static char kMotionKey, kSurfaceKey, kReturnKey;

static UIViewController *ownerOf(UIView *view) {
    for (UIResponder *node = view; node; node = node.nextResponder)
        if ([node isKindOfClass:UIViewController.class]) return (UIViewController *)node;
    return nil;
}

static BOOL isDrawerSource(UIView *view, UIView *root) {
    UIWindow *window = root.window;
    return window && view.window == window && view != window && view != root &&
        !view.hidden && view.alpha > 0.01 &&
        ![root isDescendantOfView:view] && ![view isDescendantOfView:root] &&
        view.bounds.size.width >= window.bounds.size.width * 0.9 &&
        view.bounds.size.height >= window.bounds.size.height * 0.85;
}

// An embedded drawer can share the root controller with the library.
// Only sample a separate content branch behind it, never the whole window.
static UIView *drawerContentBehind(UIView *panel, UIView *root) {
    for (UIView *node = panel; node.superview; node = node.superview) {
        NSArray<UIView *> *siblings = node.superview.subviews;
        NSUInteger index = [siblings indexOfObjectIdenticalTo:node];
        while (index != NSNotFound && index > 0) {
            UIView *candidate = siblings[--index];
            if (candidate.subviews.count && ![candidate isKindOfClass:UIControl.class] &&
                ![candidate isKindOfClass:UIVisualEffectView.class] && isDrawerSource(candidate, root))
                return candidate;
        }
    }
    return nil;
}

static UIImage *drawerSource(UIViewController *owner, UIView *root, UIView *panel) {
    UIView *screen = owner.presentingViewController.viewIfLoaded;
    if (!isDrawerSource(screen, root))
        screen = [owner.transitionCoordinator viewControllerForKey:UITransitionContextFromViewControllerKey].viewIfLoaded;
    if (!isDrawerSource(screen, root)) screen = root.window.rootViewController.viewIfLoaded;
    if (!isDrawerSource(screen, root)) screen = drawerContentBehind(panel, root);
    if (!screen) return nil;
    // Retain a point-resolution frame for the handoff on dismissal.
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:screen.bounds.size format:format];
    __block BOOL drawn = NO;
    UIImage *result = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        drawn = [screen drawViewHierarchyInRect:(CGRect){CGPointZero,screen.bounds.size} afterScreenUpdates:NO];
    }];
    return drawn ? result : nil;
}

static UIImage *drawerDefocus(UIImage *source, BOOL rtl) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}]; });
    CGFloat blurScale = source.scale * 0.5;
    CIImage *input = [[CIImage imageWithCGImage:source.CGImage]
        imageByApplyingTransform:CGAffineTransformMakeScale(0.5, 0.5)];
    CGRect rect = input.extent;
    CGFloat width = rect.size.width;
    // Wide blur under the leading text, finer detail near the exposed edge.
    CIFilter *gradient = [CIFilter filterWithName:@"CILinearGradient" withInputParameters:@{
        @"inputPoint0":[CIVector vectorWithX:width * (rtl ? 0.86 : 0.14) Y:0],
        @"inputPoint1":[CIVector vectorWithX:width * (rtl ? 0.06 : 0.94) Y:0],
        @"inputColor0":[CIColor colorWithRed:1 green:1 blue:1],
        @"inputColor1":[CIColor colorWithRed:0.31 green:0.31 blue:0.31]
    }];
    CIImage *mask = [gradient.outputImage imageByCroppingToRect:rect];
    if (!mask) return nil;
    CIFilter *blur = [CIFilter filterWithName:@"CIMaskedVariableBlur"];
    NSString *key = [blur.inputKeys containsObject:@"inputMask"] ? @"inputMask" : @"inputMaskImage";
    if (![blur.inputKeys containsObject:key]) return nil;
    [blur setValue:[input imageByClampingToExtent] forKey:kCIInputImageKey];
    [blur setValue:mask forKey:key];
    [blur setValue:@(17 * blurScale) forKey:kCIInputRadiusKey];
    CIImage *output = blur.outputImage;
    if (!output) return nil;
    CGImageRef image = [context createCGImage:output fromRect:rect];
    if (!image) return nil;
    UIImage *result = [UIImage imageWithCGImage:image scale:blurScale orientation:UIImageOrientationUp];
    CGImageRelease(image);
    return result;
}

@interface SGDrawerVeil : UIView
@end
@implementation SGDrawerVeil
+ (Class)layerClass { return CAGradientLayer.class; }
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    CAGradientLayer *layer = (CAGradientLayer *)self.layer;
    layer.colors = @[(__bridge id)[UIColor colorWithWhite:0 alpha:0.94].CGColor,
                     (__bridge id)[UIColor colorWithWhite:0 alpha:0.89].CGColor,
                     (__bridge id)[UIColor colorWithWhite:0 alpha:0.75].CGColor,
                     (__bridge id)[UIColor colorWithWhite:0 alpha:0.83].CGColor];
    layer.locations = @[@0, @0.38, @0.82, @1];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    BOOL rtl = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CAGradientLayer *layer = (CAGradientLayer *)self.layer;
    layer.startPoint = CGPointMake(rtl ? 1 : 0, 0.5);
    layer.endPoint = CGPointMake(rtl ? 0 : 1, 0.5);
}
@end

@interface SGDrawerMotion : NSObject
@property (nonatomic, weak) UIView *root;
@property (nonatomic, weak) UICollectionView *list;
@property (nonatomic) BOOL hiding;
@end

// The menu is a single plane. A critically damped spring drives the
// backdrop first, then a short reveal of the live collection. UIKit keeps
// ownership of navigation, hit testing and the interactive edge pan.
static CGFloat drawerRamp(CGFloat a, CGFloat b, CGFloat p) {
    CGFloat t = MIN(1, MAX(0, (p-a)/(b-a)));
    return t*t*(3-2*t);
}

@implementation SGDrawerMotion {
    UIVisualEffectView *_backdrop;
    UIImageView *_scene, *_still;
    UIImageView *_returnFrame, *_returnBlur;
    SGDrawerVeil *_returnVeil;
    SGDrawerVeil *_veil;
    SGDrawerSurface *_wash;
    UIViewPropertyAnimator *_blur;
    CADisplayLink *_link;
    __weak id<UIViewControllerTransitionCoordinator> _driver;
    __weak UICollectionView *_movingList;
    CATransform3D _rest;
    float _opacity;
    CGFloat _progress, _velocity, _imageMix;
    CFTimeInterval _last, _exitEnd;
    BOOL _opening, _tracking, _nativeDrag, _composited;
    NSUInteger _generation;
}

// Render the short tap entrance on the compositor. Native scrolling and
// artwork decoding must not stall the text while the backdrop is warming up.
- (void)startEntrance {
    if (!_opening || _nativeDrag || _progress > 0.25 || !_movingList) return;
    CGFloat sign = _movingList.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft ? 1 : -1;
    CAKeyframeAnimation *shift = [CAKeyframeAnimation animationWithKeyPath:@"sublayerTransform"];
    CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    NSMutableArray *positions = [NSMutableArray arrayWithCapacity:65];
    NSMutableArray *levels = [NSMutableArray arrayWithCapacity:65];
    for (NSUInteger i = 0; i <= 64; ++i) {
        double seconds = i / 120.0;
        // The text starts as soon as the background softens. Use one
        // continuous curve rather than waiting for the blur to finish.
        double z = 10.8 * seconds;
        double p = 1 + ((_progress - 1) * (1 + z) + _velocity * seconds) * exp(-z);
        CGFloat dx = sign * 27 * (1 - drawerRamp(0.06, 0.975, p));
        [positions addObject:[NSValue valueWithCATransform3D:CATransform3DTranslate(_rest, dx, 0, 0)]];
        [levels addObject:@(_opacity * drawerRamp(0.09, 0.95, p))];
    }
    shift.values = positions;
    fade.values = levels;
    CAAnimationGroup *entry = [CAAnimationGroup animation];
    entry.duration = shift.duration = fade.duration = 64.0 / 120.0;
    entry.animations = @[shift, fade];
    entry.preferredFrameRateRange = SGMotionRate(_movingList.window);
    [_movingList.layer addAnimation:entry forKey:@"qiwi.drawer.entrance"];
    _composited = YES;
}

- (void)releaseList {
    _composited = NO;
    [_movingList.layer removeAnimationForKey:@"qiwi.drawer.entrance"];
    if (_movingList) {
        _movingList.layer.sublayerTransform = _rest;
        _movingList.layer.opacity = _opacity;
        _movingList = nil;
    }
}

- (void)stopClock {
    [_link invalidate];
    _link = nil;
    _last = 0;
    _driver = nil;
    _tracking = NO;
}

- (void)dealloc {
    [_link invalidate];
    [self finishReturn:NO];
    [_blur stopAnimation:YES];
    [_backdrop removeFromSuperview];
}

// Spotify translates the entire presentation container, including the
// backdrop. Bridge its last few frames outside that moving hierarchy.
- (void)prepareReturn {
    UIWindow *window = _root.window;
    if (_returnFrame || !window || !_still.image || UIAccessibilityIsReduceTransparencyEnabled() ||
        UIAccessibilityIsReduceMotionEnabled()) return;
    UIView *branch = _root;
    while (branch.superview && branch.superview != window) branch = branch.superview;
    if (branch.superview != window) return;
    UIView *old = objc_getAssociatedObject(window, &kReturnKey);
    [old removeFromSuperview];
    _returnFrame = [[UIImageView alloc] initWithFrame:window.bounds];
    _returnFrame.alpha = 0;
    _returnFrame.image = _still.image;
    _returnFrame.contentMode = UIViewContentModeScaleAspectFill;
    _returnFrame.clipsToBounds = YES;
    _returnFrame.userInteractionEnabled = NO;
    _returnFrame.accessibilityElementsHidden = YES;
    _returnBlur = [[UIImageView alloc] initWithFrame:_returnFrame.bounds];
    _returnBlur.image = _scene.image;
    _returnBlur.contentMode = UIViewContentModeScaleAspectFill;
    _returnVeil = [[SGDrawerVeil alloc] initWithFrame:_returnFrame.bounds];
    for (UIView *v in @[_returnFrame, _returnBlur, _returnVeil])
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_returnFrame addSubview:_returnBlur];
    [_returnFrame addSubview:_returnVeil];
    [window insertSubview:_returnFrame aboveSubview:branch];
    objc_setAssociatedObject(window, &kReturnKey, _returnFrame, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The native controller can leave the hierarchy in under 180 ms. For a
// tap, keep its rendered list on the stationary backdrop until the fade
// completes. Pans continue to use the live view and UIKit progress.
- (void)animateTapExit {
    UIImageView *frame = _returnFrame;
    UICollectionView *list = _list;
    if (!frame.window || !list.window || !_returnBlur.image || _progress < 0.94 ||
        list.dragging || list.decelerating || list.window != frame.window) return;
    // Embedded drawers may use a pan without a UIKit transition driver.
    for (UIView *node = list; node; node = node.superview) {
        for (UIGestureRecognizer *gesture in node.gestureRecognizers) {
            if ([gesture isKindOfClass:UIPanGestureRecognizer.class] &&
                (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged))
                return;
        }
    }
    CGRect rect = [frame convertRect:list.bounds fromView:list];
    if (CGRectIsEmpty(rect) || CGRectGetWidth(CGRectIntersection(frame.bounds, rect)) < rect.size.width * 0.96) return;
    UIView *rows = [list snapshotViewAfterScreenUpdates:NO];
    if (!rows) return;
    rows.frame = rect;
    rows.userInteractionEnabled = NO;
    SGDrawerSurface *wash = [[SGDrawerSurface alloc] initWithFrame:frame.bounds];
    wash.backgroundColor = UIColor.clearColor;
    [frame addSubview:wash];
    [frame addSubview:rows];
    frame.alpha = 1;
    UIImageView *blur = _returnBlur;
    SGDrawerVeil *veil = _returnVeil;
    blur.alpha = _scene.alpha;
    veil.alpha = _veil.alpha;
    wash.alpha = _wash.alpha;
    CGFloat distance = list.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft ? 32 : -32;
    _exitEnd = CACurrentMediaTime() + 0.34;
    [UIView animateWithDuration:0.235 delay:0
        options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionAllowUserInteraction
        animations:^{
            rows.transform = CGAffineTransformMakeTranslation(distance, 0);
            rows.alpha = 0;
        } completion:nil];
    [UIView animateWithDuration:0.295 delay:0.045
        options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionAllowUserInteraction
        animations:^{
            veil.alpha = 0;
            wash.alpha = 0;
            blur.alpha = 0;
        } completion:nil];
}

- (void)finishReturn:(BOOL)completed {
    UIImageView *frame = _returnFrame;
    if (!frame) return;
    NSTimeInterval remaining = MAX(0, _exitEnd - CACurrentMediaTime());
    _exitEnd = 0;
    _returnFrame = nil;
    _returnBlur = nil;
    _returnVeil = nil;
    __weak UIWindow *window = frame.window;
    void (^remove)(void) = ^{
        [frame removeFromSuperview];
        UIWindow *host = window;
        if (host && objc_getAssociatedObject(host, &kReturnKey) == frame)
            objc_setAssociatedObject(host, &kReturnKey, nil, OBJC_ASSOCIATION_ASSIGN);
    };
    if (!completed || frame.alpha < 0.01 || !window) {
        remove();
        return;
    }
    // Leave one commit for the presenter to draw after viewDidDisappear.
    [UIView animateWithDuration:0.105 delay:MAX(0.018, remaining)
        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState |
                UIViewAnimationOptionCurveEaseInOut
        animations:^{ frame.alpha = 0; } completion:^(BOOL finished) { remove(); }];
}

- (void)paint {
    CGFloat p = MIN(1, MAX(0, _progress));
    CGFloat depth = drawerRamp(0, 0.62, p);
    if (_blur && fabs(_blur.fractionComplete - depth) > 0.00001)
        _blur.fractionComplete = depth;
    _veil.alpha = drawerRamp(0, 0.91, p);
    _wash.alpha = drawerRamp(0.06, 0.96, p);
    // With a captured source only blend two stationary layers. Scrubbing
    // live system blur over a scrolling library costs a second blur pass.
    _still.alpha = (_returnFrame || (_opening && !_nativeDrag && !_hiding)) ? 1 : drawerRamp(0, 0.18, p);
    if (_returnFrame && UIAccessibilityIsReduceTransparencyEnabled()) [self finishReturn:NO];
    if (_returnFrame && !_exitEnd) {
        _returnFrame.alpha = 1 - drawerRamp(0.34, 0.83, p);
        _returnBlur.alpha = depth * drawerRamp(0, 1, _imageMix);
        _returnVeil.alpha = _veil.alpha;
    }
    _scene.alpha = depth * drawerRamp(0, 1, _imageMix);
    if (!_movingList || _composited || _exitEnd) return;
    CGFloat text = drawerRamp(0.39, 0.96, p);
    CGFloat travel = drawerRamp(0.24, 1, p);
    UICollectionView *list = _movingList;
    BOOL rtl = list.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGFloat dx = (rtl ? 1 : -1) * 34 * (1 - travel);
    // Cancel the long presentation slide without changing the scroll view's
    // frame, content offset, gesture recognizers or Spotify's transition.
    CALayer *layer = list.layer.presentationLayer;
    CALayer *window = list.window.layer.presentationLayer;
    if (layer && window && text > 0 && !_nativeDrag) {
        CGFloat x = [layer convertPoint:layer.bounds.origin toLayer:window].x;
        CGFloat base = rtl ? window.bounds.size.width - list.bounds.size.width : 0;
        CGFloat shift = rtl ? MAX(0, x - base) : MIN(0, x - base);
        // Fade compensation near rest to preserve Spotify's own inset.
        if (isfinite(shift) && fabs(shift) < window.bounds.size.width)
            dx -= shift * (1 - drawerRamp(0.83, 1, p));
    }
    list.layer.sublayerTransform = CATransform3DTranslate(_rest, dx, 0, 0);
    list.layer.opacity = _opacity * text;
}

- (void)bindList {
    if (_exitEnd || !_link || !_list.window || _movingList == _list || _list.dragging || _list.decelerating ||
        _list.layer.opacity < 0.01) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self releaseList];
    _movingList = _list;
    _rest = _list.layer.sublayerTransform;
    _opacity = _list.layer.opacity;
    [self startEntrance];
    [self paint];
    [CATransaction commit];
}

- (void)tick:(CADisplayLink *)link {
    if (link != _link) return;
    if (!_root.window || !_backdrop.superview) {
        [self finishReturn:_hiding];
        [self stopClock];
        [self releaseList];
        return;
    }
    double frame = MAX(1.0 / 120, link.targetTimestamp - link.timestamp);
    double dt = MIN(1.5 * frame, MAX(0, link.targetTimestamp - _last));
    _last = link.targetTimestamp;
    id<UIViewControllerTransitionCoordinator> driver = _driver;
    BOOL reduced = UIAccessibilityIsReduceMotionEnabled();
    if (_tracking && !driver.isInteractive) {
        _tracking = NO;
        if (driver && driver.isCancelled) _hiding = _opening;
    }
    CGFloat goal = _hiding ? 0 : 1;
    if (reduced) {
        _progress = goal;
        _velocity = 0;
    } else if (_tracking) {
        CGFloat next = _opening ? driver.percentComplete : 1 - driver.percentComplete;
        if (dt > 0.001) _velocity = MAX(-7, MIN(7, (next - _progress) / dt));
        _progress = next;
    } else {
        double omega = _hiding ? 19 : 12;
        double delta = _progress - goal, b = _velocity + omega * delta;
        double decay = exp(-omega * dt);
        _progress = goal + (delta + b * dt) * decay;
        _velocity = (_velocity - omega * b * dt) * decay;
    }
    if (_scene.image && !_hiding) _imageMix = reduced ? 1 : MIN(1, _imageMix + dt / 0.115);
    BOOL done = !_tracking && fabs(_progress - goal) < 0.002 && fabs(_velocity) < 0.04 &&
        (_hiding || !_scene.image || _imageMix >= 1);
    if (done) {
        _progress = goal;
        _velocity = 0;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self paint];
    if (done) {
        if (!_hiding) [self releaseList];
        [self stopClock];
    }
    [CATransaction commit];
    if (done) [self finishReturn:_hiding];
}

- (void)transition:(BOOL)open owner:(UIViewController *)owner {
    if (!_backdrop.superview) return;
    NSUInteger generation = ++_generation;
    if (_composited && !open) {
        // Match the visible phase when the user reverses before settling.
        float alpha = ((CALayer *)_movingList.layer.presentationLayer).opacity;
        if (_movingList.layer.presentationLayer && _opacity > 0) {
            double t = MIN(1, MAX(0, alpha / _opacity));
            if (t <= 0) {
                _progress = MIN(_progress, 0.39);
                _velocity = 0;
            } else {
                // Invert the opacity ramp used by the interactive path.
                _progress = t >= 1 ? 1 : 0.39 + 0.57 * (0.5 - sin(asin(1 - 2*t)/3));
            }
        }
        [self releaseList];
    }
    if (!open && !owner.presentedViewController.isBeingPresented) [self prepareReturn];
    _opening = open;
    _hiding = !open;
    id<UIViewControllerTransitionCoordinator> driver = owner.transitionCoordinator;
    _driver = driver;
    _tracking = driver.isInteractive;
    // Once a pan starts, preserve the native horizontal travel through the
    // release and any cancellation. Re-enabling compensation mid-pan jumps.
    if (owner || !_link) _nativeDrag = _tracking;
    if (open && _exitEnd) [self finishReturn:NO];
    if (!open && !_tracking && !driver.initiallyInteractive) [self animateTapExit];
    if (_tracking) {
        __weak SGDrawerMotion *weakSelf = self;
        [driver notifyWhenInteractionChangesUsingBlock:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
            SGDrawerMotion *motion = weakSelf;
            if (!motion || motion->_generation != generation) return;
            motion->_tracking = NO;
            motion.hiding = ctx.isCancelled ? open : !open;
        }];
    }
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [self finishReturn:NO];
        [self stopClock];
        [self releaseList];
        _progress = open ? 1 : 0;
        _velocity = 0;
        [self paint];
        return;
    }
    if (!_link) {
        _last = CACurrentMediaTime();
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        _link.preferredFrameRateRange = SGMotionRate(_root.window);
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    [self bindList];
}

- (void)installLiveBlur {
    UIVisualEffectView *surface = _backdrop;
    _blur = [[UIViewPropertyAnimator alloc] initWithDuration:1 curve:UIViewAnimationCurveLinear animations:^{
        surface.effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    }];
    _blur.pausesOnCompletion = YES;
    _blur.scrubsLinearly = YES;
    _blur.fractionComplete = 0;
}

- (void)attachBackdrop {
    UIView *root = _root;
    UIWindow *window = root.window;
    UIView *panel = root, *parent = panel.superview;
    UIViewController *owner = ownerOf(root);
    UIView *stage = owner.transitionCoordinator.containerView;
    // The coordinator vanishes after presentation. Keep the existing host
    // while it is still an ancestor instead of sampling another backdrop.
    if (!_backdrop) {
        UIView *old = objc_getAssociatedObject(window, &kReturnKey);
        [old removeFromSuperview];
        objc_setAssociatedObject(window, &kReturnKey, nil, OBJC_ASSOCIATION_ASSIGN);
    }
    if (!stage && _backdrop.superview && [root isDescendantOfView:_backdrop.superview])
        stage = _backdrop.superview;
    BOOL inside = stage && stage != root && [root isDescendantOfView:stage];
    while (parent && parent != window && (inside ? parent != stage :
            parent.bounds.size.width < window.bounds.size.width - 1)) {
        panel = parent;
        parent = panel.superview;
    }
    if (!parent || parent == window || [parent isKindOfClass:UIScrollView.class] ||
        [parent isKindOfClass:UIVisualEffectView.class]) {
        [self finishReturn:NO];
        [self stopClock];
        [self releaseList];
        [_blur stopAnimation:YES];
        _blur = nil;
        [_backdrop removeFromSuperview];
        _backdrop = nil;
        return;
    }
    if (_backdrop.superview == parent) {
        NSArray *children = parent.subviews;
        if ([children indexOfObjectIdenticalTo:_backdrop] > [children indexOfObjectIdenticalTo:panel])
            [parent insertSubview:_backdrop belowSubview:panel];
        return;
    }
    [_backdrop removeFromSuperview];
    [_blur stopAnimation:YES];
    _blur = nil;
    _imageMix = 0;
    BOOL opaque = UIAccessibilityIsReduceTransparencyEnabled();
    UIImage *source = opaque ? nil : drawerSource(owner, root, panel);
    _backdrop = [[UIVisualEffectView alloc] initWithEffect:nil];
    _backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _backdrop.frame = parent.bounds;
    _backdrop.userInteractionEnabled = NO;
    _backdrop.accessibilityElementsHidden = YES;
    _still = nil;
    if (source) {
        _still = [[UIImageView alloc] initWithFrame:_backdrop.bounds];
        _still.image = source;
        _still.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _still.contentMode = UIViewContentModeScaleAspectFill;
        _still.clipsToBounds = YES;
        [_backdrop.contentView addSubview:_still];
    }
    _scene = [[UIImageView alloc] initWithFrame:_backdrop.bounds];
    _scene.contentMode = UIViewContentModeScaleAspectFill;
    _scene.clipsToBounds = YES;
    _veil = [[SGDrawerVeil alloc] initWithFrame:_backdrop.bounds];
    _wash = [[SGDrawerSurface alloc] initWithFrame:_backdrop.bounds];
    _wash.backgroundColor = UIColor.clearColor;
    for (UIView *layer in @[_scene, _veil, _wash]) {
        layer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        layer.alpha = 0;
        [_backdrop.contentView addSubview:layer];
    }
    [parent insertSubview:_backdrop belowSubview:panel];
    if (opaque) {
        _backdrop.contentView.backgroundColor = UIColor.blackColor;
    } else if (!source) {
        [self installLiveBlur];
    }
    [self transition:YES owner:owner];
    if (!source) return;
    BOOL rtl = root.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    __weak typeof(self) weakSelf = self;
    __weak UIImageView *destination = _scene;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            UIImage *processed = drawerDefocus(source, rtl);
            dispatch_async(dispatch_get_main_queue(), ^{
                SGDrawerMotion *motion = weakSelf;
                UIImageView *scene = destination;
                if (!motion || !scene || motion->_scene != scene || !scene.window ||
                    !motion.root.window || UIAccessibilityIsReduceTransparencyEnabled()) return;
                if (!processed) {
                    [motion->_still removeFromSuperview];
                    motion->_still = nil;
                    [motion installLiveBlur];
                    [motion paint];
                    return;
                }
                scene.image = processed;
                // The main spring blends the result. Only a late completion
                // after settling needs an independent crossfade.
                if (motion.hiding || motion->_link) return;
                motion->_imageMix = 1;
                [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0 : 0.115
                                 animations:^{ scene.alpha = 1; }];
            });
        }
    });
}

- (BOOL)hasBackdrop {
    UIView *host = _backdrop.superview;
    if (!host) return NO;
    // Keep the material behind the live list visible through Spotify's
    // own drawer wrappers, without changing its presenting controller.
    for (UIView *node = _root; node && node != host; node = node.superview)
        clearPanel(node, _root.bounds.size.width * 0.65, 0);
    return YES;
}

- (void)restoreDepth {
    [self transition:YES owner:nil];
}

- (void)detach {
    ++_generation;
    [self finishReturn:_hiding];
    [self stopClock];
    [self releaseList];
    [_blur stopAnimation:YES];
    _blur = nil;
    [_backdrop removeFromSuperview];
    _backdrop = nil;
    _still = nil;
    _scene = nil;
    _veil = nil;
    _wash = nil;
}
@end

static void installSurface(UIView *root, UICollectionView *list) {
    SGDrawerSurface *surface = objc_getAssociatedObject(root, &kSurfaceKey);
    if (!surface) {
        surface = [[SGDrawerSurface alloc] initWithFrame:root.bounds];
        objc_setAssociatedObject(root, &kSurfaceKey, surface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if ([root isKindOfClass:UICollectionView.class]) {
        UICollectionView *grid = (UICollectionView *)root;
        if (!grid.backgroundView) grid.backgroundView = surface;
        if (grid.backgroundView == surface) return;
        UIView *host = grid.backgroundView;
        if ([host isKindOfClass:UIVisualEffectView.class]) host = ((UIVisualEffectView *)host).contentView;
        if (surface.superview != host) {
            surface.frame = host.bounds;
            [host insertSubview:surface atIndex:0];
        }
        return;
    }
    UIView *host = [root isKindOfClass:UIVisualEffectView.class] ? ((UIVisualEffectView *)root).contentView : root;
    UIView *wrapper = list;
    while (wrapper && wrapper.superview != host) wrapper = wrapper.superview;
    if (wrapper) {
        NSArray *children = host.subviews;
        if (surface.superview != host || [children indexOfObjectIdenticalTo:surface] + 1 !=
            [children indexOfObjectIdenticalTo:wrapper]) [host insertSubview:surface belowSubview:wrapper];
    } else if (surface.superview != host) [host insertSubview:surface atIndex:0];
}

void SGDrawerAttach(UIView *root, UICollectionView *list) {
    UIWindow *window = root.window;
    if (!window || window.hidden || root.hidden || window.bounds.size.width < 1 ||
        root.bounds.size.width < window.bounds.size.width * 0.55) return;
    SGDrawerMotion *motion = objc_getAssociatedObject(root, &kMotionKey);
    if (!motion) {
        motion = [SGDrawerMotion new];
        motion.root = root;
        objc_setAssociatedObject(root, &kMotionKey, motion, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (motion.hiding) return;
    if ([root isKindOfClass:UIScrollView.class] && ((UIScrollView *)root).showsVerticalScrollIndicator)
        ((UIScrollView *)root).showsVerticalScrollIndicator = NO;
    if (list) motion.list = list;
    [motion attachBackdrop];
    BOOL hasBackdrop = [motion hasBackdrop];
    if (!hasBackdrop) installSurface(root, motion.list);
    UIView *fallback = objc_getAssociatedObject(root, &kSurfaceKey);
    fallback.hidden = hasBackdrop;
    if (list) {
        styleList(list, root);
        [motion bindList];
    }
}

void SGDrawerWillHide(UIViewController *owner) {
    SGDrawerMotion *motion = objc_getAssociatedObject(owner.viewIfLoaded, &kMotionKey);
    motion.hiding = YES;
    [motion transition:NO owner:owner];
}

void SGDrawerDidShow(UIView *root) {
    SGDrawerMotion *motion = objc_getAssociatedObject(root, &kMotionKey);
    BOOL returning = motion.hiding;
    motion.hiding = NO;
    SGDrawerAttach(root, nil);
    if (returning) [motion restoreDepth];
}

void SGDrawerDidHide(UIView *root) {
    SGDrawerMotion *motion = objc_getAssociatedObject(root, &kMotionKey);
    if (!motion) return;
    [motion detach];
    objc_setAssociatedObject(root, &kMotionKey, nil, OBJC_ASSOCIATION_ASSIGN);
}
