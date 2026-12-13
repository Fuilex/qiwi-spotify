// Player redesign: True 120 FPS GPU-driven Apple Music iOS 26 Liquid Glass open/close morph.
//
// Architecture for locked 120 Hz ProMotion fluidity:
//   - Tap-to-open and tap-to-close run 100% on Core Animation's GPU Render Server via
//     UIViewPropertyAnimator + UISpringTimingParameters + CASpringAnimation (ZERO per-frame
//     CADisplayLink CPU layout, ZERO per-frame SGShapeGlass rebuilds, ZERO per-frame shadowPath
//     re-rasterization).
//   - The expanding real iOS 26 Liquid Glass sheet (_sheet) and overlay's UIView.maskView match
//     Spotify's exact GPU position spring on overlay.layer so the player content stays 1:1 aligned
//     with the rising glass card with ZERO horizontal seam and ZERO 1-frame presentationLayer lag.
//   - Flying artwork (_coverWrap) keeps fixed bounds + a single pre-built shadowPath and animates
//     exclusively via GPU CGAffineTransform + cornerRadius + shadowOpacity.
//   - Lower player stack (npv.bottomStackView: title/artist, scrubber, controls, volume, footer)
//     flies smoothly UP from below with a silky GPU spring + gentle per-row waterfall cascade via
//     sublayerTransform (never fighting PlayerFooter.x's row transforms).
//   - Interactive finger pull-down uses a lightweight 120 Hz tracker with GPU-only transforms and
//     triggers a safe 2-frame UIGlassEffect portal refresh only if the pull is cancelled.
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
    for (UIView *sub in bar.subviews.reverseObjectEnumerator) {
        if ([sub isKindOfClass:UIImageView.class] && ((UIImageView *)sub).image) {
            return ((UIImageView *)sub).image;
        }
    }
    return nil;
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

// Reads the exact GPU timing curve Spotify attached to overlay.layer's position animation so our
// Liquid Glass sheet and mask travel in 100% locked 120 Hz GPU sync with overlay.
static id<UITimingCurveProvider> timingMatchingOverlay(UIView *overlay, BOOL opening, NSTimeInterval *outDuration) {
    CAAnimation *anim = [overlay.layer animationForKey:@"position"];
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
    if (outDuration) *outDuration = opening ? 0.44 : 0.30;
    return [[UISpringTimingParameters alloc] initWithMass:1.0
                                                stiffness:opening ? 260.0 : 360.0
                                                  damping:opening ? 29.0 : 34.0
                                          initialVelocity:CGVectorMake(0, 0)];
}

static CGAffineTransform rectToRectTransform(CGRect from, CGRect to) {
    if (from.size.width <= 0.5 || from.size.height <= 0.5) return CGAffineTransformIdentity;
    CGFloat sx = to.size.width / from.size.width;
    CGFloat sy = to.size.height / from.size.height;
    CGFloat tx = CGRectGetMidX(to) - CGRectGetMidX(from);
    CGFloat ty = CGRectGetMidY(to) - CGRectGetMidY(from);
    return CGAffineTransformConcat(CGAffineTransformMakeScale(sx, sy), CGAffineTransformMakeTranslation(tx, ty));
}

static char kBottomStackFindKey;

@interface SGRPlayerMorph : NSObject
@property (nonatomic, readonly) CGFloat restY;
@end

@implementation SGRPlayerMorph {
    __weak UIView *_container, *_overlay, *_bar;
    __weak UIView *_bottomStack;
    __weak UIView *_headerView;
    NSMutableArray<UIView *> *_staggerRows;
    NSMutableArray<UIViewPropertyAnimator *> *_animators;
    UIView *_sheet;               // real UIGlassEffect UIVisualEffectView (or solid under Reduce Transparency)
    UIView *_fieldFill;           // album-colored backdrop blooming inside _sheet
    UIImageView *_barRider;       // mini-player bar snapshot image (legacy SPTBarOverlayPresentationTransition)
    UIView *_barMaskView;         // masks out mini-cover so flying artwork never doubles up
    UIView *_maskView;            // UIView.maskView on overlay (safe for iOS 26 UIGlassEffect)
    UIView *_coverWrap;           // fixed-bounds shadow host for GPU-only flying artwork
    UIImageView *_cover;
    CGRect _card, _barArtwork, _barRest, _barOrigFrame, _coverRestRect, _spotifyFrame;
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
    if (_barRider) _bar.hidden = YES;
}

