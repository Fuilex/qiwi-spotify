// Player redesign: Apple Music iOS 26 Liquid Glass open/close morph.
//
// The mini-player pill expands as a real iOS 26 Liquid Glass sheet (UIVisualEffectView with UIGlassEffect)
// so the underlying page refracts through the growing card during the first half of the morph; the album
// artwork flies out with rounded-square corners and soft elevation shadow, the mini-player header rides
// the top edge and fades out, and the player's colored backdrop + controls bloom smoothly inside the glass.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Player.h"

@interface SPTBarOverlayPresentationTransition : NSObject
- (id<UIViewControllerContextTransitioning>)transitioningContext;
- (UIView *)overlayView;
- (UIView *)barSnapshotView;
- (UIView *)tabBarSnapshotView;
- (CGRect)barFrame;
- (double)progress;
@end

static const CGFloat kScreenRadiusFallback = 55;
static const CGFloat kMiniArtRadius = 8;

static CGFloat lerp(CGFloat a, CGFloat b, CGFloat t) {
    return a + (b - a) * t;
}

static CGRect lerpRect(CGRect a, CGRect b, CGFloat t) {
    return CGRectMake(lerp(a.origin.x, b.origin.x, t), lerp(a.origin.y, b.origin.y, t),
                      lerp(a.size.width, b.size.width, t), lerp(a.size.height, b.size.height, t));
}

// 0 until `from`, 1 from `to`, smoothstepped between.
static CGFloat ramp(CGFloat from, CGFloat to, CGFloat t) {
    CGFloat x = MIN(1, MAX(0, (t - from) / (to - from)));
    return x * x * (3 - 2 * x);
}

static CGFloat screenRadius(void) {
    static CGFloat radius;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        radius = kScreenRadiusFallback;
        @try {
            id value = [UIScreen.mainScreen valueForKey:@"_displayCornerRadius"];
            if ([value respondsToSelector:@selector(doubleValue)] && [value doubleValue] > 0) radius = [value doubleValue];
        } @catch (__unused NSException *e) {}
    });
    return radius;
}

static UIImage *snapshotImageFromBar(UIView *bar) {
    if (!bar) return nil;
    if ([bar isKindOfClass:UIImageView.class]) {
        UIImage *img = ((UIImageView *)bar).image;
        if (img) return img;
    }
    // BarTransition.x moves the snapshot image into a child UIImageView above its glass panes.
    for (UIView *sub in bar.subviews.reverseObjectEnumerator) {
        if ([sub isKindOfClass:UIImageView.class] && ((UIImageView *)sub).image) {
            return ((UIImageView *)sub).image;
        }
    }
    return nil;
}

@interface SGRPlayerMorph : NSObject
@property (nonatomic, readonly) CGFloat restY;
@end

@implementation SGRPlayerMorph {
    __weak UIView *_container, *_overlay, *_bar;
    UIView *_sheet;          // real UIGlassEffect UIVisualEffectView (or solid under Reduce Transparency)
    UIView *_fieldFill;      // album-colored backdrop blooming inside _sheet
    UIImageView *_barRider;  // mini-player bar content riding the top edge of _sheet
    UIView *_coverWrap;      // soft shadow host for flying artwork
    UIImageView *_cover;
    CALayer *_mask;
    CGRect _card, _barArtwork, _barRest, _spotifyFrame;
    CGFloat _cardRadius, _spotifyAlpha, _lastSheetRadius;
    CGColorRef _overlayColor;
    BOOL _coverHidden;
    BOOL _follows;           // 9.1.90: Spotify animates the player's frame, which the morph reads
}

- (CGFloat)restY {
    return CGRectGetMinY(_card);
}

- (void)follow {
    _follows = YES;
    _bar.hidden = YES;
}

