// Player redesign: Apple Music iOS 26 Liquid Glass open/close morph.
//
// Matches Apple Music iOS 26's fluid choreography:
//   - Zero-flash start: overlay starts hidden on frame 0 and tap open/close runs on a dedicated
//     120 Hz critically-damped Apple Music spring clock (no nil presentationLayer flash, no dead zone)
//   - Asymmetric real iOS 26 Liquid Glass sheet (width & bottom expand briskly while top rises smoothly,
//     keeping genuine translucent Liquid Glass refraction through the first half of expansion)
//   - Seamless full-scale content: overlay's top is pinned 1:1 to the rising sheet's top edge (zero
//     horizontal cut line, header never slides across the cover) while npv.bottomStackView (title,
//     artist, scrubber, controls, footer) rises naturally up out of the bottom of the expanding card
//     with gentle extra buoyant lift — matching Apple Music iOS 26
//   - Live mini-player header (text & play/pause, with left cover masked out) rides the top edge of
//     the expanding glass card and cross-dissolves cleanly as the player's own header blooms in
//   - Liquid-Glass-safe masking via UIView.maskView + safe 2-frame portal refresh only on cancelled pulls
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

// Critically-damped analytical spring with initial launch velocity matching Apple Music iOS 26.
// Monotonic 0 -> 1 with velvety launch and long silky deceleration.
static CGFloat springProgress(CFTimeInterval elapsed, double omega, double v0) {
    if (elapsed <= 0) return 0;
    double value = 1.0 - exp(-omega * elapsed) * (1.0 + (omega - v0) * elapsed);
    if (value < 0) return 0;
    if (value > 1) return 1;
    return (CGFloat)value;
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

static char kBottomStackFindKey;

@interface SGRPlayerMorph : NSObject
@property (nonatomic, readonly) CGFloat restY;
@end

@implementation SGRPlayerMorph {
    __weak UIView *_container, *_overlay, *_bar;
    __weak UIView *_bottomStack;  // npv.bottomStackView (title, artist, scrubber, controls, volume, footer)
    __weak UIView *_headerView;   // HeaderElementsUnit.view (minimize, playlist title, ...)
    UIView *_sheet;               // real UIGlassEffect UIVisualEffectView (or solid under Reduce Transparency)
    UIView *_fieldFill;           // album-colored backdrop blooming inside _sheet
    UIImageView *_barRider;       // mini-player bar snapshot image riding the top edge (when UIImageView)
    UIView *_barMaskView;         // clips out the left mini-cover area so flying artwork never doubles up
    UIView *_maskView;            // UIView.maskView on overlay (safe for iOS 26 UIGlassEffect)
    UIView *_coverWrap;           // soft shadow host for flying artwork
    UIImageView *_cover;
    CGRect _card, _barArtwork, _barRest, _barOrigFrame, _spotifyFrame, _cachedCoverRect;
    CGFloat _cardRadius, _spotifyAlpha, _lastSheetRadius;
    CGColorRef _overlayColor;
    BOOL _coverHidden;
    BOOL _follows;
    BOOL _opening;
    BOOL _hasStartedMotion;
}

- (CGFloat)restY {
    return CGRectGetMinY(_card);
}

- (void)follow {
    _follows = YES;
    // Keep Spotify's bar snapshot visible when we don't have a separate UIImageView rider so the
    // mini-player text & play button ride smoothly along the top edge of the expanding glass card.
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
    _lastSheetRadius = -1;
    _barArtwork = SGRNowPlayingArtworkFrameIn(container);
    _cachedCoverRect = CGRectNull;
    _spotifyAlpha = overlay.alpha;
    _opening = opening;

    _bottomStack = SGRFindByIdentifier(overlay, @"npv.bottomStackView", &kBottomStackFindKey);
    _headerView = findHeaderViewIn(overlay);

    // 1. Expanding real iOS 26 Liquid Glass sheet (matches Apple Music's translucent glass expansion).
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

    // 2. Album-colored player background blooming smoothly inside the glass sheet.
    _fieldFill = [[UIView alloc] initWithFrame:sheetContent.bounds];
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
        // Spotify 9.1.90 provides a UIView snapshot (_UIReplicantView); bring it above overlay so it rides cleanly.
        [container bringSubviewToFront:bar];
        bar.alpha = opening ? 1 : 0;
    }

    _overlayColor = CGColorRetain(overlay.layer.backgroundColor);
    overlay.layer.backgroundColor = NULL;

    // UIView.maskView clips overlay to the expanding glass sheet without breaking UIGlassEffect.
    _maskView = [[UIView alloc] initWithFrame:initialSheet];
    _maskView.backgroundColor = UIColor.blackColor;
    _maskView.layer.cornerCurve = kCACornerCurveContinuous;
    _maskView.layer.cornerRadius = initialRadius;
    overlay.maskView = _maskView;

    // Hide overlay immediately on frame 0 of open so the opened player can NEVER flash before animation begins.
    if (opening) {
        overlay.alpha = 0;
        if (_bottomStack) {
            _bottomStack.alpha = 0;
            _bottomStack.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.96, 0.96),
                                                             CGAffineTransformMakeTranslation(0, 48));
        }
        if (_headerView) {
            _headerView.alpha = 0;
        }
    }

    // 4. Flying album cover with Apple Music rounded-square corners and soft elevation shadow.
    UIImage *artwork = SGRNowPlayingArtwork(NULL, NULL);
    if (artwork && !CGRectIsNull(_barArtwork)) {
        _coverWrap = [[UIView alloc] initWithFrame:_barArtwork];
        _coverWrap.userInteractionEnabled = NO;
        _coverWrap.layer.shadowColor = UIColor.blackColor.CGColor;
        _coverWrap.layer.shadowOffset = CGSizeMake(0, 14);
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

        // Mask out the small mini-cover spot on the riding mini-bar so there is no ghost duplicate behind _coverWrap.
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
    if (logged++ < 3) SGLog(@"player morph: card %@ r=%.0f, artwork %@, stack %@, rider %@, cover %@",
                            NSStringFromCGRect(card), _cardRadius, NSStringFromCGRect(_barArtwork),
                            _bottomStack ? @"found" : @"missing", _barRider ? @"img" : (bar ? @"view" : @"none"),
                            _cover ? @"flown" : @"not flown");
    return self;
}

