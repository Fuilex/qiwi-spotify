// Player redesign: True 120 FPS GPU-driven Apple Music iOS 26 Liquid Glass open/close morph.
//
// Key invariants:
//   1. Tap-to-open and tap-to-close run 100% on Core Animation's GPU Render Server via
//      UIViewPropertyAnimator + UISpringTimingParameters + CASpringAnimation (zero per-frame
//      CADisplayLink CPU layout, zero per-frame SGShapeGlass or shadowPath rebuilds).
//   2. _sheet (real iOS 26 UIGlassEffect), _maskView (overlay.maskView), and _coverWrap (fixed-bounds
//      GPU transform) all run on the EXACT SAME timing curve matching Spotify's overlay position
//      animation, so the cover is mathematically guaranteed to stay inside the rising/shrinking
//      glass card and never pokes out.
//   3. A 1-time snapshot of the mini-player bar (with left artwork masked out) lives inside
//      _sheet.contentView while Spotify's bar snapshot stays hidden, so it rides the card's top edge
//      cleanly without double-moving.
//   4. Lower stack (npv.bottomStackView: title/artist, scrubber, controls, volume, footer) cascades
//      smoothly UP from below via GPU springs (staggered per-row via sublayerTransform).
//   5. Teardown is guaranteed via strong completion block on sheetAnim + dealloc failsafes (Spotify
//      9.1.90's CompactOverlayTransition does not implement animationEnded:, so relying on a weak
//      timer would leak _sheet/_coverWrap into UITransitionView).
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
    // Spotify 9.1.90 provides a UIView snapshot (_UIReplicantView): capture once cleanly into a UIImage
    // so it can live directly inside _sheet.contentView without fighting Spotify's own frame animation.
    CGSize size = bar.bounds.size;
    if (size.width >= 40 && size.height >= 24) {
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [bar drawViewHierarchyInRect:bar.bounds afterScreenUpdates:NO];
        }];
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
    if (outDuration) *outDuration = opening ? 0.44 : 0.30;
    return [[UISpringTimingParameters alloc] initWithMass:1.0
                                                stiffness:opening ? 250.0 : 350.0
                                                  damping:opening ? 29.0 : 34.0
                                          initialVelocity:CGVectorMake(0, 0)];
}

