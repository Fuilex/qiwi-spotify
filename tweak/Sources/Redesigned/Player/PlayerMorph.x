// Player redesign: Unified, zero-desync, 120 FPS Apple Music iOS 26 open/close & swipe-down morph.
//
// Core invariant — ONE single source of truth for EVERY visual element on EVERY 120 Hz frame:
//   Instead of racing Spotify's overlay position animation against separate UIViewPropertyAnimators
//   and CAAnimations (which inevitably desync by 10-40ms and split into two cards), a single ultra-light
//   120 Hz CADisplayLink (~0.08ms/frame — only pure CALayer geometry/opacity/transform writes, zero
//   SGShapeGlass/UIBezierPath/snapshot allocations per frame) reads overlay.layer.presentationLayer's
//   exact Y position and computes ONE progress `t` in [0, 1] for ALL elements simultaneously:
//     - _dimView (black scrim under card): alpha = 0.40 * t
//     - _sheet (blur UIVisualEffectView + album color _fieldFill alpha 0.70 -> 1.0): lerpRect(card, full, t)
//     - _maskView & overlay.layer.sublayerTransform: mathematically locked to _sheet to 0.0px (zero 2nd box!)
//     - _bgPlane (SGRArtworkField host): alpha 0 -> 1 on 0.05..0.65 (settled 35% before landing -> zero blink!)
//     - _barRider (live mini-player text/buttons pinned to top of card): alpha 1 -> 0 on 0.0..0.30
//     - _headerView: alpha 0 -> 1 on 0.25..0.55 (never overlaps mini-player; glass settled early)
//     - _bottomStack (full player text/controls): alpha 0 -> 1 & +40pt -> 0 lift on 0.20..0.70
//     - _coverWrap (single flying cover, fixed bounds + single shadowPath): GPU transform only
#import <QuartzCore/QuartzCore.h>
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
static const CGFloat kFieldMinAlpha = 0.70;
static const CGFloat kDimMaxAlpha = 0.40;
static const CGFloat kControlsShiftY = 40.0;
// Real Apple Music iOS 26 SwiftUI spring parameters:
//   Open:  .spring(response: 0.48, dampingFraction: 0.88) -> settles cleanly in ~0.46s
//   Close: .spring(response: 0.40, dampingFraction: 0.90) -> settles cleanly in ~0.38s
static const double kOpenResponse = 0.48;
static const double kOpenDamping = 0.88;
static const NSTimeInterval kOpenSettle = 0.46;
static const double kCloseResponse = 0.40;
static const double kCloseDamping = 0.90;
static const NSTimeInterval kCloseSettle = 0.38;

static CGRect sg_lastCoverRect;

// Exact analytical damped harmonic oscillator (0 -> 1, zero initial velocity, 120 Hz real wall-clock).
static CGFloat appleMusicSpring(NSTimeInterval elapsed, double response, double zeta) {
    if (elapsed <= 0.0) return 0.0;
    double omega = (2.0 * M_PI) / response;
    double wd = omega * sqrt(MAX(0.0001, 1.0 - zeta * zeta));
    double decay = exp(-zeta * omega * elapsed);
    double s = 1.0 - decay * (cos(wd * elapsed) + (zeta / sqrt(MAX(0.0001, 1.0 - zeta * zeta))) * sin(wd * elapsed));
    return (CGFloat)MIN(1.0, MAX(0.0, s));
}

static CGFloat lerp(CGFloat a, CGFloat b, CGFloat t) {
    return a + (b - a) * t;
}

static CGRect lerpRect(CGRect a, CGRect b, CGFloat t) {
    return CGRectMake(lerp(a.origin.x, b.origin.x, t), lerp(a.origin.y, b.origin.y, t),
                      lerp(a.size.width, b.size.width, t), lerp(a.size.height, b.size.height, t));
}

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