- (instancetype)initWithContainer:(UIView *)container overlay:(UIView *)overlay bar:(UIView *)bar barRest:(CGRect)barRest {
    CGFloat radius = 0;
    CGRect card = SGRNowPlayingCardFrameIn(container, &radius);
    if (CGRectIsNull(card) || CGRectIsEmpty(card)) return nil;
    if (!(self = [super init])) return nil;
    _container = container;
    _overlay = overlay;
    _bar = bar;
    _barRest = barRest;
    _card = card;
    _cardRadius = radius > 0 ? radius : 26;
    _lastSheetRadius = -1;
    _barArtwork = SGRNowPlayingArtworkFrameIn(container);
    _spotifyAlpha = overlay.alpha;

    // 1. Expanding real iOS 26 Liquid Glass sheet (matches Apple Music's translucent glass expansion).
    if (SGRReduceTransparency()) {
        _sheet = [[UIView alloc] initWithFrame:card];
        _sheet.backgroundColor = SGRSolidGlassFill();
        _sheet.layer.cornerCurve = kCACornerCurveContinuous;
        _sheet.clipsToBounds = YES;
    } else {
        UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
        glass.frame = card;
        glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        SGShapeGlass(glass, _cardRadius, NO);
        _sheet = glass;
    }
    _sheet.userInteractionEnabled = NO;
    [container insertSubview:_sheet belowSubview:overlay];

    UIView *sheetContent = [_sheet isKindOfClass:UIVisualEffectView.class]
        ? ((UIVisualEffectView *)_sheet).contentView : _sheet;

    // 2. Album-colored player background blooming smoothly inside the glass sheet.
    _fieldFill = [[UIView alloc] initWithFrame:sheetContent.bounds];
    _fieldFill.userInteractionEnabled = NO;
    _fieldFill.backgroundColor = SGRPlayerField().fieldColor ?: UIColor.blackColor;
    _fieldFill.layer.cornerCurve = kCACornerCurveContinuous;
    _fieldFill.clipsToBounds = YES;
    _fieldFill.alpha = 0;
    [sheetContent addSubview:_fieldFill];

    // 3. Mini-player header riding the top edge of the expanding glass sheet and fading out cleanly.
    UIImage *barImg = snapshotImageFromBar(bar);
    if (barImg) {
        _barRider = [[UIImageView alloc] initWithImage:barImg];
        _barRider.userInteractionEnabled = NO;
        _barRider.contentMode = UIViewContentModeScaleAspectFit;
        _barRider.frame = CGRectMake(0, 0, card.size.width, card.size.height);
        [sheetContent addSubview:_barRider];
    }

    _overlayColor = CGColorRetain(overlay.layer.backgroundColor);
    overlay.layer.backgroundColor = NULL;

    _mask = [CALayer layer];
    _mask.backgroundColor = UIColor.blackColor.CGColor;
    _mask.cornerCurve = kCACornerCurveContinuous;
    overlay.layer.mask = _mask;

    if (bar.superview == container && !_barRider) [container bringSubviewToFront:bar];

    // 4. Flying album cover with Apple Music rounded-square corners and soft elevation shadow.
    UIImage *artwork = SGRNowPlayingArtwork(NULL, NULL);
    if (artwork && !CGRectIsNull(_barArtwork)) {
        _coverWrap = [[UIView alloc] initWithFrame:_barArtwork];
        _coverWrap.userInteractionEnabled = NO;
        _coverWrap.layer.shadowColor = UIColor.blackColor.CGColor;
        _coverWrap.layer.shadowOffset = CGSizeMake(0, 12);
        _coverWrap.layer.shadowOpacity = 0;
        _coverWrap.layer.shadowRadius = 0;

        _cover = [[UIImageView alloc] initWithImage:artwork];
        _cover.frame = _coverWrap.bounds;
        _cover.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _cover.userInteractionEnabled = NO;
        _cover.contentMode = UIViewContentModeScaleAspectFill;
        _cover.clipsToBounds = YES;
        _cover.layer.cornerCurve = kCACornerCurveContinuous;
        _cover.layer.cornerRadius = kMiniArtRadius;
        [_coverWrap addSubview:_cover];
        [container addSubview:_coverWrap];
    }

    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: card %@ r=%.0f, artwork %@, cover %@, screen r=%.0f", NSStringFromCGRect(card), _cardRadius,
                            NSStringFromCGRect(_barArtwork), _cover ? @"flown" : @"not flown", screenRadius());
    return self;
}

