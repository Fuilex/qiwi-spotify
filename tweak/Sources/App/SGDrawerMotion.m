#import "SGDrawerMotion.h"
#import "Core/SGMotionRate.h"
#import <QuartzCore/QuartzCore.h>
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
static char kMotionKey, kSurfaceKey;
static NSString *const SGEntrance = @"qiwi.drawer.row";

static UIViewController *ownerOf(UIView *view) {
    for (UIResponder *node = view; node; node = node.nextResponder)
        if ([node isKindOfClass:UIViewController.class]) return (UIViewController *)node;
    return nil;
}

// Blend the exposed material into the solid black edge of the drawer.
// This view lives inside the backdrop, below the panel and its controls.
@interface SGDrawerEdgeShade : UIView
@end

@implementation SGDrawerEdgeShade {
    CGFloat _lastEdge;
    BOOL _lastRTL;
}
+ (Class)layerClass { return CAGradientLayer.class; }

- (void)alignWithPanelWidth:(CGFloat)width rtl:(BOOL)rtl {
    CGFloat total = self.bounds.size.width;
    if (total <= 0 || width <= 0) return;
    CGFloat edge = MAX(0.1, MIN(0.98, width / total));
    if (edge == _lastEdge && rtl == _lastRTL) return;
    _lastEdge = edge;
    _lastRTL = rtl;
    CAGradientLayer *ramp = (CAGradientLayer *)self.layer;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    ramp.startPoint = CGPointMake(rtl ? 1 : 0, 0.5);
    ramp.endPoint = CGPointMake(rtl ? 0 : 1, 0.5);
    ramp.locations = @[@0, @(MAX(0.01, edge - 0.10)), @(edge), @1];
    [CATransaction commit];
}
@end

@interface SGDrawerMotion : NSObject
@property (nonatomic, weak) UIView *root;
@property (nonatomic, weak) UICollectionView *list;
@property (nonatomic) BOOL hiding;
@end

@implementation SGDrawerMotion {
    UIVisualEffectView *_backdrop;
    SGDrawerEdgeShade *_edgeShade;
    BOOL _entered;
    NSUInteger _generation;
}

- (void)dealloc {
    [_backdrop removeFromSuperview];
}

- (void)setDepth:(BOOL)open {
    BOOL blur = open && !UIAccessibilityIsReduceTransparencyEnabled();
    _edgeShade.alpha = open ? 1 : 0;
    _backdrop.effect = blur ? [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark] : nil;
    // Spotify already dims its presenter. Preserve enough detail for a
    // continuous reveal when the drawer follows the finger back.
    _backdrop.contentView.backgroundColor = [UIColor colorWithWhite:0 alpha:(open ? (blur ? 0.32 : 1) : 0)];
}

- (void)transition:(BOOL)open owner:(UIViewController *)owner {
    if (!_backdrop.superview) return;
    NSUInteger generation = ++_generation;
    id<UIViewControllerTransitionCoordinator> driver = owner.transitionCoordinator;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [self setDepth:open];
        return;
    }
    // UIKit controls progress and rolls back both properties on cancellation.
    if (driver && [driver animateAlongsideTransitionInView:_backdrop animation:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        [self setDepth:open];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        if (self->_generation != generation) return;
        BOOL visible = ctx.isCancelled ? !open : open;
        self.hiding = !visible;
        [self setDepth:visible];
    }]) return;
    [UIView animateWithDuration:open ? 0.19 : 0.14 delay:0
        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState |
                UIViewAnimationOptionCurveEaseInOut animations:^{ [self setDepth:open]; } completion:nil];
}

