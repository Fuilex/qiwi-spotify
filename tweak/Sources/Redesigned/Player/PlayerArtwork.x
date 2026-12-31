// Player redesign: the cover sits on the field with continuous corners and a soft shadow, and shrinks
// back while playback is paused. The full lyrics stage lives outside the cover cell.
//
// Tree (trees/clean/player/01.txt:36-43): CoverArtCellImpl > ... > CoverArtTiltView 354x354 > an
// ElementView the same size > ImageViewProxy > Encore.ImageView (clips) > UIImageView, with
// Lyrics_NPVContainerKit.LyricsContainerView under the tilt view. The ElementView is what gets the
// corners and the scale: the tilt view's own transform is left to the tilt Spotify gives it when the
// cover is inspected. The image clips, so the shadow is a plate of the Kit's behind it.
//
// A paused cover keeps its shrink while the player opens and closes: the morph flies the bar's cover to
// the frame the cover is drawn at, transform included (SGRPlayerCoverFrameIn), so it lands at the size it
// stays at. Holding it at full size through the transition made it land large and spring down after, or
// grow before a close.
#import "Core/SGCore.h"
#import "Core/SGMotionRate.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Redesigned/Lyrics/SGRKaraokeView.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/LocalFiles/LocalFiles.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"
#import <objc/runtime.h>

static const CGFloat kPausedScale = 0.84;
// The bar's 40pt cover lives in a tilt view of its own; the player's is 354. The preview's room under
// the cover is the player's too; a smaller one is another preview, not ours.
static const CGFloat kCoverMinWidth = 200;

static char kPlateKey, kCustomCoverOfficialImageKey;
static NSHashTable<UIView *> *sg_tilts;
// The cover of each tilt view once found. A frame Spotify sets on a scaled view becomes its scaled
// size, leaving bounds that no longer match the tilt view's, so the cover is not looked for by size again.
static NSMapTable<UIView *, UIView *> *sg_covers;

static void enforceCustomCoverInTilt(UIView *tilt);

static CGFloat currentScale(void) {
    SPTPlayerState *state = SGPlayerState();
    if (!state.isPaused) return 1;
    return SGRReduceMotion() ? 1 : (SGRMusicStyle() ? 0.73 : kPausedScale);
}

// The child of the tilt view the size of the cover.
static UIView *coverIn(UIView *tilt) {
    if (!tilt) return nil;
    UIView *cover = [sg_covers objectForKey:tilt];
    if (cover.superview == tilt) return cover;
    for (UIView *sub in tilt.subviews) {
        if (![sub isKindOfClass:SGRShadowPlate.class] && CGSizeEqualToSize(sub.bounds.size, tilt.bounds.size)) {
            [sg_covers setObject:sub forKey:tilt];
            return sub;
        }
    }
    return nil;
}

static void updateCaption(UIView *host);
static char kCellHideMaskKey;

static BOOL isCoverCellView(UIView *v) {
    if (!v) return NO;
    static Class cellCls, legacyCellCls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cellCls = NSClassFromString(@"_TtC28NowPlaying_ContentLayersImpl16CoverArtCellImpl");
        legacyCellCls = NSClassFromString(@"_TtC28NowPlaying_ContentLayersImpl22LegacyCoverArtCellImpl");
    });
    return (cellCls && [v isKindOfClass:cellCls]) || (legacyCellCls && [v isKindOfClass:legacyCellCls]);
}

static void zeroLyricsConstraintsOn(id obj) {
    if (!obj) return;
    if (!(SGRMusicStyle() || !SGFlag(SGRKeyInlineLyrics, NO))) return;
    Class cls = object_getClass(obj);
    static const char *const kConstraintIvars[] = {
        "lyricsHeightConstraint",
        "lyricsElementHeightConstraint",
    };
    for (size_t i = 0; i < sizeof(kConstraintIvars) / sizeof(kConstraintIvars[0]); i++) {
        Ivar iv = class_getInstanceVariable(cls, kConstraintIvars[i]);
        if (!iv) continue;
        id val = object_getIvar(obj, iv);
        if ([val isKindOfClass:NSLayoutConstraint.class]) {
            NSLayoutConstraint *c = (NSLayoutConstraint *)val;
            if (c.constant != 0) c.constant = 0;
        }
    }
}

