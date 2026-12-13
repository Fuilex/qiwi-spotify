// Player redesign: Single-card, single-animator Apple Music iOS 26 Liquid Glass open/close morph.
//
// Why there is ZERO second animation:
//   Spotify 9.1.90's CompactOverlayTransition slides the real player (`overlay`) up from the bottom
//   on its own curve. While our transition runs we keep `overlay` hidden (`hidden = YES` on tap,
//   `layer.opacity = 0` on interactive drag) so Spotify's native slide never draws, while still
//   letting Spotify finish its own transition lifecycle cleanly.
//
// Everything visible is ONE card animated by ONE single UIViewPropertyAnimator from ONE progress
// (0 = mini-player card, 1 = full-screen player) with zero separate delays or timers:
//   - _dimView (under card): black scrim, alpha = 0.4 * progress
//   - _sheet (card backdrop): UIVisualEffectView (real UIGlassEffect / blur) with album artwork
//     gradient/color (_fieldFill) layered on top, alpha 0.70 -> 1.0 across progress 0 .. 1
//   - _barRider (inside _sheet.contentView, pinned to top): live transparent snapshot of the real
//     mini-player's text & buttons (no cover, no glass pane), alpha 1 -> 0 on progress 0.0 .. 0.3
//     and symmetrically 0 -> 1 on close
//   - _controlsClip + _controlsOverlay (clipped identically to _sheet): transparent snapshot of the
//     full player's header, lyrics & bottom controls anchored to screen coordinates (never sliding
//     from off-screen), fading alpha 0 -> 1 with a 40 pt upward shift across progress 0.2 .. 0.7
//   - _coverWrap: fixed resting bounds + single shadowPath, GPU transform in the exact same animator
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
static const NSTimeInterval kAppleMusicOpenDuration = 0.46;
static const NSTimeInterval kAppleMusicCloseDuration = 0.34;
static const CGFloat kAppleMusicOpenDamping = 0.89;
static const CGFloat kAppleMusicCloseDamping = 0.92;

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

static UIView *findBackgroundPlaneIn(UIView *overlay) {
    UIView *field = SGRPlayerField();
    if (field) return (field.superview && field.superview != overlay) ? field.superview : field;
    static Class bgClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ bgClass = NSClassFromString(@"_TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController"); });
    if (!bgClass) return nil;
    __block UIView *found = nil;
    SGForEachView(overlay, ^(UIView *v) {
        if (found) return;
        UIResponder *next = v.nextResponder;
        if ([next isKindOfClass:bgClass] && ((UIViewController *)next).viewIfLoaded == v) found = v;
    });
    return found;
}

// Captures the full player's controls, header & lyrics on a transparent background (no backdrop plane,
// no cover artwork) so they render directly inside our single expanding card without ever showing
// Spotify's native sliding overlay.
static UIImage *capturePlayerControlsSnapshot(UIView *overlay) {
    if (!overlay || CGRectIsEmpty(overlay.bounds)) return nil;
    UIView *bgPlane = findBackgroundPlaneIn(overlay);

    __block UIImage *img = nil;
    [UIView performWithoutAnimation:^{
        BOOL bgWasHidden = bgPlane.hidden;
        BOOL ovWasHidden = overlay.hidden;
        CGFloat ovWasAlpha = overlay.alpha;
        CGColorRef savedBg = CGColorRetain(overlay.layer.backgroundColor);

        if (bgPlane) bgPlane.hidden = YES;
        overlay.hidden = NO;
        overlay.alpha = 1.0;
        overlay.layer.backgroundColor = NULL;
        SGRPlayerSetCoverHidden(YES);

        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:overlay.bounds.size format:fmt];
        img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [overlay.layer renderInContext:ctx.CGContext];
        }];

        overlay.layer.backgroundColor = savedBg;
        CGColorRelease(savedBg);
        overlay.alpha = ovWasAlpha;
        overlay.hidden = ovWasHidden;
        if (bgPlane) bgPlane.hidden = bgWasHidden;
    }];
    return img;
}

