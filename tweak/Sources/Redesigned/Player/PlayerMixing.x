// Player redesign: the mixing pill. While the song is being carried into the next one — Spotify's own
// beat-matched plan or the mod's crossfade — a glass capsule under the header names the incoming song
// and runs a hairline across the fade's length, so a mix is seen happening, not only heard.
//
// The window comes from Shared/AutoMix (SGAutoMixMixWindow) and is the exact one playback applies.
// Position is Spotify's own, already interpolated while playing; the link only samples it, at 2 Hz
// when nothing mixes, 10 Hz while it does, and stops with the player closed. A link at the display's
// rate would hold the player's 120 Hz open and close transitions down, so while a transition runs
// the pill hides — the same rule PlayerVisualiser keeps for any view over the player.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/AutoMix/AutoMix.h"
#import "Shared/Player/PlayerState.h"
#import "Player.h"

static const CGFloat kPadX = 14, kRailHeight = 3, kPadTop = 5, kGap = 5, kPadBottom = 6, kMinWidth = 60;
static const CGFloat kWaveWidth = 16, kWaveGap = 7, kWaveBarW = 2.5, kWaveBarGap = 2.0, kWaveMaxH = 12.0;

static char kCapsuleKey;
static UIView *sg_pill, *sg_rail, *sg_fill;
static UIView *sg_waveBars[4];
static UILabel *sg_label;
static BOOL sg_shown;
static float sg_rate;
static CADisplayLink *sg_link;

static CGFloat pillHeight(void) {
    return ceil(sg_label.font.lineHeight) + kPadTop + kGap + kRailHeight + kPadBottom;
}

static void pillResize(CGFloat width) {
    CGFloat height = pillHeight(), line = ceil(sg_label.font.lineHeight);
    CGRect frame = sg_pill.frame;
    frame.size = CGSizeMake(width, height);
    sg_pill.frame = frame;
    CGFloat textX = kPadX + kWaveWidth + kWaveGap;
    CGFloat textW = MAX(0, width - textX - kPadX);
    sg_label.frame = CGRectMake(textX, kPadTop, textW, line);
    CGFloat waveMidY = kPadTop + line * 0.5;
    for (int i = 0; i < 4; i++) {
        if (!sg_waveBars[i]) continue;
        CGFloat x = kPadX + i * (kWaveBarW + kWaveBarGap);
        CGFloat h = MAX(3.5, sg_waveBars[i].bounds.size.height);
        sg_waveBars[i].frame = CGRectMake(x, round(waveMidY - h * 0.5), kWaveBarW, h);
    }
    sg_rail.frame = CGRectMake(kPadX, kPadTop + line + kGap, MAX(0, width - 2 * kPadX), kRailHeight);
    CGRect filled = sg_fill.frame;
    filled.size.height = kRailHeight;
    filled.size.width = MIN(filled.size.width, sg_rail.bounds.size.width);
    sg_fill.frame = filled;
    SGRGlassCapsuleInside(sg_pill, &kCapsuleKey, frame.size, NO);
}

static void pillPlace(UIView *parent, CGFloat top) {
    CGFloat width = CGRectGetWidth(sg_pill.frame);
    sg_pill.frame = CGRectMake(round((parent.bounds.size.width - width) / 2), round(top),
                               width, CGRectGetHeight(sg_pill.frame));
}

static void setPillContentAlpha(CGFloat alpha) {
    sg_label.alpha = alpha;
    sg_rail.alpha = alpha;
    for (int i = 0; i < 4; i++) sg_waveBars[i].alpha = alpha;
}

static void pillShow(BOOL shown) {
    if (shown == sg_shown) return;
    sg_shown = shown;
    UIView *shape = SGRGlassCapsuleInside(sg_pill, &kCapsuleKey, sg_pill.bounds.size, NO);
    if (shown) {
        sg_pill.hidden = NO;
        sg_pill.alpha = 1;
    }
    // Never fade a UIGlassEffect via parent alpha (breaks iOS 26 backdrop portal);
    // fade the glass effect itself with SGRShowGlass and the text/bars separately.
    SGRAnimate(SGRMotionFade, ^{
        sg_pill.transform = shown ? CGAffineTransformIdentity : CGAffineTransformMakeScale(0.9, 0.9);
        SGRShowGlass(shape, shown);
        setPillContentAlpha(shown ? 1 : 0);
    }, shown ? nil : ^(BOOL finished) {
        if (!sg_shown) sg_pill.hidden = YES;
    });
}

