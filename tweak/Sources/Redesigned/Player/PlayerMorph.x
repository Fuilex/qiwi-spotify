// Player redesign: Apple Music iOS 26 Spatial Motion Engine for Spotify Now Playing.
//
// Architecture (single authoritative motion state -> unified per-frame renderer):
//   1. SGRMorphConfig       Motion parameters tuned against 60 fps reference recordings.
//   2. SGRSpring1D          Exact closed-form damped harmonic oscillator supporting arbitrary
//                           (position, velocity, target, response, dampingRatio) across
//                           underdamped / critically-damped / overdamped regimes, unclamped
//                           physical state, velocity-preserving retargeting, and physical
//                           position+velocity settle detection (refresh-rate independent:
//                           60 / 80 / 90 / 120 Hz ProMotion & Low Power Mode).
//   3. SGRGeometryCache     Invalidates cached fallback artwork geometry on any size, safe-area,
//                           or paused-scale change.
//   4. SGRSavedViewState    Captures and restores ONLY the exact original properties modified
//                           by the morph (respecting SGRLyricsFadedView and originally hidden
//                           elements) in a single atomic transaction on teardown.
//   5. Interactive dismissal is observed without changing Spotify's view tree.
//      UIKit handles cancellation. Only a confirmed close starts a custom spring.
#import <QuartzCore/QuartzCore.h>
#import <os/signpost.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Player.h"
#import "Redesigned/Kit/SGRBridges.h"
#import "Shared/Player/PlayerEvents.h"
#import "Shared/Player/PlayerState.h"
#import "Core/SGGlass.h"
#import "Core/SGMotionRate.h"

@interface SPTBarOverlayPresentationTransition : NSObject
- (id<UIViewControllerContextTransitioning>)transitioningContext;
- (UIView *)overlayView;
- (UIView *)barSnapshotView;
- (UIView *)tabBarSnapshotView;
- (CGRect)barFrame;
- (double)progress;
@end

#pragma mark - 1. Centralized Motion Calibration

typedef struct {
    // Dual-Spring physics (Apple Music multi-layered depth):
    // Container uses a tighter, heavier spring; Album Artwork uses a livelier hero spring.
    double openResponse;
    double openDamping;
    double closeResponse;
    double closeDamping;
    double releaseCloseResponse;
    double releaseCloseDamping;
    double artOpenResponse;
    double artOpenDamping;
    double artCloseResponse;
    double artCloseDamping;
    double artReleaseCloseResponse;
    double artReleaseCloseDamping;

    // Physical settle criteria (position in normalized units, velocity in units/sec)
    double settlePosEps;
    double settleVelEps;
    CFTimeInterval emergencyTimeout;

    // Container & material transition (Apple Music Liquid Glass -> album color field)
    CGFloat dimMaxAlpha;
    CGFloat dimPullMinAlpha;
    CGFloat fieldMinAlpha;      // translucent glass tint at progress = 0
    CGFloat fieldRiseStart;
    CGFloat fieldRiseEnd;
    CGFloat bgPlaneStart;       // live SGRArtworkField settles 100% before spring end
    CGFloat bgPlaneEnd;
    CGFloat rimMaxAlpha;        // subtle glass edge highlight while translucent
    CGFloat rimFadeStart;
    CGFloat rimFadeEnd;

    // Choreography windows (normalized progress 0 = mini-bar, 1 = full player)
    CGFloat miniFadeStart;
    CGFloat miniFadeEnd;
    CGFloat headerRevealStart;
    CGFloat headerRevealEnd;
    CGFloat controlsRevealStart;
    CGFloat controlsRevealEnd;
    CGFloat controlsStaggerSpan;
    CGFloat controlsMaxLiftY;
    CGFloat artworkShadowStart;
    CGFloat artworkShadowEnd;
    CGFloat screenRadiusFallback;
} SGRMorphConfig;

static const SGRMorphConfig kMorphConfig = {
    // Calibrated directly against iOS 26 Apple Music side-by-side recordings:
    // - Open: smooth, substantial expansion (0.44 / 0.86) with slightly livelier artwork (0.46 / 0.82)
    // - Close: smooth, springy 120Hz Apple Music cushion bounce (0.44 / 0.76) with full unclamped arc
    .openResponse = 0.44,
    .openDamping = 0.86,
    .closeResponse = 0.44,
    .closeDamping = 0.76,
    .releaseCloseResponse = 0.40,
    .releaseCloseDamping = 0.77,
    .artOpenResponse = 0.46,
    .artOpenDamping = 0.82,
    .artCloseResponse = 0.44,
    .artCloseDamping = 0.76,
    .artReleaseCloseResponse = 0.40,
    .artReleaseCloseDamping = 0.77,

    .settlePosEps = 0.0008,
    .settleVelEps = 0.008,
    .emergencyTimeout = 1.45,

    // Material continuity: fieldMinAlpha = 0.0 so at p = 0 the card is 100% pure Liquid Glass
    // matching the live mini-player pixel-for-pixel (ZERO dark tint flash on close handoff!).
    .dimMaxAlpha = 0.44,
    .dimPullMinAlpha = 0.08,
    .fieldMinAlpha = 0.0,
    .fieldRiseStart = 0.06,
    .fieldRiseEnd = 0.68,
    .bgPlaneStart = 0.40,
    .bgPlaneEnd = 0.80,
    .rimMaxAlpha = 0.12,
    .rimFadeStart = 0.24,
    .rimFadeEnd = 0.72,

    // Synchronized choreography: mini-player clears cleanly on open (0.0->0.20) and returns
    // early on close (0.42->0.0, overridden below); full controls rise smoothly in 0.18->0.68.
    .miniFadeStart = 0.0,
    .miniFadeEnd = 0.20,
    .headerRevealStart = 0.28,
    .headerRevealEnd = 0.68,
    .controlsRevealStart = 0.18,
    .controlsRevealEnd = 0.68,
    .controlsStaggerSpan = 0.040,
    .controlsMaxLiftY = 16.0,
    .artworkShadowStart = 0.24,
    .artworkShadowEnd = 0.84,
    .screenRadiusFallback = 55.0,
};

#pragma mark - 2. Exact Analytical 1D Spring Engine (Unclamped State, Continuous Velocity)

typedef struct {
    double position;
    double velocity;
    double target;
    double response;
    double damping;
} SGRSpring1D;

static SGRSpring1D SGRSpringMake(double pos, double vel, double target, double response, double damping) {
    SGRSpring1D s;
    s.position = pos;
    s.velocity = vel;
    s.target = target;
    s.response = MAX(0.05, response);
    s.damping = MAX(0.20, damping);
    return s;
}

static void SGRSpringRetarget(SGRSpring1D *s, double target, double response, double damping) {
    if (!s) return;
    s->target = target;
    s->response = MAX(0.05, response);
    s->damping = MAX(0.20, damping);
}

// Advances (position, velocity) analytically over exact dt (frame-rate independent).
static void SGRSpringStep(SGRSpring1D *s, double dt) {
    if (!s || dt <= 0.0) return;
    if (dt > 0.05) dt = 0.05; // Protect against main-thread hitch / background resume spikes.

    double x0 = s->position - s->target;
    double v0 = s->velocity;
    double w = (2.0 * M_PI) / s->response;
    double z = s->damping;

    double x, v;
    if (fabs(z - 1.0) < 1e-4) {
        // Critically damped: x(t) = e^(-wt) * (x0 + (v0 + w*x0)*t)
        double e = exp(-w * dt);
        double c1 = x0;
        double c2 = v0 + w * x0;
        x = e * (c1 + c2 * dt);
        v = e * (c2 - w * (c1 + c2 * dt));
    } else if (z < 1.0) {
        // Underdamped
        double sq = sqrt(1.0 - z * z);
        double wd = w * sq;
        double e = exp(-z * w * dt);
        double A = x0;
        double B = (v0 + z * w * x0) / wd;
        double cs = cos(wd * dt);
        double sn = sin(wd * dt);
        x = e * (A * cs + B * sn);
        v = e * ((-z * w * A + wd * B) * cs + (-z * w * B - wd * A) * sn);
    } else {
        // Overdamped
        double sq = sqrt(z * z - 1.0);
        double r1 = -w * (z - sq);
        double r2 = -w * (z + sq);
        double denom = r1 - r2;
        double c1 = (v0 - r2 * x0) / denom;
        double c2 = (r1 * x0 - v0) / denom;
        double e1 = exp(r1 * dt);
        double e2 = exp(r2 * dt);
        x = c1 * e1 + c2 * e2;
        v = c1 * r1 * e1 + c2 * r2 * e2;
    }
    s->position = s->target + x;
    s->velocity = v;
}

static BOOL SGRSpringIsSettled(SGRSpring1D s, double posEps, double velEps) {
    return fabs(s.position - s.target) <= posEps && fabs(s.velocity) <= velEps;
}

#pragma mark - 3. Math, Projection, Rubberband & Color Helpers

static inline CGFloat clamp01(CGFloat x) {
    return x < 0.0 ? 0.0 : (x > 1.0 ? 1.0 : x);
}

static inline CGFloat lerp(CGFloat a, CGFloat b, CGFloat t) {
    return a + (b - a) * t;
}

static inline CGRect SGRMorphRect(CGRect from, CGRect to, CGFloat t, CGFloat verticalT) {
    return CGRectMake(lerp(from.origin.x, to.origin.x, t),
                      lerp(from.origin.y, to.origin.y, verticalT),
                      lerp(from.size.width, to.size.width, t),
                      lerp(from.size.height, to.size.height, t));
}

static inline CGFloat smoothstep(CGFloat edge0, CGFloat edge1, CGFloat x) {
    if (edge1 <= edge0) return x >= edge1 ? 1.0 : 0.0;
    CGFloat u = clamp01((x - edge0) / (edge1 - edge0));
    return u * u * (3.0 - 2.0 * u);
}

// Progressive boundary resistance for upward over-pull past y = 0.
static CGFloat screenCornerRadius(void) {
    static CGFloat radius;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        radius = kMorphConfig.screenRadiusFallback;
        @try {
            id value = [UIScreen.mainScreen valueForKey:@"_displayCornerRadius"];
            if ([value respondsToSelector:@selector(doubleValue)] && [value doubleValue] > 0) {
                radius = [value doubleValue];
            }
        } @catch (__unused NSException *e) {}
    });
    return radius;
}

// Fast 8x8 pixel average of album artwork so cold first open never flashes neutral/black.
static __weak UIImage *sg_cachedDomArt;
static UIColor *sg_cachedDomColor;

static UIColor *dominantColorFromArtwork(UIImage *image) {
    if (!image || !image.CGImage) return [UIColor colorWithWhite:0.14 alpha:1.0];
    if (image == sg_cachedDomArt && sg_cachedDomColor) return sg_cachedDomColor;
    enum { kSide = 8 };
    uint8_t px[kSide * kSide * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, kSide, kSide, 8, kSide * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return [UIColor colorWithWhite:0.14 alpha:1.0];
    CGContextDrawImage(ctx, CGRectMake(0, 0, kSide, kSide), image.CGImage);
    CGContextRelease(ctx);
    double r = 0, g = 0, b = 0;
    for (int i = 0; i < kSide * kSide; i++) {
        r += px[i * 4];
        g += px[i * 4 + 1];
        b += px[i * 4 + 2];
    }
    double n = kSide * kSide * 255.0;
    UIColor *avg = [UIColor colorWithRed:r / n green:g / n blue:b / n alpha:1.0];
    UIColor *result = [UIColor colorWithRed:(r / n) * 0.62 green:(g / n) * 0.62 blue:(b / n) * 0.62 alpha:1.0];
    if (SGRMusicStyle()) {
        CGFloat h = 0, s = 0, br = 0, a = 1;
        if ([avg getHue:&h saturation:&s brightness:&br alpha:&a]) {
            result = [UIColor colorWithHue:h saturation:MIN(0.84, s * 0.98)
                                brightness:0.165 + 0.26 * br alpha:1.0];
        }
    }
    sg_cachedDomArt = image;
    sg_cachedDomColor = result;
    return result;
}

static UIView *findHeaderViewIn(UIView *root) {
    if (!root) return nil;
    static Class headerClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        headerClass = NSClassFromString(@"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit");
    });
    if (!headerClass) return nil;
    __block UIView *found = nil;
    SGForEachView(root, ^(UIView *v) {
        if (found) return;
        UIResponder *next = v.nextResponder;
        if ([next isKindOfClass:headerClass] && ((UIViewController *)next).viewIfLoaded == v) {
            found = v;
        }
    });
    return found;
}