- (instancetype)initWithContainer:(UIView *)container overlay:(UIView *)overlay bar:(UIView *)bar barRest:(CGRect)barRest opening:(BOOL)opening {
    CGFloat radius = 0;
    CGRect card = SGRNowPlayingCardFrameIn(container, &radius);
    if (CGRectIsNull(card) || CGRectIsEmpty(card)) return nil;
    if (!(self = [super init])) return nil;
    _container = container;
    _overlay = overlay;
    _bar = bar;
    _barRest = barRest;
    _barOrigFrame = bar ? bar.frame : CGRectZero;
    _card = card;
    _cardRadius = radius > 0 ? radius : 26;
    _barArtwork = SGRNowPlayingArtworkFrameIn(container);
    _spotifyAlpha = overlay.alpha;
    _opening = opening;
    _animators = [NSMutableArray array];
    _staggerRows = [NSMutableArray array];

    // Pre-lay out overlay synchronously before Frame 0 so cover, bottomStack & header have exact
    // frames on the very first open and zero layout work ever happens during the 120 Hz flight.
    [UIView performWithoutAnimation:^{
        [overlay layoutIfNeeded];
    }];

    _bottomStack = SGRFindByIdentifier(overlay, @"npv.bottomStackView", &kBottomStackFindKey);
    _headerView = findHeaderViewIn(overlay);

    // Measure the cover's resting frame in overlay's local bounds (== container bounds at rest).
    _coverRestRect = SGRPlayerCoverFrameIn(overlay);

    // 1. Expanding real iOS 26 Liquid Glass sheet.
    CGRect initialSheet = opening ? card : container.bounds;
    CGFloat initialRadius = opening ? _cardRadius : screenRadius();
    if (SGRReduceTransparency()) {
        _sheet = [[UIView alloc] initWithFrame:initialSheet];
        _sheet.backgroundColor = SGRSolidGlassFill();
        _sheet.layer.cornerCurve = kCACornerCurveContinuous;
        _sheet.layer.cornerRadius = initialRadius;
        _sheet.clipsToBounds = YES;
    } else {
        UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
        glass.frame = initialSheet;
        glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        SGShapeGlass(glass, initialRadius, NO);
        _sheet = glass;
    }
    _sheet.userInteractionEnabled = NO;
    [container insertSubview:_sheet belowSubview:overlay];

    UIView *sheetContent = [_sheet isKindOfClass:UIVisualEffectView.class]
        ? ((UIVisualEffectView *)_sheet).contentView : _sheet;

    // 2. Album-colored player backdrop blooming smoothly inside the glass sheet.
    _fieldFill = [[UIView alloc] initWithFrame:sheetContent.bounds];
    _fieldFill.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _fieldFill.userInteractionEnabled = NO;
    _fieldFill.backgroundColor = SGRPlayerField().fieldColor ?: UIColor.blackColor;
    _fieldFill.layer.cornerCurve = kCACornerCurveContinuous;
    _fieldFill.layer.cornerRadius = initialRadius;
    _fieldFill.clipsToBounds = YES;
    _fieldFill.alpha = opening ? 0 : 1;
    [sheetContent addSubview:_fieldFill];

    // 3. Mini-player header riding the top edge of the expanding glass card.
    UIImage *barImg = snapshotImageFromBar(bar);
    if (barImg) {
        _barRider = [[UIImageView alloc] initWithImage:barImg];
        _barRider.userInteractionEnabled = NO;
        _barRider.contentMode = UIViewContentModeScaleAspectFit;
        _barRider.frame = CGRectMake(0, 0, initialSheet.size.width, card.size.height);
        _barRider.alpha = opening ? 1 : 0;
        [sheetContent addSubview:_barRider];
    } else if (bar && bar.superview == container) {
        [container bringSubviewToFront:bar];
        bar.alpha = opening ? 1 : 0;
    }

    _overlayColor = CGColorRetain(overlay.layer.backgroundColor);
    overlay.layer.backgroundColor = NULL;

    // UIView.maskView clips overlay cleanly to the expanding glass sheet without breaking UIGlassEffect.
    CGRect initialMask = opening ? CGRectMake(card.origin.x, 0, card.size.width, card.size.height) : container.bounds;
    _maskView = [[UIView alloc] initWithFrame:initialMask];
    _maskView.backgroundColor = UIColor.blackColor;
    _maskView.layer.cornerCurve = kCACornerCurveContinuous;
    _maskView.layer.cornerRadius = initialRadius;
    overlay.maskView = _maskView;

    // 4. Flying album cover with FIXED resting bounds + single pre-built shadowPath (pure GPU transform at 120 FPS).
    UIImage *artwork = SGRNowPlayingArtwork(NULL, NULL);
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

        // Mask out the small artwork square on the riding mini-bar so the lifted cover never leaves a ghost.
        UIView *rider = _barRider ?: (bar.superview == container ? bar : nil);
        if (rider) {
            CGFloat artEnd = CGRectGetMaxX(_barArtwork) - (_barRider ? CGRectGetMinX(_card) : CGRectGetMinX(_barOrigFrame)) + 2;
            if (artEnd > 8 && artEnd < rider.bounds.size.width * 0.5) {
                _barMaskView = [[UIView alloc] initWithFrame:CGRectMake(artEnd, 0, MAX(0, rider.bounds.size.width - artEnd), rider.bounds.size.height)];
                _barMaskView.backgroundColor = UIColor.blackColor;
                rider.maskView = _barMaskView;
            }
        }
    }

    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: card %@ r=%.0f, cover %@, stack %@",
                            NSStringFromCGRect(card), _cardRadius,
                            _cover ? NSStringFromCGRect(_coverRestRect) : @"none",
                            _bottomStack ? @"found" : @"missing");
    return self;
}