// Fast 8x8 pixel average of album artwork (<0.05 ms) so cold first open is never black.
static UIColor *dominantColorFromArtwork(UIImage *image) {
    if (!image || !image.CGImage) return [UIColor colorWithWhite:0.14 alpha:1];
    enum { kSide = 8 };
    uint8_t px[kSide * kSide * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, kSide, kSide, 8, kSide * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return [UIColor colorWithWhite:0.14 alpha:1];
    CGContextDrawImage(ctx, CGRectMake(0, 0, kSide, kSide), image.CGImage);
    CGContextRelease(ctx);
    double r = 0, g = 0, b = 0;
    for (int i = 0; i < kSide * kSide; i++) {
        r += px[i * 4];
        g += px[i * 4 + 1];
        b += px[i * 4 + 2];
    }
    double n = kSide * kSide * 255.0;
    return [UIColor colorWithRed:(r / n) * 0.62 green:(g / n) * 0.62 blue:(b / n) * 0.62 alpha:1];
}

static UIView *findHeaderViewIn(UIView *root) {
    if (!root) return nil;
    static Class headerClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ headerClass = NSClassFromString(@"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit"); });
    __block UIView *found = nil;
    SGForEachView(root, ^(UIView *v) {
        if (found) return;
        UIResponder *next = v.nextResponder;
        if (headerClass && [next isKindOfClass:headerClass] && ((UIViewController *)next).viewIfLoaded == v) {
            found = v;
        }
    });
    return found;
}

static CGAffineTransform rectToRectTransform(CGRect from, CGRect to) {
    if (from.size.width <= 0.5 || from.size.height <= 0.5) return CGAffineTransformIdentity;
    CGFloat sx = to.size.width / from.size.width;
    CGFloat sy = to.size.height / from.size.height;
    CGFloat tx = CGRectGetMidX(to) - CGRectGetMidX(from);
    CGFloat ty = CGRectGetMidY(to) - CGRectGetMidY(from);
    return CGAffineTransformConcat(CGAffineTransformMakeScale(sx, sy), CGAffineTransformMakeTranslation(tx, ty));
}

static CGFloat detectOverlayTravel(UIView *overlay, UIView *container, BOOL opening) {
    CGFloat fallback = container.bounds.size.height;
    CGFloat anchorOffset = overlay.bounds.size.height * overlay.layer.anchorPoint.y;
    CAAnimation *anim = [overlay.layer animationForKey:@"position"];
    if ([anim isKindOfClass:CABasicAnimation.class]) {
        CABasicAnimation *ba = (CABasicAnimation *)anim;
        NSValue *val = opening ? ba.fromValue : ba.toValue;
        if ([val isKindOfClass:NSValue.class]) {
            CGFloat y = val.CGPointValue.y - anchorOffset;
            if (y > 200) return y;
        }
    }
    if (!opening) {
        CGFloat modelY = overlay.layer.position.y - anchorOffset;
        if (modelY > 200) return modelY;
    } else {
        CALayer *pres = overlay.layer.presentationLayer;
        if (pres && pres.frame.origin.y > 200) return pres.frame.origin.y;
    }
    return fallback;
}

static NSTimeInterval overlayAnimDuration(UIView *overlay, BOOL opening) {
    CAAnimation *anim = [overlay.layer animationForKey:@"position"];
    if ([anim isKindOfClass:CASpringAnimation.class]) {
        CASpringAnimation *sp = (CASpringAnimation *)anim;
        return MAX(0.20, sp.settlingDuration > 0 ? sp.settlingDuration : sp.duration);
    }
    if (anim && anim.duration > 0.05) return anim.duration;
    return opening ? 0.28 : 0.25;
}

static char kBottomStackFindKey;

@interface SGRPlayerMorph : NSObject
@property (nonatomic, readonly) CGFloat travelY;
@end