#pragma mark - 4. Layout-Aware Geometry Cache

typedef struct {
    CGRect coverRect;
    CGSize containerSize;
    UIEdgeInsets safeArea;
    CGFloat coverScale;
    BOOL valid;
} SGRCoverGeometryCache;

static SGRCoverGeometryCache sg_coverCache;

static BOOL geometryCacheMatches(CGSize containerSize, UIEdgeInsets safe, CGFloat scale) {
    if (!sg_coverCache.valid || sg_coverCache.coverRect.size.width < 100.0) return NO;
    return fabs(sg_coverCache.containerSize.width - containerSize.width) < 1.0
        && fabs(sg_coverCache.containerSize.height - containerSize.height) < 1.0
        && fabs(sg_coverCache.safeArea.top - safe.top) < 1.0
        && fabs(sg_coverCache.safeArea.bottom - safe.bottom) < 1.0
        && fabs(sg_coverCache.coverScale - scale) < 0.01;
}

static CGRect resolveCoverRestRect(UIView *overlay, UIView *container, BOOL *outIsExact) {
    CGFloat scale = SGRPlayerCoverScale();
    CGSize size = container.bounds.size;
    UIEdgeInsets safe = container.safeAreaInsets;

    // In Apple Music portrait style, the resting artwork position is 100% deterministic
    // from screen size, safe area, and paused scale — use it directly so the cover never
    // flies to Spotify's unaligned lower position and then jumps upward after opening.
    if (SGRMusicStyle() && size.height >= 700.0 && size.height > size.width) {
        CGFloat top = MAX(safe.top + 32.0, round(size.height * 0.109));
        CGFloat fullSide = SGMusicArtSide(size, top);
        CGFloat scaledSide = round(fullSide * scale);
        CGFloat centerY = top + fullSide * 0.5;
        CGRect rect = CGRectMake(round((size.width - scaledSide) * 0.5),
                                 round(centerY - scaledSide * 0.5), scaledSide, scaledSide);
        if (outIsExact) *outIsExact = YES;
        return rect;
    }

    CGRect live = SGRPlayerCoverFrameIn(overlay);
    if (!CGRectIsNull(live) && live.size.width > 100.0 && live.size.height > 100.0) {
        sg_coverCache.coverRect = live;
        sg_coverCache.containerSize = size;
        sg_coverCache.safeArea = safe;
        sg_coverCache.coverScale = scale;
        sg_coverCache.valid = YES;
        if (outIsExact) *outIsExact = YES;
        return live;
    }
    if (outIsExact) *outIsExact = NO;
    if (geometryCacheMatches(size, safe, scale)) {
        return sg_coverCache.coverRect;
    }
    if (size.width > 200.0 && size.height > 400.0) {
        CGFloat fullSide = MAX(200.0, size.width - 48.0);
        CGFloat scaledSide = round(fullSide * scale);
        CGFloat topY = round(safe.top + 66.0 + (fullSide - scaledSide) * 0.5);
        return CGRectMake(round((size.width - scaledSide) * 0.5), topY, scaledSide, scaledSide);
    }
    return CGRectNull;
}

#pragma mark - 5. State Restoration Records

@interface SGRSavedViewProp : NSObject
@property (nonatomic, weak) UIView *view;
@property (nonatomic) CGFloat alpha;
@property (nonatomic) CGAffineTransform transform;
@property (nonatomic) CGFloat staggerOffset;
@end

@implementation SGRSavedViewProp
@end

#pragma mark - 6. Non-Retaining CADisplayLink Proxy

@interface SGRDisplayLinkProxy : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic) SEL action;
@end

@implementation SGRDisplayLinkProxy
- (void)handleTick:(CADisplayLink *)link {
    id t = self.target;
    if (!t) {
        [link invalidate];
        return;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [t performSelector:self.action withObject:link];
#pragma clang diagnostic pop
}
@end

#pragma mark - 7. Explicit State Machine & Diagnostics

typedef NS_ENUM(NSInteger, SGRMorphPhase) {
    SGRMorphPhaseIdle = 0,
    SGRMorphPhaseOpening,
    SGRMorphPhaseInteractivePulling,
    SGRMorphPhaseClosingMorph,
    SGRMorphPhaseFinishing,
    SGRMorphPhaseDisposed,
};

typedef struct {
    BOOL valid;
    double progress;
    double velocity;
    CGRect sheetRect;
    CGFloat sheetRadius;
    CGRect coverRect;
    BOOL hasCoverRect;
} SGRHandoffSnapshot;

static os_log_t morphSignpostLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create("com.qiwi.spotify", OS_LOG_CATEGORY_POINTS_OF_INTEREST);
    });
    return log;
}

static BOOL morphProfilerEnabled(void) {
    return SGEnabled(@"spotifyglass.debug.morphProfiler");
}

static char kBottomStackFindKey;
static NSString *const SGRPositionHoldKey = @"qiwi.player.transitionPosition";
static UIVisualEffectView *sg_pooledGlass;

static UIVisualEffectView *borrowPooledGlass(void) {
    UIVisualEffectView *blur = sg_pooledGlass;
    if (!blur || blur.superview != nil) {
        blur = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
        blur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        blur.userInteractionEnabled = NO;
        blur.accessibilityElementsHidden = YES;
        if (!sg_pooledGlass) sg_pooledGlass = blur;
    }
    return blur;
}

#pragma mark - 8. Unified Motion Renderer & Session (SGRPlayerMorph)

@interface SGRPlayerMorph : NSObject
@property (nonatomic, readonly) uint64_t sessionID;
@property (nonatomic, readonly) CGRect cardRect;
@property (nonatomic, readonly) CGFloat cardRadius;
@property (nonatomic, readonly) CGFloat endRadius;
@property (nonatomic, readonly) CGRect currentSheetRect;
@property (nonatomic, readonly) CGFloat currentSheetRadius;
@property (nonatomic, readonly) CGRect currentCoverRect;
@property (nonatomic, readonly) BOOL hasCover;
@property (nonatomic, readonly) BOOL tornDown;
@end

@implementation SGRPlayerMorph {
    uint64_t _sessionID;
    __weak UIView *_container;
    __weak UIView *_overlay;
    __weak UIView *_bar;
    __weak UIView *_tabBarSnap;

    // Managed subviews of overlay + exact saved original properties
    SGRSavedViewProp *_savedBgPlane;
    SGRSavedViewProp *_savedHeader;
    NSArray<SGRSavedViewProp *> *_savedControls;

    // Saved original overlay / bar properties
    CGColorRef _savedOverlayBgColor;
    CATransform3D _savedOverlaySubTransform;
    CGFloat _savedOverlayAlpha;
    CGRect _savedOverlayFrame;
    BOOL _savedOverlayClips;
    CALayer *_savedOverlayLayerMask;
    BOOL _opening;
    SGRHandoffSnapshot _handoff;
    CGRect _estimatedCover;
    CFTimeInterval _coverResolvedAt;
    BOOL _savedBarHidden;
    CGFloat _savedBarAlpha;
    CGFloat _savedTabBarAlpha;

    // Temporary visual hierarchy (strict z-order, zero per-frame allocation)
    UIView *_dimView;           // below _glassView
    UIVisualEffectView *_glassView; // standalone iOS 26 Liquid Glass with native cornerConfiguration (zero offscreen clip!)
    UIView *_sheet;             // lightweight rounded clipping card for _fieldFill + _rimLayer (above _glassView, below overlay)
    CALayer *_fieldFill;        // album color CALayer inside _sheet.layer (zero UIView layout churn)
    CALayer *_rimLayer;         // subtle glass specular border while translucent
    CALayer *_maskLayer;        // pure vector CALayer mask on overlay.layer (zero UIView maskView overhead)
    UIView *_frontClip;         // single merged clipped container above overlay for mini-bar + flying cover
    UIView *_coverWrap;         // fixed-bounds shadow host, GPU center+scale only
    UIImageView *_cover;        // single artwork image view
    id _artworkObserver;
    UIImageView *_barRider;     // crisp unstretched mini-player content snapshot
    UIView *_progressTrack;
    CGRect _progressFrame;
    CGFloat _progressOriginAlpha;
    CGFloat _lastGlassRadius;
    BOOL _coverVisible;         // whether _coverWrap is visible inside _frontClip

    // Resolved & live geometry
    CGRect _cardRect;
    CGRect _barArtworkRect;
    CGFloat _miniRadius;
    CGRect _coverRestRect;
    CGRect _morphStartSheet;
    CGFloat _morphStartRadius;
    CGFloat _releaseDimAlpha;
    CGRect _morphStartCover;
    BOOL _useCustomMorphOrigin;

    CGRect _currentSheetRect;
    CGFloat _currentSheetRadius;
    CGRect _currentCoverRect;

    CGFloat _cardRadius;
    CGFloat _endRadius;
    CGFloat _fullArtRadius;
    float _restingShadowOpacity;

    BOOL _follows;
    BOOL _holdsPosition;
    CGPoint _heldOrigin;
    BOOL _coverExact;
    BOOL _coverHidden, _defersMotion;
    BOOL _tornDown;
}

@synthesize sessionID = _sessionID;
@synthesize cardRect = _cardRect;
@synthesize cardRadius = _cardRadius;
@synthesize endRadius = _endRadius;
@synthesize currentSheetRect = _currentSheetRect;
@synthesize currentSheetRadius = _currentSheetRadius;
@synthesize currentCoverRect = _currentCoverRect;
@synthesize tornDown = _tornDown;

// Upgrade the thumbnail in place if full resolution arrives during the spring.
// Never hand a late result to a newer transition or overwrite a custom cover.
- (void)watchTransitionArtwork {
    __weak SGRPlayerMorph *weakSelf = self;
    NSString *initialURI = [SGURIString(SGPlayerState().track.URI) copy];
    _artworkObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:SGRNowPlayingArtworkDidChangeNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            SGRPlayerMorph *motion = weakSelf;
            if (!motion || motion->_tornDown || !motion->_cover) return;
            NSString *uri = SGURIString(SGPlayerState().track.URI);
            if (!uri.length || ![uri isEqualToString:note.userInfo[@"trackURI"]]) return;
            UIImage *image = SGRNowPlayingTransitionArtwork();
            if (!image) return;
            if (![initialURI isEqualToString:uri]) motion->_barRider.hidden = YES;
            if (motion->_cover.image != image) motion->_cover.image = image;
        }];
}

- (void)stopWatchingArtwork {
    if (!_artworkObserver) return;
    [NSNotificationCenter.defaultCenter removeObserver:_artworkObserver];
    _artworkObserver = nil;
}

- (BOOL)hasCover {
    return _coverWrap != nil;
}

- (void)holdPositionForSpring {
    // Keep Spotify's transition and completion alive, but let the sheet alone
    // position its contents. Sampling presentationLayer and correcting it on
    // the next vsync leaves a one-frame error, especially during completion.
    UIView *overlay = _overlay, *container = _container;
    if (!_follows || _holdsPosition || !overlay || !container ||
        !CATransform3DIsIdentity(overlay.layer.transform)) return;
    _heldOrigin = overlay.frame.origin;
    CGPoint position = overlay.layer.position;
    // On dismissal Spotify has already moved the model frame off screen.
    // Use the expanded origin without changing the model or its final target.
    if (!_opening) {
        position.y += container.bounds.origin.y - _heldOrigin.y;
        _heldOrigin.y = container.bounds.origin.y;
    }
    CABasicAnimation *hold = [CABasicAnimation animationWithKeyPath:@"position"];
    hold.fromValue = hold.toValue = [NSValue valueWithCGPoint:position];
    hold.duration = kMorphConfig.emergencyTimeout + 1.0;
    hold.additive = NO;
    SGApply120Hz(hold, container.window);
    [overlay.layer addAnimation:hold forKey:SGRPositionHoldKey];
    _holdsPosition = YES;
}

- (void)enableFollowModeWithTabBarSnapshot:(UIView *)tabBarSnap {
    _follows = YES;
    if (_bar) {
        _bar.hidden = YES;
    }
    [self hideTabBarSnapshot:tabBarSnap];
}