// Hide every sibling of the artwork chain inside CoverArtCellImpl / LegacyCoverArtCellImpl
// (Spotify 9.1.90 mounts inline lyrics directly inside both cell classes), and zero the cell's
// lyrics height constraints so Auto Layout never pushes the cover upward.
static void suppressCellLyrics(UIView *cell, UIView *tilt) {
    if (!cell || !tilt || ![tilt isDescendantOfView:cell]) return;
    zeroLyricsConstraintsOn(cell);
    BOOL suppress = SGRMusicStyle() || !SGFlag(SGRKeyInlineLyrics, NO);
    for (UIView *cur = tilt; cur && cur != cell; cur = cur.superview) {
        UIView *parent = cur.superview;
        if (!parent) break;
        for (UIView *sub in parent.subviews) {
            if (sub == cur || [sub isKindOfClass:SGRShadowPlate.class]) continue;
            if ([NSStringFromClass(sub.class) containsString:@"Lyrics"]) {
                updateCaption(sub);
                zeroLyricsConstraintsOn(sub);
            }
            CALayer *mask = objc_getAssociatedObject(sub, &kCellHideMaskKey);
            if (suppress) {
                if (!mask) {
                    mask = [CALayer layer];
                    objc_setAssociatedObject(sub, &kCellHideMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                if (!sub.layer.mask || sub.layer.mask == mask) sub.layer.mask = mask;
                if (!sub.hidden) sub.hidden = YES;
                if (sub.alpha != 0) sub.alpha = 0;
            } else if (mask && sub.layer.mask == mask) {
                sub.layer.mask = nil;
                if (sub.hidden) sub.hidden = NO;
                if (sub.alpha == 0) sub.alpha = 1;
            }
        }
    }
}

static void limitArtworkBand(UIView *tilt) {
    static char clipKey;
    UIView *cell = tilt.superview;
    while (cell && !isCoverCellView(cell)) cell = cell.superview;
    if (!cell) return;
    CALayer *clip = objc_getAssociatedObject(cell, &clipKey);
    if (clip && cell.layer.mask == clip) cell.layer.mask = nil;
    suppressCellLyrics(cell, tilt);
}

static BOOL inCoverCell(UIView *tilt) {
    for (UIView *v = tilt.superview; v; v = v.superview) {
        if (isCoverCellView(v)) return YES;
    }
    return NO;
}

static void scaleCover(UIView *tilt, CGFloat scale) {
    UIView *cover = coverIn(tilt);
    if (!cover) return;
    SGRShadowPlate *plate = SGRShadowPlateIn(tilt, &kPlateKey);
    if (SGRMusicStyle() && tilt.window && tilt.window.bounds.size.height > tilt.window.bounds.size.width) {
        CGSize screen = tilt.window.bounds.size;
        CGFloat top = MAX(tilt.window.safeAreaInsets.top+32,round(screen.height*.109));
        scale *= MIN(1, SGMusicArtSide(screen,top) / MAX(1, tilt.bounds.size.width));
    }
    CGAffineTransform transform = CGAffineTransformMakeScale(scale, scale);
    cover.transform = transform;
    plate.transform = transform;
}

#pragma mark - where the cover is

// A preloaded neighbour can be in the same window and not hidden. Use
// horizontal position only: the whole sheet travels vertically on dismissal.
static UIView *showingTilt(void) {
    UIView *best = nil;
    CGFloat distance = CGFLOAT_MAX;
    for (UIView *tilt in sg_tilts) {
        UIWindow *window = tilt.window;
        if (!window || CGRectIsEmpty(tilt.bounds)) continue;
        BOOL hidden = NO;
        for (UIView *v = tilt; v && !hidden; v = v.superview) hidden = v.hidden;
        if (hidden) continue;
        if (sg_tilts.count == 1) return tilt;
        CGRect frame = [tilt convertRect:tilt.bounds toView:window];
        if (CGRectGetMaxX(frame) <= CGRectGetMinX(window.bounds) ||
            CGRectGetMinX(frame) >= CGRectGetMaxX(window.bounds)) continue;
        CGFloat offset = fabs(CGRectGetMidX(frame) - CGRectGetMidX(window.bounds));
        if (offset < distance) {
            best = tilt;
            distance = offset;
        }
    }
    return best;
}

UIView *SGRPlayerCoverList(void) {
    for (UIView *v = showingTilt(); v; v = v.superview) {
        if ([v isKindOfClass:UICollectionView.class]) return v;
    }
    return nil;
}

CGRect SGRPlayerCoverFrameIn(UIView *host) {
    UIView *tilt = showingTilt();
    UIView *cover = coverIn(tilt);
    // The cover's own transform is the paused shrink, which is what the eye sees it at.
    return cover && host ? [host convertRect:cover.bounds fromView:cover] : CGRectNull;
}

CGFloat SGRPlayerCoverScale(void) {
    return currentScale();
}

CGRect SGRPlayerArtworkAreaIn(UIView *host) {
    UIView *tilt = showingTilt();
    if (!tilt || !host) return CGRectNull;
    // The band is the first view over the cover as wide as the player: the cover sits inset inside it
    // (01.txt:33-36, CoverArtCellImpl > UIView {0, 110, 402, 466.67} > UIView {24, 8, ...} > the tilt view).
    for (UIView *v = tilt.superview; v; v = v.superview) {
        if (v == host) break;
        if (v.bounds.size.width >= host.bounds.size.width - 1) return [host convertRect:v.bounds fromView:v];
    }
    return CGRectNull;
}

// Hide every active cover & shadow plate in the carousel while PlayerMorph owns the flying cover
// so a preloaded/recentered cell can never pop in early and create a double cover or double shadow.
static BOOL sg_holdCover;

static void syncHoldForTilt(UIView *tilt) {
    if (!tilt) return;
    UIView *cover = coverIn(tilt);
    SGRShadowPlate *plate = SGRShadowPlateIn(tilt, &kPlateKey);
    if (sg_holdCover) {
        if (cover && cover.alpha != 0) cover.alpha = 0;
        if (plate && plate.alpha != 0) plate.alpha = 0;
    } else {
        CGFloat restAlpha = SGRReduceMotion() && SGPlayerState().isPaused ? 0.75 : 1;
        if (cover && cover.alpha != restAlpha) cover.alpha = restAlpha;
        if (plate && plate.alpha != 1) plate.alpha = 1;
    }
}

void SGRPlayerSetCoverHidden(BOOL hidden) {
    sg_holdCover = hidden;
    for (UIView *tilt in sg_tilts.allObjects) syncHoldForTilt(tilt);
}

#pragma mark - the paused shrink

static UIViewPropertyAnimator *sg_coverScaleAnimator;

static void scaleEveryCover(BOOL animated) {
    CGFloat scale = currentScale();
    NSArray<UIView *> *tilts = sg_tilts.allObjects;
    void (^apply)(void) = ^{
        for (UIView *tilt in tilts) {
            scaleCover(tilt, scale);
            syncHoldForTilt(tilt);
        }
    };
    if (sg_coverScaleAnimator.isRunning) {
        [sg_coverScaleAnimator stopAnimation:YES];
        sg_coverScaleAnimator = nil;
    }
    if (animated && SGRMusicStyle() && !SGRReduceMotion()) {
        // Interruptible Apple Music hero artwork spring (duration 0.52, bounce 0.20 on resume).
        BOOL growing = (scale >= 0.99);
        sg_coverScaleAnimator = SGSpringAnimator(growing ? 0.52 : 0.44,
                                                 growing ? 0.20 : 0.12,
                                                 CGVectorMake(0, 0),
                                                 apply,
                                                 nil);
        [sg_coverScaleAnimator startAnimation];
    } else if (animated) {
        SGRAnimate(SGRReduceMotion() ? SGRMotionRespond : SGRMotionLayout, apply, nil);
    } else {
        apply();
    }
}

#pragma mark - hold to play faster

// Holding either side of the cover plays at kHoldSpeed until the finger lifts, and the speed set before
// comes back. The middle third is left alone, and a hold that starts to move is a swipe to the next track.
// It is a speed like the menu's, so with Pitch follows speed on (until switched off) it also plays an
// octave higher, the way a record does. The native look's copy is in Native/Player/PlayerGestures.x.
static const double kHoldSpeed = 2;
static char kHoldKey, kBadgeGlassKey;

@interface SGRCoverHold : UILongPressGestureRecognizer
@end

@implementation SGRCoverHold {
    double _before;
    UIView *_badge;
    UILabel *_badgeLabel;
    BOOL _badgeShown;
}

- (void)sgr_held {
    UIView *cover = self.view;
    if (self.state == UIGestureRecognizerStateBegan) {
        CGFloat x = [self locationInView:cover].x, third = cover.bounds.size.width / 3;
        if ((x > third && x < 2 * third) || !SGPlayerSpeedAllowed()) {
            self.enabled = NO;
            self.enabled = YES;   // cancels this hold
            return;
        }
        _before = SGPlayerSpeed();
        SGSetPlayerSpeed(kHoldSpeed);
        SGPlayFeedback(SGFeedbackGrab);
        [self showBadge:YES on:cover];
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, @"Playing at 2 times speed");
    } else if (self.state == UIGestureRecognizerStateEnded || self.state == UIGestureRecognizerStateCancelled
               || self.state == UIGestureRecognizerStateFailed) {
        if (_before > 0) SGSetPlayerSpeed(_before);
        _before = 0;
        [self showBadge:NO on:cover];
    }
}

// "2×" and a forward glyph on the Kit's glass capsule at the top of the cover while it is held. What fades
// is the glass's effect (SGShapeGlass), never an alpha over it; the capsule grows in from 0.9 with the Kit's
// press spring and goes with its exit, quicker than it came: the finger is already off the cover.
- (void)showBadge:(BOOL)shown on:(UIView *)cover {
    if (shown && !_badge) {
        _badgeLabel = [UILabel new];
        UIFont *font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        NSTextAttachment *arrows = [NSTextAttachment textAttachmentWithImage:[[UIImage systemImageNamed:@"forward.fill"
            withConfiguration:[UIImageSymbolConfiguration configurationWithFont:font]] imageWithTintColor:UIColor.whiteColor
            renderingMode:UIImageRenderingModeAlwaysOriginal]];
        NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:@"2×  "
            attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.whiteColor}];
        [text appendAttributedString:[NSAttributedString attributedStringWithAttachment:arrows]];
        _badgeLabel.attributedText = text;
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badge = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 92, 34)];
        _badge.userInteractionEnabled = NO;
        _badgeLabel.frame = _badge.bounds;
        _badgeLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_badge addSubview:_badgeLabel];
    }
    if (!_badge) return;
    _badgeShown = shown;
    UIView *badge = _badge, *label = _badgeLabel;
    // Made again by the Kit if Reduce Transparency changed: then it is a solid fill, which fades by alpha.
    UIView *shape = SGRGlassCapsuleInside(badge, &kBadgeGlassKey, badge.bounds.size, NO);
    void (^state)(BOOL) = ^(BOOL on) {
        SGRShowGlass(shape, on);
        label.alpha = on ? 1 : 0;
    };
    if (shown) {
        if (badge.superview != cover) {
            badge.center = CGPointMake(CGRectGetMidX(cover.bounds), 30);
            state(NO);
            badge.transform = SGRReduceMotion() ? CGAffineTransformIdentity : CGAffineTransformMakeScale(0.9, 0.9);
            [cover addSubview:badge];
        }
        // A fade alone under Reduce Motion, where the Kit's spring would be no animation at all.
        SGRAnimate(SGRReduceMotion() ? SGRMotionFade : SGRMotionPress, ^{
            state(YES);
            badge.transform = CGAffineTransformIdentity;
        }, nil);
    } else {
        SGRAnimate(SGRMotionExit, ^{ state(NO); }, ^(BOOL finished) {
            if (finished && !self->_badgeShown) [badge removeFromSuperview];
        });
    }
}