// Captures the player's colored/gradient field so the card's tint matches the live player 1:1 at progress = 1.
static UIImage *captureFieldSnapshot(CGSize size) {
    UIView *field = SGRPlayerField();
    if (!field || CGRectIsEmpty(field.bounds) || size.width < 40 || size.height < 40) return nil;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [field.layer renderInContext:ctx.CGContext];
    }];
}

static NSTimeInterval overlayRawDuration(UIView *overlay, BOOL opening) {
    CAAnimation *anim = [overlay.layer animationForKey:@"position"];
    if ([anim isKindOfClass:CASpringAnimation.class]) {
        CASpringAnimation *sp = (CASpringAnimation *)anim;
        NSTimeInterval d = sp.settlingDuration > 0 ? sp.settlingDuration : sp.duration;
        if (d > 0.08) return d;
    }
    if ([anim isKindOfClass:CABasicAnimation.class] && anim.duration > 0.08) {
        return anim.duration;
    }
    return opening ? kAppleMusicOpenDuration : kAppleMusicCloseDuration;
}

static id<UITimingCurveProvider> appleMusicSpring(BOOL opening) {
    return [[UISpringTimingParameters alloc] initWithDampingRatio:opening ? kAppleMusicOpenDamping : kAppleMusicCloseDamping
                                                  initialVelocity:CGVectorMake(0, 0)];
}