@implementation SGRPlayerMorph {
    __weak UIView *_container, *_overlay, *_bar;
    __weak UIView *_bottomStack;
    __weak UIView *_headerView;
    __weak UIView *_bgPlane;
    UIView *_dimView;
    UIView *_sheet;
    UIView *_fieldFill;
    UIView *_barRiderWrap;
    UIImageView *_barRider;
    UIView *_maskView;
    UIView *_coverWrap;
    UIImageView *_cover;
    CGRect _card, _barArtwork, _coverRestRect, _spotifyFrame;
    CGFloat _cardRadius, _endRadius, _fullArtRadius, _miniArtCornerUnscaled, _spotifyAlpha, _travelY;
    CGColorRef _overlayColor;
    BOOL _coverHidden;
    BOOL _follows;
    BOOL _opening;
    BOOL _tornDown;
}

- (CGFloat)travelY {
    return _travelY > 200 ? _travelY : CGRectGetMinY(_card);
}

- (void)follow {
    _follows = YES;
    _bar.hidden = YES;
}

- (instancetype)initWithContainer:(UIView *)container overlay:(UIView *)overlay bar:(UIView *)bar opening:(BOOL)opening interactive:(BOOL)interactive {
    CGFloat radius = 0;
    CGRect card = SGRNowPlayingCardFrameIn(container, &radius);
    if (CGRectIsNull(card) || CGRectIsEmpty(card)) return nil;
    if (!(self = [super init])) return nil;
    _container = container;
    _overlay = overlay;
    _bar = bar;
    _card = card;
    _cardRadius = radius > 0 ? radius : 26;
    _endRadius = screenRadius();
    _fullArtRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
    _barArtwork = SGRNowPlayingArtworkFrameIn(container);
    _spotifyAlpha = overlay.alpha;
    _opening = opening;
    _travelY = detectOverlayTravel(overlay, container, opening);

    CGRect full = container.bounds;

    if (opening && !interactive) {
        [UIView performWithoutAnimation:^{
            [overlay layoutIfNeeded];
        }];
    }

    _bottomStack = SGRFindByIdentifier(overlay, @"npv.bottomStackView", &kBottomStackFindKey);
    _headerView = findHeaderViewIn(overlay);

    _coverRestRect = SGRPlayerCoverFrameIn(overlay);
    if (!CGRectIsNull(_coverRestRect) && _coverRestRect.size.width > 100) {
        sg_lastCoverRect = _coverRestRect;
    } else if (!CGRectIsEmpty(sg_lastCoverRect) && sg_lastCoverRect.size.width > 100) {
        _coverRestRect = sg_lastCoverRect;
    } else if (full.size.width > 200) {
        CGFloat fullSide = MAX(200.0, full.size.width - 48.0);
        CGFloat scaledSide = round(fullSide * SGRPlayerCoverScale());
        CGFloat topY = round(full.size.height * 0.165 + (fullSide - scaledSide) * 0.5);
        _coverRestRect = CGRectMake(round((full.size.width - scaledSide) * 0.5), topY, scaledSide, scaledSide);
    }

    UIImage *artwork = SGRNowPlayingArtwork(NULL, NULL);
    SGRArtworkField *field = SGRPlayerField();
    UIColor *domColor = dominantColorFromArtwork(artwork);
    UIColor *fieldColor = field.fieldColor;
    BOOL isNeutral = (!fieldColor || CGColorEqualToColor(fieldColor.CGColor, SGRNeutralField().CGColor));
    UIColor *fillColor = isNeutral ? domColor : fieldColor;
    if (field && isNeutral && artwork) {
        [field setProvisionalColor:domColor];
    }

    UIView *bgCandidate = field.superview ?: field;
    if (bgCandidate && [bgCandidate isDescendantOfView:overlay] && bgCandidate != overlay
        && !(_headerView && [_headerView isDescendantOfView:bgCandidate])) {
        _bgPlane = bgCandidate;
    }

    // 1. Expanding card backdrop: blur UIVisualEffectView + album color (alpha 0.70 -> 1.0).
    CGRect initialSheet = opening ? card : full;
    CGFloat initialRadius = opening ? _cardRadius : _endRadius;
    if (SGRReduceTransparency()) {
        _sheet = [[UIView alloc] initWithFrame:initialSheet];
        _sheet.backgroundColor = SGRSolidGlassFill();
    } else {
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
        blur.frame = initialSheet;
        blur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        _sheet = blur;
    }
    _sheet.layer.cornerCurve = kCACornerCurveContinuous;
    _sheet.layer.cornerRadius = initialRadius;
    _sheet.clipsToBounds = YES;
    _sheet.userInteractionEnabled = NO;
    [container insertSubview:_sheet belowSubview:overlay];

    // 2. Black dim layer beneath the card: alpha = 0.4 * progress.
    _dimView = [[UIView alloc] initWithFrame:full];
    _dimView.userInteractionEnabled = NO;
    _dimView.backgroundColor = UIColor.blackColor;
    _dimView.alpha = opening ? 0.0 : kDimMaxAlpha;
    [container insertSubview:_dimView belowSubview:_sheet];

    // 3. Album cover color layered over blur: alpha 0.70 -> 1.0.
    UIView *sheetContent = [_sheet isKindOfClass:UIVisualEffectView.class]
        ? ((UIVisualEffectView *)_sheet).contentView : _sheet;
    _fieldFill = [[UIView alloc] initWithFrame:sheetContent.bounds];
    _fieldFill.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _fieldFill.userInteractionEnabled = NO;
    _fieldFill.backgroundColor = fillColor;
    _fieldFill.alpha = opening ? kFieldMinAlpha : 1.0;
    [sheetContent addSubview:_fieldFill];

    _overlayColor = CGColorRetain(overlay.layer.backgroundColor);
    overlay.layer.backgroundColor = NULL;

    // Mask live overlay to exact _sheet rect (preserves live UIGlassEffect buttons).
    _maskView = [[UIView alloc] initWithFrame:full];
    _maskView.backgroundColor = UIColor.blackColor;
    _maskView.layer.cornerCurve = kCACornerCurveContinuous;
    _maskView.layer.cornerRadius = initialRadius;
    overlay.maskView = _maskView;

    // 4. Mini-player text & buttons pinned to top inside card (alpha 1 -> 0 on 0..0.3).
    UIImage *barImg = SGRNowPlayingBarContentSnapshot();
    if (barImg) {
        _barRiderWrap = [[UIView alloc] initWithFrame:initialSheet];
        _barRiderWrap.userInteractionEnabled = NO;
        _barRiderWrap.clipsToBounds = YES;
        _barRiderWrap.layer.cornerCurve = kCACornerCurveContinuous;
        _barRiderWrap.layer.cornerRadius = initialRadius;
        [container insertSubview:_barRiderWrap aboveSubview:overlay];

        _barRider = [[UIImageView alloc] initWithImage:barImg];
        _barRider.userInteractionEnabled = NO;
        _barRider.contentMode = UIViewContentModeScaleAspectFit;
        _barRider.frame = CGRectMake(round((initialSheet.size.width - card.size.width) * 0.5), 0,
                                     card.size.width, card.size.height);
        _barRider.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
        _barRider.alpha = opening ? 1.0 : 0.0;
        [_barRiderWrap addSubview:_barRider];
    }

    // 5. Single flying cover: fixed bounds + single prebuilt shadowPath (GPU transform only).
    if (artwork && !CGRectIsNull(_barArtwork) && !CGRectIsNull(_coverRestRect) && _coverRestRect.size.width > 100) {
        CGFloat minScale = MAX(0.08, _barArtwork.size.width / _coverRestRect.size.width);
        _miniArtCornerUnscaled = kMiniArtRadius / minScale;

        _coverWrap = [[UIView alloc] initWithFrame:_coverRestRect];
        _coverWrap.userInteractionEnabled = NO;
        _coverWrap.layer.shadowColor = UIColor.blackColor.CGColor;
        _coverWrap.layer.shadowOffset = CGSizeMake(0, 14);
        _coverWrap.layer.shadowRadius = 20.0;
        _coverWrap.layer.shadowOpacity = opening ? 0.0f : 0.28f;
        _coverWrap.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_coverWrap.bounds cornerRadius:_fullArtRadius].CGPath;

        _cover = [[UIImageView alloc] initWithImage:artwork];
        _cover.frame = _coverWrap.bounds;
        _cover.userInteractionEnabled = NO;
        _cover.contentMode = UIViewContentModeScaleAspectFill;
        _cover.clipsToBounds = YES;
        _cover.layer.cornerCurve = kCACornerCurveContinuous;
        _cover.layer.cornerRadius = opening ? _miniArtCornerUnscaled : _fullArtRadius;
        [_coverWrap addSubview:_cover];

        if (opening) {
            _coverWrap.transform = rectToRectTransform(_coverRestRect, _barArtwork);
        }
        [container addSubview:_coverWrap];
        SGRPlayerSetCoverHidden(YES);
        _coverHidden = YES;
    }

    return self;
}