#pragma mark - Pure 120 FPS GPU Render-Server Transitions (Tap Open & Tap Close)

- (void)startGPUTransition {
    UIView *container = _container, *overlay = _overlay, *bar = _bar;
    if (!container || !overlay) return;
    _gpuDriven = YES;

    CGRect full = container.bounds;
    CGFloat endRadius = screenRadius();
    CGFloat fullArtRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
    NSTimeInterval dur = 0.44;
    id<UITimingCurveProvider> sheetTiming = timingMatchingOverlay(overlay, _opening, &dur);

    if (_opening) {
        // --- INITIAL STATE (committed synchronously before Frame 0: ZERO flash) ---
        BOOL spotifyFadesOverlay = ([overlay.layer animationForKey:@"opacity"] != nil);
        [UIView performWithoutAnimation:^{
            if (!spotifyFadesOverlay) overlay.alpha = 0.0;
            if (self->_headerView) {
                self->_headerView.alpha = 0.0;
                self->_headerView.transform = CGAffineTransformMakeTranslation(0, 10);
            }
            if (self->_bottomStack) {
                self->_bottomStack.alpha = 0.0;
                self->_bottomStack.transform = CGAffineTransformConcat(
                    CGAffineTransformMakeScale(0.93, 0.93),
                    CGAffineTransformMakeTranslation(0, 92)
                );
                if ([self->_bottomStack isKindOfClass:UIStackView.class]) {
                    NSUInteger idx = 0;
                    for (UIView *row in ((UIStackView *)self->_bottomStack).arrangedSubviews) {
                        if (row.hidden || row.bounds.size.height < 1) continue;
                        [self->_staggerRows addObject:row];
                        row.layer.sublayerTransform = CATransform3DMakeTranslation(0, 22.0 + idx * 18.0, 0);
                        idx++;
                    }
                }
            }
        }];

        // 1. Expanding real iOS 26 Liquid Glass sheet + overlay maskView in 100% locked 120 Hz GPU sync with overlay.
        UIViewPropertyAnimator *sheetAnim = [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:sheetTiming];
        [sheetAnim addAnimations:^{
            self->_sheet.frame = full;
            if ([self->_sheet isKindOfClass:UIVisualEffectView.class]) {
                SGShapeGlass(self->_sheet, endRadius, NO);
            } else {
                self->_sheet.layer.cornerRadius = endRadius;
            }
            self->_fieldFill.layer.cornerRadius = endRadius;
            self->_maskView.frame = full;
            self->_maskView.layer.cornerRadius = endRadius;
            if (self->_barRider) {
                self->_barRider.frame = CGRectMake(0, 0, full.size.width, self->_card.size.height);
            } else if (bar && bar.superview == container) {
                CGRect f = self->_barOrigFrame;
                f.origin.y -= self->_card.origin.y;
                bar.frame = f;
            }
        }];
        [_animators addObject:sheetAnim];
        [sheetAnim startAnimation];

        // 2. Translucent Liquid Glass bloom: stay genuinely glassy early, then melt smoothly into album color.
        UIViewPropertyAnimator *fillAnim = [[UIViewPropertyAnimator alloc] initWithDuration:MAX(0.20, dur * 0.62) curve:UIViewAnimationCurveEaseInOut animations:^{
            self->_fieldFill.alpha = 1.0;
            if (!spotifyFadesOverlay) overlay.alpha = 1.0;
        }];
        [_animators addObject:fillAnim];
        [fillAnim startAnimationAfterDelay:0.06];

        // 3. Mini-player text & controls dissolve out cleanly at the top edge while player header blooms in.
        UIViewPropertyAnimator *riderOut = [[UIViewPropertyAnimator alloc] initWithDuration:0.15 curve:UIViewAnimationCurveEaseOut animations:^{
            if (self->_barRider) self->_barRider.alpha = 0.0;
            else if (bar && bar.superview == container) bar.alpha = 0.0;
        }];
        [_animators addObject:riderOut];
        [riderOut startAnimationAfterDelay:0.02];

        if (_headerView) {
            UIViewPropertyAnimator *headerIn = [[UIViewPropertyAnimator alloc] initWithDuration:0.20 curve:UIViewAnimationCurveEaseOut animations:^{
                self->_headerView.alpha = 1.0;
                self->_headerView.transform = CGAffineTransformIdentity;
            }];
            [_animators addObject:headerIn];
            [headerIn startAnimationAfterDelay:0.14];
        }

        // 4. Flying album cover: pure GPU transform + cornerRadius + shadowOpacity at locked 120 FPS.
        if (_coverWrap && _cover) {
            UISpringTimingParameters *artSpring = [[UISpringTimingParameters alloc] initWithMass:1.0 stiffness:295.0 damping:30.0 initialVelocity:CGVectorMake(0, 0)];
            UIViewPropertyAnimator *artAnim = [[UIViewPropertyAnimator alloc] initWithDuration:0 timingParameters:artSpring];
            [artAnim addAnimations:^{
                self->_coverWrap.transform = CGAffineTransformIdentity;
                self->_cover.layer.cornerRadius = fullArtRadius;
            }];
            [_animators addObject:artAnim];
            [artAnim startAnimation];

            CABasicAnimation *shadowIn = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
            shadowIn.fromValue = @(0.0f);
            shadowIn.toValue = @(0.28f);
            shadowIn.duration = MAX(0.22, dur * 0.72);
            shadowIn.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            _coverWrap.layer.shadowOpacity = 0.28f;
            [_coverWrap.layer addAnimation:shadowIn forKey:@"sgr_shadow"];

            if (SGRPlayerMotionShowing()) {
                UIViewPropertyAnimator *artOut = [[UIViewPropertyAnimator alloc] initWithDuration:0.16 curve:UIViewAnimationCurveEaseOut animations:^{
                    self->_coverWrap.alpha = 0.0;
                }];
                [_animators addObject:artOut];
                [artOut startAnimationAfterDelay:MAX(0.16, dur * 0.52)];
            }
        }

        // 5. Signature Apple Music lower-section GPU spring fly-up + velvety waterfall cascade per row.
        // Intentionally NOT stored in _animators so completed opens let the GPU finish its silky tail
        // settle naturally past animationEnded: with zero abrupt snap.
        if (_bottomStack) {
            UISpringTimingParameters *stackSpring = [[UISpringTimingParameters alloc] initWithMass:1.0 stiffness:225.0 damping:27.0 initialVelocity:CGVectorMake(0, 0)];
            UIViewPropertyAnimator *stackAnim = [[UIViewPropertyAnimator alloc] initWithDuration:0 timingParameters:stackSpring];
            [stackAnim addAnimations:^{
                self->_bottomStack.transform = CGAffineTransformIdentity;
            }];
            [stackAnim startAnimationAfterDelay:0.03];

            UIViewPropertyAnimator *stackFade = [[UIViewPropertyAnimator alloc] initWithDuration:0.22 curve:UIViewAnimationCurveEaseOut animations:^{
                self->_bottomStack.alpha = 1.0;
            }];
            [stackFade startAnimationAfterDelay:0.05];

            CFTimeInterval now = CACurrentMediaTime();
            for (NSUInteger idx = 0; idx < _staggerRows.count; idx++) {
                UIView *row = _staggerRows[idx];
                CASpringAnimation *cascade = [CASpringAnimation animationWithKeyPath:@"sublayerTransform"];
                cascade.mass = 1.0;
                cascade.stiffness = 215.0;
                cascade.damping = 26.0;
                cascade.initialVelocity = 0.0;
                cascade.fromValue = [NSValue valueWithCATransform3D:row.layer.sublayerTransform];
                cascade.toValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
                cascade.beginTime = now + 0.04 + idx * 0.022;
                cascade.duration = cascade.settlingDuration;
                cascade.fillMode = kCAFillModeBackwards;
                row.layer.sublayerTransform = CATransform3DIdentity;
                [row.layer addAnimation:cascade forKey:@"sgr_cascade"];
            }
        }
    } else {
        // --- TAP-TO-CLOSE: crisp, fluid Apple Music GPU close ---
        CGRect endMask = CGRectMake(_card.origin.x, 0, _card.size.width, _card.size.height);

        UIViewPropertyAnimator *sheetAnim = [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:sheetTiming];
        [sheetAnim addAnimations:^{
            self->_sheet.frame = self->_card;
            if ([self->_sheet isKindOfClass:UIVisualEffectView.class]) {
                SGShapeGlass(self->_sheet, self->_cardRadius, NO);
            } else {
                self->_sheet.layer.cornerRadius = self->_cardRadius;
            }
            self->_fieldFill.layer.cornerRadius = self->_cardRadius;
            self->_maskView.frame = endMask;
            self->_maskView.layer.cornerRadius = self->_cardRadius;
            if (self->_barRider) {
                self->_barRider.frame = CGRectMake(0, 0, self->_card.size.width, self->_card.size.height);
            } else if (bar && bar.superview == container) {
                bar.frame = self->_barOrigFrame;
            }
        }];
        [_animators addObject:sheetAnim];
        [sheetAnim startAnimation];

        UIViewPropertyAnimator *fillOut = [[UIViewPropertyAnimator alloc] initWithDuration:MAX(0.14, dur * 0.55) curve:UIViewAnimationCurveEaseOut animations:^{
            self->_fieldFill.alpha = 0.0;
        }];
        [_animators addObject:fillOut];
        [fillOut startAnimation];

        if (_headerView) {
            UIViewPropertyAnimator *headerOut = [[UIViewPropertyAnimator alloc] initWithDuration:0.10 curve:UIViewAnimationCurveEaseIn animations:^{
                self->_headerView.alpha = 0.0;
            }];
            [_animators addObject:headerOut];
            [headerOut startAnimation];
        }

        UIViewPropertyAnimator *riderIn = [[UIViewPropertyAnimator alloc] initWithDuration:0.14 curve:UIViewAnimationCurveEaseOut animations:^{
            if (self->_barRider) self->_barRider.alpha = 1.0;
            else if (bar && bar.superview == container) bar.alpha = 1.0;
        }];
        [_animators addObject:riderIn];
        [riderIn startAnimationAfterDelay:0.06];

        if (_coverWrap && _cover) {
            CGAffineTransform endArt = rectToRectTransform(_coverRestRect, _barArtwork);
            UISpringTimingParameters *artSpring = [[UISpringTimingParameters alloc] initWithMass:1.0 stiffness:360.0 damping:34.0 initialVelocity:CGVectorMake(0, 0)];
            UIViewPropertyAnimator *artAnim = [[UIViewPropertyAnimator alloc] initWithDuration:0 timingParameters:artSpring];
            [artAnim addAnimations:^{
                self->_coverWrap.transform = endArt;
                self->_cover.layer.cornerRadius = self->_miniArtCornerUnscaled;
                self->_coverWrap.alpha = 1.0;
            }];
            [_animators addObject:artAnim];
            [artAnim startAnimation];

            CABasicAnimation *shadowOut = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
            shadowOut.fromValue = @(_coverWrap.layer.shadowOpacity);
            shadowOut.toValue = @(0.0f);
            shadowOut.duration = 0.16;
            shadowOut.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            _coverWrap.layer.shadowOpacity = 0.0f;
            [_coverWrap.layer addAnimation:shadowOut forKey:@"sgr_shadow"];
        }

        if (_bottomStack) {
            UIViewPropertyAnimator *stackOut = [[UIViewPropertyAnimator alloc] initWithDuration:0.16 curve:UIViewAnimationCurveEaseIn animations:^{
                self->_bottomStack.alpha = 0.0;
                self->_bottomStack.transform = CGAffineTransformConcat(
                    CGAffineTransformMakeScale(0.95, 0.95),
                    CGAffineTransformMakeTranslation(0, 56)
                );
            }];
            [_animators addObject:stackOut];
            [stackOut startAnimation];
        }
    }
}