static CAPropertyAnimation *makeAppleMusicLayerAnim(NSString *keyPath, id fromVal, id toVal, NSTimeInterval dur, BOOL opening) {
    double zeta = opening ? kAppleMusicOpenDamping : kAppleMusicCloseDamping;
    double omega = (opening ? 8.2 : 9.4) / MAX(0.18, dur);
    CASpringAnimation *a = [CASpringAnimation animationWithKeyPath:keyPath];
    a.mass = 1.0;
    a.stiffness = omega * omega;
    a.damping = 2.0 * zeta * omega;
    a.initialVelocity = 0.0;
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

@interface SGRPlayerMorph : NSObject
@property (nonatomic, readonly) CGFloat restY;
@end

@implementation SGRPlayerMorph {
    __weak UIView *_container, *_overlay, *_bar;
    UIViewPropertyAnimator *_animator;  // SINGLE unified animator driving every layer from one progress
    UIView *_dimView;                   // black scrim under card: alpha = 0.4 * progress
    UIView *_sheet;                     // UIVisualEffectView (real UIGlassEffect / blur)
    UIImageView *_fieldFill;            // album cover color/gradient over blur: alpha 0.70 -> 1.0
    UIImageView *_barRider;             // live mini-player text & buttons pinned to top of _sheet
    UIView *_controlsClip;              // clips _controlsOverlay identically to _sheet's expanding card
    UIImageView *_controlsOverlay;      // full-player header, lyrics & controls inside the same card
    UIView *_coverWrap;                 // fixed-bounds shadow host for GPU-only flying artwork
    UIImageView *_cover;
    CGRect _card, _barArtwork, _coverRestRect;
    CGFloat _cardRadius, _miniArtCornerUnscaled;
    BOOL _coverHidden;
    BOOL _follows;
    BOOL _opening;
    BOOL _interactive;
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
    _opening = opening;
    _interactive = interactive;

    CGRect full = container.bounds;

    // Pre-lay out real overlay before Frame 0 so cover rect & control snapshot are exact on the first open.
    [UIView performWithoutAnimation:^{
        [overlay layoutIfNeeded];
    }];

    _coverRestRect = SGRPlayerCoverFrameIn(overlay);
    if (!CGRectIsNull(_coverRestRect) && _coverRestRect.size.width > 100) {
        sg_lastCoverRect = _coverRestRect;
    } else if (!CGRectIsEmpty(sg_lastCoverRect) && sg_lastCoverRect.size.width > 100) {
        _coverRestRect = sg_lastCoverRect;
    } else if (full.size.width > 200) {
        // Cold first open fallback before CoverArtCellImpl lays out: centered Spotify artwork slot.
        CGFloat fullSide = MAX(200.0, full.size.width - 48.0);
        CGFloat scaledSide = round(fullSide * SGRPlayerCoverScale());
        CGFloat topY = round(full.size.height * 0.165 + (fullSide - scaledSide) * 0.5);
        _coverRestRect = CGRectMake(round((full.size.width - scaledSide) * 0.5), topY, scaledSide, scaledSide);
    }

    // Capture full player controls & field gradient BEFORE hiding the real overlay.
    UIImage *controlsImg = capturePlayerControlsSnapshot(overlay);
    _coverHidden = YES; // capturePlayerControlsSnapshot called SGRPlayerSetCoverHidden(YES)
    UIImage *fieldImg = captureFieldSnapshot(full.size);
    UIImage *barImg = SGRNowPlayingBarContentSnapshot();

    // Hide the real Spotify overlay completely so Spotify's native slide-up NEVER shows as a second card.
    // On interactive finger pull-down, use layer.opacity = 0 so UIKit's pan gesture keeps tracking smoothly.
    if (interactive) {
        overlay.layer.opacity = 0.0f;
    } else {
        overlay.hidden = YES;
    }
    if (bar) bar.hidden = YES;

    // 1. Black scrim beneath the card: alpha = 0.4 * progress.
    _dimView = [[UIView alloc] initWithFrame:full];
    _dimView.userInteractionEnabled = NO;
    _dimView.backgroundColor = UIColor.blackColor;
    _dimView.alpha = opening ? 0.0 : kDimMaxAlpha;
    [container addSubview:_dimView];

    // 2. Single expanding card: UIVisualEffectView with real Liquid Glass / blur.
    CGRect initialSheet = opening ? card : full;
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
    [container addSubview:_sheet];

    UIView *sheetContent = [_sheet isKindOfClass:UIVisualEffectView.class]
        ? ((UIVisualEffectView *)_sheet).contentView : _sheet;
    sheetContent.clipsToBounds = YES;

    // 3. Album cover color/gradient layered over blur/glass: alpha 0.70 -> 1.0.
    _fieldFill = [[UIImageView alloc] initWithFrame:sheetContent.bounds];
    _fieldFill.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _fieldFill.userInteractionEnabled = NO;
    _fieldFill.contentMode = UIViewContentModeScaleAspectFill;
    _fieldFill.backgroundColor = SGRPlayerField().fieldColor ?: UIColor.blackColor;
    _fieldFill.image = fieldImg;
    _fieldFill.layer.cornerCurve = kCACornerCurveContinuous;
    _fieldFill.layer.cornerRadius = initialRadius;
    _fieldFill.clipsToBounds = YES;
    _fieldFill.alpha = opening ? kFieldMinAlpha : 1.0;
    [sheetContent addSubview:_fieldFill];

    // 4. Mini-player text & buttons always inside _sheet, pinned to its top edge (alpha 1 -> 0 on 0..0.3).
    if (barImg) {
        _barRider = [[UIImageView alloc] initWithImage:barImg];
        _barRider.userInteractionEnabled = NO;
        _barRider.contentMode = UIViewContentModeScaleToFill;
        _barRider.frame = CGRectMake(0, 0, sheetContent.bounds.size.width, card.size.height);
        _barRider.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _barRider.alpha = opening ? 1.0 : 0.0;
        [sheetContent addSubview:_barRider];
    }

    // 5. Full player controls, lyrics & header clipped identically to _sheet (part of the same card).
    // Counter-positioned by -sheet.origin so controls stay at their screen position + max 40 pt shift
    // (never crawling up from off-screen and header never colliding with the album cover).
    if (controlsImg) {
        _controlsClip = [[UIView alloc] initWithFrame:initialSheet];
        _controlsClip.userInteractionEnabled = NO;
        _controlsClip.clipsToBounds = YES;
        _controlsClip.layer.cornerCurve = kCACornerCurveContinuous;
        _controlsClip.layer.cornerRadius = initialRadius;
        [container addSubview:_controlsClip];

        _controlsOverlay = [[UIImageView alloc] initWithImage:controlsImg];
        _controlsOverlay.userInteractionEnabled = NO;
        _controlsOverlay.bounds = (CGRect){CGPointZero, full.size};
        _controlsOverlay.center = CGPointMake(full.size.width / 2.0 - initialSheet.origin.x,
                                              full.size.height / 2.0 - initialSheet.origin.y);
        _controlsOverlay.alpha = opening ? 0.0 : 1.0;
        if (opening) {
            _controlsOverlay.transform = CGAffineTransformMakeTranslation(0, kControlsShiftY);
        }
        [_controlsClip addSubview:_controlsOverlay];
    }

    // 6. Single flying album cover: fixed resting bounds + single shadowPath (zero double cover).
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
    }

    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: card %@ r=%.0f, barSnap %@, controlsSnap %@, cover %@",
                            NSStringFromCGRect(card), _cardRadius,
                            barImg ? @"ok" : @"nil", controlsImg ? @"ok" : @"nil",
                            _cover ? NSStringFromCGRect(_coverRestRect) : @"none");
    return self;
}