- (void)hideTabBarSnapshot:(UIView *)tabBarSnap {
    if (tabBarSnap && _tabBarSnap != tabBarSnap) {
        _tabBarSnap.alpha = _savedTabBarAlpha;
        _tabBarSnap = tabBarSnap;
        _savedTabBarAlpha = tabBarSnap.alpha;
        tabBarSnap.alpha = 0.0;
    }
}

- (void)captureControlsInOverlay:(UIView *)overlay {
    UIView *bottomStack = SGRFindByIdentifier(overlay, @"npv.bottomStackView", &kBottomStackFindKey);
    if (!bottomStack) return;

    // Animate bottomStack as ONE single composited group (1 GPU layer instead of 6 separate
    // offscreen alpha+plusLighter passes per 8.33ms frame!) when lyrics aren't fading children.
    if (!bottomStack.hidden && bottomStack.alpha > 0.01 && !SGRLyricsFadedView(bottomStack) && !SGRPlayerLyricsOpen()) {
        SGRSavedViewProp *prop = [SGRSavedViewProp new];
        prop.view = bottomStack;
        prop.alpha = bottomStack.alpha;
        prop.transform = bottomStack.transform;
        prop.staggerOffset = 0.0;
        _savedControls = @[prop];
        return;
    }

    NSMutableArray<SGRSavedViewProp *> *list = [NSMutableArray array];
    NSMutableArray<UIView *> *children = [NSMutableArray array];
    if ([bottomStack isKindOfClass:UIStackView.class]) {
        [children addObjectsFromArray:((UIStackView *)bottomStack).arrangedSubviews];
        for (UIView *sub in bottomStack.subviews) {
            if (![children containsObject:sub]) [children addObject:sub];
        }
    } else {
        [children addObjectsFromArray:bottomStack.subviews];
    }

    // Filter to visible, non-lyrics-owned children so we never alter hidden or lyrics-managed views.
    NSMutableArray<UIView *> *eligible = [NSMutableArray array];
    for (UIView *sub in children) {
        BOOL isVolume = [NSStringFromClass(sub.class) isEqualToString:@"SGRVolumeRow"];
        if (SGRLyricsFadedView(sub)) continue;
        if (isVolume && SGRPlayerVolumeOn() && !sub.hidden) {
            [eligible addObject:sub];
            continue;
        }
        if (sub.hidden || sub.alpha <= 0.01) continue;
        [eligible addObject:sub];
    }

    if (eligible.count >= 2 && eligible.count <= 10) {
        // Sort top-to-bottom so Track Info -> Timeline -> Playback Controls -> Volume -> Footer rise coherently.
        [eligible sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            return [@(a.frame.origin.y) compare:@(b.frame.origin.y)];
        }];
        NSUInteger count = eligible.count;
        for (NSUInteger i = 0; i < count; i++) {
            UIView *v = eligible[i];
            BOOL isVolume = [NSStringFromClass(v.class) isEqualToString:@"SGRVolumeRow"];
            SGRSavedViewProp *prop = [SGRSavedViewProp new];
            prop.view = v;
            prop.alpha = isVolume ? 1.0 : v.alpha;
            prop.transform = v.transform;
            prop.staggerOffset = count > 1 ? ((CGFloat)i / (CGFloat)(count - 1)) * kMorphConfig.controlsStaggerSpan : 0.0;
            [list addObject:prop];
        }
    } else if (!bottomStack.hidden && bottomStack.alpha > 0.01 && !SGRLyricsFadedView(bottomStack)) {
        SGRSavedViewProp *prop = [SGRSavedViewProp new];
        prop.view = bottomStack;
        prop.alpha = bottomStack.alpha;
        prop.transform = bottomStack.transform;
        prop.staggerOffset = 0.0;
        [list addObject:prop];
    }
    _savedControls = [list copy];
}

- (instancetype)initWithSessionID:(uint64_t)sessionID
                        container:(UIView *)container
                          overlay:(UIView *)overlay
                              bar:(UIView *)bar
                          opening:(BOOL)opening
                      interactive:(BOOL)interactive {
    CGFloat radius = 0;
    CGRect card = CGRectNull, tappedArtworkRect = CGRectNull;
    UIImage *tappedContent = nil;
    CGFloat progressAlpha = 1;
    BOOL fromDock = opening && SGRConsumeDockOpening(container, &card, &tappedArtworkRect, &radius,
                                                     &tappedContent, &progressAlpha);
    if (!fromDock) card = SGRNowPlayingCardFrameIn(container, &radius);
    if (CGRectIsNull(card) || CGRectIsEmpty(card)) return nil;
    if (!(self = [super init])) return nil;

    _sessionID = sessionID;
    _container = container;
    _overlay = overlay;
    _bar = bar;
    _cardRect = card;
    _cardRadius = radius > 0 ? radius : 26.0;
    _endRadius = screenCornerRadius();
    _fullArtRadius = SGRRadiusArtwork * SGRPlayerCoverScale();
    _barArtworkRect = fromDock ? tappedArtworkRect : SGRNowPlayingArtworkFrameIn(container);
    _progressOriginAlpha = progressAlpha;
    _miniRadius = SGRMiniArtworkRadius(CGRectGetWidth(_barArtworkRect), SGFlag(SGRKeyNowPlayingRoundedArtwork, YES));

    // Save exact original overlay & bar state before touching any property.
    _savedOverlayAlpha = overlay.alpha;
    _savedOverlayFrame = overlay.frame;
    _savedOverlayClips = overlay.clipsToBounds;
    _savedOverlayLayerMask = overlay.layer.mask;
    _opening = opening;
    _defersMotion = opening && SGRPlayerBackground() == SGRPlayerBackgroundAnimated;
    if (_defersMotion) SGRPlayerMotionOpening(sessionID, YES);
    _savedOverlaySubTransform = overlay.layer.sublayerTransform;
    _savedOverlayBgColor = CGColorRetain(overlay.layer.backgroundColor);
    if (bar) {
        _savedBarHidden = bar.hidden;
        _savedBarAlpha = bar.alpha;
    }

    CGRect full = container.bounds;

    // A closing overlay is already laid out when the gesture ends.
    // Run a single layout pass on open (avoiding a double full-tree pass on cold launch).
    if (opening && !interactive) {
        [UIView performWithoutAnimation:^{
            [overlay layoutIfNeeded];
            if (SGRMusicStyle()) SGRPlayerAlignMusicCoverIn(overlay);
        }];
    }

    // Resolve visual groups inside overlay once (zero view-tree scans inside 120 Hz tick).
    UIView *headerView = findHeaderViewIn(overlay);
    if (headerView && !headerView.hidden && headerView.alpha > 0.01) {
        _savedHeader = [SGRSavedViewProp new];
        _savedHeader.view = headerView;
        _savedHeader.alpha = headerView.alpha;
        _savedHeader.transform = headerView.transform;
    }
    [self captureControlsInOverlay:overlay];

    // Only fly the thumbnail to a full-size destination that actually exists.
    // Animated backgrounds (including late posters) and Fill have no such cover.
    BOOL fullCover = SGRPlayerUsesFullCover();
    _coverRestRect = fullCover ? resolveCoverRestRect(overlay, container, &_coverExact) : CGRectNull;

    // Resolve album color & immediately sync field if track changed while player was closed
    // (e.g. skipped via mini-player) so frame 0 never shows the previous track's background color!
    NSString *trackURI = SGURIString(SGPlayerState().track.URI);
    UIImage *artwork = SGRNowPlayingTransitionArtwork();
    SGRArtworkField *field = SGRPlayerField();
    UIColor *fieldColor = field.fieldColor;
    BOOL isNeutral = (!fieldColor || CGColorEqualToColor(fieldColor.CGColor, SGRNeutralField().CGColor));
    BOOL staleField = (trackURI.length > 0 && (!field.artworkIdentity.length || ![field.artworkIdentity isEqualToString:trackURI]));
    UIColor *fillColor = (isNeutral || staleField) ? dominantColorFromArtwork(artwork) : fieldColor;
    if (field && artwork && (isNeutral || staleField)) {
        [field setImmediateColor:fillColor];
        if (trackURI.length) [field setArtwork:artwork identity:trackURI animated:NO];
    }

    UIView *bgCandidate = field.superview ?: field;
    if (bgCandidate && [bgCandidate isDescendantOfView:overlay] && bgCandidate != overlay
        && !(headerView && [headerView isDescendantOfView:bgCandidate])) {
        _savedBgPlane = [SGRSavedViewProp new];
        _savedBgPlane.view = bgCandidate;
        _savedBgPlane.alpha = bgCandidate.alpha;
        _savedBgPlane.transform = bgCandidate.transform;
    }

    CGRect initialSheet = opening ? card : full;
    CGFloat initialRadius = opening ? _cardRadius : _endRadius;
    _currentSheetRect = initialSheet;
    _currentSheetRadius = initialRadius;
    _currentCoverRect = opening && fullCover ? _barArtworkRect : _coverRestRect;

    // Build all temporary layers atomically with implicit CA actions disabled (perfect first frame).
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        // 1. Lightweight card for _fieldFill + _rimLayer; standalone _glassView directly below it
        //    using iOS 26 native cornerConfiguration (ZERO clipsToBounds / offscreen masking on glass!).
        self->_sheet = [[UIView alloc] initWithFrame:initialSheet];
        self->_sheet.backgroundColor = SGRReduceTransparency() ? SGRSolidGlassFill() : UIColor.clearColor;
        self->_sheet.layer.cornerCurve = kCACornerCurveContinuous;
        self->_sheet.layer.cornerRadius = initialRadius;
        self->_sheet.clipsToBounds = YES;
        self->_sheet.userInteractionEnabled = NO;
        self->_sheet.accessibilityElementsHidden = YES;
        [container insertSubview:self->_sheet belowSubview:overlay];

        if (!SGRReduceTransparency()) {
            // Reuse a single pre-warmed Liquid Glass view across opens/closes so frame 0
            // (even on cold launch!) never stalls allocating a fresh Metal glass pipeline.
            UIVisualEffectView *blur = borrowPooledGlass();
            blur.frame = initialSheet;
            SGShapeGlass(blur, initialRadius, NO);
            self->_lastGlassRadius = initialRadius;
            // Keep _glassView mounted & warm from frame 0 on BOTH open and close so toggling
            // hidden mid-flight never stalls the GPU rebuilding CABackdropLayer on close!
            blur.hidden = NO;
            [container insertSubview:blur belowSubview:self->_sheet];
            self->_glassView = blur;
        }

        // 2. Dimming scrim under glass & card.
        self->_dimView = [[UIView alloc] initWithFrame:full];
        self->_dimView.userInteractionEnabled = NO;
        self->_dimView.accessibilityElementsHidden = YES;
        self->_dimView.backgroundColor = UIColor.blackColor;
        self->_dimView.alpha = opening ? 0.0 : kMorphConfig.dimMaxAlpha;
        [container insertSubview:self->_dimView belowSubview:(self->_glassView ?: self->_sheet)];

        // 3. Album tint CALayer over glass (zero UIView autoresizing layout pass per frame).
        self->_fieldFill = [CALayer layer];
        self->_fieldFill.actions = @{@"bounds": NSNull.null, @"position": NSNull.null,
                                     @"frame": NSNull.null, @"opacity": NSNull.null};
        self->_fieldFill.frame = self->_sheet.bounds;
        self->_fieldFill.backgroundColor = fillColor.CGColor;
        self->_fieldFill.opacity = opening ? (float)kMorphConfig.fieldMinAlpha : 1.0f;
        [self->_sheet.layer addSublayer:self->_fieldFill];

        // Subtle Liquid Glass light-catching edge while translucent.
        if (!SGRReduceTransparency()) {
            self->_rimLayer = [CALayer layer];
            self->_rimLayer.actions = @{@"bounds": NSNull.null, @"position": NSNull.null,
                                        @"frame": NSNull.null, @"cornerRadius": NSNull.null,
                                        @"opacity": NSNull.null};
            self->_rimLayer.frame = self->_sheet.bounds;
            self->_rimLayer.cornerCurve = kCACornerCurveContinuous;
            self->_rimLayer.cornerRadius = initialRadius;
            self->_rimLayer.borderWidth = 0.5;
            self->_rimLayer.borderColor = [UIColor colorWithWhite:1.0 alpha:1.0].CGColor;
            self->_rimLayer.opacity = 0.0f;
            [self->_sheet.layer addSublayer:self->_rimLayer];
        }

        // Lift overlay's own backgroundColor & disable bounds clipping so sublayerTransform + _maskLayer
        // clip exclusively to _sheet with zero secondary clipping boundary.
        overlay.layer.backgroundColor = NULL;
        overlay.clipsToBounds = NO;

        // 4. Pure opaque vector CALayer mask (eliminates UIView.maskView layout/trait overhead).
        self->_maskLayer = [CALayer layer];
        self->_maskLayer.actions = @{@"bounds": NSNull.null, @"position": NSNull.null,
                                     @"frame": NSNull.null, @"cornerRadius": NSNull.null};
        self->_maskLayer.backgroundColor = UIColor.blackColor.CGColor;
        self->_maskLayer.opaque = YES;
        self->_maskLayer.cornerCurve = kCACornerCurveContinuous;
        self->_maskLayer.cornerRadius = initialRadius;
        self->_maskLayer.frame = full;
        overlay.layer.mask = opening ? nil : self->_maskLayer;

        // 5. Single merged clipped container above overlay for mini-player content + flying cover.
        self->_frontClip = [[UIView alloc] initWithFrame:initialSheet];
        self->_frontClip.userInteractionEnabled = NO;
        self->_frontClip.accessibilityElementsHidden = YES;
        self->_frontClip.clipsToBounds = YES;
        self->_frontClip.layer.cornerCurve = kCACornerCurveContinuous;
        self->_frontClip.layer.cornerRadius = initialRadius;
        [container insertSubview:self->_frontClip aboveSubview:overlay];

        // 5a. Mini-player text & buttons pinned to top of card (behind flying cover inside _frontClip).
        UIImage *barImg = tappedContent ?: SGRNowPlayingBarContentSnapshot();
        BOOL miniOnly = !fullCover && artwork && !CGRectIsNull(self->_barArtworkRect)
                        && !CGRectIsEmpty(self->_barArtworkRect);
        if (barImg || miniOnly) {
            if (progressAlpha > 0) {
                self->_progressTrack = SGRNowPlayingTransitionProgress();
                self->_progressFrame = fromDock ? (CGRect){CGPointZero, card.size} : self->_progressTrack.frame;
                self->_progressTrack.frame = self->_progressFrame;
                self->_progressTrack.alpha = opening ? progressAlpha : 0;
                [self->_frontClip addSubview:self->_progressTrack];
            }
            self->_barRider = [[UIImageView alloc] initWithImage:barImg];
            self->_barRider.userInteractionEnabled = NO;
            self->_barRider.contentMode = UIViewContentModeScaleAspectFit;
            self->_barRider.frame = CGRectMake((initialSheet.size.width - card.size.width) * 0.5, 0,
                                               card.size.width, card.size.height);
            if (miniOnly) {
                self->_cover = [[UIImageView alloc] initWithImage:artwork];
                self->_cover.frame = CGRectOffset(self->_barArtworkRect, -card.origin.x, -card.origin.y);
                self->_cover.contentMode = UIViewContentModeScaleAspectFill;
                self->_cover.clipsToBounds = YES;
                self->_cover.layer.cornerRadius = self->_miniRadius;
                self->_cover.layer.cornerCurve = kCACornerCurveContinuous;
                [self->_barRider addSubview:self->_cover];
                [self watchTransitionArtwork];
            }
            self->_barRider.alpha = opening ? 1.0 : 0.0;
            [self->_frontClip addSubview:self->_barRider];
        }

        // 5b. Artwork proxy clipped inside _frontClip (fixed resting bounds + immediate shadowPath).
        if (artwork && !CGRectIsNull(self->_barArtworkRect) && !CGRectIsNull(self->_coverRestRect)
            && self->_coverRestRect.size.width > 100.0) {
            CGFloat minScale = MAX(0.08, self->_barArtworkRect.size.width / self->_coverRestRect.size.width);

            SGRShadowPlate *plate = [[SGRShadowPlate alloc] initWithFrame:(CGRect){CGPointZero, self->_coverRestRect.size}];
            self->_coverWrap = plate;
            plate.cornerRadius = self->_fullArtRadius;
            // Match PlayerArtwork.x's exact shadow scale (paused scale * music portrait ratio).
            CGFloat totalScale = SGRPlayerCoverScale();
            if (SGRMusicStyle() && full.size.height > full.size.width) {
                CGFloat top = MAX(container.safeAreaInsets.top + 32.0, round(full.size.height * 0.109));
                CGFloat fullSide = SGMusicArtSide(full.size, top);
                CGFloat stockSide = MAX(1.0, full.size.width - 48.0);
                totalScale *= MIN(1.0, fullSide / stockSide);
            }
            plate.layer.shadowRadius *= totalScale;
            CGSize offset = plate.layer.shadowOffset;
            plate.layer.shadowOffset = CGSizeMake(offset.width * totalScale, offset.height * totalScale);
            plate.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:plate.bounds
                                                                cornerRadius:self->_fullArtRadius].CGPath;
            self->_restingShadowOpacity = plate.layer.shadowOpacity;
            if (opening) plate.layer.shadowOpacity = 0;

            self->_cover = [[UIImageView alloc] initWithImage:artwork];
            [self watchTransitionArtwork];
            self->_cover.frame = self->_coverWrap.bounds;
            self->_cover.userInteractionEnabled = NO;
            self->_cover.contentMode = UIViewContentModeScaleAspectFill;
            self->_cover.clipsToBounds = YES;
            self->_cover.layer.cornerCurve = kCACornerCurveContinuous;
            self->_cover.layer.cornerRadius = opening ? self->_miniRadius / minScale : self->_fullArtRadius;
            [self->_coverWrap addSubview:self->_cover];
            [self->_frontClip addSubview:self->_coverWrap];

            if (interactive && !opening) {
                // Keep the real cover visible until the first matching frame.
                self->_coverWrap.hidden = YES;
                self->_coverVisible = NO;
            } else {
                self->_coverVisible = YES;
                SGRPlayerSetCoverHidden(YES);
                self->_coverHidden = YES;
            }
        }
    }];
    [CATransaction commit];

    return self;
}