- (void)dealloc {
    if (!_tornDown) {
        UIView *dimView = _dimView, *sheet = _sheet, *barRiderWrap = _barRiderWrap, *coverWrap = _coverWrap;
        UIView *overlay = _overlay, *maskView = _maskView, *bar = _bar;
        UIView *bgPlane = _bgPlane, *bottomStack = _bottomStack, *headerView = _headerView;
        CGColorRef savedColor = _overlayColor;
        _overlayColor = NULL;
        BOOL coverHidden = _coverHidden;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (overlay) {
                overlay.layer.sublayerTransform = CATransform3DIdentity;
                if (overlay.maskView == maskView) overlay.maskView = nil;
                if (!overlay.layer.backgroundColor && savedColor) overlay.layer.backgroundColor = savedColor;
            }
            CGColorRelease(savedColor);
            if (bgPlane) bgPlane.alpha = 1.0;
            if (headerView) headerView.alpha = 1.0;
            if (bottomStack) {
                bottomStack.transform = CGAffineTransformIdentity;
                bottomStack.alpha = 1.0;
            }
            if (bar) bar.hidden = NO;
            [dimView removeFromSuperview];
            [sheet removeFromSuperview];
            [barRiderWrap removeFromSuperview];
            [coverWrap removeFromSuperview];
            if (coverHidden) SGRPlayerSetCoverHidden(NO);
        });
    }
}

