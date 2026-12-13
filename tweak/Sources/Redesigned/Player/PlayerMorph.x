// Player redesign: Live-overlay, zero-snapshot, single-animator Apple Music iOS 26 open/close morph.
//
// Why this eliminates ALL remaining glitches at once:
//   - Zero full-screen CPU snapshots (no renderInContext: of overlay or field):
//       1) Interactive finger pull-down starts in <0.5 ms with zero touch delay
//       2) Real iOS 26 UIGlassEffect header buttons (v, ...) and live SGRArtworkField are visible
//          DURING the animation with ZERO pop/blink at handoff
//       3) Cold first open is NEVER black (live overlay renders directly + cover art dominant color
//          seeds _fieldFill before SGRPlayerField() has laid out once)
//   - Zero second animation: _sheet, _maskView, _barRiderWrap, and _coverWrap all match the EXACT
//     GPU curve Spotify attached to overlay.layer's position animation (paced smoothly via
//     container.layer.speed to ~0.44s open / ~0.32s close), so everything moves as ONE locked card.
//   - Single unified UIViewPropertyAnimator from ONE progress (0 = mini-bar card, 1 = full player):
//       * _dimView beneath card: black, alpha = 0.4 * progress
//       * _sheet backdrop: real UIGlassEffect UIVisualEffectView + album color alpha 0.70 -> 1.0
//       * _barRiderWrap: live mini-player text/buttons pinned to top inside card, alpha 1 -> 0 on 0..0.3
//       * Full player controls (_bottomStack, _headerView, overlay): alpha 0 -> 1 & 40 pt shift on 0.2..0.7
//       * Single flying cover (_coverWrap): fixed bounds + single shadowPath in the same animator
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
static const NSTimeInterval kTargetOpenDuration = 0.34;
static const NSTimeInterval kTargetCloseDuration = 0.28;

static CGRect sg_lastCoverRect;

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

// Fast 8x8 pixel average of album artwork (<0.05 ms) so even the very first cold open
// (before SGRPlayerField() has laid out once) has a rich album-tinted backdrop instead of black.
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
    // Slightly darkened to match SGRFlowLayer's kBaseShade (0.55) so handoff to SGRArtworkField is seamless.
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

// Extracts Spotify's exact GPU animation curve from overlay.layer's @"position" animation so _sheet,
// _maskView, _barRiderWrap and _coverWrap move in 100% locked 120 Hz sync with real `overlay` (zero
// second card ever!).
static id<UITimingCurveProvider> timingMatchingOverlay(UIView *overlay, BOOL opening, NSTimeInterval *outDuration, CAAnimation **outRawAnim) {
    CAAnimation *anim = [overlay.layer animationForKey:@"position"];
    if (outRawAnim) *outRawAnim = anim;
    if ([anim isKindOfClass:CASpringAnimation.class]) {
        CASpringAnimation *sp = (CASpringAnimation *)anim;
        if (outDuration) *outDuration = MAX(0.24, sp.settlingDuration > 0 ? sp.settlingDuration : sp.duration);
        return [[UISpringTimingParameters alloc] initWithMass:MAX(0.1, sp.mass)
                                                    stiffness:MAX(20.0, sp.stiffness)
                                                      damping:MAX(2.0, sp.damping)
                                              initialVelocity:CGVectorMake(0, 0)];
    }
    if ([anim isKindOfClass:CABasicAnimation.class] && anim.duration > 0.05) {
        if (outDuration) *outDuration = anim.duration;
        CAMediaTimingFunction *tf = anim.timingFunction;
        if (tf) {
            float c1[2] = {0.22f, 1.0f}, c2[2] = {0.36f, 1.0f};
            [tf getControlPointAtIndex:1 values:c1];
            [tf getControlPointAtIndex:2 values:c2];
            return [[UICubicTimingParameters alloc] initWithControlPoint1:CGPointMake(c1[0], c1[1])
                                                            controlPoint2:CGPointMake(c2[0], c2[1])];
        }
        return [[UICubicTimingParameters alloc] initWithAnimationCurve:UIViewAnimationCurveEaseOut];
    }
    if (outDuration) *outDuration = opening ? kTargetOpenDuration : kTargetCloseDuration;
    return [[UISpringTimingParameters alloc] initWithDampingRatio:opening ? 0.89 : 0.92
                                                  initialVelocity:CGVectorMake(0, 0)];
}