// Configure a morph that starts from an arbitrary live dragged sheet / interrupted frame (zero jump!).
- (void)resumeFromSnapshot:(SGRHandoffSnapshot)snapshot {
    if (snapshot.valid && !CGRectIsEmpty(snapshot.sheetRect)) _handoff = snapshot;
}

- (void)beginMorphFromSheet:(CGRect)startSheet radius:(CGFloat)startRadius coverRect:(CGRect)startCover {
    _handoff.valid = NO;
    _useCustomMorphOrigin = YES;
    _morphStartSheet = startSheet;
    _morphStartRadius = startRadius;
    CGFloat pull = clamp01(startSheet.origin.y / MAX(1, _container.bounds.size.height * 0.55));
    _releaseDimAlpha = lerp(kMorphConfig.dimMaxAlpha, kMorphConfig.dimPullMinAlpha, pull);
    if (!CGRectIsNull(startCover) && startCover.size.width > 40.0) {
        _morphStartCover = startCover;
    } else if (!CGRectIsNull(_coverRestRect)) {
        CGFloat dy = startSheet.origin.y;
        _morphStartCover = CGRectOffset(_coverRestRect, 0, dy);
    }
    if (_coverWrap && !_coverVisible) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _coverWrap.hidden = NO;
        _coverVisible = YES;
        if (!_coverHidden) {
            SGRPlayerSetCoverHidden(YES);
            _coverHidden = YES;
        }
        [CATransaction commit];
    }
}

// Live presentation origin of Spotify's overlay in container coordinates.
- (CGPoint)liveOverlayOrigin {
    UIView *overlay = _overlay;
    if (!overlay) return CGPointZero;
    if (_holdsPosition) return _heldOrigin;
    if (_follows) {
        CALayer *pres = overlay.layer.presentationLayer;
        return pres ? pres.frame.origin : overlay.layer.frame.origin;
    }
    return overlay.frame.origin;
}

#pragma mark - Spatial Card <-> Full Player Morph (Unclamped Physical Progress)

- (void)renderMorphAtProgress:(double)physicalProgress {
    [self renderMorphAtProgress:physicalProgress artProgress:physicalProgress];
}