- (void)apply:(CGFloat)t {
    UIView *container = _container, *overlay = _overlay, *bar = _bar;
    if (!container || !overlay) return;
    t = MIN(1, MAX(0, t));
    _spotifyAlpha = overlay.alpha;
    _spotifyFrame = overlay.frame;

    if (_follows) {
        CALayer *drawn = overlay.layer.presentationLayer ?: overlay.layer;
        _spotifyFrame = drawn.frame;
    }
    CGRect full = container.bounds;
    CGRect sheet = lerpRect(_card, full, t);
    CGFloat radius = lerp(_cardRadius, screenRadius(), t);
    CGFloat scale = full.size.width > 0 ? sheet.size.width / full.size.width : 1;
    CGPoint origin = _follows ? _spotifyFrame.origin : CGPointMake(_spotifyFrame.origin.x, sheet.origin.y);
    CGSize size = overlay.bounds.size;
    CGPoint middle = CGPointMake(size.width / 2, size.height / 2);
    CGPoint target = CGPointMake(sheet.origin.x - origin.x, sheet.origin.y - origin.y);
    CGPoint shift = CGPointMake(target.x - middle.x + scale * middle.x, target.y - middle.y + scale * middle.y);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        overlay.layer.sublayerTransform = CATransform3DIdentity;
        if (!self->_follows) overlay.frame = (CGRect){origin, self->_spotifyFrame.size};
        CGRect coverInPlayer = SGRPlayerCoverFrameIn(overlay);

        overlay.layer.sublayerTransform = CATransform3DScale(CATransform3DMakeTranslation(shift.x, shift.y, 0), scale, scale, 1);
        self->_mask.frame = CGRectMake(target.x, target.y, sheet.size.width, sheet.size.height);
        self->_mask.cornerRadius = radius;
        // Reveal translucent Liquid Glass during the first part of the morph, then bloom the player smoothly.
        overlay.layer.opacity = (float)ramp(0.24, 0.76, t);

        self->_sheet.frame = sheet;
        if ([self->_sheet isKindOfClass:UIVisualEffectView.class]) {
            if (fabs(radius - self->_lastSheetRadius) > 0.25) {
                self->_lastSheetRadius = radius;
                SGShapeGlass(self->_sheet, radius, NO);
            }
        } else {
            self->_sheet.layer.cornerRadius = radius;
        }
        self->_fieldFill.frame = self->_sheet.bounds;
        self->_fieldFill.layer.cornerRadius = radius;
        self->_fieldFill.alpha = ramp(0.20, 0.72, t);

        if (self->_barRider) {
            self->_barRider.frame = CGRectMake(0, 0, sheet.size.width, self->_card.size.height);
            self->_barRider.alpha = 1.0 - ramp(0.05, 0.42, t);
        } else if (bar && !self->_follows) {
            CGFloat rise = sheet.origin.y - self->_card.origin.y;
            CGRect frame = bar.frame;
            frame.origin.y = self->_barRest.origin.y + rise;
            bar.frame = frame;
            bar.alpha = 1 - ramp(0.05, 0.40, t);
        }

        if (self->_coverWrap && self->_cover) {
            CGRect from = CGRectOffset(self->_barArtwork, -self->_card.origin.x, -self->_card.origin.y);
            if (CGRectIsNull(coverInPlayer)) {
                self->_coverWrap.hidden = YES;
            } else {
                CGRect to = CGRectMake(middle.x + scale * (coverInPlayer.origin.x - middle.x) + shift.x + origin.x,
                                       middle.y + scale * (coverInPlayer.origin.y - middle.y) + shift.y + origin.y,
                                       coverInPlayer.size.width * scale, coverInPlayer.size.height * scale);
                self->_coverWrap.hidden = NO;
                if (!self->_coverHidden) {
                    SGRPlayerSetCoverHidden(YES);
                    self->_coverHidden = YES;
                }
                to = CGRectOffset(to, -sheet.origin.x, -sheet.origin.y);
                CGRect coverFrame = CGRectOffset(lerpRect(from, to, t), sheet.origin.x, sheet.origin.y);
                CGFloat artRadius = lerp(kMiniArtRadius, SGRRadiusArtwork * SGRPlayerCoverScale() * scale, t);
                self->_coverWrap.frame = coverFrame;
                self->_cover.layer.cornerRadius = artRadius;
                self->_coverWrap.layer.shadowRadius = 18.0 * t;
                self->_coverWrap.layer.shadowOpacity = (float)(0.28 * ramp(0.15, 0.85, t));
                self->_coverWrap.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self->_coverWrap.bounds cornerRadius:artRadius].CGPath;
                self->_coverWrap.alpha = SGRPlayerMotionShowing() ? 1 - ramp(0.6, 1, t) : 1;
            }
        }
    }];
    [CATransaction commit];
}