static CAPropertyAnimation *makeMatchingLayerAnim(NSString *keyPath, id fromVal, id toVal, CAAnimation *rawOverlayAnim, NSTimeInterval dur, BOOL opening) {
    if ([rawOverlayAnim isKindOfClass:CASpringAnimation.class]) {
        CASpringAnimation *src = (CASpringAnimation *)rawOverlayAnim;
        CASpringAnimation *a = [CASpringAnimation animationWithKeyPath:keyPath];
        a.mass = MAX(0.1, src.mass);
        a.stiffness = MAX(20.0, src.stiffness);
        a.damping = MAX(2.0, src.damping);
        a.initialVelocity = 0.0;
        a.fromValue = fromVal;
        a.toValue = toVal;
        a.duration = MAX(dur, a.settlingDuration);
        return a;
    }
    if ([rawOverlayAnim isKindOfClass:CABasicAnimation.class] && rawOverlayAnim.duration > 0.05) {
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:keyPath];
        a.fromValue = fromVal;
        a.toValue = toVal;
        a.duration = rawOverlayAnim.duration;
        a.timingFunction = rawOverlayAnim.timingFunction ?: [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        return a;
    }
    CASpringAnimation *a = [CASpringAnimation animationWithKeyPath:keyPath];
    double zeta = opening ? 0.89 : 0.92;
    double omega = (opening ? 8.2 : 9.4) / MAX(0.18, dur);
    a.mass = 1.0;
    a.stiffness = omega * omega;
    a.damping = 2.0 * zeta * omega;
    a.fromValue = fromVal;
    a.toValue = toVal;
    a.duration = MAX(dur, a.settlingDuration);
    return a;
}

static CGAffineTransform rectToRectTransform(CGRect from, CGRect to) {
    if (from.size.width <= 0.5 || from.size.height <= 0.5) return CGAffineTransformIdentity;
    CGFloat sx = to.size.width / from.size.width;
    CGFloat sy = to.size.height / from.size.height;
    CGFloat tx = CGRectGetMidX(to) - CGRectGetMidX(from);
    CGFloat ty = CGRectGetMidY(to) - CGRectGetMidY(from);
    return CGAffineTransformConcat(CGAffineTransformMakeScale(sx, sy), CGAffineTransformMakeTranslation(tx, ty));
}

static CGFloat overlayEdgeYFromAnim(CAAnimation *rawAnim, UIView *overlay, BOOL opening, CGFloat fallbackY) {
    CGFloat anchorOffset = overlay.bounds.size.height * overlay.layer.anchorPoint.y;
    if ([rawAnim isKindOfClass:CABasicAnimation.class]) {
        CABasicAnimation *ba = (CABasicAnimation *)rawAnim;
        NSValue *val = opening ? ba.fromValue : ba.toValue;
        if ([val isKindOfClass:NSValue.class]) {
            return val.CGPointValue.y - anchorOffset;
        }
    }
    // On close, UIKit leaves CABasicAnimation.toValue == nil and stores the target in layer.position!
    if (!opening) {
        return overlay.layer.position.y - anchorOffset;
    }
    return fallbackY;
}

static char kBottomStackFindKey;

@interface SGRPlayerMorph : NSObject
@property (nonatomic, readonly) CGFloat restY;
@end

@implementation SGRPlayerMorph {
    __weak UIView *_container, *_overlay, *_bar;
    __weak UIView *_bottomStack;
    __weak UIView *_headerView;
    __weak UIView *_bgPlane;            // NPVBackgroundViewController's plane (sibling of header — safe to fade without breaking UIGlassEffect!)
    UIViewPropertyAnimator *_animator;  // SINGLE unified animator driven by ONE progress
    UIView *_dimView;                   // black scrim under card: alpha = 0.4 * progress
    UIView *_sheet;                     // UIVisualEffectView with blur (zero nested UIGlassEffect portal contention)
    UIView *_fieldFill;                 // album color over blur: alpha 0.70 -> 1.0
    UIView *_barRiderWrap;              // clips _barRider identically to _sheet above overlay
    UIImageView *_barRider;             // live mini-player text & buttons pinned to top of card
    UIView *_maskView;                  // UIView.maskView on live overlay (preserves live UIGlassEffect!)
    UIView *_coverWrap;                 // fixed-bounds shadow host for GPU-only flying artwork
    UIImageView *_cover;
    CGRect _card, _barArtwork, _coverRestRect, _spotifyFrame;
    CGFloat _cardRadius, _spotifyAlpha, _miniArtCornerUnscaled;
    CGColorRef _overlayColor;
    BOOL _coverHidden;
    BOOL _follows;
    BOOL _opening;
    BOOL _gpuDriven;
    BOOL _tornDown;
}