void SGRPlayerMixPillRefreshGlass(void) {
    if (!sg_pill || !sg_pill.window || !sg_shown || SGRReduceTransparency()) return;
    if (@available(iOS 26.0, *)) {
        UIView *shape = objc_getAssociatedObject(sg_pill, &kCapsuleKey);
        if (![shape isKindOfClass:UIVisualEffectView.class]) return;
        UIVisualEffectView *vev = (UIVisualEffectView *)shape;
        [UIView performWithoutAnimation:^{ vev.effect = nil; }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!sg_pill || !sg_pill.window || !sg_shown) return;
            UIView *s = SGRGlassCapsuleInside(sg_pill, &kCapsuleKey, sg_pill.bounds.size, NO);
            if ([s isKindOfClass:UIVisualEffectView.class]) {
                UIVisualEffectView *v = (UIVisualEffectView *)s;
                [UIView performWithoutAnimation:^{
                    v.effect = SGGlassEffect();
                    SGShapeGlass(v, MIN(sg_pill.bounds.size.width, sg_pill.bounds.size.height) / 2, YES);
                    [v setNeedsLayout];
                }];
            }
        });
    }
}

static void pillTearDown(void) {
    [sg_link invalidate];
    sg_link = nil;
    sg_rate = 0;
}

static void pillTick(CADisplayLink *link) {
    if (!sg_pill || sg_pill.superview == nil) {
        pillTearDown();
        return;
    }
    if (sg_pill.window == nil) {
        pillShow(NO);
        return;
    }
    SPTPlayerState *state = SGPlayerState();
    double at = -1;
    if (state) {
        double reported = state.isPaused ? state.positionAsOfTimestamp : state.position;
        if (isfinite(reported)) at = reported;
    }
    double start = 0, end = 0;
    NSString *next = nil;
    BOOL window = !SGRPlayerIsTransitioning() && SGAutoMixMixWindow(&start, &end, &next);
    double progress = window && end > start ? (at - start) / (end - start) : 0;
    BOOL mixing = window && at >= start - 0.4 && progress < 1.12;
    pillShow(mixing);
    float rate = SGRReduceMotion() ? 4 : (mixing ? 30 : 2);
    if (rate != sg_rate) {
        sg_rate = rate;
        sg_link.preferredFrameRateRange = CAFrameRateRangeMake(rate / 2, rate, rate);
    }
    if (!mixing) return;
    [sg_pill.superview bringSubviewToFront:sg_pill];
    NSMutableString *text = [NSMutableString stringWithString:@"Mixing"];
    if (next.length) [text appendString:[@" into " stringByAppendingString:next]];
    CGFloat most = MAX(sg_pill.superview.bounds.size.width - 24, kMinWidth);
    CGFloat measured = MIN(ceil([text sizeWithAttributes:@{NSFontAttributeName: sg_label.font}].width) + 2 * kPadX + kWaveWidth + kWaveGap, most);
    if (![sg_label.text isEqualToString:text] || fabs(CGRectGetWidth(sg_pill.frame) - measured) > 1) {
        CGFloat top = CGRectGetMinY(sg_pill.frame);
        sg_label.text = text;
        pillResize(MAX(measured, kMinWidth));
        pillPlace(sg_pill.superview, top);
    }
    CGFloat width = sg_rail.bounds.size.width * MAX(0, MIN(1, progress));
    if (fabs(sg_fill.frame.size.width - width) > 0.5) {
        CGRect filled = sg_fill.frame;
        filled.size.width = width;
        sg_fill.frame = filled;
    }
    // Pulse the 4-bar waveform in time with the track's BPM (static balanced heights under Reduce Motion).
    double bpm = SGAutoMixCurrentBPM();
    if (bpm < 50.0 || bpm > 220.0) bpm = 120.0;
    double phase = CACurrentMediaTime() * (bpm / 60.0) * M_PI * 2.0;
    double intensity = 0.45 + 0.55 * sin(M_PI * MAX(0.0, MIN(1.0, progress)));
    CGFloat waveMidY = kPadTop + ceil(sg_label.font.lineHeight) * 0.5;
    static const double kOffsets[4] = {0.0, 1.35, 2.7, 4.1};
    static const CGFloat kStaticH[4] = {5.5, 10.5, 8.0, 6.0};
    for (int i = 0; i < 4; i++) {
        if (!sg_waveBars[i]) continue;
        CGFloat h = SGRReduceMotion() ? kStaticH[i]
            : (CGFloat)(3.5 + (kWaveMaxH - 3.5) * intensity * (0.5 + 0.5 * sin(phase + kOffsets[i])));
        CGFloat x = kPadX + i * (kWaveBarW + kWaveBarGap);
        sg_waveBars[i].frame = CGRectMake(x, waveMidY - h * 0.5, kWaveBarW, h);
    }
}

@interface SGRMixDriver : NSObject
@end
@implementation SGRMixDriver
- (void)tick:(CADisplayLink *)link { pillTick(link); }
@end
static SGRMixDriver *sg_driver;