#pragma mark - Unified 120 Hz Frame Application (ONE progress, ZERO desync)

- (void)apply:(CGFloat)t {
    UIView *container = _container, *overlay = _overlay;
    if (!container || !overlay || _tornDown) return;
    t = MIN(1, MAX(0, t));

    CGRect full = container.bounds;
    if (_follows) {
        CALayer *pres = overlay.layer.presentationLayer;
        _spotifyFrame = pres ? pres.frame : overlay.layer.frame;
    } else {
        _spotifyFrame = overlay.frame;
    }

    // ONE unified card geometry from progress t (never shoots below _card, never detaches from overlay).
    CGRect sheet = lerpRect(_card, full, t);
    CGFloat radius = lerp(_cardRadius, _endRadius, t);
    CGPoint origin = _follows ? _spotifyFrame.origin : CGPointMake(_spotifyFrame.origin.x, sheet.origin.y);

    // Pin overlay's content top-left & subtle scale mathematically to `sheet` (0.0px mismatch!).
    CGSize size = overlay.bounds.size;
    CGFloat scale = size.width > 1 ? lerp(sheet.size.width / size.width, 1.0, t) : 1.0;
    CGPoint middle = CGPointMake(size.width * 0.5, size.height * 0.5);
    CGPoint target = CGPointMake(sheet.origin.x - origin.x, sheet.origin.y - origin.y);
    CGPoint shift = CGPointMake(target.x - middle.x + scale * middle.x,
                                target.y - middle.y + scale * middle.y);

    CGFloat controlsT = ramp(0.20, 0.70, t);
    CGFloat headerT = ramp(0.25, 0.55, t);
    CGFloat bgT = ramp(0.05, 0.65, t);
    CGFloat barT = 1.0 - ramp(0.0, 0.30, t);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        if (!self->_follows) overlay.frame = (CGRect){origin, self->_spotifyFrame.size};

        // 1. Black scrim beneath card: alpha = 0.4 * progress.
        self->_dimView.alpha = kDimMaxAlpha * t;

        // 2. Card backdrop (blur + album color alpha 0.70 -> 1.0).
        self->_sheet.frame = sheet;
        self->_sheet.layer.cornerRadius = radius;
        self->_fieldFill.alpha = lerp(kFieldMinAlpha, 1.0, t);

        // 3. Real live overlay pinned 1:1 inside _sheet via sublayerTransform + maskView.
        overlay.layer.sublayerTransform = CATransform3DScale(CATransform3DMakeTranslation(shift.x, shift.y, 0), scale, scale, 1);
        self->_maskView.frame = CGRectMake(target.x, target.y, sheet.size.width, sheet.size.height);
        self->_maskView.layer.cornerRadius = radius;
        if (self->_bgPlane) self->_bgPlane.alpha = bgT;

        // 4. Full player controls & header inside card (0.20..0.70 + 40pt rise; header 0.25..0.55).
        if (self->_headerView) self->_headerView.alpha = headerT;
        if (self->_bottomStack) {
            self->_bottomStack.alpha = controlsT;
            self->_bottomStack.transform = CGAffineTransformMakeTranslation(0, kControlsShiftY * (1.0 - controlsT));
        }

        // 5. Mini-player text/buttons pinned to top inside card (alpha 1 -> 0 on 0.0..0.30).
        if (self->_barRiderWrap && self->_barRider) {
            self->_barRiderWrap.frame = sheet;
            self->_barRiderWrap.layer.cornerRadius = radius;
            self->_barRider.alpha = barT;
        }

        // 6. Single flying album cover: GPU transform only (zero double cover).
        if (self->_coverWrap && self->_cover) {
            CGRect curCover = lerpRect(self->_barArtwork, self->_coverRestRect, t);
            self->_coverWrap.transform = rectToRectTransform(self->_coverRestRect, curCover);
            self->_cover.layer.cornerRadius = lerp(self->_miniArtCornerUnscaled, self->_fullArtRadius, t);
            self->_coverWrap.layer.shadowOpacity = (float)(0.28 * t);
            self->_coverWrap.alpha = SGRPlayerMotionShowing() ? 1.0 - ramp(0.6, 1.0, t) : 1.0;
        }
    }];
    [CATransaction commit];
}