- (void)apply:(CGFloat)t {
    UIView *container = _container, *overlay = _overlay, *bar = _bar;
    if (!container || !overlay) return;
    t = MIN(1, MAX(0, t));

    if (!_bottomStack) _bottomStack = SGRFindByIdentifier(overlay, @"npv.bottomStackView", &kBottomStackFindKey);
    if (!_headerView) _headerView = findHeaderViewIn(overlay);

    CGRect full = container.bounds;
    if (_follows) {
        CALayer *pres = overlay.layer.presentationLayer;
        if (pres) {
            _hasStartedMotion = YES;
            _spotifyFrame = pres.frame;
        } else if (!_hasStartedMotion) {
            _spotifyFrame = (CGRect){CGPointMake(0, _opening ? full.size.height : 0), overlay.bounds.size};
        } else {
            _spotifyFrame = overlay.layer.frame;
        }
    } else {
        _spotifyFrame = overlay.frame;
    }

    // Apple Music iOS 26 asymmetric expansion:
    // Horizontal edges & bottom expand briskly into place while the top rises with the velvety spring.
    CGFloat tX = (CGFloat)(1.0 - pow(1.0 - t, 2.1));
    CGFloat tBottom = (CGFloat)(1.0 - pow(1.0 - t, 2.5));
    CGFloat left = lerp(CGRectGetMinX(_card), CGRectGetMinX(full), tX);
    CGFloat right = lerp(CGRectGetMaxX(_card), CGRectGetMaxX(full), tX);
    CGFloat top = lerp(CGRectGetMinY(_card), CGRectGetMinY(full), t);
    CGFloat bottom = lerp(CGRectGetMaxY(_card), CGRectGetMaxY(full), tBottom);
    CGRect sheet = CGRectMake(left, top, MAX(1, right - left), MAX(1, bottom - top));
    CGFloat radius = lerp(_cardRadius, screenRadius(), (CGFloat)pow(t, 0.78));

    CGPoint origin = _follows ? _spotifyFrame.origin : CGPointMake(_spotifyFrame.origin.x, sheet.origin.y);
    // Pure 2D translation (1:1 scale, ZERO shrinking): pins overlay's top EXACTLY to sheet.origin.y so:
    //   1) SGRArtworkField covers 100% of _sheet from top to bottom (ZERO horizontal cut seam!)
    //   2) Header stays strictly at the top of the card (NEVER slides across the cover art!)
    //   3) Full-scale bottomStack (title/artist/scrubber/controls) naturally rises smoothly up from the bottom of the card!
    CGFloat subShiftY = sheet.origin.y - origin.y;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        overlay.layer.sublayerTransform = CATransform3DIdentity;
        if (!self->_follows) overlay.frame = (CGRect){CGPointMake(origin.x, sheet.origin.y), self->_spotifyFrame.size};

        // Measure the resting cover rect in overlay's local bounds (== container bounds at rest).
        CGRect coverInPlayer = SGRPlayerCoverFrameIn(overlay);
        if (!CGRectIsNull(coverInPlayer) && coverInPlayer.size.width > 120) {
            self->_cachedCoverRect = coverInPlayer;
        } else {
            coverInPlayer = self->_cachedCoverRect;
        }

        // Apply pure vertical alignment shift (no scale distortion) and clip via UIView.maskView.
        overlay.layer.sublayerTransform = CATransform3DMakeTranslation(0, subShiftY, 0);
        self->_maskView.frame = CGRectMake(sheet.origin.x - origin.x, sheet.origin.y - origin.y,
                                           sheet.size.width, sheet.size.height);
        self->_maskView.layer.cornerRadius = radius;

        // Translucent real Liquid Glass early, then bloom the full player smoothly inside the card.
        overlay.alpha = ramp(0.18, 0.72, t);

        // Gentle extra buoyant lift on npv.bottomStackView (title, artist, scrubber, controls, footer)
        // on top of the sheet's upward travel so the lower half floats silkily into place like Apple Music.
        if (self->_bottomStack) {
            CGFloat stackCurve = (CGFloat)(1.0 - pow(1.0 - t, 1.75));
            CGFloat extraLift = 48.0 * (1.0 - stackCurve);
            CGFloat stackScale = lerp(0.96, 1.0, ramp(0.20, 0.92, t));
            self->_bottomStack.transform = CGAffineTransformConcat(
                CGAffineTransformMakeScale(stackScale, stackScale),
                CGAffineTransformMakeTranslation(0, extraLift)
            );
            self->_bottomStack.alpha = ramp(0.22, 0.68, t);
        }

        // Player header (v, playlist title, ...) blooms in cleanly at the top right after the mini-bar exits.
        if (self->_headerView) {
            self->_headerView.alpha = ramp(0.45, 0.86, t);
        }

        // Expanding real iOS 26 Liquid Glass sheet + album-colored backdrop fill.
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
        self->_fieldFill.alpha = ramp(0.22, 0.78, t);

        // Mini-player text & controls ride the top edge of the expanding glass card and dissolve out cleanly.
        CGFloat riderAlpha = 1.0 - ramp(0.05, 0.40, t);
        if (self->_barRider) {
            self->_barRider.frame = CGRectMake(0, 0, sheet.size.width, self->_card.size.height);
            if (self->_barMaskView) {
                CGFloat artEnd = CGRectGetMaxX(self->_barArtwork) - CGRectGetMinX(self->_card) + 2;
                self->_barMaskView.frame = CGRectMake(artEnd, 0, MAX(0, sheet.size.width - artEnd), self->_card.size.height);
            }
            self->_barRider.alpha = riderAlpha;
        } else if (bar && bar.superview == container) {
            CGFloat rise = sheet.origin.y - self->_card.origin.y;
            CGRect f = self->_follows ? self->_barOrigFrame : self->_barRest;
            f.origin.y += rise;
            bar.frame = f;
            bar.alpha = riderAlpha;
        }

        // Independent flying rounded-square artwork in container coordinates (harmonious with the rising sheet).
        if (self->_coverWrap && self->_cover) {
            if (CGRectIsNull(coverInPlayer)) {
                self->_coverWrap.hidden = YES;
            } else {
                self->_coverWrap.hidden = NO;
                if (!self->_coverHidden) {
                    SGRPlayerSetCoverHidden(YES);
                    self->_coverHidden = YES;
                }
                CGFloat tArt = (CGFloat)(1.0 - pow(1.0 - t, 1.18));
                CGRect coverFrame = lerpRect(self->_barArtwork, coverInPlayer, tArt);
                CGFloat artRadius = lerp(kMiniArtRadius, SGRRadiusArtwork * SGRPlayerCoverScale(), tArt);
                self->_coverWrap.frame = coverFrame;
                self->_cover.layer.cornerRadius = artRadius;
                self->_coverWrap.layer.shadowRadius = 22.0 * tArt;
                self->_coverWrap.layer.shadowOpacity = (float)(0.30 * ramp(0.14, 0.86, t));
                self->_coverWrap.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self->_coverWrap.bounds cornerRadius:artRadius].CGPath;
                self->_coverWrap.alpha = SGRPlayerMotionShowing() ? 1.0 - ramp(0.62, 1.0, t) : 1.0;
            }
        }
    }];
    [CATransaction commit];
}