// The context line sits under the top row; the pill rides under its capsule. Any wide label but the
// pill's own is the anchor, the way PlayerHeader.x finds the context line for its pill.
static UILabel *anchorIn(UIView *host) {
    __block UILabel *found = nil;
    SGForEachView(host, ^(UIView *view) {
        if (found || view == sg_label || ![view isKindOfClass:UILabel.class]) return;
        UILabel *label = (UILabel *)view;
        if (label.hidden || label.alpha < 0.01 || !label.text.length || label.bounds.size.width < 60) return;
        found = label;
    });
    return found;
}

static void pillMount(UIView *parent) {
    if (!parent) return;
    if (!sg_driver) sg_driver = [SGRMixDriver new];
    if (!sg_pill) {
        sg_pill = [UIView new];
        sg_pill.userInteractionEnabled = NO;
        sg_pill.accessibilityElementsHidden = YES;
        sg_pill.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        sg_pill.hidden = YES;   // nothing mixes until a window says so
        sg_pill.alpha = 1;
        sg_label = [UILabel new];
        sg_label.font = SGRFont(UIFontTextStyleFootnote, UIFontWeightMedium,
                                UIContentSizeCategoryAccessibilityExtraExtraExtraLarge);
        sg_label.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.94];
        sg_label.lineBreakMode = NSLineBreakByTruncatingTail;
        sg_label.text = @"Mixing";
        [sg_pill addSubview:sg_label];
        for (int i = 0; i < 4; i++) {
            UIView *bar = [UIView new];
            bar.layer.cornerRadius = kWaveBarW * 0.5;
            bar.frame = CGRectMake(0, 0, kWaveBarW, 6);
            sg_waveBars[i] = bar;
            [sg_pill addSubview:bar];
        }
        sg_rail = [UIView new];
        sg_rail.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.2];
        sg_rail.layer.cornerRadius = kRailHeight / 2;
        sg_fill = [UIView new];
        sg_fill.layer.cornerRadius = kRailHeight / 2;
        [sg_rail addSubview:sg_fill];
        [sg_pill addSubview:sg_rail];
        UIView *shape = SGRGlassCapsuleInside(sg_pill, &kCapsuleKey, CGSizeMake(kMinWidth, pillHeight()), NO);
        SGRShowGlass(shape, NO);
        setPillContentAlpha(0);
    }
    if (sg_pill.superview != parent) {
        [sg_pill removeFromSuperview];
        [parent addSubview:sg_pill];
    }
    UIColor *accent = SGRAccent();
    sg_fill.backgroundColor = accent;
    for (int i = 0; i < 4; i++) sg_waveBars[i].backgroundColor = accent;
    UILabel *anchor = anchorIn(parent);
    CGFloat top = floor(parent.bounds.size.height * 0.24);
    if (anchor && anchor.superview) {
        CGPoint center = [parent convertPoint:anchor.center fromView:anchor.superview];
        // PlayerHeader.x wraps that line in a capsule at least 34 pt tall, centred on it.
        CGFloat capsule = MAX(34, ceil((anchor.font ?: sg_label.font).lineHeight) + 14);
        top = center.y + capsule / 2 + 6;
    }
    CGFloat most = MAX(parent.bounds.size.width - 24, kMinWidth);
    CGFloat measured = MIN(ceil([sg_label.text sizeWithAttributes:@{NSFontAttributeName: sg_label.font}].width) + 2 * kPadX + kWaveWidth + kWaveGap, most);
    pillResize(MAX(measured, kMinWidth));
    pillPlace(parent, top);
    if (!sg_link) {
        sg_rate = SGRReduceMotion() ? 4 : 2;
        sg_link = [CADisplayLink displayLinkWithTarget:sg_driver selector:@selector(tick:)];
        [sg_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        sg_link.preferredFrameRateRange = CAFrameRateRangeMake(sg_rate / 2, sg_rate, sg_rate);
    }
}

void SGRPlayerMixPillRelayout(UIViewController *unit) {
    if (!unit) return;
    pillMount(unit.viewIfLoaded);
}

%hook _TtC20NowPlaying_ModesImpl18HeaderElementsUnit
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    SGRPlayerMixPillRelayout((UIViewController *)self);
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    SGRPlayerMixPillRelayout((UIViewController *)self);
}
- (void)viewDidLayoutSubviews {
    %orig;
    SGRPlayerMixPillRelayout((UIViewController *)self);
}
- (void)viewDidDisappear:(BOOL)animated {
    pillTearDown();
    sg_shown = NO;
    if (sg_pill) {
        sg_pill.hidden = YES;
        UIView *shape = objc_getAssociatedObject(sg_pill, &kCapsuleKey);
        SGRShowGlass(shape, NO);
        setPillContentAlpha(0);
    }
    %orig;
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[@"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit"]);
}