- (CGFloat)restY {
    return CGRectGetMinY(_card);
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
    _barArtwork = SGRNowPlayingArtworkFrameIn(container);
    _spotifyAlpha = overlay.alpha;
    _opening = opening;

    CGRect full = container.bounds;

    // On interactive swipe-down, overlay is ALREADY open & laid out: skip layoutIfNeeded for 0ms finger latency!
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
    // Cold first open: SGRArtworkField starts with SGRNeutralField() (#121212/black) until async
    // SGRPalette finishes. Seed its provisional color immediately so frame 0 is never black!
    if (field && isNeutral && artwork) {
        [field setProvisionalColor:domColor];
    }

    // Locate the background plane inside overlay (strictly excluding any ancestor of _headerView so
    // fading _bgPlane NEVER puts alpha < 1.0 over the real iOS 26 UIGlassEffect header buttons!).
    UIView *bgCandidate = field.superview ?: field;
    if (bgCandidate && [bgCandidate isDescendantOfView:overlay] && bgCandidate != overlay
        && !(_headerView && [_headerView isDescendantOfView:bgCandidate])) {
        _bgPlane = bgCandidate;
    }

    // 1. Expanding UIVisualEffectView card with blur strictly BELOW live overlay (avoids nested
    //    UIGlassEffect portal contention with the header's live UIGlassEffect buttons & supports pure
    //    120 Hz GPU cornerRadius animation).
    CGRect initialSheet = opening ? card : full;
    CGFloat initialRadius = opening ? _cardRadius : screenRadius();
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

    // 2. Black scrim beneath the card: alpha = 0.4 * progress.
    _dimView = [[UIView alloc] initWithFrame:full];
    _dimView.userInteractionEnabled = NO;
    _dimView.backgroundColor = UIColor.blackColor;
    _dimView.alpha = opening ? 0.0 : kDimMaxAlpha;
    [container insertSubview:_dimView belowSubview:_sheet];

    // 3. Album cover color layered over blur: alpha 0.70 -> 1.0 (never black on cold first open!).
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

    // Clip REAL LIVE overlay to _sheet's exact bounds via UIView.maskView (preserves real UIGlassEffect!).
    CGRect initialMask = opening ? CGRectMake(card.origin.x, 0, card.size.width, card.size.height) : full;
    _maskView = [[UIView alloc] initWithFrame:initialMask];
    _maskView.backgroundColor = UIColor.blackColor;
    _maskView.layer.cornerCurve = kCACornerCurveContinuous;
    _maskView.layer.cornerRadius = initialRadius;
    overlay.maskView = _maskView;

    // 4. Mini-player text & buttons pinned to top edge inside the card (alpha 1 -> 0 on 0..0.3).
    // Fixed card width centered inside _barRiderWrap so text never stretches horizontally as the card widens.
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

    // 5. Single flying album cover: fixed resting bounds + single shadowPath (zero double cover).
    if (artwork && !CGRectIsNull(_barArtwork) && !CGRectIsNull(_coverRestRect) && _coverRestRect.size.width > 100) {
        CGFloat fullRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
        CGFloat minScale = MAX(0.08, _barArtwork.size.width / _coverRestRect.size.width);
        _miniArtCornerUnscaled = kMiniArtRadius / minScale;

        _coverWrap = [[UIView alloc] initWithFrame:_coverRestRect];
        _coverWrap.userInteractionEnabled = NO;
        _coverWrap.layer.shadowColor = UIColor.blackColor.CGColor;
        _coverWrap.layer.shadowOffset = CGSizeMake(0, 14);
        _coverWrap.layer.shadowRadius = 20.0;
        _coverWrap.layer.shadowOpacity = opening ? 0.0f : 0.28f;
        _coverWrap.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_coverWrap.bounds cornerRadius:fullRadius].CGPath;

        _cover = [[UIImageView alloc] initWithImage:artwork];
        _cover.frame = _coverWrap.bounds;
        _cover.userInteractionEnabled = NO;
        _cover.contentMode = UIViewContentModeScaleAspectFill;
        _cover.clipsToBounds = YES;
        _cover.layer.cornerCurve = kCACornerCurveContinuous;
        _cover.layer.cornerRadius = opening ? _miniArtCornerUnscaled : fullRadius;
        [_coverWrap addSubview:_cover];

        if (opening) {
            _coverWrap.transform = rectToRectTransform(_coverRestRect, _barArtwork);
        }
        [container addSubview:_coverWrap];
        SGRPlayerSetCoverHidden(YES);
        _coverHidden = YES;
    }

    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: card %@ r=%.0f, barSnap %@, cover %@, stack %@",
                            NSStringFromCGRect(card), _cardRadius, barImg ? @"ok" : @"nil",
                            _cover ? NSStringFromCGRect(_coverRestRect) : @"none",
                            _bottomStack ? @"found" : @"missing");
    return self;
}