- (void)tearDown:(BOOL)needsGlassReset {
    UIView *overlay = _overlay;
    UIView *bar = _bar;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        overlay.layer.sublayerTransform = CATransform3DIdentity;
        if (overlay.maskView == self->_maskView) overlay.maskView = nil;
        overlay.alpha = self->_follows ? 1.0 : self->_spotifyAlpha;
        if (overlay && !self->_follows) overlay.frame = self->_spotifyFrame;
        if (self->_bottomStack) {
            self->_bottomStack.transform = CGAffineTransformIdentity;
            self->_bottomStack.alpha = 1.0;
        }
        if (self->_headerView) {
            self->_headerView.transform = CGAffineTransformIdentity;
            self->_headerView.alpha = 1.0;
        }
        if (bar) {
            if (bar.maskView == self->_barMaskView) bar.maskView = nil;
            if (self->_follows) bar.hidden = NO;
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
static const CFTimeInterval kSpringOpenMax = 0.48;
static const CFTimeInterval kSpringCloseMax = 0.34;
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
@property (nonatomic) BOOL closing, wasInteractive, springDriven;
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
    CFTimeInterval now = CACurrentMediaTime();
    BOOL interactive = self.context.isInteractive;

    // Non-interactive tap-to-open and tap-to-close run on our own 120Hz Apple Music spring clock:
    // eliminates the frame-0 full-player flash and Spotify's bottom dead zone.
    if (self.springDriven && !interactive) {
        CFTimeInterval elapsed = MAX(0, now - self.startTime);
        CGFloat t;
        if (!self.closing) {
            t = springProgress(elapsed, 13.8, 5.2);
            [self.morph apply:t];
            BOOL done = (t >= 0.996 || elapsed >= kSpringOpenMax) && overlay.layer.animationKeys.count == 0;
            if (done || elapsed >= kGiveUp) [self finishWithReset:NO];
        } else {
            t = 1.0 - springProgress(elapsed, 17.5, 7.0);
            [self.morph apply:t];
            BOOL done = (t <= 0.004 || elapsed >= kSpringCloseMax) && overlay.layer.animationKeys.count == 0;
            if (done || elapsed >= kGiveUp) [self finishWithReset:NO];
        }
        return;
    }

    // Interactive pull-down (and post-release settle): tracks the finger 1:1 with zero flash on frame 0.
    CALayer *pres = overlay.layer.presentationLayer;
    CGFloat rest = self.morph.restY > 0 ? self.morph.restY : container.bounds.size.height;
    CGFloat y;
    if (pres) {
        y = pres.frame.origin.y;
    } else if (interactive) {
        y = overlay.layer.frame.origin.y;
    } else {
        y = self.closing ? 0 : rest;
    }
    [self.morph apply:rest > 0 ? MIN(1, MAX(0, 1 - y / rest)) : 1];

    // Speed up only an actual downward close after release, never a cancelled pull snapping back to top.
    if (self.closing && self.wasInteractive && !interactive && !self.sped && y > rest * 0.22) {
        runFaster(container.layer);
        self.sped = YES;
    }
    self.wasInteractive = interactive;
    BOOL settledAtTop = (y <= 0.5 && fabs(y - self.lastY) <= 0.5 && overlay.layer.animationKeys.count == 0);
    BOOL moving = overlay.layer.animationKeys.count > 0 || fabs(y - self.lastY) > 0.5 || (interactive && !settledAtTop);
    self.lastY = y;
    self.still = moving ? 0 : self.still + 1;
    if ((interactive && !settledAtTop) || !self.settledSince) self.settledSince = now;
    if ((self.still >= 3 && !interactive) || (settledAtTop && self.still >= 20) || now - self.settledSince > kGiveUp) {
        // Only trigger 2-frame glass portal reset when a dismiss pull snapped back to top (cancelled).
        [self finishWithReset:(self.closing && settledAtTop)];
    }
}

- (void)finishWithReset:(BOOL)resetGlass {
    if (!self.link) return;
    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: let go after %.2f s (%@)", CACurrentMediaTime() - self.startTime, self.springDriven ? @"spring" : @"follow");
    [self.link invalidate];
    self.link = nil;
    if (self.sped) {
        CALayer *layer = self.container.layer;
        layer.speed = 1;
        layer.beginTime = 0;
        layer.timeOffset = 0;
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
    follower.springDriven = !context.isInteractive;
    if (follower.closing && !context.isInteractive) {
        runFaster(container.layer);
        follower.sped = YES;
    }
    follower.link = [CADisplayLink displayLinkWithTarget:follower selector:@selector(tick:)];
    follower.link.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
    [follower.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    objc_setAssociatedObject(transition, &kFollowerKey, follower, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Apply initial frame (t=0 for open, t=1 for close) synchronously BEFORE the first CA commit: zero flash.
    [morph apply:opening ? 0.0 : 1.0];
    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"player morph: follows CompactOverlayTransition (%@%@)", opening ? @"open" : @"close",
                            context.isInteractive ? @", interactive" : @", spring");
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
