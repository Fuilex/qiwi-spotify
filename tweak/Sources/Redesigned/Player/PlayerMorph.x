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
//   5. SGRMorphStateMachine Explicit phases (Opening, InteractivePulling, ReturningToExpanded,
//                           ClosingMorph, Finishing, Disposed) with monotonic session IDs so
//                           interruptions or late cleanup from a prior transition can never
//                           corrupt an active transition.
//   6. Two-Mode Gesture     Matches Apple Music iOS 26: while dragging down, the full player
//                           tracks 1:1 as an intact rounded sheet; on finger release, velocity
//                           projects the outcome (WWDC 2018 exponential deceleration) and hands
//                           off the live finger velocity directly into either the Return spring
//                           or the Morph-to-Mini-Player spring from the exact dragged rect.
#import <QuartzCore/QuartzCore.h>
#import <os/signpost.h>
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

#pragma mark - 1. Centralized Motion Calibration

typedef struct {
    // Spring physics (response in seconds, dimensionless dampingRatio)
    double openResponse;
    double openDamping;
    double closeResponse;
    double closeDamping;
    double releaseCloseResponse;
    double releaseCloseDamping;
    double returnResponse;
    double returnDamping;

    // Physical settle criteria (position in normalized units, velocity in units/sec)
    double settlePosEps;
    double settleVelEps;
    double settleDragPosEps;    // points (for interactive cancel return)
    double settleDragVelEps;    // points/sec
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
    float artworkShadowMax;
    CGFloat miniArtworkRadius;
    CGFloat screenRadiusFallback;

    // Interactive pull-down sheet (direct manipulation before release)
    CGFloat pullMaxInsetX;
    CGFloat pullCornerRadius;
    CGFloat pullHeightShrinkRatio;
    CGFloat pullRubberbandConstant;
    double projectionDecelRate; // WWDC 2018 exponential deceleration rate
} SGRMorphConfig;