- (void)dealloc {
    if (!_tornDown) {
        UIView *dimView = _dimView, *sheet = _sheet, *controlsClip = _controlsClip, *coverWrap = _coverWrap;
        UIView *overlay = _overlay, *bar = _bar;
        BOOL coverHidden = _coverHidden;
        dispatch_async(dispatch_get_main_queue(), ^{
            overlay.hidden = NO;
            overlay.layer.opacity = 1.0f;
            if (bar) bar.hidden = NO;
            [dimView removeFromSuperview];
            [sheet removeFromSuperview];
            [controlsClip removeFromSuperview];
            [coverWrap removeFromSuperview];
            if (coverHidden) SGRPlayerSetCoverHidden(NO);
        });
    }
}

#pragma mark - Single Unified 120 FPS GPU Animator (Tap Open & Tap Close)

- (void)startGPUTransitionWithLocalDuration:(NSTimeInterval)dur completion:(void (^)(void))onComplete {
    UIView *container = _container;
    if (!container) {
        if (onComplete) onComplete();
        return;
    }
    _gpuDriven = YES;

    CGRect full = container.bounds;
    CGFloat endRadius = screenRadius();
    CGFloat fullArtRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
    id<UITimingCurveProvider> timing = appleMusicSpring(_opening);

    if (_opening) {
        UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:timing];
        [anim addAnimations:^{
            self->_dimView.alpha = kDimMaxAlpha;

            self->_sheet.frame = full;
            if ([self->_sheet isKindOfClass:UIVisualEffectView.class]) {
                SGShapeGlass(self->_sheet, endRadius, NO);
            } else {
                self->_sheet.layer.cornerRadius = endRadius;
            }
            self->_fieldFill.layer.cornerRadius = endRadius;
            self->_fieldFill.alpha = 1.0;

            if (self->_controlsClip && self->_controlsOverlay) {
                self->_controlsClip.frame = full;
                self->_controlsClip.layer.cornerRadius = endRadius;
                self->_controlsOverlay.center = CGPointMake(full.size.width / 2.0, full.size.height / 2.0);
            }

            if (self->_coverWrap && self->_cover) {
                self->_coverWrap.transform = CGAffineTransformIdentity;
                self->_cover.layer.cornerRadius = fullArtRadius;
            }

            [UIView animateKeyframesWithDuration:0 delay:0 options:0 animations:^{
                // 1. Mini-player pinned to top of card: fades out cleanly over the first 30% of spring travel
                // so it is completely gone before the card reaches the playlist header at the top.
                if (self->_barRider) {
                    [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.18 animations:^{
                        self->_barRider.alpha = 0.0;
                    }];
                }
                // 2. Full player controls inside same card: fade 0 -> 1 and 40 pt lift across progress 0.2 .. 0.7
                if (self->_controlsOverlay) {
                    [UIView addKeyframeWithRelativeStartTime:0.14 relativeDuration:0.44 animations:^{
                        self->_controlsOverlay.alpha = 1.0;
                        self->_controlsOverlay.transform = CGAffineTransformIdentity;
                    }];
                }
                if (self->_coverWrap && SGRPlayerMotionShowing()) {
                    [UIView addKeyframeWithRelativeStartTime:0.55 relativeDuration:0.40 animations:^{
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
            CAPropertyAnimation *shadowIn = makeAppleMusicLayerAnim(@"shadowOpacity", @(0.0f), @(0.28f), dur, YES);
            _coverWrap.layer.shadowOpacity = 0.28f;
            [_coverWrap.layer addAnimation:shadowIn forKey:@"sgr_shadow"];
        }
    } else {
        CGAffineTransform endArt = (_coverWrap && _cover) ? rectToRectTransform(_coverRestRect, _barArtwork) : CGAffineTransformIdentity;

        UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:timing];
        [anim addAnimations:^{
            self->_dimView.alpha = 0.0;

            self->_sheet.frame = self->_card;
            if ([self->_sheet isKindOfClass:UIVisualEffectView.class]) {
                SGShapeGlass(self->_sheet, self->_cardRadius, NO);
            } else {
                self->_sheet.layer.cornerRadius = self->_cardRadius;
            }
            self->_fieldFill.layer.cornerRadius = self->_cardRadius;
            self->_fieldFill.alpha = kFieldMinAlpha;

            if (self->_controlsClip && self->_controlsOverlay) {
                self->_controlsClip.frame = self->_card;
                self->_controlsClip.layer.cornerRadius = self->_cardRadius;
                // On close, let controls ride DOWN inside the shrinking card (centered horizontally,
                // moving vertically WITH the card) so the shrinking cover never overlaps the track text,
                // matching Apple Music's pull-down/close sheet.
                self->_controlsOverlay.center = CGPointMake(self->_card.size.width / 2.0, full.size.height / 2.0);
            }

            if (self->_coverWrap && self->_cover) {
                self->_coverWrap.transform = endArt;
                self->_cover.layer.cornerRadius = self->_miniArtCornerUnscaled;
                self->_coverWrap.alpha = 1.0;
            }

            [UIView animateKeyframesWithDuration:0 delay:0 options:0 animations:^{
                // Full player controls fade & drift down 40 pt cleanly below the shrinking cover
                if (self->_controlsOverlay) {
                    [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.45 animations:^{
                        self->_controlsOverlay.alpha = 0.0;
                        self->_controlsOverlay.transform = CGAffineTransformMakeTranslation(0, kControlsShiftY);
                    }];
                }
                // Mini-player fades smoothly back in as the card settles into the mini-player pill
                if (self->_barRider) {
                    [UIView addKeyframeWithRelativeStartTime:0.55 relativeDuration:0.45 animations:^{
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
            CAPropertyAnimation *shadowOut = makeAppleMusicLayerAnim(@"shadowOpacity", @(_coverWrap.layer.shadowOpacity), @(0.0f), dur, NO);
            _coverWrap.layer.shadowOpacity = 0.0f;
            [_coverWrap.layer addAnimation:shadowOut forKey:@"sgr_shadow"];
        }
    }
}

#pragma mark - Interactive Finger Tracking (Swipe Down & Legacy SPTBarOverlay)

- (void)apply:(CGFloat)t {
    UIView *container = _container;
    if (!container || _gpuDriven) return;
    t = MIN(1, MAX(0, t));

    CGRect full = container.bounds;
    CGRect sheet = lerpRect(_card, full, t);
    CGFloat radius = lerp(_cardRadius, screenRadius(), t);
    CGFloat controlsT = ramp(0.2, 0.7, t);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        // Keep Spotify's real overlay & bar snapshot strictly invisible on every interactive frame
        // (Spotify's CompactOverlayTransition writes overlay.alpha = 1 during drag, which caused a
        // second sliding player behind/below our card).
        UIView *overlay = self->_overlay;
        if (overlay && overlay.layer.opacity != 0.0f) overlay.layer.opacity = 0.0f;
        UIView *bar = self->_bar;
        if (bar && !bar.hidden) bar.hidden = YES;

        // Black dim layer under card: alpha = 0.4 * progress.
        self->_dimView.alpha = kDimMaxAlpha * t;

        // Card backdrop (blur/glass + album color/gradient alpha 0.70 -> 1.0).
        self->_sheet.frame = sheet;
        self->_sheet.layer.cornerRadius = radius;
        self->_fieldFill.layer.cornerRadius = radius;
        self->_fieldFill.alpha = lerp(kFieldMinAlpha, 1.0, t);

        // Mini-player pinned to top of card: alpha 1 at 0.0 -> 0 at 0.3.
        if (self->_barRider) {
            self->_barRider.frame = CGRectMake(0, 0, sheet.size.width, self->_card.size.height);
            self->_barRider.alpha = 1.0 - ramp(0.0, 0.3, t);
        }

        // Full player controls inside same card:
        // - On open: anchored in screen space + 40 pt upward shift on progress 0.2 .. 0.7
        // - On close / interactive pull-down: ride DOWN with the card (matching Apple Music's
        //   pull-down sheet) so the shrinking cover stays cleanly above the title & controls.
        if (self->_controlsClip && self->_controlsOverlay) {
            self->_controlsClip.frame = sheet;
            self->_controlsClip.layer.cornerRadius = radius;
            if (self->_opening) {
                self->_controlsOverlay.center = CGPointMake(full.size.width / 2.0 - sheet.origin.x,
                                                            full.size.height / 2.0 - sheet.origin.y);
            } else {
                self->_controlsOverlay.center = CGPointMake(sheet.size.width / 2.0, full.size.height / 2.0);
            }
            self->_controlsOverlay.alpha = controlsT;
            self->_controlsOverlay.transform = CGAffineTransformMakeTranslation(0, kControlsShiftY * (1.0 - controlsT));
        }

        // Single flying cover (fixed bounds, GPU transform).
        if (self->_coverWrap && self->_cover) {
            CGRect curCover = lerpRect(self->_barArtwork, self->_coverRestRect, t);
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
        // Reveal the real player atomically as we remove the transition card: zero flash, zero double cover.
        if (self->_coverHidden) SGRPlayerSetCoverHidden(NO);
        overlay.hidden = NO;
        overlay.layer.opacity = 1.0f;
        if (bar) bar.hidden = NO;
        [self->_dimView removeFromSuperview];
        [self->_sheet removeFromSuperview];
        [self->_controlsClip removeFromSuperview];
        [self->_coverWrap removeFromSuperview];
    }];
    [CATransaction commit];
    _coverHidden = NO;
    _cover = nil;
    _coverWrap = nil;
    _dimView = nil;
    _barRider = nil;
    _controlsOverlay = nil;
    _controlsClip = nil;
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

// Single active follower ensures a new transition always tears down any previous one (zero leak / zero double cover).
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
        if (opening) {
            // On presentation UIKit keeps container (UITransitionView) alive after Spotify finishes,
            // so run our single unified animator at full Apple Music open duration (0.54s spring)
            // without layer speed scaling that would make the cover snap too fast.
            [morph startGPUTransitionWithLocalDuration:kAppleMusicOpenDuration completion:^{
                [follower finishWithReset:NO];
            }];
        } else {
            // On dismissal UIKit destroys container when Spotify finishes, so pace container.layer
            // to Apple Music's 0.34s close duration so our single animator finishes in exact sync.
            NSTimeInterval rawDur = overlayRawDuration(overlay, NO);
            float speed = MAX(0.75f, MIN(kCloseSpeed, (float)(rawDur / kAppleMusicCloseDuration)));
            if (fabsf(speed - 1.0f) > 0.04f) {
                setLayerSpeed(container.layer, speed);
                follower.sped = YES;
            }
            [morph startGPUTransitionWithLocalDuration:rawDur completion:^{
                [follower finishWithReset:NO];
            }];
        }
    } else {
        follower.link = [CADisplayLink displayLinkWithTarget:follower selector:@selector(tick:)];
        follower.link.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
        [follower.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        [morph apply:opening ? 0.0 : 1.0];
    }

    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: CompactOverlayTransition (%@, %@)", opening ? @"open" : @"close",
                            interactive ? @"interactive" : @"single-card-120fps");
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