@end

static void watchHold(UIView *tilt) {
    if (objc_getAssociatedObject(tilt, &kHoldKey)) return;
    SGRCoverHold *hold = [[SGRCoverHold alloc] initWithTarget:nil action:nil];
    [hold addTarget:hold action:@selector(sgr_held)];
    hold.minimumPressDuration = 0.35;
    [tilt addGestureRecognizer:hold];
    objc_setAssociatedObject(tilt, &kHoldKey, hold, OBJC_ASSOCIATION_ASSIGN);
}

%hook _TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView
- (void)didMoveToSuperview {
    %orig;
    UIView *tilt = (UIView *)self;
    if (sg_holdCover && tilt.superview && inCoverCell(tilt)) {
        [sg_tilts addObject:tilt];
        [UIView performWithoutAnimation:^{ syncHoldForTilt(tilt); }];
    }
}

- (void)didMoveToWindow {
    %orig;
    UIView *tilt = (UIView *)self;
    if (sg_holdCover && tilt.window && inCoverCell(tilt)) {
        [sg_tilts addObject:tilt];
        [UIView performWithoutAnimation:^{ syncHoldForTilt(tilt); }];
    }
}

- (void)layoutSubviews {
    UIView *tilt = (UIView *)self;
    BOOL player = inCoverCell(tilt);
    %orig;
    if (tilt.bounds.size.width < kCoverMinWidth || !player) return;
    UIView *cover = coverIn(tilt);
    if (!cover) return;
    [sg_tilts addObject:tilt];
    enforceCustomCoverInTilt(tilt);
    watchHold(tilt);
    limitArtworkBand(tilt);
    SGRPlayerMotionCoverLaidOut();
    // The cover fills the tilt view (01.txt:37); bounds and center, unlike a frame, hold under the scale.
    CGRect bounds = tilt.bounds;
    CGPoint middle = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    if (!CGSizeEqualToSize(cover.bounds.size, bounds.size)) cover.bounds = (CGRect){cover.bounds.origin, bounds.size};
    if (!CGPointEqualToPoint(cover.center, middle)) cover.center = middle;
    // Its image is placed again for the new size (the ImageViewProxy hook below makes it fill the cover).
    for (UIView *image in cover.subviews) {
        if (!CGRectEqualToRect(image.frame, cover.bounds)) image.bounds = image.bounds, image.center = image.center;
    }

    cover.layer.cornerRadius = SGRRadiusArtwork;
    cover.layer.cornerCurve = kCACornerCurveContinuous;
    cover.clipsToBounds = YES;
    SGRShadowPlate *plate = SGRShadowPlateIn(tilt, &kPlateKey);
    plate.bounds = cover.bounds;
    plate.center = cover.center;
    // The same value an animation in flight is heading to, so a layout pass never cuts one short.
    scaleCover(tilt, currentScale());
    if (SGRMusicStyle()) SGRPlayerAlignMusicCoverIn(nil);
    if (sg_holdCover && tilt.window)
        [UIView performWithoutAnimation:^{ syncHoldForTilt(tilt); }];

    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: cover %@ rounded %.0f with a shadow plate, scale %.2f", NSStringFromClass(cover.class), SGRRadiusArtwork, currentScale()); });
}
%end