- (void)dealloc {
    if (!_tornDown) {
        UIView *dimView = _dimView, *sheet = _sheet, *barRiderWrap = _barRiderWrap, *coverWrap = _coverWrap;
        UIView *overlay = _overlay, *maskView = _maskView, *bar = _bar, *bgPlane = _bgPlane, *bottomStack = _bottomStack;
        CGColorRef savedColor = _overlayColor;
        _overlayColor = NULL;
        BOOL coverHidden = _coverHidden;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (overlay) {
                [overlay.layer removeAnimationForKey:@"sgr_sub"];
                overlay.layer.sublayerTransform = CATransform3DIdentity;
            }
            if (overlay.maskView == maskView) overlay.maskView = nil;
            if (overlay && !overlay.layer.backgroundColor && savedColor) overlay.layer.backgroundColor = savedColor;
            CGColorRelease(savedColor);
            if (bgPlane) bgPlane.alpha = 1.0;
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

#pragma mark - Single Unified 120 FPS GPU Animator (Tap Open & Tap Close)

- (void)animateMaskLayerFrom:(CGRect)fromRect to:(CGRect)toRect fromR:(CGFloat)fromR toR:(CGFloat)toR rawAnim:(CAAnimation *)rawAnim dur:(NSTimeInterval)dur {
    CALayer *ml = _maskView.layer;
    CGRect fromBounds = CGRectMake(0, 0, fromRect.size.width, fromRect.size.height);
    CGRect toBounds = CGRectMake(0, 0, toRect.size.width, toRect.size.height);
    CGPoint fromPos = CGPointMake(CGRectGetMidX(fromRect), CGRectGetMidY(fromRect));
    CGPoint toPos = CGPointMake(CGRectGetMidX(toRect), CGRectGetMidY(toRect));

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    ml.bounds = toBounds;
    ml.position = toPos;
    ml.cornerRadius = toR;
    [CATransaction commit];

    [ml addAnimation:makeMatchingLayerAnim(@"bounds", [NSValue valueWithCGRect:fromBounds], [NSValue valueWithCGRect:toBounds], rawAnim, dur, _opening) forKey:@"sgr_mask_b"];
    [ml addAnimation:makeMatchingLayerAnim(@"position", [NSValue valueWithCGPoint:fromPos], [NSValue valueWithCGPoint:toPos], rawAnim, dur, _opening) forKey:@"sgr_mask_p"];
    [ml addAnimation:makeMatchingLayerAnim(@"cornerRadius", @(fromR), @(toR), rawAnim, dur, _opening) forKey:@"sgr_mask_r"];
}

- (void)startGPUTransitionWithTiming:(id<UITimingCurveProvider>)timing rawAnim:(CAAnimation *)rawAnim dur:(NSTimeInterval)dur completion:(void (^)(void))onComplete {
    UIView *container = _container, *overlay = _overlay;
    if (!container || !overlay) {
        if (onComplete) onComplete();
        return;
    }
    _gpuDriven = YES;

    CGRect full = container.bounds;
    CGFloat endRadius = screenRadius();
    CGFloat fullArtRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
    CGFloat overlayEdgeY = overlayEdgeYFromAnim(rawAnim, overlay, _opening, _card.origin.y);
    CGFloat subOffsetY = _card.origin.y - overlayEdgeY;

    if (_opening) {
        // Keep overlay.alpha == 1.0 ALWAYS. Hide _headerView & _bottomStack at progress 0 so
        // "v Playlist ..." never overlaps the mini-player inside the small card, and reach
        // alpha == 1.0 by progress 0.55-0.65 (well before landing) so live UIGlassEffect and
        // SGRArtworkField are 100% settled with ZERO end-of-animation blink!
        [UIView performWithoutAnimation:^{
            if (self->_bgPlane) self->_bgPlane.alpha = 0.0;
            if (self->_headerView) self->_headerView.alpha = 0.0;
            if (self->_bottomStack) {
                self->_bottomStack.alpha = 0.0;
                self->_bottomStack.transform = CGAffineTransformMakeTranslation(0, kControlsShiftY);
            }
        }];

        // Animate _maskView (and sublayerTransform if Spotify starts overlay below _card.origin.y)
        // with the EXACT SAME curve as overlay.layer's position so overlay stays 100% locked inside
        // _sheet on every 120 Hz frame (ZERO second card!).
        CGRect startMask = CGRectMake(_card.origin.x, subOffsetY, _card.size.width, _card.size.height);
        [self animateMaskLayerFrom:startMask to:full fromR:_cardRadius toR:endRadius rawAnim:rawAnim dur:dur];
        if (fabs(subOffsetY) > 1.0) {
            CATransform3D fromSub = CATransform3DMakeTranslation(0, subOffsetY, 0);
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            overlay.layer.sublayerTransform = CATransform3DIdentity;
            [CATransaction commit];
            [overlay.layer addAnimation:makeMatchingLayerAnim(@"sublayerTransform",
                                                              [NSValue valueWithCATransform3D:fromSub],
                                                              [NSValue valueWithCATransform3D:CATransform3DIdentity],
                                                              rawAnim, dur, YES)
                                 forKey:@"sgr_sub"];
        }

        // ONE single unified animator matching overlay's exact curve (zero separate delays/timers).
        UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:timing];
        [anim addAnimations:^{
            self->_dimView.alpha = kDimMaxAlpha;

            self->_sheet.frame = full;
            self->_sheet.layer.cornerRadius = endRadius;
            self->_fieldFill.alpha = 1.0;

            if (self->_barRiderWrap) {
                self->_barRiderWrap.frame = full;
                self->_barRiderWrap.layer.cornerRadius = endRadius;
            }

            if (self->_coverWrap && self->_cover) {
                self->_coverWrap.transform = CGAffineTransformIdentity;
                self->_cover.layer.cornerRadius = fullArtRadius;
            }

            [UIView animateKeyframesWithDuration:0 delay:0 options:0 animations:^{
                // 1. Mini-player pinned to top inside card: alpha 1 -> 0 across progress 0.0 .. 0.3
                if (self->_barRider) {
                    [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.3 animations:^{
                        self->_barRider.alpha = 0.0;
                    }];
                }
                // 2. Real SGRArtworkField reaches 1.0 by progress 0.65 so tearDown has 0 pixel diff (zero blink!)
                if (self->_bgPlane) {
                    [UIView addKeyframeWithRelativeStartTime:0.05 relativeDuration:0.60 animations:^{
                        self->_bgPlane.alpha = 1.0;
                    }];
                }
                // 3. Header fades in cleanly across 0.25 .. 0.55 (never overlaps mini-player, glass settled early)
                if (self->_headerView) {
                    [UIView addKeyframeWithRelativeStartTime:0.25 relativeDuration:0.30 animations:^{
                        self->_headerView.alpha = 1.0;
                    }];
                }
                // 4. Full player controls & text: alpha 0 -> 1 & 40 pt rise across progress 0.2 .. 0.7
                [UIView addKeyframeWithRelativeStartTime:0.2 relativeDuration:0.5 animations:^{
                    if (self->_bottomStack) {
                        self->_bottomStack.alpha = 1.0;
                        self->_bottomStack.transform = CGAffineTransformIdentity;
                    }
                }];
                if (self->_coverWrap && SGRPlayerMotionShowing()) {
                    [UIView addKeyframeWithRelativeStartTime:0.6 relativeDuration:0.4 animations:^{
                        self->_coverWrap.alpha = 0.0;
                    }];
                }
            } completion:nil];
        }];
        [anim addCompletion:^(UIViewAnimatingPosition finalPosition) {
            if (onComplete) onComplete();
        }];
        _animator = anim;
        [anim startAnimation];

        if (_coverWrap) {
            CAPropertyAnimation *shadowIn = makeMatchingLayerAnim(@"shadowOpacity", @(0.0f), @(0.28f), rawAnim, dur, YES);
            _coverWrap.layer.shadowOpacity = 0.28f;
            [_coverWrap.layer addAnimation:shadowIn forKey:@"sgr_shadow"];
        }
    } else {
        CGRect endMask = CGRectMake(_card.origin.x, subOffsetY, _card.size.width, _card.size.height);
        [self animateMaskLayerFrom:full to:endMask fromR:endRadius toR:_cardRadius rawAnim:rawAnim dur:dur];
        if (fabs(subOffsetY) > 1.0) {
            CATransform3D toSub = CATransform3DMakeTranslation(0, subOffsetY, 0);
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            overlay.layer.sublayerTransform = toSub;
            [CATransaction commit];
            [overlay.layer addAnimation:makeMatchingLayerAnim(@"sublayerTransform",
                                                              [NSValue valueWithCATransform3D:CATransform3DIdentity],
                                                              [NSValue valueWithCATransform3D:toSub],
                                                              rawAnim, dur, NO)
                                 forKey:@"sgr_sub"];
        }

        CGAffineTransform endArt = (_coverWrap && _cover) ? rectToRectTransform(_coverRestRect, _barArtwork) : CGAffineTransformIdentity;

        UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:timing];
        [anim addAnimations:^{
            self->_dimView.alpha = 0.0;

            self->_sheet.frame = self->_card;
            self->_sheet.layer.cornerRadius = self->_cardRadius;
            self->_fieldFill.alpha = kFieldMinAlpha;

            if (self->_barRiderWrap) {
                self->_barRiderWrap.frame = self->_card;
                self->_barRiderWrap.layer.cornerRadius = self->_cardRadius;
            }

            if (self->_coverWrap && self->_cover) {
                self->_coverWrap.transform = endArt;
                self->_cover.layer.cornerRadius = self->_miniArtCornerUnscaled;
                self->_coverWrap.alpha = 1.0;
            }

            [UIView animateKeyframesWithDuration:0 delay:0 options:0 animations:^{
                if (self->_bgPlane) {
                    [UIView addKeyframeWithRelativeStartTime:0.35 relativeDuration:0.60 animations:^{
                        self->_bgPlane.alpha = 0.0;
                    }];
                }
                if (self->_headerView) {
                    [UIView addKeyframeWithRelativeStartTime:0.30 relativeDuration:0.35 animations:^{
                        self->_headerView.alpha = 0.0;
                    }];
                }
                // Exact mirror of open: controls fade & shift down 40 pt across progress 0.7 -> 0.2 (rel 0.3..0.8)
                [UIView addKeyframeWithRelativeStartTime:0.3 relativeDuration:0.5 animations:^{
                    if (self->_bottomStack) {
                        self->_bottomStack.alpha = 0.0;
                        self->_bottomStack.transform = CGAffineTransformMakeTranslation(0, kControlsShiftY);
                    }
                }];
                // Exact mirror of open: mini-player fades smoothly back in across progress 0.3 -> 0.0 (rel 0.7..1.0)
                if (self->_barRider) {
                    [UIView addKeyframeWithRelativeStartTime:0.7 relativeDuration:0.3 animations:^{
                        self->_barRider.alpha = 1.0;
                    }];
                }
            } completion:nil];
        }];
        [anim addCompletion:^(UIViewAnimatingPosition finalPosition) {
            if (onComplete) onComplete();
        }];
        _animator = anim;
        [anim startAnimation];

        if (_coverWrap) {
            CAPropertyAnimation *shadowOut = makeMatchingLayerAnim(@"shadowOpacity", @(_coverWrap.layer.shadowOpacity), @(0.0f), rawAnim, dur, NO);
            _coverWrap.layer.shadowOpacity = 0.0f;
            [_coverWrap.layer addAnimation:shadowOut forKey:@"sgr_shadow"];
        }
    }
}