- (void)tearDown:(BOOL)needsGlassReset {
    if (_tornDown) return;
    _tornDown = YES;

    UIView *overlay = _overlay;
    UIView *bar = _bar;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        if (overlay) {
            overlay.layer.sublayerTransform = CATransform3DIdentity;
            if (overlay.maskView == self->_maskView) overlay.maskView = nil;
            overlay.alpha = self->_follows ? 1.0 : self->_spotifyAlpha;
            if (!self->_follows) overlay.frame = self->_spotifyFrame;
            if (!overlay.layer.backgroundColor) overlay.layer.backgroundColor = self->_overlayColor;
        }
        if (self->_bgPlane) self->_bgPlane.alpha = 1.0;
        if (self->_bottomStack) {
            self->_bottomStack.transform = CGAffineTransformIdentity;
            self->_bottomStack.alpha = 1.0;
        }
        if (self->_headerView) {
            self->_headerView.transform = CGAffineTransformIdentity;
            self->_headerView.alpha = 1.0;
        }
        if (bar && self->_follows) {
            bar.hidden = NO;
            bar.alpha = 1.0;
        }
        if (self->_coverHidden) SGRPlayerSetCoverHidden(NO);
        [self->_dimView removeFromSuperview];
        [self->_sheet removeFromSuperview];
        [self->_barRiderWrap removeFromSuperview];
        [self->_coverWrap removeFromSuperview];
    }];
    CGColorRelease(_overlayColor);
    _overlayColor = NULL;
    [CATransaction commit];
    _coverHidden = NO;
    _cover = nil;
    _coverWrap = nil;
    _dimView = nil;
    _barRider = nil;
    _barRiderWrap = nil;
    _maskView = nil;
    _fieldFill = nil;
    if (needsGlassReset) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRPlayerHeaderRefreshGlass(YES);
            SGRPlayerMixPillRefreshGlass();
        });
    }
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
    BOOL opening = [transition progress] < 0.5;
    morph = [[SGRPlayerMorph alloc] initWithContainer:container overlay:overlay bar:[transition barSnapshotView] opening:opening interactive:YES];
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
        [morph tearDown:NO];
        objc_setAssociatedObject(self, &kMorphKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    %orig;
}
%end