- (void)renderMorphAtProgress:(double)physicalProgress artProgress:(double)artPhysicalProgress {
    UIView *container = _container, *overlay = _overlay;
    if (!container || !overlay || _tornDown) return;

    // Separate physical motion progress (allows natural spring tail) from bounded visual progress.
    CGFloat pRaw = (CGFloat)physicalProgress;
    CGFloat p = clamp01(pRaw);
    CGFloat aRaw = (CGFloat)artPhysicalProgress;
    CGFloat a = clamp01(aRaw);

    // Measure the resting artwork without the previous frame's compensation.
    if (_coverWrap && !_coverExact && !_useCustomMorphOrigin) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CATransform3D compensation = overlay.layer.sublayerTransform;
        overlay.layer.sublayerTransform = _savedOverlaySubTransform;
        CGRect exact = SGRPlayerCoverFrameIn(overlay);
        overlay.layer.sublayerTransform = compensation;
        [CATransaction commit];
        if (!CGRectIsNull(exact) && exact.size.width > 100.0 && exact.size.height > 100.0) {
            _coverExact = YES;
            _estimatedCover = _coverRestRect;
            _coverResolvedAt = CACurrentMediaTime();
            _coverRestRect = exact;
            sg_coverCache.coverRect = exact;
            sg_coverCache.containerSize = container.bounds.size;
            sg_coverCache.safeArea = container.safeAreaInsets;
            sg_coverCache.coverScale = SGRPlayerCoverScale();
            sg_coverCache.valid = YES;
            if (_coverVisible) {
                SGRPlayerSetCoverHidden(YES);
                _coverHidden = YES;
            }
        }
    }

    CGRect full = container.bounds;
    CGRect topSheet = _useCustomMorphOrigin ? _morphStartSheet : full;
    CGFloat topRadius = _useCustomMorphOrigin ? _morphStartRadius : _endRadius;
    CGRect topCover = (_useCustomMorphOrigin && !CGRectIsNull(_morphStartCover)) ? _morphStartCover : _coverRestRect;

    if (_coverResolvedAt && !_useCustomMorphOrigin) {
        CGFloat t = smoothstep(0, 0.075, CACurrentMediaTime() - _coverResolvedAt);
        topCover = SGRMorphRect(_estimatedCover, topCover, t, t);
        if (t >= 1) _coverResolvedAt = 0;
    }

    // Only the remaining distance is traversed after a reversal. Opacity still
    // uses absolute openness, so neither the mini nor the controls flash back.
    CGRect startSheet = _cardRect;
    CGRect startCover = _barArtworkRect;
    CGFloat startRadius = _cardRadius;
    CGFloat travel = p;
    // Unclamped smooth physical spring arc at the close bounce (never flat-topped!).
    CGFloat travelY = MAX(-0.045, MIN(1.030, pRaw));
    CGFloat artTravel = a;
    CGFloat artTravelY = MAX(-0.045, MIN(1.035, aRaw));
    if (_handoff.valid) {
        CGFloat anchor = clamp01(_handoff.progress);
        if (_opening && anchor < 1.0) {
            startSheet = _handoff.sheetRect;
            startRadius = _handoff.sheetRadius;
            if (_handoff.hasCoverRect) startCover = _handoff.coverRect;
            travel = clamp01((p - anchor) / (1.0 - anchor));
            travelY = travel;
            artTravel = clamp01((a - anchor) / (1.0 - anchor));
            artTravelY = artTravel;
        } else if (!_opening && anchor > 0) {
            topSheet = _handoff.sheetRect;
            topRadius = _handoff.sheetRadius;
            if (_handoff.hasCoverRect) topCover = _handoff.coverRect;
            travel = clamp01(p / anchor);
            travelY = travel;
            artTravel = clamp01(a / anchor);
            artTravelY = artTravel;
        }
    }
    CGRect sheet = SGRMorphRect(startSheet, topSheet, travel, travelY);
    CGFloat radius = MAX(0.0, lerp(startRadius, topRadius, travel));

    CGPoint origin = _follows ? [self liveOverlayOrigin] : CGPointMake(_savedOverlayFrame.origin.x, sheet.origin.y);

    // Pure translation (scale = 1.0): zero text blur, zero icon distortion, zero glass artifacts!
    CGFloat shiftX = CGRectGetMidX(sheet) - (origin.x + overlay.bounds.size.width * 0.5);
    CGFloat shiftY = sheet.origin.y - origin.y;

    // Material & choreography curves from unified progress p.
    CGFloat fieldAlpha = lerp(kMorphConfig.fieldMinAlpha, 1.0,
                              smoothstep(kMorphConfig.fieldRiseStart, kMorphConfig.fieldRiseEnd, p));
    CGFloat bgAlpha = smoothstep(kMorphConfig.bgPlaneStart, kMorphConfig.bgPlaneEnd, p);
    float rimAlpha = (float)(kMorphConfig.rimMaxAlpha * smoothstep(0, 0.24, p) * (1.0 - smoothstep(kMorphConfig.rimFadeStart, kMorphConfig.rimFadeEnd, p)));
    CGFloat miniAlpha = _opening
        ? (1.0 - smoothstep(kMorphConfig.miniFadeStart, kMorphConfig.miniFadeEnd, p))
        : (1.0 - smoothstep(0.0, 0.42, p));
    if (_useCustomMorphOrigin) miniAlpha = 1.0 - smoothstep(0.04, 0.38, p);
    CGFloat headerAlpha = smoothstep(kMorphConfig.headerRevealStart, kMorphConfig.headerRevealEnd, p);

    _currentSheetRect = sheet;
    _currentSheetRadius = radius;

    BOOL overlayInvisible = (p <= 0.14);
    CGRect sheetBounds = (CGRect){CGPointZero, sheet.size};
    CGPoint sheetCenter = CGPointMake(CGRectGetMidX(sheet), CGRectGetMidY(sheet));
    CGPoint sheetLocalCenter = CGPointMake(sheet.size.width * 0.5, sheet.size.height * 0.5);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!_follows) {
        overlay.frame = (CGRect){origin, _savedOverlayFrame.size};
    }

    // 1. Background dimming scrim
    _dimView.alpha = (_useCustomMorphOrigin ? _releaseDimAlpha : kMorphConfig.dimMaxAlpha) * p;

    // 2. Card host + standalone iOS 26 Liquid Glass (native cornerConfiguration, zero offscreen clip,
    //    never toggled hidden mid-flight so close never hitches re-warming CABackdropLayer!).
    _sheet.bounds = sheetBounds;
    _sheet.center = sheetCenter;
    _sheet.layer.cornerRadius = radius;
    if (_glassView) {
        _glassView.bounds = sheetBounds;
        _glassView.center = sheetCenter;
        if (fieldAlpha < 0.995 && fabs(radius - _lastGlassRadius) > 1.2) {
            SGShapeGlass(_glassView, radius, NO);
            _lastGlassRadius = radius;
        }
    }
    _fieldFill.bounds = sheetBounds;
    _fieldFill.position = sheetLocalCenter;
    _fieldFill.opacity = (float)fieldAlpha;
    if (_rimLayer) {
        BOOL needRim = (rimAlpha > 0.004f);
        if (_rimLayer.hidden == needRim) _rimLayer.hidden = !needRim;
        if (needRim) {
            _rimLayer.bounds = sheetBounds;
            _rimLayer.position = sheetLocalCenter;
            _rimLayer.cornerRadius = radius;
            _rimLayer.opacity = rimAlpha;
        }
    }

    // 3. Zero-mask 120 FPS live overlay:
    //    - p <= 0.22: all overlay children are alpha=0 -> hide overlay completely (0 GPU cost)
    //    - p > 0.22: all player controls sit 24-32pt inside screen edges and bgPlane starts at 0.42
    //      (when card is already full-width), so NO full-screen offscreen layer.mask is ever needed!
    if (overlay.layer.mask == _maskLayer) overlay.layer.mask = nil;
    if (overlayInvisible) {
        if (overlay.alpha != 0.0) overlay.alpha = 0.0;
    } else {
        if (overlay.alpha != _savedOverlayAlpha) overlay.alpha = _savedOverlayAlpha;
        overlay.layer.sublayerTransform = CATransform3DMakeTranslation(shiftX, shiftY, 0.0);
    }

    // On cold first open, Spotify can finish mounting header / bottomStack / bgPlane a frame
    // or two after animateTransition: begins. Capture any missing group lazily once so it joins
    // the unified fade/lift immediately instead of popping in raw at full opacity!
    if (_opening) {
        if (!_savedHeader) {
            UIView *headerView = findHeaderViewIn(overlay);
            if (headerView && !headerView.hidden && headerView.alpha > 0.01) {
                _savedHeader = [SGRSavedViewProp new];
                _savedHeader.view = headerView;
                _savedHeader.alpha = headerView.alpha;
                _savedHeader.transform = headerView.transform;
            }
        }
        if (!_savedControls.count) {
            [self captureControlsInOverlay:overlay];
        }
        if (!_savedBgPlane) {
            SGRArtworkField *field = SGRPlayerField();
            UIView *bgCandidate = field.superview ?: field;
            if (bgCandidate && [bgCandidate isDescendantOfView:overlay] && bgCandidate != overlay
                && !(_savedHeader.view && [_savedHeader.view isDescendantOfView:bgCandidate])) {
                _savedBgPlane = [SGRSavedViewProp new];
                _savedBgPlane.view = bgCandidate;
                _savedBgPlane.alpha = bgCandidate.alpha;
                _savedBgPlane.transform = bgCandidate.transform;
            }
        }
    }

    // 4. Live SGRArtworkField settles to full opacity by p = 0.80 -> zero handoff blink
    if (_savedBgPlane.view) {
        _savedBgPlane.view.alpha = _savedBgPlane.alpha * bgAlpha;
    }

    // 5. Full-player header (appears after mini-player clears top edge)
    if (_savedHeader.view) {
        _savedHeader.view.alpha = _savedHeader.alpha * headerAlpha;
    }

    // 6. Full-player lower controls: directly coupled to spring progress p (single-layer
    //    120Hz translation, landing strictly at prop.transform at p = 1.0 with zero snap).
    for (SGRSavedViewProp *prop in _savedControls) {
        UIView *v = prop.view;
        if (!v) continue;
        CGFloat gT = smoothstep(kMorphConfig.controlsRevealStart + prop.staggerOffset,
                                MIN(0.96, kMorphConfig.controlsRevealEnd + prop.staggerOffset),
                                p);
        v.alpha = prop.alpha * gT;
        CGFloat liftY = kMorphConfig.controlsMaxLiftY * (1.0 - p);
        v.transform = CGAffineTransformTranslate(prop.transform, 0.0, liftY);
    }

    // 7. Single merged front clipped container for mini-player content + flying cover
    if (_frontClip) {
        _frontClip.bounds = sheetBounds;
        _frontClip.center = sheetCenter;
        _frontClip.layer.cornerRadius = radius;
    }

    if (_barRider) {
        BOOL showMini = (miniAlpha > 0.004);
        if (_barRider.hidden == showMini) _barRider.hidden = !showMini;
        if (showMini) {
            CGFloat riderLift = 2.0 * smoothstep(0, 0.35, p);
            _barRider.center = CGPointMake(sheet.size.width * 0.5,
                                           _cardRect.size.height * 0.5 - riderLift);
            _barRider.alpha = miniAlpha;
        }
        if (_progressTrack) {
            CGFloat progA = _progressOriginAlpha * (1 - smoothstep(0.018, 0.145, p));
            BOOL showProg = (progA > 0.004);
            if (_progressTrack.hidden == showProg) _progressTrack.hidden = !showProg;
            if (showProg) {
                _progressTrack.frame = CGRectOffset(_progressFrame,
                    (sheet.size.width - _cardRect.size.width) * 0.5,
                    sheet.size.height - _cardRect.size.height);
                _progressTrack.alpha = progA;
            }
        }
    }

    // 8. Single continuous flying artwork inside _frontClip (fixed bounds + immediate shadowPath)
    if (_coverWrap && _cover) {
        if (!_coverVisible) {
            _coverWrap.hidden = NO;
            _coverVisible = YES;
        }
        if (!_coverHidden) {
            SGRPlayerSetCoverHidden(YES);
            _coverHidden = YES;
        }

        // Dual-Spring hero artwork: driven by livelier _artSpring for Apple Music depth separation.
        CGFloat rest = 1 - artTravel;
        CGFloat sizeT = artTravel * (1 - 0.44 * rest * rest * rest * rest);
        if (!_handoff.valid && !_useCustomMorphOrigin) {
            sizeT = MAX(-0.032, MIN(1.036, sizeT + (aRaw - a) * 0.92));
        }
        CGRect curCover = SGRMorphRect(startCover, topCover, sizeT, artTravelY);
        _currentCoverRect = curCover;

        CGFloat sx = curCover.size.width / MAX(1.0, _coverWrap.bounds.size.width);
        CGFloat sy = curCover.size.height / MAX(1.0, _coverWrap.bounds.size.height);
        _coverWrap.center = CGPointMake(CGRectGetMidX(curCover) - sheet.origin.x,
                                        CGRectGetMidY(curCover) - sheet.origin.y);
        _coverWrap.transform = CGAffineTransformMakeScale(MAX(0.01, sx), MAX(0.01, sy));
        CGFloat side = MIN(curCover.size.width, curCover.size.height);
        CGFloat compactRadius = side * _miniRadius / MAX(1, _barArtworkRect.size.width);
        CGFloat visibleRadius = lerp(compactRadius, _fullArtRadius, smoothstep(0.015, 0.32, p));
        _cover.layer.cornerRadius = visibleRadius / MAX(0.01, MIN(sx, sy));

        CGFloat shadowT = smoothstep(kMorphConfig.artworkShadowStart, kMorphConfig.artworkShadowEnd, p);
        _coverWrap.layer.shadowOpacity = (float)(_restingShadowOpacity * shadowT);
        _coverWrap.alpha = SGRPlayerMotionShowing() ? (1.0 - smoothstep(0.65, 0.96, p)) : 1.0;
    }
    [CATransaction commit];
}

#pragma mark - Atomic, Idempotent State Restoration

- (void)tearDownWithGlassReset:(BOOL)needsGlassReset {
    [self tearDownWithGlassReset:needsGlassReset preserveCover:NO];
}

- (void)tearDownWithGlassReset:(BOOL)needsGlassReset preserveCover:(BOOL)preserveCover {
    if (_tornDown) return;
    _tornDown = YES;
    [self stopWatchingArtwork];

    UIView *overlay = _overlay;
    UIView *bar = _bar;
    UIView *tabBarSnap = _tabBarSnap;
    BOOL completedClose = (!_opening && !needsGlassReset);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        if (overlay) {
            if (self->_holdsPosition) [overlay.layer removeAnimationForKey:SGRPositionHoldKey];
            overlay.layer.sublayerTransform = self->_savedOverlaySubTransform;
            overlay.clipsToBounds = self->_savedOverlayClips;
            if (overlay.layer.mask == self->_maskLayer || overlay.layer.mask == nil) {
                overlay.layer.mask = self->_savedOverlayLayerMask;
            }
            overlay.alpha = self->_savedOverlayAlpha;
            if (!self->_follows) overlay.frame = self->_savedOverlayFrame;
            if (!overlay.layer.backgroundColor && self->_savedOverlayBgColor) {
                overlay.layer.backgroundColor = self->_savedOverlayBgColor;
            }
        }
        if (self->_savedBgPlane.view) {
            self->_savedBgPlane.view.alpha = self->_savedBgPlane.alpha;
            self->_savedBgPlane.view.transform = self->_savedBgPlane.transform;
        }
        if (self->_savedHeader.view) {
            self->_savedHeader.view.alpha = self->_savedHeader.alpha;
            self->_savedHeader.view.transform = self->_savedHeader.transform;
        }
        for (SGRSavedViewProp *prop in self->_savedControls) {
            UIView *v = prop.view;
            if (!v) continue;
            v.alpha = prop.alpha;
            v.transform = prop.transform;
        }
        // On a completed close, keep Spotify's stale npbSnapshotView & tabBarSnapshotView hidden
        // so they NEVER flash over our real live dock bar before animationEnded: discards them!
        if (bar && self->_follows) {
            if (completedClose) {
                bar.hidden = YES;
                bar.alpha = 0.0;
            } else {
                bar.hidden = self->_savedBarHidden;
                bar.alpha = self->_savedBarAlpha;
            }
        }
        if (tabBarSnap) {
            tabBarSnap.alpha = completedClose ? 0.0 : self->_savedTabBarAlpha;
        }
        if (self->_coverHidden) {
            if (!preserveCover && !SGRPlayerMorphActive()) {
                if (self->_opening && SGRMusicStyle()) SGRPlayerAlignMusicCoverIn(overlay);
                SGRPlayerSetCoverHidden(NO);
            }
            self->_coverHidden = NO;
        }
        [self->_glassView removeFromSuperview];
        [self->_dimView removeFromSuperview];
        [self->_sheet removeFromSuperview];
        [self->_frontClip removeFromSuperview];
    }];
    CGColorRelease(_savedOverlayBgColor);
    _savedOverlayBgColor = NULL;
    [CATransaction commit];

    // The movie must be revealed outside the disabled-actions transaction.
    if (_defersMotion) SGRPlayerMotionOpening(_sessionID, NO);
    _cover = nil;
    _coverWrap = nil;
    _frontClip = nil;
    _dimView = nil;
    _progressTrack = nil;
    _barRider = nil;
    _maskLayer = nil;
    _glassView = nil;
    _fieldFill = nil;
    _rimLayer = nil;
    _sheet = nil;

    if (needsGlassReset) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRPlayerHeaderRefreshGlass(YES);
            SGRPlayerMixPillRefreshGlass();
            SGRPlayerRefreshFooterLayout();
            SGRNowPlayingBarRefresh();
        });
    } else if (_opening) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRPlayerRefreshFooterLayout();
        });
    }
}