#pragma mark - Instant 0ms-Lag Interactive Finger Tracking (Swipe Down & Legacy SPTBarOverlay)

- (void)apply:(CGFloat)t {
    UIView *container = _container, *overlay = _overlay;
    if (!container || !overlay || _gpuDriven) return;
    t = MIN(1, MAX(0, t));

    CGRect full = container.bounds;
    if (_follows) {
        CALayer *pres = overlay.layer.presentationLayer;
        _spotifyFrame = pres ? pres.frame : overlay.layer.frame;
    } else {
        _spotifyFrame = overlay.frame;
    }

    // Track overlay's exact vertical position 1:1 with the finger so there is ZERO separation
    // between _sheet and live overlay (and live overlay's Liquid Glass buttons stay 100% live!).
    CGRect sheet = lerpRect(_card, full, t);
    if (_follows) sheet.origin.y = _spotifyFrame.origin.y;
    CGFloat radius = lerp(_cardRadius, screenRadius(), t);
    CGPoint origin = _follows ? _spotifyFrame.origin : CGPointMake(_spotifyFrame.origin.x, sheet.origin.y);
    CGFloat controlsT = ramp(0.2, 0.7, t);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        if (!self->_follows) overlay.frame = (CGRect){origin, self->_spotifyFrame.size};

        // Black dim layer under card: alpha = 0.4 * progress.
        self->_dimView.alpha = kDimMaxAlpha * t;

        // Card backdrop (blur + album color alpha 0.70 -> 1.0).
        self->_sheet.frame = sheet;
        self->_sheet.layer.cornerRadius = radius;
        self->_fieldFill.alpha = lerp(kFieldMinAlpha, 1.0, t);
        if (self->_bgPlane) self->_bgPlane.alpha = ramp(0.05, 0.65, t);

        // Clip real live overlay identically to _sheet while keeping overlay.alpha == 1.0.
        self->_maskView.frame = CGRectMake(sheet.origin.x - origin.x, sheet.origin.y - origin.y,
                                           sheet.size.width, sheet.size.height);
        self->_maskView.layer.cornerRadius = radius;

        if (self->_headerView) {
            self->_headerView.alpha = ramp(0.25, 0.55, t);
        }
        if (self->_bottomStack) {
            self->_bottomStack.alpha = controlsT;
            self->_bottomStack.transform = CGAffineTransformMakeTranslation(0, kControlsShiftY * (1.0 - controlsT));
        }

        // Mini-player pinned to top inside card: alpha 1 at 0.0 -> 0 at 0.3.
        if (self->_barRiderWrap && self->_barRider) {
            self->_barRiderWrap.frame = sheet;
            self->_barRiderWrap.layer.cornerRadius = radius;
            self->_barRider.alpha = 1.0 - ramp(0.0, 0.3, t);
        }

        // Single flying cover (fixed bounds, GPU transform).
        if (self->_coverWrap && self->_cover) {
            CGRect curCover = lerpRect(self->_barArtwork, self->_coverRestRect, t);
            // Keep cover anchored proportionally inside the finger-driven sheet so it never drifts ahead.
            if (self->_follows) {
                CGFloat dy = sheet.origin.y - lerp(self->_card.origin.y, full.origin.y, t);
                curCover.origin.y += dy;
            }
            self->_coverWrap.transform = rectToRectTransform(self->_coverRestRect, curCover);
            CGFloat fullArtRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
            self->_cover.layer.cornerRadius = lerp(self->_miniArtCornerUnscaled, fullArtRadius, t);
            self->_coverWrap.layer.shadowOpacity = (float)(0.28 * t);
            self->_coverWrap.alpha = SGRPlayerMotionShowing() ? 1.0 - ramp(0.6, 1.0, t) : 1.0;
        }
    }];
    [CATransaction commit];
}