static const SGRMorphConfig kMorphConfig = {
    // Fitted to 60 fps Apple Music iOS 26 capture (open RMSE 0.0060, drag-release RMSE 0.0025).
    .openResponse = 0.377,
    .openDamping = 0.94,
    .closeResponse = 0.355,
    .closeDamping = 0.925,
    .releaseCloseResponse = 0.350,
    .releaseCloseDamping = 0.92,
    .returnResponse = 0.360,
    .returnDamping = 0.93,

    .settlePosEps = 0.0015,
    .settleVelEps = 0.015,
    .settleDragPosEps = 0.5,
    .settleDragVelEps = 6.0,
    .emergencyTimeout = 1.40,

    // Material continuity: stays genuinely translucent frosted Liquid Glass through the first half
    // of expansion (matching Apple Music open_sheet f293..f300), then blooms into full album color
    // and live SGRArtworkField before the spring settling tail ends (zero handoff blink).
    .dimMaxAlpha = 0.40,
    .dimPullMinAlpha = 0.08,
    .fieldMinAlpha = 0.04,
    .fieldRiseStart = 0.39,
    .fieldRiseEnd = 0.93,
    .bgPlaneStart = 0.52,
    .bgPlaneEnd = 0.96,
    .rimMaxAlpha = 0.28,
    .rimFadeStart = 0.30,
    .rimFadeEnd = 0.82,

    // Let the mini title ride the top edge until the artwork clears it.
    .miniFadeStart = 0.32,
    .miniFadeEnd = 0.72,
    .headerRevealStart = 0.64,
    .headerRevealEnd = 0.91,
    .controlsRevealStart = 0.48,
    .controlsRevealEnd = 0.87,
    .controlsStaggerSpan = 0.070,
    .controlsMaxLiftY = 16.0,
    .artworkShadowStart = 0.40,
    .artworkShadowEnd = 1.00,
    .artworkShadowMax = 0.28f,
    .miniArtworkRadius = 8.0,
    .screenRadiusFallback = 55.0,

    .pullMaxInsetX = 12.0,
    .pullCornerRadius = 38.0,
    .pullHeightShrinkRatio = 0.06,
    .pullRubberbandConstant = 0.55,
    .projectionDecelRate = 0.992,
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

// Apple WWDC 2018 exponential deceleration projection (points).
static inline CGFloat projectMomentum(CGFloat velocityPtsPerSec, double decelRate) {
    return (CGFloat)((velocityPtsPerSec / 1000.0) * decelRate / (1.0 - decelRate));
}

// Progressive boundary resistance for upward over-pull past y = 0.
static inline CGFloat rubberbandOffset(CGFloat overshoot, CGFloat dimension, CGFloat c) {
    if (dimension <= 1.0) return 0.0;
    return (overshoot * dimension * c) / (dimension + c * fabs(overshoot));
}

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
static UIColor *dominantColorFromArtwork(UIImage *image) {
    if (!image || !image.CGImage) return [UIColor colorWithWhite:0.14 alpha:1.0];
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
    return [UIColor colorWithRed:(r / n) * 0.62 green:(g / n) * 0.62 blue:(b / n) * 0.62 alpha:1.0];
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
    SGRMorphPhaseReturningToExpanded,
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
    UIView *_savedOverlayMask;
    BOOL _opening;
    SGRHandoffSnapshot _handoff;
    CGRect _estimatedCover;
    CFTimeInterval _coverResolvedAt;
    BOOL _savedBarHidden;
    CGFloat _savedBarAlpha;
    CGFloat _savedTabBarAlpha;

    // Temporary visual hierarchy (strict z-order, zero per-frame allocation)
    UIView *_dimView;           // below _sheet
    UIView *_sheet;             // UIVisualEffectView blur (below overlay)
    UIView *_fieldFill;         // album color inside _sheet.contentView
    CALayer *_rimLayer;         // subtle glass specular border while translucent
    UIView *_maskView;          // overlay.maskView (clipped identically to _sheet)
    UIView *_coverClip;         // above overlay, clips _coverWrap identically to _sheet
    UIView *_coverWrap;         // fixed-bounds shadow host, GPU center+scale only
    UIImageView *_cover;        // single artwork image view
    UIView *_barRiderWrap;      // behind the flying cover, above the full player
    UIImageView *_barRider;     // crisp unstretched mini-player content snapshot
    CALayer *_progressMask;

    // Resolved & live geometry
    CGRect _cardRect;
    CGRect _barArtworkRect;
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

    BOOL _follows;
    BOOL _holdsPosition;
    CGPoint _heldOrigin;
    BOOL _coverExact;
    BOOL _coverHidden;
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
    [overlay.layer addAnimation:hold forKey:SGRPositionHoldKey];
    _holdsPosition = YES;
}

- (void)enableFollowModeWithTabBarSnapshot:(UIView *)tabBarSnap {
    _follows = YES;
    if (_bar) {
        _bar.hidden = YES;
    }
    if (tabBarSnap) {
        _tabBarSnap = tabBarSnap;
        _savedTabBarAlpha = tabBarSnap.alpha;
        tabBarSnap.alpha = 0.0;
    }
}

- (void)captureControlsInOverlay:(UIView *)overlay {
    UIView *bottomStack = SGRFindByIdentifier(overlay, @"npv.bottomStackView", &kBottomStackFindKey);
    if (!bottomStack) return;

    NSMutableArray<SGRSavedViewProp *> *list = [NSMutableArray array];
    NSArray<UIView *> *children = [bottomStack isKindOfClass:UIStackView.class]
        ? ((UIStackView *)bottomStack).arrangedSubviews
        : bottomStack.subviews;

    // Filter to visible, non-lyrics-owned children so we never alter hidden or lyrics-managed views.
    NSMutableArray<UIView *> *eligible = [NSMutableArray array];
    for (UIView *sub in children) {
        if (sub.hidden || sub.alpha <= 0.01 || SGRLyricsFadedView(sub)) continue;
        [eligible addObject:sub];
    }

    if (eligible.count >= 2 && eligible.count <= 8) {
        // Sort top-to-bottom so Track Info -> Timeline -> Playback Controls -> Footer rise coherently.
        [eligible sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            return [@(a.frame.origin.y) compare:@(b.frame.origin.y)];
        }];
        NSUInteger count = eligible.count;
        for (NSUInteger i = 0; i < count; i++) {
            UIView *v = eligible[i];
            SGRSavedViewProp *prop = [SGRSavedViewProp new];
            prop.view = v;
            prop.alpha = v.alpha;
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
    CGRect card = SGRNowPlayingCardFrameIn(container, &radius);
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
    _barArtworkRect = SGRNowPlayingArtworkFrameIn(container);

    // Save exact original overlay & bar state before touching any property.
    _savedOverlayAlpha = overlay.alpha;
    _savedOverlayFrame = overlay.frame;
    _savedOverlayClips = overlay.clipsToBounds;
    _savedOverlayMask = overlay.maskView;
    _opening = opening;
    _savedOverlaySubTransform = overlay.layer.sublayerTransform;
    _savedOverlayBgColor = CGColorRetain(overlay.layer.backgroundColor);
    if (bar) {
        _savedBarHidden = bar.hidden;
        _savedBarAlpha = bar.alpha;
    }

    CGRect full = container.bounds;

    // On interactive swipe-down, overlay is already expanded & laid out: zero layout stall on touch-down.
    if (opening && !interactive) {
        [UIView performWithoutAnimation:^{
            [overlay layoutIfNeeded];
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

    _coverRestRect = resolveCoverRestRect(overlay, container, &_coverExact);

    // Resolve album color & seed provisional color on cold first open so frame 0 is never black.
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
    _currentCoverRect = opening ? _barArtworkRect : _coverRestRect;

    // Build all temporary layers atomically with implicit CA actions disabled (perfect first frame).
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        // 1. Expanding frosted glass card backdrop (UltraThinMaterialDark stays genuinely glassy
        //    during early expansion instead of turning opaque grey prematurely).
        if (SGRReduceTransparency()) {
            self->_sheet = [[UIView alloc] initWithFrame:initialSheet];
            self->_sheet.backgroundColor = SGRSolidGlassFill();
        } else {
            UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
            blur.frame = initialSheet;
            blur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
            self->_sheet = blur;
        }
        self->_sheet.layer.cornerCurve = kCACornerCurveContinuous;
        self->_sheet.layer.cornerRadius = initialRadius;
        self->_sheet.clipsToBounds = YES;
        self->_sheet.userInteractionEnabled = NO;
        self->_sheet.accessibilityElementsHidden = YES;
        [container insertSubview:self->_sheet belowSubview:overlay];

        // 2. Dimming scrim under card.
        self->_dimView = [[UIView alloc] initWithFrame:full];
        self->_dimView.userInteractionEnabled = NO;
        self->_dimView.accessibilityElementsHidden = YES;
        self->_dimView.backgroundColor = UIColor.blackColor;
        self->_dimView.alpha = opening ? 0.0 : kMorphConfig.dimMaxAlpha;
        [container insertSubview:self->_dimView belowSubview:self->_sheet];

        // 3. Album tint layer over blur (starts translucent 0.08 -> opaque 1.0 like Apple Music).
        UIView *sheetContent = [self->_sheet isKindOfClass:UIVisualEffectView.class]
            ? ((UIVisualEffectView *)self->_sheet).contentView : self->_sheet;
        self->_fieldFill = [[UIView alloc] initWithFrame:sheetContent.bounds];
        self->_fieldFill.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self->_fieldFill.userInteractionEnabled = NO;
        self->_fieldFill.backgroundColor = fillColor;
        self->_fieldFill.alpha = opening ? kMorphConfig.fieldMinAlpha : 1.0;
        [sheetContent addSubview:self->_fieldFill];

        // Subtle Liquid Glass light-catching edge while translucent.
        if (!SGRReduceTransparency()) {
            self->_rimLayer = [CALayer layer];
            self->_rimLayer.frame = self->_sheet.bounds;
            self->_rimLayer.cornerCurve = kCACornerCurveContinuous;
            self->_rimLayer.cornerRadius = initialRadius;
            self->_rimLayer.borderWidth = 0.5;
            self->_rimLayer.borderColor = [UIColor colorWithWhite:1.0 alpha:1.0].CGColor;
            self->_rimLayer.opacity = opening ? (float)kMorphConfig.rimMaxAlpha : 0.0f;
            [self->_sheet.layer addSublayer:self->_rimLayer];
        }

        // Lift overlay's own backgroundColor & disable bounds clipping so sublayerTransform + maskView
        // clip exclusively to _sheet with zero secondary clipping boundary.
        overlay.layer.backgroundColor = NULL;
        overlay.clipsToBounds = NO;

        // 4. Mask clipping real live overlay to exact _sheet bounds (preserves live UIGlassEffect).
        self->_maskView = [[UIView alloc] initWithFrame:full];
        self->_maskView.backgroundColor = UIColor.blackColor;
        self->_maskView.layer.cornerCurve = kCACornerCurveContinuous;
        self->_maskView.layer.cornerRadius = initialRadius;
        overlay.maskView = self->_maskView;

        // 5. Artwork proxy clipped to card (fixed resting bounds + single shadowPath, GPU center+scale).
        if (artwork && !CGRectIsNull(self->_barArtworkRect) && !CGRectIsNull(self->_coverRestRect)
            && self->_coverRestRect.size.width > 100.0) {
            CGFloat minScale = MAX(0.08, self->_barArtworkRect.size.width / self->_coverRestRect.size.width);

            self->_coverClip = [[UIView alloc] initWithFrame:initialSheet];
            self->_coverClip.userInteractionEnabled = NO;
            self->_coverClip.accessibilityElementsHidden = YES;
            self->_coverClip.clipsToBounds = YES;
            self->_coverClip.layer.cornerCurve = kCACornerCurveContinuous;
            self->_coverClip.layer.cornerRadius = initialRadius;
            [container insertSubview:self->_coverClip aboveSubview:overlay];

            self->_coverWrap = [[UIView alloc] initWithFrame:(CGRect){CGPointZero, self->_coverRestRect.size}];
            self->_coverWrap.userInteractionEnabled = NO;
            self->_coverWrap.layer.shadowColor = UIColor.blackColor.CGColor;
            self->_coverWrap.layer.shadowOffset = CGSizeMake(0, 14);
            self->_coverWrap.layer.shadowRadius = 20.0;
            self->_coverWrap.layer.shadowOpacity = opening ? 0.0f : kMorphConfig.artworkShadowMax;
            self->_coverWrap.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self->_coverWrap.bounds
                                                                           cornerRadius:self->_fullArtRadius].CGPath;

            self->_cover = [[UIImageView alloc] initWithImage:artwork];
            self->_cover.frame = self->_coverWrap.bounds;
            self->_cover.userInteractionEnabled = NO;
            self->_cover.contentMode = UIViewContentModeScaleAspectFill;
            self->_cover.clipsToBounds = YES;
            self->_cover.layer.cornerCurve = kCACornerCurveContinuous;
            self->_cover.layer.cornerRadius = opening ? kMorphConfig.miniArtworkRadius / minScale : self->_fullArtRadius;
            [self->_coverWrap addSubview:self->_cover];
            [self->_coverClip addSubview:self->_coverWrap];

            if (interactive && !opening) {
                // During direct interactive drag, real player artwork stays live inside the intact sheet.
                self->_coverClip.hidden = YES;
            } else {
                SGRPlayerSetCoverHidden(YES);
                self->_coverHidden = YES;
            }
        }

        // 6. Mini-player text & buttons pinned to top of card (above coverClip so title stays crisp).
        UIImage *barImg = SGRNowPlayingBarContentSnapshot();
        if (barImg) {
            self->_barRiderWrap = [[UIView alloc] initWithFrame:initialSheet];
            self->_barRiderWrap.userInteractionEnabled = NO;
            self->_barRiderWrap.accessibilityElementsHidden = YES;
            self->_barRiderWrap.clipsToBounds = YES;
            self->_barRiderWrap.layer.cornerCurve = kCACornerCurveContinuous;
            self->_barRiderWrap.layer.cornerRadius = initialRadius;
            [container insertSubview:self->_barRiderWrap aboveSubview:overlay];

            self->_barRider = [[UIImageView alloc] initWithImage:barImg];
            self->_barRider.userInteractionEnabled = NO;
            self->_barRider.contentMode = UIViewContentModeScaleAspectFit;
            self->_barRider.frame = CGRectMake((initialSheet.size.width - card.size.width) * 0.5, 0,
                                               card.size.width, card.size.height);
            // The mini progress track is centred 3 pt from the bottom and
            // at most 5 pt tall. Fade just that strip as the cover takes off.
            CALayer *contentMask = [CALayer layer];
            contentMask.frame = self->_barRider.bounds;
            CALayer *head = [CALayer layer];
            CGFloat split = MAX(0, card.size.height - 6.0);
            head.frame = CGRectMake(0, 0, card.size.width, split);
            head.backgroundColor = UIColor.blackColor.CGColor;
            [contentMask addSublayer:head];
            self->_progressMask = [CALayer layer];
            self->_progressMask.frame = CGRectMake(0, split, card.size.width, card.size.height - split);
            self->_progressMask.backgroundColor = UIColor.blackColor.CGColor;
            [contentMask addSublayer:self->_progressMask];
            self->_barRider.layer.mask = contentMask;
            self->_barRider.alpha = opening ? 1.0 : 0.0;
            [self->_barRiderWrap addSubview:self->_barRider];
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
    _releaseDimAlpha = _dimView.alpha;
    if (!CGRectIsNull(startCover) && startCover.size.width > 40.0) {
        _morphStartCover = startCover;
    } else if (!CGRectIsNull(_coverRestRect)) {
        CGFloat dy = startSheet.origin.y;
        _morphStartCover = CGRectOffset(_coverRestRect, 0, dy);
    }
    if (_coverClip && _coverClip.hidden) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _coverClip.hidden = NO;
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

#pragma mark - Mode A: Interactive Intact-Sheet Pull-Down (Matches Apple Music drag_sheet)

- (void)renderPullDownAtOffsetY:(CGFloat)rawDragY {
    UIView *container = _container, *overlay = _overlay;
    if (!container || !overlay || _tornDown) return;

    CGRect full = container.bounds;
    CGFloat dragY = rawDragY >= 0.0
        ? rawDragY
        : -rubberbandOffset(-rawDragY, full.size.height, kMorphConfig.pullRubberbandConstant);

    CGFloat pullFrac = clamp01(dragY / MAX(1.0, full.size.height * 0.55));
    CGFloat insetX = lerp(0.0, kMorphConfig.pullMaxInsetX, pullFrac);
    CGFloat sheetH = MAX(120.0, full.size.height - MAX(0.0, dragY) * kMorphConfig.pullHeightShrinkRatio);
    CGRect sheet = CGRectMake(insetX, dragY, full.size.width - 2.0 * insetX, sheetH);
    CGFloat radius = lerp(_endRadius, kMorphConfig.pullCornerRadius, clamp01(fabs(dragY) / 72.0));
    CGPoint origin = [self liveOverlayOrigin];

    _currentSheetRect = sheet;
    _currentSheetRadius = radius;
    if (!CGRectIsNull(_coverRestRect)) {
        _currentCoverRect = CGRectOffset(_coverRestRect,
                                         CGRectGetMidX(sheet) - full.size.width * 0.5,
                                         sheet.origin.y);
    }

    CGFloat shiftX = CGRectGetMidX(sheet) - (origin.x + overlay.bounds.size.width * 0.5);
    CGFloat shiftY = sheet.origin.y - origin.y;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        self->_dimView.alpha = lerp(kMorphConfig.dimMaxAlpha, kMorphConfig.dimPullMinAlpha, pullFrac);

        self->_sheet.frame = sheet;
        self->_sheet.layer.cornerRadius = radius;
        self->_fieldFill.alpha = 1.0;
        if (self->_rimLayer) {
            self->_rimLayer.frame = self->_sheet.bounds;
            self->_rimLayer.cornerRadius = radius;
            self->_rimLayer.opacity = 0.0f;
        }

        // Pure translation (scale = 1.0): full player stays razor-sharp & 100% intact while pulling.
        // CoreAnimation applies overlay.layer.sublayerTransform to overlay.layer.mask as well, so
        // _maskView sits in overlay's post-sublayerTransform coordinate space (y = 0, centered X).
        overlay.layer.sublayerTransform = CATransform3DMakeTranslation(shiftX, shiftY, 0.0);
        CGFloat maskX = (overlay.bounds.size.width - sheet.size.width) * 0.5;
        self->_maskView.frame = CGRectMake(maskX, 0.0, sheet.size.width, sheet.size.height);
        self->_maskView.layer.cornerRadius = radius;

        if (self->_savedBgPlane.view) self->_savedBgPlane.view.alpha = self->_savedBgPlane.alpha;
        if (self->_savedHeader.view) self->_savedHeader.view.alpha = self->_savedHeader.alpha;
        for (SGRSavedViewProp *prop in self->_savedControls) {
            UIView *v = prop.view;
            if (!v) continue;
            v.alpha = prop.alpha;
            v.transform = prop.transform;
        }

        if (self->_barRiderWrap && self->_barRider) {
            self->_barRiderWrap.frame = sheet;
            self->_barRiderWrap.layer.cornerRadius = radius;
            self->_barRider.alpha = 0.0;
        }
        if (self->_coverClip) {
            self->_coverClip.hidden = YES;
        }
    }];
    [CATransaction commit];
}

#pragma mark - Mode B: Spatial Card <-> Full Player Morph (Unclamped Physical Progress)

- (void)renderMorphAtProgress:(double)physicalProgress {
    UIView *container = _container, *overlay = _overlay;
    if (!container || !overlay || _tornDown) return;

    // Separate physical motion progress (allows natural spring tail) from bounded visual progress.
    CGFloat pRaw = (CGFloat)physicalProgress;
    CGFloat p = clamp01(pRaw);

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
            if (!_coverClip.hidden) {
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
    CGFloat travelY = MAX(-0.012, MIN(1.012, pRaw));
    if (_handoff.valid) {
        CGFloat anchor = clamp01(_handoff.progress);
        if (_opening && anchor < 1.0) {
            startSheet = _handoff.sheetRect;
            startRadius = _handoff.sheetRadius;
            if (_handoff.hasCoverRect) startCover = _handoff.coverRect;
            travel = clamp01((p - anchor) / (1.0 - anchor));
            travelY = travel;
        } else if (!_opening && anchor > 0) {
            topSheet = _handoff.sheetRect;
            topRadius = _handoff.sheetRadius;
            if (_handoff.hasCoverRect) topCover = _handoff.coverRect;
            travel = clamp01(p / anchor);
            travelY = travel;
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
    float rimAlpha = (float)(kMorphConfig.rimMaxAlpha * (1.0 - smoothstep(kMorphConfig.rimFadeStart, kMorphConfig.rimFadeEnd, p)));
    CGFloat miniAlpha = 1.0 - smoothstep(kMorphConfig.miniFadeStart, kMorphConfig.miniFadeEnd, p);
    // On release the compact controls arrive before the cover lands.
    if (_useCustomMorphOrigin) miniAlpha = 1.0 - smoothstep(0.54, 0.94, p);
    CGFloat headerAlpha = smoothstep(kMorphConfig.headerRevealStart, kMorphConfig.headerRevealEnd, p);

    _currentSheetRect = sheet;
    _currentSheetRadius = radius;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        if (!self->_follows) {
            overlay.frame = (CGRect){origin, self->_savedOverlayFrame.size};
        }

        // 1. Background dimming scrim
        // Keep the backdrop at the finger's last brightness on the release frame.
        self->_dimView.alpha = (self->_useCustomMorphOrigin ? self->_releaseDimAlpha : kMorphConfig.dimMaxAlpha) * p;

        // 2. Frosted glass card + blooming album tint + dissolving glass specular rim
        self->_sheet.frame = sheet;
        self->_sheet.layer.cornerRadius = radius;
        self->_fieldFill.alpha = fieldAlpha;
        if (self->_rimLayer) {
            self->_rimLayer.frame = self->_sheet.bounds;
            self->_rimLayer.cornerRadius = radius;
            self->_rimLayer.opacity = rimAlpha;
        }

        // 3. Live overlay mathematically locked to _sheet (0.0px offset, native 1.0 scale).
        //    CRITICAL: CoreAnimation transforms overlay.layer.mask by overlay.layer.sublayerTransform!
        //    Since shiftY already moves overlay's y=0 to sheet.origin.y (and shiftX centers overlay on
        //    sheet.midX), _maskView MUST sit at (maskX, 0) — NEVER offset by (sheet.origin - origin) a
        //    second time, which previously double-shifted the mask and created the inner rounded box!
        overlay.layer.sublayerTransform = CATransform3DMakeTranslation(shiftX, shiftY, 0.0);
        CGFloat maskX = (overlay.bounds.size.width - sheet.size.width) * 0.5;
        self->_maskView.frame = CGRectMake(maskX, 0.0, sheet.size.width, sheet.size.height);
        self->_maskView.layer.cornerRadius = radius;

        // 4. Live SGRArtworkField settles to full opacity by p = 0.84 -> zero handoff blink
        if (self->_savedBgPlane.view) {
            self->_savedBgPlane.view.alpha = self->_savedBgPlane.alpha * bgAlpha;
        }

        // 5. Full-player header (appears after mini-player clears top edge)
        if (self->_savedHeader.view) {
            self->_savedHeader.view.alpha = self->_savedHeader.alpha * headerAlpha;
        }

        // 6. Full-player lower visual groups (Track Info -> Timeline -> Playback -> Secondary)
        for (SGRSavedViewProp *prop in self->_savedControls) {
            UIView *v = prop.view;
            if (!v) continue;
            CGFloat gT = smoothstep(kMorphConfig.controlsRevealStart + prop.staggerOffset,
                                    MIN(0.98, kMorphConfig.controlsRevealEnd + prop.staggerOffset),
                                    p);
            v.alpha = prop.alpha * gT;
            // Allow the lower controls to finish moving after becoming opaque.
            CGFloat lift = smoothstep(0.54 + prop.staggerOffset, 1.0, p);
            CGFloat liftY = kMorphConfig.controlsMaxLiftY * (1.0 - lift);
            v.transform = CGAffineTransformTranslate(prop.transform, 0.0, liftY);
        }

        // 7. Mini-player text & buttons pinned to top of card (zero horizontal stretch)
        if (self->_barRiderWrap && self->_barRider) {
            self->_barRiderWrap.frame = sheet;
            self->_barRiderWrap.layer.cornerRadius = radius;
            CGFloat riderLift = 4.0 * smoothstep(0, 0.28, p);
            self->_barRider.frame = CGRectMake((sheet.size.width - self->_cardRect.size.width) * 0.5, -riderLift,
                                               self->_cardRect.size.width, self->_cardRect.size.height);
            self->_progressMask.opacity = (float)(1.0 - smoothstep(0.0, 0.085, p));
            self->_barRider.alpha = miniAlpha;
        }

        // 8. Single continuous flying artwork clipped to card (fixed bounds + single shadowPath)
        if (self->_coverClip && self->_coverWrap && self->_cover) {
            if (self->_coverClip.hidden && !self->_coverHidden) {
                SGRPlayerSetCoverHidden(YES);
                self->_coverHidden = YES;
            }
            self->_coverClip.hidden = NO;
            self->_coverClip.frame = sheet;
            self->_coverClip.layer.cornerRadius = radius;

            CGRect curCover = SGRMorphRect(startCover, topCover, travel, travelY);
            self->_currentCoverRect = curCover;

            // The snapshot keeps its original bounds even when the real artwork
            // lays out late. Convert the desired on-screen corner radius to local points.
            CGFloat sx = curCover.size.width / MAX(1.0, self->_coverWrap.bounds.size.width);
            CGFloat sy = curCover.size.height / MAX(1.0, self->_coverWrap.bounds.size.height);
            self->_coverWrap.center = CGPointMake(CGRectGetMidX(curCover) - sheet.origin.x,
                                                  CGRectGetMidY(curCover) - sheet.origin.y);
            self->_coverWrap.transform = CGAffineTransformMakeScale(MAX(0.01, sx), MAX(0.01, sy));
            CGFloat visibleRadius = lerp(kMorphConfig.miniArtworkRadius, self->_fullArtRadius, p);
            self->_cover.layer.cornerRadius = visibleRadius / MAX(0.01, MIN(sx, sy));

            CGFloat shadowT = smoothstep(kMorphConfig.artworkShadowStart, kMorphConfig.artworkShadowEnd, p);
            self->_coverWrap.layer.shadowOpacity = (float)(kMorphConfig.artworkShadowMax * shadowT);
            // Smooth handoff into animated artwork (Canvas / Motion) if active on full player.
            self->_coverWrap.alpha = SGRPlayerMotionShowing() ? (1.0 - smoothstep(0.65, 0.96, p)) : 1.0;
        }
    }];
    [CATransaction commit];
}

#pragma mark - Atomic, Idempotent State Restoration

- (void)tearDownWithGlassReset:(BOOL)needsGlassReset {
    if (_tornDown) return;
    _tornDown = YES;

    UIView *overlay = _overlay;
    UIView *bar = _bar;
    UIView *tabBarSnap = _tabBarSnap;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        if (overlay) {
            if (self->_holdsPosition) [overlay.layer removeAnimationForKey:SGRPositionHoldKey];
            overlay.layer.sublayerTransform = self->_savedOverlaySubTransform;
            overlay.clipsToBounds = self->_savedOverlayClips;
            if (overlay.maskView == self->_maskView) overlay.maskView = self->_savedOverlayMask;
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
        if (bar && self->_follows) {
            bar.hidden = self->_savedBarHidden;
            bar.alpha = self->_savedBarAlpha;
        }
        if (tabBarSnap && self->_follows) {
            tabBarSnap.alpha = self->_savedTabBarAlpha;
        }
        if (self->_coverHidden) {
            SGRPlayerSetCoverHidden(NO);
            self->_coverHidden = NO;
        }
        [self->_dimView removeFromSuperview];
        [self->_sheet removeFromSuperview];
        [self->_coverClip removeFromSuperview];
        [self->_barRiderWrap removeFromSuperview];
    }];
    CGColorRelease(_savedOverlayBgColor);
    _savedOverlayBgColor = NULL;
    [CATransaction commit];

    _cover = nil;
    _coverWrap = nil;
    _coverClip = nil;
    _dimView = nil;
    _progressMask = nil;
    _barRider = nil;
    _barRiderWrap = nil;
    _maskView = nil;
    _fieldFill = nil;
    _rimLayer = nil;
    _sheet = nil;

    if (needsGlassReset) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRPlayerHeaderRefreshGlass(YES);
            SGRPlayerMixPillRefreshGlass();
        });
    }
}

- (void)dealloc {
    if (!_tornDown) {
        // Capture locally so dealloc never resurrects self; emergency cleanup only.
        UIView *dimView = _dimView, *sheet = _sheet, *coverClip = _coverClip, *barRiderWrap = _barRiderWrap;
        UIView *overlay = _overlay, *maskView = _maskView, *bar = _bar, *tabBarSnap = _tabBarSnap;
        SGRSavedViewProp *savedBg = _savedBgPlane, *savedHeader = _savedHeader;
        NSArray<SGRSavedViewProp *> *savedControls = _savedControls;
        CGColorRef savedBgColor = _savedOverlayBgColor;
        _savedOverlayBgColor = NULL;
        CATransform3D savedSub = _savedOverlaySubTransform;
        BOOL savedOverlayClips = _savedOverlayClips;
        BOOL heldPosition = _holdsPosition;
        UIView *savedMask = _savedOverlayMask;
        BOOL savedBarHidden = _savedBarHidden, follows = _follows, coverHidden = _coverHidden;
        CGFloat savedBarAlpha = _savedBarAlpha, savedTabAlpha = _savedTabBarAlpha;

        dispatch_async(dispatch_get_main_queue(), ^{
            if (overlay) {
                if (heldPosition) [overlay.layer removeAnimationForKey:SGRPositionHoldKey];
                overlay.layer.sublayerTransform = savedSub;
                overlay.clipsToBounds = savedOverlayClips;
                if (overlay.maskView == maskView) overlay.maskView = savedMask;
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
            if (bar && follows) { bar.hidden = savedBarHidden; bar.alpha = savedBarAlpha; }
            if (tabBarSnap && follows) tabBarSnap.alpha = savedTabAlpha;
            if (coverHidden) SGRPlayerSetCoverHidden(NO);
            [dimView removeFromSuperview];
            [sheet removeFromSuperview];
            [coverClip removeFromSuperview];
            [barRiderWrap removeFromSuperview];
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
    if (morph || !create || SGRReduceMotion()) return morph;
    id<UIViewControllerContextTransitioning> context = [transition transitioningContext];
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
    if (morph) [self tabBarSnapshotView].alpha = 0.0;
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

static CGFloat spotifyTargetOverlayY(UIView *overlay) {
    if (!overlay) return 0.0;
    CGFloat anchorOffset = overlay.bounds.size.height * overlay.layer.anchorPoint.y;
    return overlay.layer.position.y - anchorOffset;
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
@end

static SGRMorphCoordinator *sg_activeCoordinator;

@implementation SGRMorphCoordinator {
    uint64_t _sessionID;
    SGRMorphPhase _phase;
    BOOL _closing;

    SGRSpring1D _spring;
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
    BOOL _finishingCancelledClose;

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
        // Mode A: Direct 1:1 finger tracking of intact rounded full-player sheet.
        _phase = SGRMorphPhaseInteractivePulling;
        CGFloat initialY = [morph liveOverlayOrigin].y;
        _lastDragY = initialY;
        [morph renderPullDownAtOffsetY:initialY];
    } else if (opening) {
        [morph resumeFromSnapshot:handoff];
        _phase = SGRMorphPhaseOpening;
        double initPos = handoff.valid ? handoff.progress : 0.0;
        double initVel = handoff.valid ? handoff.velocity : 0.0;
        _spring = SGRSpringMake(initPos, initVel, 1.0, kMorphConfig.openResponse, kMorphConfig.openDamping);
        [self paceContainerToHoldTransitionForOpening:YES];
        [morph renderMorphAtProgress:initPos];
    } else {
        _phase = SGRMorphPhaseClosingMorph;
        double initPos = handoff.valid ? handoff.progress : 1.0;
        double initVel = handoff.valid ? handoff.velocity : 0.0;
        [morph resumeFromSnapshot:handoff];
        _spring = SGRSpringMake(initPos, initVel, 0.0, kMorphConfig.closeResponse, kMorphConfig.closeDamping);
        [self paceContainerToHoldTransitionForOpening:NO];
        [morph renderMorphAtProgress:initPos];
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
    _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];

    return self;
}

- (void)paceContainerToHoldTransitionForOpening:(BOOL)opening {
    // During a live pull the native position remains the gesture input.
    // Take over only after resolving the native dismissal/cancellation target.
    [_morph holdPositionForSpring];
    _lastTickTime = 0;
    CALayer *layer = _container.layer;
    if (!layer) return;
    if (!_layerPaced) {
        _savedLayerSpeed = layer.speed;
        _savedLayerBeginTime = layer.beginTime;
        _savedLayerTimeOffset = layer.timeOffset;
        _layerPaced = YES;
    }
    // Keep Spotify's underlying transition container alive until our spring satisfies its physical
    // settle criterion, without letting Spotify's shorter ~0.25s animation tear down prematurely.
    NSTimeInterval spotifyDur = spotifyOverlayAnimDuration(_overlay, opening);
    NSTimeInterval holdTarget = opening ? 0.56 : 0.46;
    float speed = MAX(0.32f, MIN(0.92f, (float)(spotifyDur / holdTarget)));
    applyLayerSpeed(layer, speed);
}

- (void)accelerateSpotifyCompletion {
    CALayer *layer = _container.layer;
    if (!layer) return;
    if (!_layerPaced) {
        _savedLayerSpeed = layer.speed;
        _savedLayerBeginTime = layer.beginTime;
        _savedLayerTimeOffset = layer.timeOffset;
        _layerPaced = YES;
    }
    applyLayerSpeed(layer, 5.0f);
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
    if (_phase == SGRMorphPhaseInteractivePulling || _phase == SGRMorphPhaseReturningToExpanded) {
        CGFloat vy = _phase == SGRMorphPhaseReturningToExpanded ? (CGFloat)_spring.velocity : _dragVelocityY;
        snap.velocity = -vy / gap;
    } else if (_phase == SGRMorphPhaseFinishing) {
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
    if (!overlay || !container || !_morph) {
        [self finishWithGlassReset:NO];
        return;
    }

    // The timeout budgets the spring only, not time spent holding a drag.
    _startTime = CACurrentMediaTime();
    CGFloat currentY = _lastDragY;
    CGFloat fullH = MAX(1.0, container.bounds.size.height);
    CGFloat spotifyTargetY = spotifyTargetOverlayY(overlay);

    // Combine Spotify's committed transition target with WWDC 2018 momentum projection.
    CGFloat projectedY = currentY + projectMomentum(_dragVelocityY, kMorphConfig.projectionDecelRate);
    BOOL committedDismiss = !_context.transitionWasCancelled &&
        (spotifyTargetY > 80.0 || (spotifyTargetY > 1.0 && projectedY > fullH * 0.25));

    if (committedDismiss) {
        // Hand off live dragged geometry + finger release velocity directly into ClosingMorph spring!
        CGRect liveCover = !CGRectIsEmpty(_morph.currentCoverRect)
            ? _morph.currentCoverRect
            : SGRPlayerCoverFrameIn(container);
        [_morph beginMorphFromSheet:_morph.currentSheetRect
                             radius:_morph.currentSheetRadius
                          coverRect:liveCover];

        CGFloat remainingY = MAX(120.0, _morph.cardRect.origin.y - currentY);
        double normVel = -((double)_dragVelocityY / (double)remainingY);
        // Preserve ordinary drags, soften very fast releases near the card.
        if (normVel < -3.0) normVel = -3.0 - 3.0 * tanh((-normVel - 3.0) / 3.0);
        normVel = MIN(2.0, normVel);

        _phase = SGRMorphPhaseClosingMorph;
        _spring = SGRSpringMake(1.0, normVel, 1.0, kMorphConfig.releaseCloseResponse, kMorphConfig.releaseCloseDamping);
        SGRSpringRetarget(&_spring, 0.0, kMorphConfig.releaseCloseResponse, kMorphConfig.releaseCloseDamping);
        [self paceContainerToHoldTransitionForOpening:NO];
        [_morph renderMorphAtProgress:1.0];
    } else {
        // Cancelled pull: spring intact rounded sheet smoothly back to y = 0 carrying exact velocity.
        _phase = SGRMorphPhaseReturningToExpanded;
        _spring = SGRSpringMake((double)currentY, (double)_dragVelocityY, (double)currentY,
                                kMorphConfig.returnResponse, kMorphConfig.returnDamping);
        SGRSpringRetarget(&_spring, 0.0, kMorphConfig.returnResponse, kMorphConfig.returnDamping);
        [self paceContainerToHoldTransitionForOpening:YES];
        [_morph renderPullDownAtOffsetY:currentY];
    }
}

- (void)tick:(CADisplayLink *)link {
    if (_phase == SGRMorphPhaseDisposed) return;

    UIView *container = _container, *overlay = _overlay;
    if (!container || !overlay || !overlay.window || !_morph) {
        [self finishWithGlassReset:NO];
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    // Sample the spring on the display clock. Main-thread callback jitter
    // should not turn into uneven spacing between consecutive rendered poses.
    CFTimeInterval frameTime = link.targetTimestamp;
    double dt = _lastTickTime > 0 ? frameTime - _lastTickTime
                                  : MIN(1.0 / 60.0, frameTime - link.timestamp);
    _lastTickTime = MAX(_lastTickTime, frameTime);
    if (dt < 0.0) dt = 0.0;

    if (_signpostID) {
        _frameCount++;
        if (dt > _maxFrameInterval) _maxFrameInterval = dt;
    }

    // Emergency timeout failsafe (never the primary completion criterion).
    if (_phase != SGRMorphPhaseInteractivePulling && (now - _startTime) > kMorphConfig.emergencyTimeout) {
        [self finishWithGlassReset:(_closing && _phase == SGRMorphPhaseReturningToExpanded)];
        return;
    }

    switch (_phase) {
        case SGRMorphPhaseInteractivePulling: {
            // Spotify may already have moved the model layer to its destination.
            // Use the last displayed drag, not the first native spring frame.
            if (!_context.isInteractive) {
                [self transitionFromPullRelease];
                break;
            }
            CGFloat y = [_morph liveOverlayOrigin].y;
            if (dt > 0.001 && dt < 0.1) {
                CGFloat instantV = (y - _lastDragY) / (CGFloat)dt;
                CGFloat keep = (CGFloat)pow(0.45, dt * 60.0);
                _dragVelocityY = lerp(instantV, _dragVelocityY, keep);
            } else if (dt >= 0.1) {
                _dragVelocityY = 0;
            }
            _lastDragY = y;
            [_morph renderPullDownAtOffsetY:y];
            break;
        }
        case SGRMorphPhaseReturningToExpanded: {
            SGRSpringStep(&_spring, dt);
            [_morph renderPullDownAtOffsetY:(CGFloat)_spring.position];
            if (SGRSpringIsSettled(_spring, kMorphConfig.settleDragPosEps, kMorphConfig.settleDragVelEps)) {
                [_morph renderPullDownAtOffsetY:0.0];
                _finishingExpanded = YES;
                _finishingCancelledClose = YES;
                _phase = SGRMorphPhaseFinishing;
                _finishingSince = now;
                [self accelerateSpotifyCompletion];
            }
            break;
        }

        case SGRMorphPhaseOpening:
        case SGRMorphPhaseClosingMorph: {
            SGRSpringStep(&_spring, dt);
            [_morph renderMorphAtProgress:_spring.position];
            if (SGRSpringIsSettled(_spring, kMorphConfig.settlePosEps, kMorphConfig.settleVelEps)) {
                BOOL isOpen = (_phase == SGRMorphPhaseOpening);
                [_morph renderMorphAtProgress:_spring.target];
                _finishingExpanded = isOpen;
                _finishingCancelledClose = NO;
                _phase = SGRMorphPhaseFinishing;
                _finishingSince = now;
                [self accelerateSpotifyCompletion];
            }
            break;
        }

        case SGRMorphPhaseFinishing: {
            // Keep final resting frame locked pixel-for-pixel while Spotify finishes its internal callback.
            if (_finishingCancelledClose) {
                [_morph renderPullDownAtOffsetY:0.0];
            } else {
                [_morph renderMorphAtProgress:_finishingExpanded ? 1.0 : 0.0];
            }
            NSArray<NSString *> *keys = overlay.layer.animationKeys;
            BOOL nativeDone = !keys.count || (keys.count == 1 && [keys.firstObject isEqualToString:SGRPositionHoldKey]);
            if (nativeDone || (now - _finishingSince) > 0.14) {
                [self finishWithGlassReset:_finishingCancelledClose];
            }
            break;
        }

        case SGRMorphPhaseIdle:
        case SGRMorphPhaseDisposed:
            break;
    }
}

- (void)finishWithGlassReset:(BOOL)resetGlass {
    if (_phase == SGRMorphPhaseDisposed) return;
    _phase = SGRMorphPhaseDisposed;

    if (sg_activeCoordinator == self) {
        sg_activeCoordinator = nil;
    }
    if (_bgObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_bgObserver];
        _bgObserver = nil;
    }
    [_displayLink invalidate];
    _displayLink = nil;

    [self restoreContainerLayerTiming];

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

    [_morph tearDownWithGlassReset:resetGlass];
    _morph = nil;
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
        [_morph tearDownWithGlassReset:NO];
    }
}

@end

static id ivarOf(id object, const char *name) {
    if (!object || !name) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    return ivar ? object_getIvar(object, ivar) : nil;
}

static char kCoordinatorKey, kTransitionSessionKey;

static void startCompactTransition(id transition, id<UIViewControllerContextTransitioning> context) {
    if (SGRReduceMotion() || !context) return;
    UIView *container = context.containerView;
    if (!container || container.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassRegular) return;

    UIViewController *to = [context viewControllerForKey:UITransitionContextToViewControllerKey];
    BOOL opening = to.isBeingPresented;
    UIView *overlay = opening
        ? [context viewForKey:UITransitionContextToViewKey]
        : [context viewForKey:UITransitionContextFromViewKey];
    if (!overlay || overlay.superview != container) return;

    // Preserve live presentation position & velocity if interrupting an active transition!
    SGRHandoffSnapshot handoff;
    memset(&handoff, 0, sizeof(handoff));
    SGRMorphCoordinator *prior = sg_activeCoordinator;
    if (prior && prior.phase != SGRMorphPhaseDisposed) {
        handoff = [prior captureHandoffSnapshot];
        [prior finishWithGlassReset:NO];
    }
    SGRMorphCoordinator *attachedOld = objc_getAssociatedObject(transition, &kCoordinatorKey);
    if (attachedOld && attachedOld != prior) {
        [attachedOld finishWithGlassReset:NO];
    }

    BOOL interactive = context.isInteractive;
    uint64_t sid = sg_nextSessionID++;
    UIView *barSnap = ivarOf(transition, "npbSnapshotView");
    UIView *tabSnap = ivarOf(transition, "tabBarSnapshotView");
    if (barSnap && ![barSnap isKindOfClass:UIView.class]) barSnap = nil;
    if (tabSnap && ![tabSnap isKindOfClass:UIView.class]) tabSnap = nil;

    SGRPlayerMorph *morph = [[SGRPlayerMorph alloc] initWithSessionID:sid
                                                            container:container
                                                              overlay:overlay
                                                                  bar:barSnap
                                                              opening:opening
                                                          interactive:interactive];
    if (!morph) return;
    [morph enableFollowModeWithTabBarSnapshot:tabSnap];

    SGRMorphCoordinator *coordinator = [[SGRMorphCoordinator alloc] initWithSessionID:sid
                                                                                morph:morph
                                                                            container:container
                                                                              overlay:overlay
                                                                              context:context
                                                                              opening:opening
                                                                          interactive:interactive
                                                                              handoff:handoff];
    sg_activeCoordinator = coordinator;
    objc_setAssociatedObject(transition, &kCoordinatorKey, coordinator, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(transition, &kTransitionSessionKey, @(sid), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook _TtC19MainUI_TabBarUIImpl24CompactOverlayTransition
- (void)animateTransition:(id<UIViewControllerContextTransitioning>)context {
    %orig;
    startCompactTransition(self, context);
}

- (void)startInteractiveTransition:(id<UIViewControllerContextTransitioning>)context {
    %orig;
    startCompactTransition(self, context);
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
    if (coordinator) {
        [coordinator finishWithGlassReset:cancelledDismiss];
        objc_setAssociatedObject(self, &kCoordinatorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(self, &kTransitionSessionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