#pragma mark - Lightweight 120 Hz Interactive Finger Tracking (Swipe Down & Legacy SPTBarOverlay)

- (void)apply:(CGFloat)t {
    UIView *container = _container, *overlay = _overlay, *bar = _bar;
    if (!container || !overlay || _gpuDriven) return;
    t = MIN(1, MAX(0, t));

    CGRect full = container.bounds;
    if (_follows) {
        CALayer *pres = overlay.layer.presentationLayer;
        _spotifyFrame = pres ? pres.frame : overlay.layer.frame;
    } else {
        _spotifyFrame = overlay.frame;
    }

    CGRect sheet = lerpRect(_card, full, t);
    CGFloat radius = lerp(_cardRadius, screenRadius(), t);
    CGPoint origin = _follows ? _spotifyFrame.origin : CGPointMake(_spotifyFrame.origin.x, sheet.origin.y);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        if (!self->_follows) overlay.frame = (CGRect){origin, self->_spotifyFrame.size};

        self->_maskView.frame = CGRectMake(sheet.origin.x - origin.x, sheet.origin.y - origin.y,
                                           sheet.size.width, sheet.size.height);
        self->_maskView.layer.cornerRadius = radius;
        if (!self->_follows) overlay.alpha = ramp(0.15, 0.70, t);

        // Lightweight GPU cornerRadius during interactive finger drag (never rebuild SGShapeGlass per frame!).
        self->_sheet.frame = sheet;
        self->_sheet.layer.cornerRadius = radius;
        self->_fieldFill.layer.cornerRadius = radius;
        self->_fieldFill.alpha = ramp(0.20, 0.78, t);

        if (self->_bottomStack) {
            CGFloat drop = 56.0 * (1.0 - t);
            CGFloat sc = lerp(0.95, 1.0, t);
            self->_bottomStack.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(sc, sc),
                                                                   CGAffineTransformMakeTranslation(0, drop));
            self->_bottomStack.alpha = ramp(0.32, 0.85, t);
        }
        if (self->_headerView) {
            self->_headerView.alpha = ramp(0.45, 0.88, t);
        }

        CGFloat riderAlpha = 1.0 - ramp(0.05, 0.42, t);
        if (self->_barRider) {
            self->_barRider.frame = CGRectMake(0, 0, sheet.size.width, self->_card.size.height);
            self->_barRider.alpha = riderAlpha;
        } else if (bar && bar.superview == container) {
            CGRect f = self->_follows ? self->_barOrigFrame : self->_barRest;
            f.origin.y += (sheet.origin.y - self->_card.origin.y);
            bar.frame = f;
            bar.alpha = riderAlpha;
        }

        if (self->_coverWrap && self->_cover) {
            CGRect curCover = lerpRect(self->_barArtwork, self->_coverRestRect, t);
            self->_coverWrap.transform = rectToRectTransform(self->_coverRestRect, curCover);
            CGFloat fullArtRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
            self->_cover.layer.cornerRadius = lerp(self->_miniArtCornerUnscaled, fullArtRadius, t);
            self->_coverWrap.layer.shadowOpacity = (float)(0.28 * ramp(0.20, 0.85, t));
            self->_coverWrap.alpha = SGRPlayerMotionShowing() ? 1.0 - ramp(0.60, 1.0, t) : 1.0;
        }
    }];
    [CATransaction commit];
}