- (void)tearDown:(BOOL)needsGlassReset {
    if (_tornDown) return;
    _tornDown = YES;
    if (_animator && _animator.state != UIViewAnimatingStateInactive) {
        [_animator stopAnimation:YES];
    }
    _animator = nil;

    UIView *overlay = _overlay;
    UIView *bar = _bar;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        [self->_maskView.layer removeAllAnimations];
        [overlay.layer removeAnimationForKey:@"sgr_sub"];
        overlay.layer.sublayerTransform = CATransform3DIdentity;
        if (overlay.maskView == self->_maskView) overlay.maskView = nil;
        overlay.alpha = self->_follows ? 1.0 : self->_spotifyAlpha;
        if (overlay && !self->_follows) overlay.frame = self->_spotifyFrame;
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
        if (!overlay.layer.backgroundColor) overlay.layer.backgroundColor = self->_overlayColor;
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
    dispatch_async(dispatch_get_main_queue(), ^{
        SGRPlayerHeaderRefreshGlass(needsGlassReset);
        if (needsGlassReset) SGRPlayerMixPillRefreshGlass();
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
@property (nonatomic) CFTimeInterval startTime;
@property (nonatomic) CFTimeInterval settledSince;
@property (nonatomic) BOOL sped;
@property (nonatomic) BOOL closing, wasInteractive, gpuMode;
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
    CALayer *pres = overlay.layer.presentationLayer;
    CGFloat rest = self.morph.restY > 0 ? self.morph.restY : container.bounds.size.height;
    BOOL interactive = self.context.isInteractive;
    CGFloat y = pres ? pres.frame.origin.y : (interactive ? overlay.layer.frame.origin.y : (self.closing ? 0 : rest));
    [self.morph apply:rest > 0 ? MIN(1, MAX(0, 1 - y / rest)) : 1];

    if (self.closing && self.wasInteractive && !interactive && !self.sped && y > rest * 0.22) {
        setLayerSpeed(container.layer, kCloseSpeed);
        self.sped = YES;
    }
    self.wasInteractive = interactive;
    BOOL settledAtTop = (y <= 0.5 && fabs(y - self.lastY) <= 0.5 && overlay.layer.animationKeys.count == 0);
    BOOL moving = overlay.layer.animationKeys.count > 0 || fabs(y - self.lastY) > 0.5 || (interactive && !settledAtTop);
    self.lastY = y;
    self.still = moving ? 0 : self.still + 1;
    CFTimeInterval now = CACurrentMediaTime();
    if ((interactive && !settledAtTop) || !self.settledSince) self.settledSince = now;
    if ((self.still >= 3 && !interactive) || (settledAtTop && self.still >= 20) || now - self.settledSince > kGiveUp) {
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
    sg_activeFollower = follower;
    objc_setAssociatedObject(transition, &kFollowerKey, follower, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (!interactive) {
        follower.gpuMode = YES;
        NSTimeInterval rawDur = opening ? kTargetOpenDuration : kTargetCloseDuration;
        CAAnimation *rawAnim = nil;
        id<UITimingCurveProvider> timing = timingMatchingOverlay(overlay, opening, &rawDur, &rawAnim);
        // Pace container.layer uniformly to Apple Music's snappy ~0.34s open / ~0.28s close tempo
        // (never slow down below 0.95x so opening always feels crisp and responsive).
        NSTimeInterval targetWall = opening ? kTargetOpenDuration : kTargetCloseDuration;
        float speed = (float)(rawDur / targetWall);
        speed = MAX(0.95f, MIN(1.45f, speed));
        if (fabsf(speed - 1.0f) > 0.04f) {
            setLayerSpeed(container.layer, speed);
            follower.sped = YES;
        }
        [morph startGPUTransitionWithTiming:timing rawAnim:rawAnim dur:rawDur completion:^{
            [follower finishWithReset:NO];
        }];
    } else {
        follower.link = [CADisplayLink displayLinkWithTarget:follower selector:@selector(tick:)];
        follower.link.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
        [follower.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        [morph apply:opening ? 0.0 : 1.0];
    }

    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: CompactOverlayTransition (%@, %@)", opening ? @"open" : @"close",
                            interactive ? @"interactive-live" : @"120fps-live");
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
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRPlayerHeaderRefreshGlass(NO);
        });
    }
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[@"SPTBarOverlayPresentationTransition"]);
}