- (void)tearDown {
    UIView *overlay = _overlay;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    overlay.layer.sublayerTransform = CATransform3DIdentity;
    if (overlay.layer.mask == _mask) overlay.layer.mask = nil;
    overlay.layer.opacity = 1.0f;
    if (!_follows) overlay.alpha = _spotifyAlpha;
    if (overlay && !_follows) overlay.frame = _spotifyFrame;
    if (_follows) _bar.hidden = NO;
    if (!overlay.layer.backgroundColor) overlay.layer.backgroundColor = _overlayColor;
    CGColorRelease(_overlayColor);
    _overlayColor = NULL;
    [_sheet removeFromSuperview];
    [_coverWrap removeFromSuperview];
    [CATransaction commit];
    if (_coverHidden) SGRPlayerSetCoverHidden(NO);
    _coverHidden = NO;
    _cover = nil;
    _coverWrap = nil;
    _barRider = nil;
    _fieldFill = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGRPlayerHeaderRefreshGlass(NO);
    });
}

@end

static char kMorphKey;

static SGRPlayerMorph *morphFor(SPTBarOverlayPresentationTransition *transition, BOOL create) {
    SGRPlayerMorph *morph = objc_getAssociatedObject(transition, &kMorphKey);
    if (morph || !create || SGRReduceMotion()) return morph;
    id<UIViewControllerContextTransitioning> context = [transition transitioningContext];
    UIView *container = context.containerView, *overlay = [transition overlayView];
    if (!container || !overlay || overlay.superview != container) return nil;
    if (container.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassRegular) return nil;
    morph = [[SGRPlayerMorph alloc] initWithContainer:container overlay:overlay bar:[transition barSnapshotView] barRest:[transition barFrame]];
    if (morph) objc_setAssociatedObject(transition, &kMorphKey, morph, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return morph;
}

%hook SPTBarOverlayPresentationTransition
- (void)setProgress:(double)progress {
    %orig;
    SGRPlayerMorph *morph = morphFor(self, YES);
    [morph apply:[self progress]];
    if (morph) [self tabBarSnapshotView].alpha = 0;
}

- (void)destroyTransitioningContext {
    SGRPlayerMorph *morph = morphFor(self, NO);
    if (morph) {
        [morph tearDown];
        objc_setAssociatedObject(self, &kMorphKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    %orig;
}
%end

#pragma mark - 9.1.90

static const CFTimeInterval kGiveUp = 0.9;
static const float kCloseSpeed = 1.45;

@interface SGRMorphFollower : NSObject
@property (nonatomic, strong) SGRPlayerMorph *morph;
@property (nonatomic, weak) UIView *container, *overlay;
@property (nonatomic, weak) id<UIViewControllerContextTransitioning> context;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic) NSInteger still;
@property (nonatomic) CGFloat lastY;
@property (nonatomic) CFTimeInterval settledSince;
@property (nonatomic) BOOL sped;
@property (nonatomic) BOOL closing, wasInteractive;
@end

static void runFaster(CALayer *layer) {
    CFTimeInterval now = CACurrentMediaTime(), local = [layer convertTime:now fromLayer:nil];
    layer.speed = kCloseSpeed;
    layer.beginTime = layer.superlayer ? [layer.superlayer convertTime:now fromLayer:nil] : now;
    layer.timeOffset = local;
}

@implementation SGRMorphFollower
- (void)tick:(CADisplayLink *)link {
    UIView *container = self.container, *overlay = self.overlay;
    if (!container || !overlay || !overlay.window) {
        [self finish];
        return;
    }
    CALayer *drawn = overlay.layer.presentationLayer ?: overlay.layer;
    CGFloat y = drawn.frame.origin.y, rest = self.morph.restY > 0 ? self.morph.restY : container.bounds.size.height;
    [self.morph apply:rest > 0 ? MIN(1, MAX(0, 1 - y / rest)) : 1];
    BOOL interactive = self.context.isInteractive;
    // Speed up only an actual downward close after release, never a slight cancelled pull snapping back to top.
    if (self.closing && self.wasInteractive && !interactive && !self.sped && y > rest * 0.22) {
        runFaster(container.layer);
        self.sped = YES;
    }
    self.wasInteractive = interactive;
    BOOL settledAtTop = (y <= 0.5 && fabs(y - self.lastY) <= 0.5 && overlay.layer.animationKeys.count == 0);
    BOOL moving = overlay.layer.animationKeys.count > 0 || fabs(y - self.lastY) > 0.5 || (interactive && !settledAtTop);
    self.lastY = y;
    self.still = moving ? 0 : self.still + 1;
    CFTimeInterval now = CACurrentMediaTime();
    if ((interactive && !settledAtTop) || !self.settledSince) self.settledSince = now;
    if ((self.still >= 3 && !interactive) || (settledAtTop && self.still >= 20) || now - self.settledSince > kGiveUp) [self finish];
}
- (void)finish {
    if (!self.link) return;
    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: let go after %.2f s, %@", CACurrentMediaTime() - self.settledSince, self.still >= 3 ? @"settled" : @"given up");
    [self.link invalidate];
    self.link = nil;
    if (self.sped) {
        CALayer *layer = self.container.layer;
        layer.speed = 1;
        layer.beginTime = 0;
        layer.timeOffset = 0;
    }
    [self.morph tearDown];
    self.morph = nil;
}
@end

static id ivarOf(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    return ivar ? object_getIvar(object, ivar) : nil;
}

static char kFollowerKey;

static void followTransition(id transition, id<UIViewControllerContextTransitioning> context) {
    if (SGRReduceMotion() || !context) return;
    UIView *container = context.containerView;
    if (container.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassRegular) return;
    UIViewController *to = [context viewControllerForKey:UITransitionContextToViewControllerKey];
    UIView *overlay = to.isBeingPresented ? [context viewForKey:UITransitionContextToViewKey] : [context viewForKey:UITransitionContextFromViewKey];
    if (!overlay || overlay.superview != container) return;
    SGRMorphFollower *old = objc_getAssociatedObject(transition, &kFollowerKey);
    [old finish];
    SGRPlayerMorph *morph = [[SGRPlayerMorph alloc] initWithContainer:container overlay:overlay bar:ivarOf(transition, "npbSnapshotView") barRest:CGRectZero];
    if (!morph) return;
    [morph follow];
    ((UIView *)ivarOf(transition, "tabBarSnapshotView")).alpha = 0;
    SGRMorphFollower *follower = [SGRMorphFollower new];
    follower.morph = morph;
    follower.container = container;
    follower.overlay = overlay;
    follower.context = context;
    follower.lastY = CGFLOAT_MAX;
    follower.closing = !to.isBeingPresented;
    follower.wasInteractive = context.isInteractive;
    if (follower.closing && !context.isInteractive) {
        runFaster(container.layer);
        follower.sped = YES;
    }
    follower.link = [CADisplayLink displayLinkWithTarget:follower selector:@selector(tick:)];
    follower.link.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
    [follower.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    objc_setAssociatedObject(transition, &kFollowerKey, follower, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [follower tick:follower.link];
    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: follows CompactOverlayTransition (%@)", to.isBeingPresented ? @"open" : @"close");
}

%hook _TtC19MainUI_TabBarUIImpl24CompactOverlayTransition
- (void)animateTransition:(id<UIViewControllerContextTransitioning>)context {
    %orig;
    followTransition(self, context);
}
- (void)startInteractiveTransition:(id<UIViewControllerContextTransitioning>)context {
    %orig;
    followTransition(self, context);
}
- (void)animationEnded:(BOOL)transitionCompleted {
    SGRMorphFollower *follower = objc_getAssociatedObject(self, &kFollowerKey);
    if (follower) {
        [follower finish];
        objc_setAssociatedObject(self, &kFollowerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    %orig;
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[@"SPTBarOverlayPresentationTransition"]);
}