// Helper to animate a CALayer property with the exact same GPU curve as Spotify's overlay position animation.
static CAPropertyAnimation *makeMatchingLayerAnim(NSString *keyPath, id fromVal, id toVal, CAAnimation *rawOverlayAnim, NSTimeInterval fallbackDur, BOOL opening) {
    if ([rawOverlayAnim isKindOfClass:CASpringAnimation.class]) {
        CASpringAnimation *src = (CASpringAnimation *)rawOverlayAnim;
        CASpringAnimation *a = [CASpringAnimation animationWithKeyPath:keyPath];
        a.mass = MAX(0.1, src.mass);
        a.stiffness = MAX(20.0, src.stiffness);
        a.damping = MAX(2.0, src.damping);
        a.initialVelocity = 0.0;
        a.fromValue = fromVal;
        a.toValue = toVal;
        a.duration = MAX(0.24, a.settlingDuration);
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
    a.mass = 1.0;
    a.stiffness = opening ? 250.0 : 350.0;
    a.damping = opening ? 29.0 : 34.0;
    a.fromValue = fromVal;
    a.toValue = toVal;
    a.duration = MAX(fallbackDur, a.settlingDuration);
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
    UIImageView *_barRider;       // 1-time snapshot of mini-player bar riding _sheet's top edge
    CALayer *_barRiderMask;       // masks out left mini-cover area so flying artwork never doubles up
    UIView *_maskView;            // UIView.maskView on overlay (safe for iOS 26 UIGlassEffect)
    UIView *_coverWrap;           // fixed-bounds shadow host for GPU-only flying artwork
    UIImageView *_cover;
    CGRect _card, _barArtwork, _barRest, _coverRestRect, _spotifyFrame;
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
    // Always hide Spotify's bar snapshot in 9.1.90: our _barRider inside _sheet.contentView replaces it
    // cleanly so it never double-moves or drifts outside the glass card.
    _bar.hidden = YES;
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
    _card = card;
    _cardRadius = radius > 0 ? radius : 26;
    _barArtwork = SGRNowPlayingArtworkFrameIn(container);
    _spotifyAlpha = overlay.alpha;
    _opening = opening;
    _animators = [NSMutableArray array];
    _staggerRows = [NSMutableArray array];

    // Pre-lay out overlay synchronously before Frame 0 so cover, bottomStack & header have exact
    // frames on the very first open and zero layout work happens during the 120 Hz flight.
    [UIView performWithoutAnimation:^{
        [overlay layoutIfNeeded];
    }];

    _bottomStack = SGRFindByIdentifier(overlay, @"npv.bottomStackView", &kBottomStackFindKey);
    _headerView = findHeaderViewIn(overlay);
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

    // 3. Mini-player header snapshot riding _sheet's top edge (stays locked inside the glass card).
    UIImage *barImg = snapshotImageFromBar(bar);
    if (barImg) {
        _barRider = [[UIImageView alloc] initWithImage:barImg];
        _barRider.userInteractionEnabled = NO;
        _barRider.contentMode = UIViewContentModeScaleAspectFit;
        _barRider.frame = CGRectMake(0, 0, initialSheet.size.width, card.size.height);
        _barRider.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _barRider.alpha = opening ? 1 : 0;
        [sheetContent addSubview:_barRider];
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

        // Mask out the small artwork square on _barRider so the lifted cover never leaves a ghost behind.
        if (_barRider) {
            CGFloat artEnd = CGRectGetMaxX(_barArtwork) - CGRectGetMinX(_card) + 2;
            if (artEnd > 8 && artEnd < _card.size.width * 0.5) {
                _barRiderMask = [CALayer layer];
                _barRiderMask.backgroundColor = UIColor.blackColor.CGColor;
                _barRiderMask.frame = CGRectMake(artEnd, 0, MAX(0, _card.size.width - artEnd), _card.size.height);
                _barRider.layer.mask = _barRiderMask;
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

- (void)dealloc {
    if (!_tornDown) {
        UIView *sheet = _sheet, *coverWrap = _coverWrap;
        UIView *overlay = _overlay, *maskView = _maskView;
        CGColorRef savedColor = _overlayColor;
        _overlayColor = NULL;
        BOOL coverHidden = _coverHidden;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (overlay.maskView == maskView) overlay.maskView = nil;
            if (overlay && !overlay.layer.backgroundColor && savedColor) overlay.layer.backgroundColor = savedColor;
            CGColorRelease(savedColor);
            [sheet removeFromSuperview];
            [coverWrap removeFromSuperview];
            if (coverHidden) SGRPlayerSetCoverHidden(NO);
        });
    }
}

#pragma mark - Pure 120 FPS GPU Render-Server Transitions (Tap Open & Tap Close)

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

- (void)startGPUTransitionWithCompletion:(void (^)(void))onComplete {
    UIView *container = _container, *overlay = _overlay;
    if (!container || !overlay) {
        if (onComplete) onComplete();
        return;
    }
    _gpuDriven = YES;

    CGRect full = container.bounds;
    CGFloat endRadius = screenRadius();
    CGFloat fullArtRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
    NSTimeInterval dur = 0.44;
    CAAnimation *rawAnim = nil;
    id<UITimingCurveProvider> sheetTiming = timingMatchingOverlay(overlay, _opening, &dur, &rawAnim);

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
                    CGAffineTransformMakeTranslation(0, 88)
                );
                if ([self->_bottomStack isKindOfClass:UIStackView.class]) {
                    NSUInteger idx = 0;
                    for (UIView *row in ((UIStackView *)self->_bottomStack).arrangedSubviews) {
                        if (row.hidden || row.bounds.size.height < 1) continue;
                        [self->_staggerRows addObject:row];
                        row.layer.sublayerTransform = CATransform3DMakeTranslation(0, 20.0 + idx * 16.0, 0);
                        idx++;
                    }
                }
            }
        }];

        // Animate _maskView's layer explicitly on the GPU in 100% lockstep with overlay & _sheet.
        CGRect startMask = CGRectMake(_card.origin.x, 0, _card.size.width, _card.size.height);
        [self animateMaskLayerFrom:startMask to:full fromR:_cardRadius toR:endRadius rawAnim:rawAnim dur:dur];

        // 1. Expanding real iOS 26 Liquid Glass sheet + flying album cover on the EXACT SAME GPU curve
        // so the cover is mathematically guaranteed to stay inside the rising glass card at every frame.
        UIViewPropertyAnimator *sheetAnim = [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:sheetTiming];
        [sheetAnim addAnimations:^{
            self->_sheet.frame = full;
            if ([self->_sheet isKindOfClass:UIVisualEffectView.class]) {
                SGShapeGlass(self->_sheet, endRadius, NO);
            } else {
                self->_sheet.layer.cornerRadius = endRadius;
            }
            self->_fieldFill.layer.cornerRadius = endRadius;
            if (self->_coverWrap && self->_cover) {
                self->_coverWrap.transform = CGAffineTransformIdentity;
                self->_cover.layer.cornerRadius = fullArtRadius;
            }
        }];
        [sheetAnim addCompletion:^(UIViewAnimatingPosition finalPosition) {
            if (onComplete) onComplete();
        }];
        [_animators addObject:sheetAnim];
        [sheetAnim startAnimation];

        if (_coverWrap) {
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

        // 2. Translucent real Liquid Glass bloom: keep the first ~35% clearly glassy, then melt into album color.
        UIViewPropertyAnimator *fillAnim = [[UIViewPropertyAnimator alloc] initWithDuration:MAX(0.20, dur * 0.56) curve:UIViewAnimationCurveEaseInOut animations:^{
            self->_fieldFill.alpha = 1.0;
            if (!spotifyFadesOverlay) overlay.alpha = 1.0;
        }];
        [_animators addObject:fillAnim];
        [fillAnim startAnimationAfterDelay:MAX(0.08, dur * 0.20)];

        // 3. Mini-player text & controls dissolve out cleanly at the top edge while player header blooms in.
        if (_barRider) {
            UIViewPropertyAnimator *riderOut = [[UIViewPropertyAnimator alloc] initWithDuration:0.14 curve:UIViewAnimationCurveEaseOut animations:^{
                self->_barRider.alpha = 0.0;
            }];
            [_animators addObject:riderOut];
            [riderOut startAnimationAfterDelay:0.02];
        }

        if (_headerView) {
            UIViewPropertyAnimator *headerIn = [[UIViewPropertyAnimator alloc] initWithDuration:0.20 curve:UIViewAnimationCurveEaseOut animations:^{
                self->_headerView.alpha = 1.0;
                self->_headerView.transform = CGAffineTransformIdentity;
            }];
            [_animators addObject:headerIn];
            [headerIn startAnimationAfterDelay:0.13];
        }

        // 4. Signature Apple Music lower-section GPU spring fly-up + velvety waterfall cascade per row.
        if (_bottomStack) {
            UISpringTimingParameters *stackSpring = [[UISpringTimingParameters alloc] initWithMass:1.0 stiffness:220.0 damping:26.5 initialVelocity:CGVectorMake(0, 0)];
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
                cascade.stiffness = 210.0;
                cascade.damping = 25.5;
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
        [self animateMaskLayerFrom:full to:endMask fromR:endRadius toR:_cardRadius rawAnim:rawAnim dur:dur];

        CGAffineTransform endArt = (_coverWrap && _cover) ? rectToRectTransform(_coverRestRect, _barArtwork) : CGAffineTransformIdentity;

        UIViewPropertyAnimator *sheetAnim = [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:sheetTiming];
        [sheetAnim addAnimations:^{
            self->_sheet.frame = self->_card;
            if ([self->_sheet isKindOfClass:UIVisualEffectView.class]) {
                SGShapeGlass(self->_sheet, self->_cardRadius, NO);
            } else {
                self->_sheet.layer.cornerRadius = self->_cardRadius;
            }
            self->_fieldFill.layer.cornerRadius = self->_cardRadius;
            if (self->_coverWrap && self->_cover) {
                self->_coverWrap.transform = endArt;
                self->_cover.layer.cornerRadius = self->_miniArtCornerUnscaled;
                self->_coverWrap.alpha = 1.0;
            }
        }];
        [sheetAnim addCompletion:^(UIViewAnimatingPosition finalPosition) {
            if (onComplete) onComplete();
        }];
        [_animators addObject:sheetAnim];
        [sheetAnim startAnimation];

        if (_coverWrap) {
            CABasicAnimation *shadowOut = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
            shadowOut.fromValue = @(_coverWrap.layer.shadowOpacity);
            shadowOut.toValue = @(0.0f);
            shadowOut.duration = 0.16;
            shadowOut.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            _coverWrap.layer.shadowOpacity = 0.0f;
            [_coverWrap.layer addAnimation:shadowOut forKey:@"sgr_shadow"];
        }

        // Fade out album color & overlay cleanly so the translucent Liquid Glass card reveals the Home Screen.
        UIViewPropertyAnimator *fillOut = [[UIViewPropertyAnimator alloc] initWithDuration:MAX(0.14, dur * 0.52) curve:UIViewAnimationCurveEaseOut animations:^{
            self->_fieldFill.alpha = 0.0;
            overlay.alpha = 0.0;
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

        if (_barRider) {
            UIViewPropertyAnimator *riderIn = [[UIViewPropertyAnimator alloc] initWithDuration:0.14 curve:UIViewAnimationCurveEaseOut animations:^{
                self->_barRider.alpha = 1.0;
            }];
            [_animators addObject:riderIn];
            [riderIn startAnimationAfterDelay:0.06];
        }

        if (_bottomStack) {
            UIViewPropertyAnimator *stackOut = [[UIViewPropertyAnimator alloc] initWithDuration:0.15 curve:UIViewAnimationCurveEaseIn animations:^{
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
        overlay.alpha = ramp(0.18, 0.72, t);

        // Lightweight GPU cornerRadius during interactive drag (never rebuild SGShapeGlass per frame!).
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
        } else if (bar && !self->_follows) {
            CGRect f = self->_barRest;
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
        [self->_maskView.layer removeAllAnimations];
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
        if (bar && self->_follows) {
            bar.hidden = NO;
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
    _barRiderMask = nil;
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

// Keep a single active follower reference so a new transition ALWAYS tears down any previous one
// even if Spotify 9.1.90 creates a fresh CompactOverlayTransition instance for close vs open.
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

    // Tear down any previous transition cleanly BEFORE creating the new one (zero leaked views ever).
    [sg_activeFollower finishWithReset:NO];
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
    sg_activeFollower = follower;
    objc_setAssociatedObject(transition, &kFollowerKey, follower, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (!context.isInteractive) {
        // Pure GPU Render-Server 120 FPS path: ZERO CADisplayLink!
        // Completion block & fallback timer strongly retain `follower` until teardown runs.
        follower.gpuMode = YES;
        if (follower.closing) {
            runFaster(container.layer);
            follower.sped = YES;
        }
        [morph startGPUTransitionWithCompletion:^{
            [follower finishWithReset:NO];
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((opening ? 0.65 : 0.45) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [follower finishWithReset:NO];
        });
    } else {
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