- (void)dealloc {
    [self stopWatchingArtwork];
    if (!_tornDown) {
        // Capture locally so dealloc never resurrects self; emergency cleanup only.
        UIView *dimView = _dimView, *sheet = _sheet, *frontClip = _frontClip;
        UIView *overlay = _overlay, *bar = _bar, *tabBarSnap = _tabBarSnap;
        CALayer *maskLayer = _maskLayer, *savedMask = _savedOverlayLayerMask;
        SGRSavedViewProp *savedBg = _savedBgPlane, *savedHeader = _savedHeader;
        NSArray<SGRSavedViewProp *> *savedControls = _savedControls;
        CGColorRef savedBgColor = _savedOverlayBgColor;
        _savedOverlayBgColor = NULL;
        CATransform3D savedSub = _savedOverlaySubTransform;
        BOOL savedOverlayClips = _savedOverlayClips;
        BOOL heldPosition = _holdsPosition;
        uint64_t deferredMotion = _defersMotion ? _sessionID : 0;
        BOOL savedBarHidden = _savedBarHidden, follows = _follows, coverHidden = _coverHidden, opening = _opening;
        CGFloat savedBarAlpha = _savedBarAlpha, savedTabAlpha = _savedTabBarAlpha;

        dispatch_async(dispatch_get_main_queue(), ^{
            if (overlay) {
                if (heldPosition) [overlay.layer removeAnimationForKey:SGRPositionHoldKey];
                overlay.layer.sublayerTransform = savedSub;
                overlay.clipsToBounds = savedOverlayClips;
                if (overlay.layer.mask == maskLayer || overlay.layer.mask == nil) overlay.layer.mask = savedMask;
                if (!overlay.layer.backgroundColor && savedBgColor) overlay.layer.backgroundColor = savedBgColor;
            }
            CGColorRelease(savedBgColor);
            if (savedBg.view) savedBg.view.alpha = savedBg.alpha;
            if (savedHeader.view) savedHeader.view.alpha = savedHeader.alpha;
            for (SGRSavedViewProp *p in savedControls) {
                if (!p.view) continue;
                p.view.alpha = p.alpha;
                p.view.transform = p.transform;
            }
            if (bar && follows && opening) { bar.hidden = savedBarHidden; bar.alpha = savedBarAlpha; }
            if (tabBarSnap && opening) tabBarSnap.alpha = savedTabAlpha;
            if (coverHidden && !SGRPlayerMorphActive()) SGRPlayerSetCoverHidden(NO);
            if (deferredMotion) SGRPlayerMotionOpening(deferredMotion, NO);
            [dimView removeFromSuperview];
            [sheet removeFromSuperview];
            [frontClip removeFromSuperview];
        });
    } else if (_savedOverlayBgColor) {
        CGColorRelease(_savedOverlayBgColor);
        _savedOverlayBgColor = NULL;
    }
}

@end

#pragma mark - 9. Legacy Spotify 9.1.78 Compatibility Adapter

static char kLegacyMorphKey;
static uint64_t sg_nextSessionID = 1;