- (void)tearDown:(BOOL)needsGlassReset {
    if (_tornDown) return;
    _tornDown = YES;
    for (UIViewPropertyAnimator *anim in _animators) {
        if (anim.state != UIViewAnimatingStateInactive) [anim stopAnimation:YES];
    }
    [_animators removeAllObjects];

    UIView *overlay = _overlay;
    UIView *bar = _bar;
    BOOL keepSmoothTail = (_gpuDriven && _opening && !needsGlassReset);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        overlay.layer.sublayerTransform = CATransform3DIdentity;
        if (overlay.maskView == self->_maskView) overlay.maskView = nil;
        overlay.alpha = self->_follows ? 1.0 : self->_spotifyAlpha;
        if (overlay && !self->_follows) overlay.frame = self->_spotifyFrame;
        if (!keepSmoothTail) {
            if (self->_bottomStack) {
                self->_bottomStack.transform = CGAffineTransformIdentity;
                self->_bottomStack.alpha = 1.0;
            }
            for (UIView *row in self->_staggerRows) {
                [row.layer removeAnimationForKey:@"sgr_cascade"];
                row.layer.sublayerTransform = CATransform3DIdentity;
            }
        }
        [self->_staggerRows removeAllObjects];
        if (self->_headerView && !keepSmoothTail) {
            self->_headerView.transform = CGAffineTransformIdentity;
            self->_headerView.alpha = 1.0;
        }
        if (bar) {
            if (bar.maskView == self->_barMaskView) bar.maskView = nil;
            if (self->_follows) bar.hidden = NO;
            bar.alpha = 1.0;
        }
        if (!overlay.layer.backgroundColor) overlay.layer.backgroundColor = self->_overlayColor;
        [self->_sheet removeFromSuperview];
        [self->_coverWrap removeFromSuperview];
    }];
    CGColorRelease(_overlayColor);
    _overlayColor = NULL;
    [CATransaction commit];
    if (_coverHidden) SGRPlayerSetCoverHidden(NO);
    _coverHidden = NO;
    _cover = nil;
    _coverWrap = nil;
    _barRider = nil;
    _barMaskView = nil;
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
    morph = [[SGRPlayerMorph alloc] initWithContainer:container overlay:overlay bar:[transition barSnapshotView] barRest:[transition barFrame] opening:opening];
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
        [self finishWithReset:NO];
        return;
    }
    CALayer *pres = overlay.layer.presentationLayer;
    CGFloat rest = self.morph.restY > 0 ? self.morph.restY : container.bounds.size.height;
    BOOL interactive = self.context.isInteractive;
    CGFloat y = pres ? pres.frame.origin.y : (interactive ? overlay.layer.frame.origin.y : (self.closing ? 0 : rest));
    [self.morph apply:rest > 0 ? MIN(1, MAX(0, 1 - y / rest)) : 1];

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
    if ((self.still >= 3 && !interactive) || (settledAtTop && self.still >= 20) || now - self.settledSince > kGiveUp) {
        [self finishWithReset:(self.closing && settledAtTop)];
    }
}