// A lyric preview may be a drawn layer, a label, or a sibling of the
// artwork. Never mask a container that owns the tilt view.
static NSHashTable<UIView *> *lyricPreviews;
static char captionMaskKey;
static BOOL shouldSuppressCaption(UIView *host) {
    if (!(SGRMusicStyle() || !SGFlag(SGRKeyInlineLyrics, NO))) return NO;
    for (UIView *tilt in sg_tilts) {
        if ([tilt isDescendantOfView:host]) return NO;
    }
    return YES;
}
static void updateCaption(UIView *host) {
    BOOL suppress = shouldSuppressCaption(host);
    CALayer *mask = objc_getAssociatedObject(host,&captionMaskKey);
    if (suppress) {
        if (!host.layer.mask || host.layer.mask == mask) {
            if (!mask) {
                mask = [CALayer layer];
                objc_setAssociatedObject(host,&captionMaskKey,mask,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            host.layer.mask = mask;
        }
        if (!host.hidden) host.hidden = YES;
        if (host.alpha != 0) host.alpha = 0;
    } else if (mask && host.layer.mask == mask) {
        host.layer.mask = nil;
        if (host.hidden) host.hidden = NO;
        if (host.alpha == 0) host.alpha = 1;
    }
}
void SGRRefreshLyricPreviews(void) {
    for (UIView *host in lyricPreviews.allObjects) updateCaption(host);
}
BOOL SGRUseArtistLyricPreview(void) {
    return SGRMusicStyle() && SGFlag(SGRKeyInlineLyrics, NO);
}

static void handleCoverCellLayout(UIView *cell) {
    zeroLyricsConstraintsOn(cell);
    for (UIView *tilt in sg_tilts) {
        if ([tilt isDescendantOfView:cell]) {
            suppressCellLyrics(cell, tilt);
            break;
        }
    }
}

%hook _TtC28NowPlaying_ContentLayersImpl16CoverArtCellImpl
- (void)layoutSubviews {
    %orig;
    handleCoverCellLayout((UIView *)self);
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    handleCoverCellLayout((UIView *)self);
}
%end

%hook _TtC28NowPlaying_ContentLayersImpl22LegacyCoverArtCellImpl
- (void)layoutSubviews {
    %orig;
    handleCoverCellLayout((UIView *)self);
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    handleCoverCellLayout((UIView *)self);
}
%end

%hook _TtC22Lyrics_NPVContainerKit19LyricsContainerView
- (void)didMoveToWindow {
    %orig;
    UIView *host = (UIView *)self;
    if (host.window) {
        [lyricPreviews addObject:host];
        updateCaption(host);
        zeroLyricsConstraintsOn(host);
    }
}
- (void)layoutSubviews {
    %orig;
    updateCaption((UIView *)self);
    zeroLyricsConstraintsOn(self);
}
- (void)setHidden:(BOOL)hidden {
    %orig(shouldSuppressCaption((UIView *)self) ? YES : hidden);
}
- (void)setAlpha:(CGFloat)alpha {
    %orig(shouldSuppressCaption((UIView *)self) ? 0.0 : alpha);
}
%end

%hook _TtC28NowPlaying_ContentLayersImpl25LegacyLyricsContainerView
- (void)didMoveToWindow {
    %orig;
    UIView *host = (UIView *)self;
    if (host.window) {
        [lyricPreviews addObject:host];
        updateCaption(host);
    }
}
- (void)layoutSubviews {
    %orig;
    updateCaption((UIView *)self);
}
- (void)setHidden:(BOOL)hidden {
    %orig(shouldSuppressCaption((UIView *)self) ? YES : hidden);
}
- (void)setAlpha:(CGFloat)alpha {
    %orig(shouldSuppressCaption((UIView *)self) ? 0.0 : alpha);
}
%end

%hook _TtC25Lyrics_NPVElementsKitImpl26LyricsElementContainerView
- (CGSize)intrinsicContentSize {
    if (shouldSuppressCaption((UIView *)self)) return CGSizeZero;
    return %orig;
}
- (void)didMoveToWindow {
    %orig;
    UIView *host = (UIView *)self;
    if (host.window) {
        [lyricPreviews addObject:host];
        updateCaption(host);
    }
}
- (void)layoutSubviews {
    %orig;
    updateCaption((UIView *)self);
}
- (void)setHidden:(BOOL)hidden {
    %orig(shouldSuppressCaption((UIView *)self) ? YES : hidden);
}
- (void)setAlpha:(CGFloat)alpha {
    %orig(shouldSuppressCaption((UIView *)self) ? 0.0 : alpha);
}
%end

%hook _TtC25Lyrics_NPVElementsKitImpl24LyricsElementWrapperView
- (CGSize)intrinsicContentSize {
    if (shouldSuppressCaption((UIView *)self)) return CGSizeZero;
    return %orig;
}
- (void)didMoveToWindow {
    %orig;
    UIView *host = (UIView *)self;
    if (host.window) {
        [lyricPreviews addObject:host];
        updateCaption(host);
    }
}
- (void)layoutSubviews {
    %orig;
    updateCaption((UIView *)self);
}
- (void)setHidden:(BOOL)hidden {
    %orig(shouldSuppressCaption((UIView *)self) ? YES : hidden);
}
- (void)setAlpha:(CGFloat)alpha {
    %orig(shouldSuppressCaption((UIView *)self) ? 0.0 : alpha);
}
%end

%hook _TtC17Canvas_CommonImpl26CanvasNowPlayingLyricsView
- (void)didMoveToWindow {
    %orig;
    UIView *host = (UIView *)self;
    if (host.window) {
        [lyricPreviews addObject:host];
        updateCaption(host);
    }
}
- (void)layoutSubviews {
    %orig;
    updateCaption((UIView *)self);
}
- (void)setHidden:(BOOL)hidden {
    %orig(shouldSuppressCaption((UIView *)self) ? YES : hidden);
}
- (void)setAlpha:(CGFloat)alpha {
    %orig(shouldSuppressCaption((UIView *)self) ? 0.0 : alpha);
}
%end

%hook _TtC17Canvas_CommonImpl33CanvasNowPlayingLyricsElementView
- (void)didMoveToWindow {
    %orig;
    UIView *host = (UIView *)self;
    if (host.window) {
        [lyricPreviews addObject:host];
        updateCaption(host);
    }
}
- (void)layoutSubviews {
    %orig;
    updateCaption((UIView *)self);
}
- (void)setHidden:(BOOL)hidden {
    %orig(shouldSuppressCaption((UIView *)self) ? YES : hidden);
}
- (void)setAlpha:(CGFloat)alpha {
    %orig(shouldSuppressCaption((UIView *)self) ? 0.0 : alpha);
}
%end

// The cover's image (ImageViewProxy > Encore.ImageView) keeps the size Spotify gave it for a cell with the preview,
// 317 in a 345 box on a track with lyrics, at the box's top left: the image sat off center with a blank band right
// and under it (issue #21). In the player's cover it fills the box the cover now is, whatever size it is given.
// Auto Layout places it through its bounds and center, a frame set by hand through its frame.
static UIView *coverOfImage(UIView *image) {
    UIView *box = image.superview;
    return box && coverIn(box.superview) == box ? box : nil;
}

static NSString *sg_cachedCustomCoverPath;
static NSDate *sg_cachedCustomCoverMtime;
static UIImage *sg_cachedCustomCoverImage;

static UIImage *currentCustomCover(void) {
    SPTPlayerTrack *track = SGPlayerState().track;
    NSString *uri = SGURIString(track.URI);
    if (!uri.length) return nil;
    NSDictionary *metadata = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    NSString *albumURI = [metadata[@"album_uri"] isKindOfClass:NSString.class] ? metadata[@"album_uri"] : nil;
    NSDictionary *edit = SGTrackEditFor(uri, albumURI);
    NSString *path = SGTrackArtworkCoverPath(edit);
    if (!path.length) return nil;
    NSDate *mtime = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil].fileModificationDate;
    if (sg_cachedCustomCoverImage && [sg_cachedCustomCoverPath isEqualToString:path] &&
        ((!mtime && !sg_cachedCustomCoverMtime) || [mtime isEqualToDate:sg_cachedCustomCoverMtime])) {
        return sg_cachedCustomCoverImage;
    }
    UIImage *img = [UIImage imageWithContentsOfFile:path];
    sg_cachedCustomCoverPath = [path copy];
    sg_cachedCustomCoverMtime = mtime;
    sg_cachedCustomCoverImage = img;
    return img;
}

static BOOL playerCoverImage(UIView *view) {
    static Class tiltClass;
    if (!tiltClass) tiltClass = NSClassFromString(@"_TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView");
    if (!tiltClass) return NO;
    UIView *root = nil;
    for (UIView *ancestor = view.superview; ancestor; ancestor = ancestor.superview) {
        if ([ancestor isKindOfClass:tiltClass]) {
            root = ancestor;
            break;
        }
    }
    if (!root || !inCoverCell(root)) return NO;
    UIView *active = showingTilt();
    return !active || active == root;
}

static void enforceCustomCoverInTilt(UIView *tilt) {
    UIImage *custom = currentCustomCover();
    if (!custom || !inCoverCell(tilt)) return;
    UIView *active = showingTilt();
    if (active && active != tilt) return;
    SGForEachView(tilt, ^(UIView *view) {
        if ([view isKindOfClass:UIImageView.class]) {
            UIImageView *image = (UIImageView *)view;
            if (image.image != custom) image.image = custom;
        }
    });
}

%hook UIImageView
- (void)setImage:(UIImage *)image {
    UIImageView *view = (UIImageView *)self;
    if (!playerCoverImage(view)) {
        %orig(image);
        return;
    }
    UIImage *custom = currentCustomCover();
    if (!custom) {
        objc_setAssociatedObject(view, &kCustomCoverOfficialImageKey, image, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    %orig(custom ?: image);
}

- (void)layoutSubviews {
    %orig;
    UIImageView *view = (UIImageView *)self;
    if (!playerCoverImage(view)) return;
    UIImage *custom = currentCustomCover();
    if (custom) {
        if (view.image != custom) view.image = custom;
    } else {
        UIImage *official = objc_getAssociatedObject(view, &kCustomCoverOfficialImageKey);
        if (official && view.image != official) view.image = official;
    }
}
%end

%hook _TtC22NowPlaying_ElementsKitP33_1D6A1393FEB35D7207F503DA17E7748E14ImageViewProxy
- (void)setFrame:(CGRect)frame {
    UIView *box = coverOfImage((UIView *)self);
    %orig(box ? box.bounds : frame);
}
- (void)setBounds:(CGRect)bounds {
    UIView *box = coverOfImage((UIView *)self);
    %orig(box ? (CGRect){bounds.origin, box.bounds.size} : bounds);
}
- (void)setCenter:(CGPoint)center {
    UIView *box = coverOfImage((UIView *)self);
    %orig(box ? CGPointMake(CGRectGetMidX(box.bounds), CGRectGetMidY(box.bounds)) : center);
}
// What it holds keeps its own 317 unless it is laid out to this view's size again: the Encore image view here,
// and the image and placeholder in that (below).
- (void)layoutSubviews {
    %orig;
    UIView *proxy = (UIView *)self;
    if (!coverOfImage(proxy)) return;
    for (UIView *image in proxy.subviews) {
        if (!CGRectEqualToRect(image.frame, proxy.bounds)) image.frame = proxy.bounds;
    }
}
%end

%hook _TtCE15Encore_MediaKitO16EncoreFoundation6Encore9ImageView
- (void)layoutSubviews {
    %orig;
    UIView *view = (UIView *)self;
    static Class proxyClass;
    if (!proxyClass) proxyClass = NSClassFromString(@"_TtC22NowPlaying_ElementsKitP33_1D6A1393FEB35D7207F503DA17E7748E14ImageViewProxy");
    if (![view.superview isKindOfClass:proxyClass] || !coverOfImage(view.superview)) return;
    for (UIView *part in view.subviews) {
        if (!CGRectEqualToRect(part.frame, view.bounds)) part.frame = view.bounds;
    }
}
%end


@interface SGRPlayerArtworkWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRPlayerArtworkWatcher {
    NSInteger _paused;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _paused = -1;
    return self;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSInteger paused = state.isPaused ? 1 : 0;
    if (paused == _paused) return;
    _paused = paused;
    scaleEveryCover(YES);
    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"redesign player: state paused=%d loading=%d, %lu covers scaled", state.isPaused, state.isLoading, (unsigned long)sg_tilts.count);
}

@end

static SGRPlayerArtworkWatcher *sg_artworkWatcher;

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    lyricPreviews = [NSHashTable weakObjectsHashTable];
    sg_tilts = [NSHashTable weakObjectsHashTable];
    sg_covers = [NSMapTable weakToWeakObjectsMapTable];
    sg_artworkWatcher = [SGRPlayerArtworkWatcher new];
    SGAddPlayerStateObserver(sg_artworkWatcher);
    SGRequireClasses(@[
        @"_TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView",
        @"_TtC28NowPlaying_ContentLayersImpl16CoverArtCellImpl",
        @"_TtC22Lyrics_NPVContainerKit19LyricsContainerView",
    ]);
}