static SGRPlayerMorph *legacyMorphFor(SPTBarOverlayPresentationTransition *transition, BOOL create) {
    SGRPlayerMorph *morph = objc_getAssociatedObject(transition, &kLegacyMorphKey);
    if (!create) return morph;
    id<UIViewControllerContextTransitioning> context = [transition transitioningContext];
    if (!context || SGRNativePlayerOpening(context) || context.isInteractive || context.transitionWasCancelled) {
        if (morph) {
            [morph tearDownWithGlassReset:NO];
            objc_setAssociatedObject(transition, &kLegacyMorphKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return nil;
    }
    if (morph || SGRReduceMotion()) return morph;
    UIView *container = context.containerView;
    UIView *overlay = [transition overlayView];
    if (!container || !overlay || overlay.superview != container) return nil;
    if (container.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassRegular) return nil;
    BOOL opening = [transition progress] < 0.5;
    morph = [[SGRPlayerMorph alloc] initWithSessionID:sg_nextSessionID++
                                            container:container
                                              overlay:overlay
                                                  bar:[transition barSnapshotView]
                                              opening:opening
                                          interactive:YES];
    if (morph) objc_setAssociatedObject(transition, &kLegacyMorphKey, morph, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return morph;
}

%hook SPTBarOverlayPresentationTransition
- (void)setProgress:(double)progress {
    %orig;
    SGRPlayerMorph *morph = legacyMorphFor(self, YES);
    [morph renderMorphAtProgress:[self progress]];
    [morph hideTabBarSnapshot:[self tabBarSnapshotView]];
}

- (void)destroyTransitioningContext {
    SGRPlayerMorph *morph = legacyMorphFor(self, NO);
    if (morph) {
        [morph tearDownWithGlassReset:NO];
        objc_setAssociatedObject(self, &kLegacyMorphKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    %orig;
}
%end

#pragma mark - 10. Spotify 9.1.90 Transition Coordinator (CompactOverlayTransition)

static NSTimeInterval spotifyOverlayAnimDuration(UIView *overlay, BOOL opening) {
    CAAnimation *anim = [overlay.layer animationForKey:@"position"];
    if ([anim isKindOfClass:CASpringAnimation.class]) {
        CASpringAnimation *sp = (CASpringAnimation *)anim;
        return MAX(0.18, sp.settlingDuration > 0 ? sp.settlingDuration : sp.duration);
    }
    if (anim && anim.duration > 0.05) return anim.duration;
    return opening ? 0.28 : 0.25;
}

static void applyLayerSpeed(CALayer *layer, float speed) {
    if (!layer) return;
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval local = [layer convertTime:now fromLayer:nil];
    layer.speed = speed;
    layer.beginTime = layer.superlayer ? [layer.superlayer convertTime:now fromLayer:nil] : now;
    layer.timeOffset = local;
}

@interface SGRMorphCoordinator : NSObject
@property (nonatomic, readonly) uint64_t sessionID;
@property (nonatomic, readonly) SGRMorphPhase phase;
@property (nonatomic, readonly) BOOL closing;
@property (nonatomic, strong) SGRPlayerMorph *morph;
@property (nonatomic, weak) UIView *container;
@property (nonatomic, weak) UIView *overlay;
@property (nonatomic, weak) id<UIViewControllerContextTransitioning> context;
- (instancetype)initWithSessionID:(uint64_t)sessionID
                            morph:(SGRPlayerMorph *)morph
                        container:(UIView *)container
                          overlay:(UIView *)overlay
                          context:(id<UIViewControllerContextTransitioning>)context
                          opening:(BOOL)opening
                      interactive:(BOOL)interactive
                          handoff:(SGRHandoffSnapshot)handoff;
- (SGRHandoffSnapshot)captureHandoffSnapshot;
- (void)finishWithGlassReset:(BOOL)resetGlass;
- (void)finishWithGlassReset:(BOOL)resetGlass preserveCover:(BOOL)preserveCover;
@end

static SGRMorphCoordinator *sg_activeCoordinator;

BOOL SGRPlayerMorphActive(void) {
    return sg_activeCoordinator != nil && sg_activeCoordinator.phase != SGRMorphPhaseDisposed;
}

@implementation SGRMorphCoordinator {
    uint64_t _sessionID;
    SGRMorphPhase _phase;
    BOOL _closing;

    SGRSpring1D _spring;
    SGRSpring1D _artSpring;
    CADisplayLink *_displayLink;
    id _bgObserver;

    // Saved container layer timing state
    BOOL _layerPaced;
    float _savedLayerSpeed;
    CFTimeInterval _savedLayerBeginTime;
    CFTimeInterval _savedLayerTimeOffset;

    // High-precision wall-clock tracking & velocity estimator
    CFTimeInterval _startTime;
    CFTimeInterval _lastTickTime;
    CFTimeInterval _finishingSince;
    CGFloat _lastDragY;
    CGFloat _dragVelocityY; // smoothed pts/sec during InteractivePulling
    BOOL _finishingExpanded;
    __weak UIView *_pendingBar;
    __weak UIView *_pendingTabs;
    BOOL _dismissalConfirmed;
    BOOL _pullRounded;
    CGFloat _savedPullRadius;
    CALayerCornerCurve _savedPullCurve;
    BOOL _savedPullMasks;

    // Optional debug profiling
    os_signpost_id_t _signpostID;
    NSUInteger _frameCount;
    CFTimeInterval _maxFrameInterval;
}

@synthesize sessionID = _sessionID;
@synthesize phase = _phase;
@synthesize closing = _closing;

- (instancetype)initWithSessionID:(uint64_t)sessionID
                            morph:(SGRPlayerMorph *)morph
                        container:(UIView *)container
                          overlay:(UIView *)overlay
                          context:(id<UIViewControllerContextTransitioning>)context
                          opening:(BOOL)opening
                      interactive:(BOOL)interactive
                          handoff:(SGRHandoffSnapshot)handoff {
    if (!(self = [super init])) return nil;
    _sessionID = sessionID;
    _morph = morph;
    _container = container;
    _overlay = overlay;
    _context = context;
    _closing = !opening;

    CFTimeInterval now = CACurrentMediaTime();
    _startTime = now;
    _lastTickTime = 0;
    _lastDragY = 0.0;
    _dragVelocityY = 0.0;

    if (morphProfilerEnabled()) {
        os_log_t log = morphSignpostLog();
        _signpostID = os_signpost_id_generate(log);
        os_signpost_interval_begin(log, _signpostID, "PlayerMorph", "%s %s",
                                   opening ? "open" : "close",
                                   interactive ? "interactive" : "spring");
    }

    if (interactive && !opening) {
        // Observe the live gesture while giving the dragged sheet Apple Music's
        // continuous rounded top corners (without touching masks or layer timing).
        _phase = SGRMorphPhaseInteractivePulling;
        CALayer *live = overlay.layer.presentationLayer ?: overlay.layer;
        _lastDragY = live.frame.origin.y;
        _savedPullRadius = overlay.layer.cornerRadius;
        _savedPullCurve = overlay.layer.cornerCurve;
        _savedPullMasks = overlay.layer.masksToBounds;
        _pullRounded = YES;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        overlay.layer.cornerCurve = kCACornerCurveContinuous;
        overlay.layer.masksToBounds = YES;
        overlay.layer.cornerRadius = screenCornerRadius();
        [CATransaction commit];
    } else if (opening) {
        [morph resumeFromSnapshot:handoff];
        _phase = SGRMorphPhaseOpening;
        double initPos = handoff.valid ? handoff.progress : 0.0;
        double initVel = handoff.valid ? handoff.velocity : 0.0;
        _spring = SGRSpringMake(initPos, initVel, 1.0, kMorphConfig.openResponse, kMorphConfig.openDamping);
        _artSpring = SGRSpringMake(initPos, initVel, 1.0, kMorphConfig.artOpenResponse, kMorphConfig.artOpenDamping);
        [self paceContainerToHoldTransitionForOpening:YES];
        [morph renderMorphAtProgress:initPos artProgress:initPos];
    } else {
        _phase = SGRMorphPhaseClosingMorph;
        double initPos = handoff.valid ? handoff.progress : 1.0;
        double initVel = handoff.valid ? handoff.velocity : 0.0;
        [morph resumeFromSnapshot:handoff];
        _spring = SGRSpringMake(initPos, initVel, 0.0, kMorphConfig.closeResponse, kMorphConfig.closeDamping);
        _artSpring = SGRSpringMake(initPos, initVel, 0.0, kMorphConfig.artCloseResponse, kMorphConfig.artCloseDamping);
        [self paceContainerToHoldTransitionForOpening:NO];
        [morph renderMorphAtProgress:initPos artProgress:initPos];
    }

    __weak typeof(self) weakSelf = self;
    _bgObserver = [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                                  object:nil
                                                                   queue:NSOperationQueue.mainQueue
                                                              usingBlock:^(__unused NSNotification *note) {
        [weakSelf finishWithGlassReset:NO];
    }];

    // Non-retaining CADisplayLink proxy guarantees zero retain cycle.
    SGRDisplayLinkProxy *proxy = [SGRDisplayLinkProxy new];
    proxy.target = self;
    proxy.action = @selector(tick:);
    _displayLink = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(handleTick:)];
    _displayLink.preferredFrameRateRange = SGMotionRate(_container.window);
    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];

    return self;
}

- (void)observeDismissal:(id<UIViewControllerTransitionCoordinator>)driver
                      bar:(UIView *)bar tabs:(UIView *)tabs {
    _pendingBar = bar;
    _pendingTabs = tabs;
    __weak typeof(self) weakSelf = self;
    [driver notifyWhenInteractionChangesUsingBlock:^(id<UIViewControllerTransitionCoordinatorContext> result) {
        SGRMorphCoordinator *owner = weakSelf;
        if (!owner || owner.phase != SGRMorphPhaseInteractivePulling) return;
        if (result.isCancelled) {
            [owner finishWithGlassReset:NO];
            return;
        }
        owner->_dismissalConfirmed = YES;
    }];
}

- (void)paceContainerToHoldTransitionForOpening:(BOOL)opening {
    // During a live pull the native position remains the gesture input.
    // Take over only after resolving the native dismissal/cancellation target.
    CALayer *layer = _container.layer;
    if (!layer || layer.speed <= 0) return;
    [_morph holdPositionForSpring];
    _lastTickTime = 0;
    if (!_layerPaced) {
        _savedLayerSpeed = layer.speed;
        _savedLayerBeginTime = layer.beginTime;
        _savedLayerTimeOffset = layer.timeOffset;
        _layerPaced = YES;
    }
    // Keep Spotify's underlying transition container alive until our spring satisfies its physical
    // settle criterion, including the soft downward cushion dip on close.
    NSTimeInterval spotifyDur = spotifyOverlayAnimDuration(_overlay, opening);
    NSTimeInterval holdTarget = 0.78;
    float speed = MAX(0.28f, MIN(0.95f, (float)(spotifyDur / holdTarget)));
    applyLayerSpeed(layer, speed);
}

- (void)accelerateSpotifyCompletion {
    CALayer *layer = _container.layer;
    if (!layer || layer.speed <= 0) return;
    if (!_layerPaced) {
        _savedLayerSpeed = layer.speed;
        _savedLayerBeginTime = layer.beginTime;
        _savedLayerTimeOffset = layer.timeOffset;
        _layerPaced = YES;
    }
    applyLayerSpeed(layer, 8.0f);
}

- (void)restoreContainerLayerTiming {
    if (!_layerPaced) return;
    CALayer *layer = _container.layer;
    if (layer) {
        layer.speed = _savedLayerSpeed > 0 ? _savedLayerSpeed : 1.0f;
        layer.beginTime = _savedLayerBeginTime;
        layer.timeOffset = _savedLayerTimeOffset;
    }
    _layerPaced = NO;
}

- (SGRHandoffSnapshot)captureHandoffSnapshot {
    SGRHandoffSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    if (_phase == SGRMorphPhaseDisposed || !_morph) return snap;

    snap.valid = YES;
    snap.sheetRect = _morph.currentSheetRect;
    snap.sheetRadius = _morph.currentSheetRadius;
    snap.coverRect = _morph.currentCoverRect;
    snap.hasCoverRect = _morph.hasCover && !CGRectIsEmpty(snap.coverRect);

    // A released pull runs a local 1..0 spring from the dragged sheet.
    // Normalize to the actual gap to the card for the next transition.
    CGFloat gap = MAX(1.0, _morph.cardRect.origin.y - _container.bounds.origin.y);
    snap.progress = clamp01((_morph.cardRect.origin.y - snap.sheetRect.origin.y) / gap);
    if (_phase == SGRMorphPhaseFinishing) {
        snap.velocity = 0;
    } else {
        snap.velocity = _spring.velocity;
        if (_phase == SGRMorphPhaseClosingMorph && _spring.position > 0.001)
            snap.velocity *= snap.progress / _spring.position;
    }
    return snap;
}

- (void)transitionFromPullRelease {
    UIView *overlay = _overlay, *container = _container;
    if (!_context || _context.transitionWasCancelled || !overlay || overlay.superview != container) {
        [self finishWithGlassReset:NO];
        return;
    }
    // Use this frame's geometry, even if a frame elapsed since the last drag sample.
    CALayer *live = overlay.layer.presentationLayer;
    CGRect sheet = live ? live.frame : (CGRect){CGPointMake(0, _lastDragY), overlay.bounds.size};
    if (CGRectIsEmpty(sheet) || CGRectGetMinY(sheet) >= CGRectGetMaxY(container.bounds) ||
        !CATransform3DIsIdentity(overlay.layer.transform) || _container.layer.speed <= 0) {
        [self finishWithGlassReset:NO];
        return;
    }
    CGFloat currentY = CGRectGetMinY(sheet);
    CGFloat radius = _pullRounded ? overlay.layer.cornerRadius : (live ? live.cornerRadius : overlay.layer.cornerRadius);
    if (radius < 20.0) radius = 44.0;
    if (_pullRounded) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        overlay.layer.cornerRadius = _savedPullRadius;
        overlay.layer.cornerCurve = _savedPullCurve;
        overlay.layer.masksToBounds = _savedPullMasks;
        [CATransaction commit];
        _pullRounded = NO;
    }
    CGRect art = SGRPlayerCoverFrameIn(overlay);
    if (!CGRectIsNull(art)) art = CGRectOffset(art, sheet.origin.x, sheet.origin.y);
    _morph = [[SGRPlayerMorph alloc] initWithSessionID:_sessionID container:container
                                               overlay:overlay bar:_pendingBar opening:NO interactive:YES];
    if (!_morph) {
        [self finishWithGlassReset:NO];
        return;
    }
    [_morph enableFollowModeWithTabBarSnapshot:_pendingTabs];
    _startTime = CACurrentMediaTime();
    [_morph beginMorphFromSheet:sheet radius:radius coverRect:art];

    CGFloat remainingY = MAX(120.0, _morph.cardRect.origin.y - currentY);
    double normVel = -((double)_dragVelocityY / (double)remainingY);
    // Preserve ordinary drags, soften very fast releases near the card.
    if (normVel < -3.0) normVel = -3.0 - 3.0 * tanh((-normVel - 3.0) / 3.0);
    normVel = MIN(2.0, normVel);

    _phase = SGRMorphPhaseClosingMorph;
    _spring = SGRSpringMake(1.0, normVel, 1.0, kMorphConfig.releaseCloseResponse, kMorphConfig.releaseCloseDamping);
    SGRSpringRetarget(&_spring, 0.0, kMorphConfig.releaseCloseResponse, kMorphConfig.releaseCloseDamping);
    _artSpring = SGRSpringMake(1.0, normVel, 1.0, kMorphConfig.artReleaseCloseResponse, kMorphConfig.artReleaseCloseDamping);
    SGRSpringRetarget(&_artSpring, 0.0, kMorphConfig.artReleaseCloseResponse, kMorphConfig.artReleaseCloseDamping);
    [self paceContainerToHoldTransitionForOpening:NO];
    [_morph renderMorphAtProgress:1.0 artProgress:1.0];
}

- (void)tick:(CADisplayLink *)link {
    if (_phase == SGRMorphPhaseDisposed) return;
    if (_phase == SGRMorphPhaseOpening && (_context.isInteractive || _context.transitionWasCancelled)) {
        if (_context.isInteractive) SGRNativePlayerOpening(_context);
        [self finishWithGlassReset:YES];
        return;
    }

    UIView *container = _container, *overlay = _overlay;
    BOOL observing = _phase == SGRMorphPhaseInteractivePulling;
    if (!container || !overlay || !overlay.window || (!_morph && !observing) ||
        (observing && !_context) || (_closing && _context.transitionWasCancelled)) {
        [self finishWithGlassReset:NO];
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    // Sample the spring on the display clock. On frame 0 use a clean single vsync step
    // so transition setup work never causes a 20% jump on the very first rendered frame.
    CFTimeInterval frameTime = link.targetTimestamp;
    double stepNom = MAX(1.0 / 120.0, MIN(1.0 / 60.0, frameTime - link.timestamp));
    double dt = _lastTickTime > 0 ? frameTime - _lastTickTime : stepNom;
    _lastTickTime = MAX(_lastTickTime, frameTime);
    if (dt < 0.0) dt = 0.0;

    if (_signpostID) {
        _frameCount++;
        if (dt > _maxFrameInterval) _maxFrameInterval = dt;
    }

    // Emergency timeout failsafe (never the primary completion criterion).
    if (_phase != SGRMorphPhaseInteractivePulling && (now - _startTime) > kMorphConfig.emergencyTimeout) {
        [self finishWithGlassReset:NO];
        return;
    }

    switch (_phase) {
        case SGRMorphPhaseInteractivePulling: {
            if (_dismissalConfirmed) {
                [self transitionFromPullRelease];
                break;
            }
            if (!_context.isInteractive) {
                // No confirmation from UIKit. Leave the native finish alone.
                [self finishWithGlassReset:NO];
                return;
            }
            CALayer *live = overlay.layer.presentationLayer ?: overlay.layer;
            CGFloat y = live.frame.origin.y;
            if (_pullRounded) {
                CGFloat r = lerp(screenCornerRadius(), 44.0, clamp01(y / 140.0));
                if (fabs(overlay.layer.cornerRadius - r) > 0.25) {
                    [CATransaction begin];
                    [CATransaction setDisableActions:YES];
                    overlay.layer.cornerRadius = r;
                    [CATransaction commit];
                }
            }
            if (dt > 0.001 && dt < 0.1) {
                CGFloat instantV = (y - _lastDragY) / (CGFloat)dt;
                CGFloat keep = (CGFloat)pow(0.45, dt * 60.0);
                _dragVelocityY = lerp(instantV, _dragVelocityY, keep);
            } else if (dt >= 0.1) {
                _dragVelocityY = 0;
            }
            _lastDragY = y;
            break;
        }
        case SGRMorphPhaseOpening:
        case SGRMorphPhaseClosingMorph: {
            // Advance dual analytical springs by true physical elapsed vsync time.
            // Cap stepDt to 18ms (~2 frames at 120Hz) so a cold-launch VC instantiation spike
            // never teleports the spring forward by multiple frames in a single jump.
            double stepDt = MIN(dt, 0.018);
            SGRSpringStep(&_spring, stepDt);
            SGRSpringStep(&_artSpring, stepDt);
            BOOL settled = SGRSpringIsSettled(_spring, kMorphConfig.settlePosEps, kMorphConfig.settleVelEps)
                        && SGRSpringIsSettled(_artSpring, kMorphConfig.settlePosEps, kMorphConfig.settleVelEps);
            if (settled) {
                BOOL isOpen = (_phase == SGRMorphPhaseOpening);
                [_morph renderMorphAtProgress:_spring.target artProgress:_artSpring.target];
                _finishingExpanded = isOpen;
                _phase = SGRMorphPhaseFinishing;
                _finishingSince = now;
                [self accelerateSpotifyCompletion];
            } else {
                [_morph renderMorphAtProgress:_spring.position artProgress:_artSpring.position];
            }
            break;
        }

        case SGRMorphPhaseFinishing: {
            // Keep final resting frame locked pixel-for-pixel while Spotify finishes its internal callback.
            CGFloat endP = _finishingExpanded ? 1.0 : 0.0;
            [_morph renderMorphAtProgress:endP artProgress:endP];
            if (_finishingExpanded) {
                NSArray<NSString *> *keys = overlay.layer.animationKeys;
                BOOL nativeDone = !keys.count || (keys.count == 1 && [keys.firstObject isEqualToString:SGRPositionHoldKey]);
                if (nativeDone || (now - _finishingSince) > 0.14) {
                    [self finishWithGlassReset:NO];
                }
            } else if ((now - _finishingSince) > 0.45) {
                // On close, hold our seamless mini-player proxy until animationEnded: reveals
                // Spotify's live mini-player underneath (zero blank-frame blink!).
                [self finishWithGlassReset:NO];
            }
            break;
        }

        case SGRMorphPhaseIdle:
        case SGRMorphPhaseDisposed:
            break;
    }
}

- (void)finishWithGlassReset:(BOOL)resetGlass {
    [self finishWithGlassReset:resetGlass preserveCover:NO];
}

- (void)finishWithGlassReset:(BOOL)resetGlass preserveCover:(BOOL)preserveCover {
    if (_phase == SGRMorphPhaseDisposed) return;
    _phase = SGRMorphPhaseDisposed;

    BOOL wasActive = (sg_activeCoordinator == self);
    if (wasActive) {
        sg_activeCoordinator = nil;
    }
    if (_bgObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_bgObserver];
        _bgObserver = nil;
    }
    [_displayLink invalidate];
    _displayLink = nil;

    [self restoreContainerLayerTiming];

    if (_pullRounded && _overlay) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _overlay.layer.cornerRadius = _savedPullRadius;
        _overlay.layer.cornerCurve = _savedPullCurve;
        _overlay.layer.masksToBounds = _savedPullMasks;
        [CATransaction commit];
        _pullRounded = NO;
    }

    if (_signpostID) {
        os_log_t log = morphSignpostLog();
        os_signpost_interval_end(log, _signpostID, "PlayerMorph",
                                 "frames=%lu max_dt=%.2fms",
                                 (unsigned long)_frameCount, _maxFrameInterval * 1000.0);
        SGLog(@"player morph perf: %lu frames, dur=%.0fms, max_dt=%.2fms",
              (unsigned long)_frameCount,
              (CACurrentMediaTime() - _startTime) * 1000.0,
              _maxFrameInterval * 1000.0);
        _signpostID = 0;
    }

    [_morph tearDownWithGlassReset:resetGlass preserveCover:preserveCover];
    _morph = nil;
    if (wasActive && !preserveCover) {
        [NSNotificationCenter.defaultCenter postNotificationName:SGPlayerTransitionEndedNotification object:nil];
    }
}

- (void)dealloc {
    if (_bgObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_bgObserver];
        _bgObserver = nil;
    }
    [_displayLink invalidate];
    _displayLink = nil;
    if (_phase != SGRMorphPhaseDisposed) {
        [self restoreContainerLayerTiming];

    if (_pullRounded && _overlay) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _overlay.layer.cornerRadius = _savedPullRadius;
        _overlay.layer.cornerCurve = _savedPullCurve;
        _overlay.layer.masksToBounds = _savedPullMasks;
        [CATransaction commit];
        _pullRounded = NO;
    }
        [_morph tearDownWithGlassReset:NO];
    }
}