- (void)attachBackdrop {
    UIView *root = _root;
    UIWindow *window = root.window;
    UIView *panel = root, *parent = panel.superview;
    while (parent && parent != window && parent.bounds.size.width < window.bounds.size.width - 1) {
        panel = parent;
        parent = panel.superview;
    }
    if (!parent || parent == window || [parent isKindOfClass:UIScrollView.class] ||
        [parent isKindOfClass:UIVisualEffectView.class]) {
        [_backdrop removeFromSuperview];
        return;
    }
    CGFloat width = _list ? MIN(root.bounds.size.width, _list.bounds.size.width) : root.bounds.size.width;
    BOOL rtl = root.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    if (_backdrop.superview == parent) {
        [_edgeShade alignWithPanelWidth:width rtl:rtl];
        NSArray *children = parent.subviews;
        if ([children indexOfObjectIdenticalTo:_backdrop] > [children indexOfObjectIdenticalTo:panel])
            [parent insertSubview:_backdrop belowSubview:panel];
        return;
    }
    [_backdrop removeFromSuperview];
    _backdrop = [[UIVisualEffectView alloc] initWithEffect:nil];
    _backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _backdrop.frame = parent.bounds;
    _backdrop.userInteractionEnabled = NO;
    _backdrop.accessibilityElementsHidden = YES;
    _edgeShade = [[SGDrawerEdgeShade alloc] initWithFrame:_backdrop.bounds];
    _edgeShade.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _edgeShade.userInteractionEnabled = NO;
    _edgeShade.opaque = NO;
    _edgeShade.alpha = 0;
    CAGradientLayer *ramp = (CAGradientLayer *)_edgeShade.layer;
    id clear = (__bridge id)[UIColor colorWithWhite:0 alpha:0].CGColor;
    ramp.colors = @[clear, clear, (__bridge id)UIColor.blackColor.CGColor,
                    (__bridge id)[UIColor colorWithWhite:0 alpha:0.94].CGColor];
    [_edgeShade alignWithPanelWidth:width rtl:rtl];
    [_backdrop.contentView addSubview:_edgeShade];
    [parent insertSubview:_backdrop belowSubview:panel];
    [self transition:YES owner:ownerOf(root)];
}

- (void)revealRows {
    UICollectionView *list = _list;
    if (_entered || !list.window || !list.visibleCells.count) return;
    _entered = YES;
    if (UIAccessibilityIsReduceMotionEnabled() || ownerOf(_root).transitionCoordinator.isInteractive ||
        list.dragging || list.decelerating) return;
    CAFrameRateRange rate = SGMotionRate(list.window);
    CGFloat direction = list.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft ? 1 : -1;
    for (UICollectionViewCell *cell in list.visibleCells) {
        CGFloat depth = MIN(1, MAX(0, (cell.center.y - list.bounds.origin.y) / MAX(1, list.bounds.size.height)));
        CAKeyframeAnimation *shift = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
        CGFloat dx = direction * (16 + 13 * depth);
        shift.additive = YES;
        shift.values = @[@(dx), @(0.62 * dx), @(0.14 * dx), @(0.015 * dx), @0];
        shift.keyTimes = @[@0, @0.26, @0.54, @0.8, @1];
        shift.calculationMode = kCAAnimationCubic;
        shift.duration = 0.33 + 0.065 * depth;
        // Only the live rows fade in. The gradient stays opaque throughout.
        CAAnimationGroup *entry = [CAAnimationGroup animation];
        entry.duration = shift.duration;
        entry.preferredFrameRateRange = rate;
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @0.45;
        fade.toValue = @1;
        fade.duration = 0.16 + 0.035 * depth;
        fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        entry.animations = cell.layer.opacity >= 0.99 ? @[shift, fade] : @[shift];
        [cell.layer addAnimation:entry forKey:SGEntrance];
    }
}

- (void)detach {
    ++_generation;
    [_backdrop removeFromSuperview];
    _backdrop = nil;
    _edgeShade = nil;
    for (UICollectionViewCell *cell in _list.visibleCells)
        [cell.layer removeAnimationForKey:SGEntrance];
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
    installSurface(root, motion.list);
    if (list) {
        styleList(list, root);
        [motion revealRows];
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
    if (returning) [motion setDepth:YES];
}

void SGDrawerDidHide(UIView *root) {
    SGDrawerMotion *motion = objc_getAssociatedObject(root, &kMotionKey);
    if (!motion) return;
    [motion detach];
    objc_setAssociatedObject(root, &kMotionKey, nil, OBJC_ASSOCIATION_ASSIGN);
}