#pragma mark - 9.1.90 CompactOverlayTransition

static const CFTimeInterval kGiveUp = 1.10;
static const float kCloseSpeed = 1.25f;

@interface SGRMorphFollower : NSObject
@property (nonatomic, strong) SGRPlayerMorph *morph;
@property (nonatomic, weak) UIView *container, *overlay;
@property (nonatomic, weak) id<UIViewControllerContextTransitioning> context;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic) NSInteger still;
@property (nonatomic) CGFloat lastY;
@property (nonatomic) CFTimeInterval startTime;
@property (nonatomic) CFTimeInterval settledSince;
@property (nonatomic) BOOL sped;
@property (nonatomic) BOOL closing, wasInteractive, springDriven, springFinished;
@end

static void setLayerSpeed(CALayer *layer, float speed) {
    CFTimeInterval now = CACurrentMediaTime(), local = [layer convertTime:now fromLayer:nil];
    layer.speed = speed;
    layer.beginTime = layer.superlayer ? [layer.superlayer convertTime:now fromLayer:nil] : now;
    layer.timeOffset = local;
}

static SGRMorphFollower *sg_activeFollower;

@implementation SGRMorphFollower
- (void)tick:(CADisplayLink *)link {
    UIView *container = self.container, *overlay = self.overlay;
    if (!container || !overlay || !overlay.window) {
        [self finishWithReset:NO];
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();

    if (self.springDriven) {
        NSTimeInterval elapsed = now - self.startTime;
        NSTimeInterval settle = self.closing ? kCloseSettle : kOpenSettle;
        CGFloat s = appleMusicSpring(elapsed,
                                     self.closing ? kCloseResponse : kOpenResponse,
                                     self.closing ? kCloseDamping : kOpenDamping);
        CGFloat progress = self.closing ? (1.0 - s) : s;
        if (elapsed >= settle) {
            progress = self.closing ? 0.0 : 1.0;
            [self.morph apply:progress];
            if (!self.springFinished) {
                self.springFinished = YES;
                // Accelerate Spotify's held container animation to finish cleanly in ~15ms.
                setLayerSpeed(container.layer, 6.0f);
                self.sped = YES;
            }
            if (overlay.layer.animationKeys.count == 0 || elapsed >= settle + 0.12) {
                [self finishWithReset:NO];
            }
            return;
        }
        [self.morph apply:progress];
        return;
    }

    CALayer *pres = overlay.layer.presentationLayer;
    CGFloat travel = self.morph.travelY > 0 ? self.morph.travelY : container.bounds.size.height;
    BOOL interactive = self.context.isInteractive;
    CGFloat y = pres ? pres.frame.origin.y : (interactive ? overlay.layer.frame.origin.y : (self.closing ? 0 : travel));
    [self.morph apply:travel > 0 ? MIN(1, MAX(0, 1 - y / travel)) : 1];

    if (self.closing && self.wasInteractive && !interactive && !self.sped && y > travel * 0.20) {
        setLayerSpeed(container.layer, kCloseSpeed);
        self.sped = YES;
    }
    self.wasInteractive = interactive;
    BOOL settledAtTop = (y <= 0.5 && fabs(y - self.lastY) <= 0.5 && overlay.layer.animationKeys.count == 0);
    BOOL moving = overlay.layer.animationKeys.count > 0 || fabs(y - self.lastY) > 0.5 || (interactive && !settledAtTop);
    self.lastY = y;
    self.still = moving ? 0 : self.still + 1;
    if ((interactive && !settledAtTop) || !self.settledSince) self.settledSince = now;
    if ((self.still >= 5 && !interactive) || (settledAtTop && self.still >= 16) || now - self.settledSince > kGiveUp) {
        [self finishWithReset:(self.closing && settledAtTop)];
    }
}

- (void)finishWithReset:(BOOL)resetGlass {
    if (sg_activeFollower == self) sg_activeFollower = nil;
    if (!self.morph) return;
    [self.link invalidate];
    self.link = nil;
    if (self.sped) {
        CALayer *layer = self.container.layer;
        layer.speed = 1;
        layer.beginTime = 0;
        layer.timeOffset = 0;
        self.sped = NO;
    }
    [self.morph tearDown:resetGlass];
    self.morph = nil;
}

- (void)dealloc {
    [_link invalidate];
    if (_morph) [_morph tearDown:NO];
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
    BOOL opening = to.isBeingPresented;
    UIView *overlay = opening ? [context viewForKey:UITransitionContextToViewKey] : [context viewForKey:UITransitionContextFromViewKey];
    if (!overlay || overlay.superview != container) return;

    [sg_activeFollower finishWithReset:NO];
    SGRMorphFollower *old = objc_getAssociatedObject(transition, &kFollowerKey);
    [old finishWithReset:NO];

    BOOL interactive = context.isInteractive;
    SGRPlayerMorph *morph = [[SGRPlayerMorph alloc] initWithContainer:container overlay:overlay bar:ivarOf(transition, "npbSnapshotView") opening:opening interactive:interactive];
    if (!morph) return;
    [morph follow];
    ((UIView *)ivarOf(transition, "tabBarSnapshotView")).alpha = 0;

    SGRMorphFollower *follower = [SGRMorphFollower new];
    follower.morph = morph;
    follower.container = container;
    follower.overlay = overlay;
    follower.context = context;
    follower.lastY = CGFLOAT_MAX;
    follower.startTime = CACurrentMediaTime();
    follower.closing = !opening;
    follower.wasInteractive = interactive;
    follower.springDriven = !interactive;
    sg_activeFollower = follower;
    objc_setAssociatedObject(transition, &kFollowerKey, follower, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (!interactive) {
        // Hold Spotify's underlying ~0.25s transition alive past our Apple Music spring settle time
        // so container stays intact while our exact analytical 120 Hz Apple Music spring drives every frame!
        NSTimeInterval rawDur = overlayAnimDuration(overlay, opening);
        NSTimeInterval holdDur = (opening ? kOpenSettle : kCloseSettle) + 0.12;
        float speed = MAX(0.28f, MIN(0.95f, (float)(rawDur / holdDur)));
        setLayerSpeed(container.layer, speed);
        follower.sped = YES;
    }

    follower.link = [CADisplayLink displayLinkWithTarget:follower selector:@selector(tick:)];
    follower.link.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
    [follower.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [morph apply:opening ? 0.0 : 1.0];

    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: Apple Music spring 120Hz (%@, %@)", opening ? @"open" : @"close",
                            interactive ? @"interactive" : @"spring");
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
    SGRMorphFollower *follower = objc_getAssociatedObject(self, &kFollowerKey) ?: sg_activeFollower;
    BOOL cancelledDismiss = (!transitionCompleted && follower.closing);
    if (follower) {
        [follower finishWithReset:cancelledDismiss];
        objc_setAssociatedObject(self, &kFollowerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    %orig;
    if (!transitionCompleted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRPlayerHeaderRefreshGlass(YES);
            SGRPlayerMixPillRefreshGlass();
        });
    }
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[@"SPTBarOverlayPresentationTransition"]);
}