@end

static id ivarOf(id object, const char *name) {
    if (!object || !name) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    return ivar ? object_getIvar(object, ivar) : nil;
}

static char kCoordinatorKey, kTransitionSessionKey, kStartingInteractionKey;

// A nested animateTransition: can run before UIKit reports isInteractive.
// Latch on the context, so releasing the finger cannot start a second animation.
static char kNativePlayerOpeningKey;
static BOOL nativeOpening(id<UIViewControllerContextTransitioning> context, BOOL gesture) {
    if (!context) return NO;
    if (objc_getAssociatedObject(context, &kNativePlayerOpeningKey)) return YES;
    UIViewController *to = [context viewControllerForKey:UITransitionContextToViewControllerKey];
    UIViewController *from = [context viewControllerForKey:UITransitionContextFromViewControllerKey];
    if (!to.isBeingPresented && (from.isBeingDismissed || !from || to.presentingViewController != from)) return NO;
    if (!gesture && !context.isInteractive &&
        !to.transitionCoordinator.initiallyInteractive && !from.transitionCoordinator.initiallyInteractive &&
        !to.transitionCoordinator.isInteractive && !from.transitionCoordinator.isInteractive) return NO;
    objc_setAssociatedObject(context, &kNativePlayerOpeningKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

BOOL SGRNativePlayerOpening(id<UIViewControllerContextTransitioning> context) {
    return nativeOpening(context, NO);
}

static void startCompactTransition(id transition, id<UIViewControllerContextTransitioning> context, BOOL gesture) {
    if (SGRReduceMotion() || !context || nativeOpening(context, gesture)) return;
    UIView *container = context.containerView;
    if (!container || container.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassRegular) return;

    UIViewController *to = [context viewControllerForKey:UITransitionContextToViewControllerKey];
    BOOL opening = to.isBeingPresented;
    UIViewController *from = [context viewControllerForKey:UITransitionContextFromViewControllerKey];
    id<UIViewControllerTransitionCoordinator> driver = from.transitionCoordinator ?: to.transitionCoordinator;
    BOOL interactive = !opening && (gesture || context.isInteractive || driver.initiallyInteractive);
    if (context.transitionWasCancelled) return;
    SGRMorphCoordinator *existing = objc_getAssociatedObject(transition, &kCoordinatorKey);
    if (existing.context == context && existing.phase != SGRMorphPhaseDisposed &&
        (!interactive || existing.phase == SGRMorphPhaseInteractivePulling)) return;
    UIView *overlay = opening
        ? [context viewForKey:UITransitionContextToViewKey]
        : [context viewForKey:UITransitionContextFromViewKey];
    if (!overlay || overlay.superview != container) return;

    // Preserve live presentation position, velocity & hidden real cover if interrupting an active transition!
    SGRHandoffSnapshot handoff;
    memset(&handoff, 0, sizeof(handoff));
    SGRMorphCoordinator *prior = sg_activeCoordinator;
    if (prior && prior.phase != SGRMorphPhaseDisposed) {
        handoff = [prior captureHandoffSnapshot];
        [prior finishWithGlassReset:NO preserveCover:!interactive];
    }
    SGRMorphCoordinator *attachedOld = objc_getAssociatedObject(transition, &kCoordinatorKey);
    if (attachedOld && attachedOld != prior) {
        [attachedOld finishWithGlassReset:NO preserveCover:!interactive];
    }

    // Never infer a successful dismissal from the model layer's offscreen target.
    if (interactive && !driver.isInteractive) {
        if (!SGRPlayerMorphActive()) SGRPlayerSetCoverHidden(NO);
        return;
    }
    uint64_t sid = sg_nextSessionID++;
    UIView *barSnap = ivarOf(transition, "npbSnapshotView");
    UIView *tabSnap = ivarOf(transition, "tabBarSnapshotView");
    if (barSnap && ![barSnap isKindOfClass:UIView.class]) barSnap = nil;
    if (tabSnap && ![tabSnap isKindOfClass:UIView.class]) tabSnap = nil;

    SGRPlayerMorph *morph = nil;
    if (!interactive) {
        morph = [[SGRPlayerMorph alloc] initWithSessionID:sid container:container
                                                  overlay:overlay bar:barSnap opening:opening interactive:NO];
        if (!morph) {
            if (!SGRPlayerMorphActive()) SGRPlayerSetCoverHidden(NO);
            return;
        }
        [morph enableFollowModeWithTabBarSnapshot:tabSnap];
    }

    SGRMorphCoordinator *coordinator = [[SGRMorphCoordinator alloc] initWithSessionID:sid
                                                                                morph:morph
                                                                            container:container
                                                                              overlay:overlay
                                                                              context:context
                                                                              opening:opening
                                                                          interactive:interactive
                                                                              handoff:handoff];
    if (interactive) [coordinator observeDismissal:driver bar:barSnap tabs:tabSnap];
    sg_activeCoordinator = coordinator;
    objc_setAssociatedObject(transition, &kCoordinatorKey, coordinator, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(transition, &kTransitionSessionKey, @(sid), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Immediately freeze Metal wash shader & layout repairs for 100% of this morph.
    [NSNotificationCenter.defaultCenter postNotificationName:SGPlayerTransitionNotification object:nil];
}

static void extendCompactDuration(id transition, double minDuration) {
    if (!transition || SGRReduceMotion()) return;
    Ivar iv = class_getInstanceVariable(object_getClass(transition), "transitionDuration");
    if (!iv) return;
    const char *enc = ivar_getTypeEncoding(iv);
    if (enc && enc[0] == 'd') {
        double *ptr = (double *)((char *)(__bridge void *)transition + ivar_getOffset(iv));
        if (*ptr < minDuration) *ptr = minDuration;
    }
}

%hook _TtC19MainUI_TabBarUIImpl24CompactOverlayTransition
- (NSTimeInterval)transitionDuration:(id<UIViewControllerContextTransitioning>)transitionContext {
    NSTimeInterval base = %orig;
    if (SGRReduceMotion()) return base;
    return MAX(base, 0.78);
}

- (void)animateTransition:(id<UIViewControllerContextTransitioning>)context {
    if (!objc_getAssociatedObject(self, &kStartingInteractionKey)) {
        extendCompactDuration(self, 0.78);
    }
    %orig;
    if (!objc_getAssociatedObject(self, &kStartingInteractionKey)) startCompactTransition(self, context, NO);
}

- (void)startInteractiveTransition:(id<UIViewControllerContextTransitioning>)context {
    extendCompactDuration(self, 0.78);
    // Restore any interrupted tap's hidden views before Spotify takes its snapshots.
    if (nativeOpening(context, YES)) {
        SGRMorphCoordinator *prior = sg_activeCoordinator;
        if (prior.context == context || prior.container == context.containerView)
            [prior finishWithGlassReset:YES];
    }
    // Spotify can call animateTransition: from inside this method.
    objc_setAssociatedObject(self, &kStartingInteractionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    %orig;
    objc_setAssociatedObject(self, &kStartingInteractionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    startCompactTransition(self, context, YES);
}

- (void)animationEnded:(BOOL)transitionCompleted {
    SGRMorphCoordinator *coordinator = objc_getAssociatedObject(self, &kCoordinatorKey);
    NSNumber *boundSession = objc_getAssociatedObject(self, &kTransitionSessionKey);
    // Session-isolated: a stale animationEnded: from an earlier transition can never kill a newer session.
    if (!coordinator && boundSession && sg_activeCoordinator
        && sg_activeCoordinator.sessionID == boundSession.unsignedLongLongValue) {
        coordinator = sg_activeCoordinator;
    }
    BOOL cancelledDismiss = (!transitionCompleted && coordinator.closing);
    BOOL completedClose = (transitionCompleted && coordinator.closing);
    objc_setAssociatedObject(self, &kCoordinatorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, &kTransitionSessionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (completedClose) {
        // Let Spotify restore the real live mini-player FIRST, then remove our morph proxy
        // in the exact same turn so there are 0 blank/flashing frames on close!
        %orig;
        if (coordinator) [coordinator finishWithGlassReset:NO];
    } else {
        if (coordinator) [coordinator finishWithGlassReset:cancelledDismiss];
        %orig;
    }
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
    SGRequireClasses(@[@"_TtC19MainUI_TabBarUIImpl24CompactOverlayTransition"]);
    // Pre-allocate the pooled Liquid Glass effect view after launch so even the very first
    // cold player open starts with zero glass pipeline allocation latency on Frame 0.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!SGRReduceTransparency() && !sg_pooledGlass) {
            (void)borrowPooledGlass();
        }
    });
}