- (void)finishWithReset:(BOOL)resetGlass {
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
    SGRMorphFollower *old = objc_getAssociatedObject(transition, &kFollowerKey);
    [old finishWithReset:NO];
    SGRPlayerMorph *morph = [[SGRPlayerMorph alloc] initWithContainer:container overlay:overlay bar:ivarOf(transition, "npbSnapshotView") barRest:CGRectZero opening:opening];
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
    follower.wasInteractive = context.isInteractive;
    objc_setAssociatedObject(transition, &kFollowerKey, follower, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (!context.isInteractive) {
        // Pure GPU Render-Server 120 FPS path: ZERO CADisplayLink!
        follower.gpuMode = YES;
        if (follower.closing) {
            runFaster(container.layer);
            follower.sped = YES;
        }
        [morph startGPUTransition];
        // Safety net in case animationEnded: is delayed or skipped.
        __weak SGRMorphFollower *weakFollower = follower;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((opening ? 0.68 : 0.50) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakFollower finishWithReset:NO];
        });
    } else {
        // Interactive finger pull-down path.
        follower.link = [CADisplayLink displayLinkWithTarget:follower selector:@selector(tick:)];
        follower.link.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
        [follower.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        [morph apply:opening ? 0.0 : 1.0];
    }

    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: CompactOverlayTransition (%@, %@)", opening ? @"open" : @"close",
                            context.isInteractive ? @"interactive" : @"120fps-gpu");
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
