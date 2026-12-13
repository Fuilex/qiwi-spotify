#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRRepaint.h"
#import "Redesigned/Kit/SGRTokens.h"
#import "Redesigned/Kit/SGRBridges.h"
#import "Redesigned/Kit/SGRRestyle.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LocalFiles/LocalFiles.h"
#import "Shared/Player/NowPlayingExtras.h"
#import "Shared/Player/PlayerEvents.h"
#import "Shared/Player/PlayerState.h"
#import "NowPlayingBar.h"
#import <objc/message.h>
#import <objc/runtime.h>

UIView *SGRFindByIdentifier(UIView *root, NSString *identifier, const void *cacheKey);

static const CGFloat kCardRadius = 24;
static char kGlassKey, kProgressViewKey, kProgressAlphaKey, kNowPlayingBarTitleKey, kNowPlayingBarArtistKey;
static __weak UIVisualEffectView *sg_cardGlass;
static __weak UIView *sg_cardArtwork;
static __weak UIView *sg_cardContent;
static __weak UIView *sg_progressLine;
static __weak UIView *sg_miniProgressView;
static __weak UIViewController *sg_container;
static BOOL sg_docked;
static CGRect sg_dockRow;   // window coordinates
static __weak UIView *sg_dockHost;
static NSTimer *sg_progressTimer;
static UIViewPropertyAnimator *sg_dockAnimator;
static BOOL sg_dockAnimating;
static NSUInteger sg_dockAnimGeneration;
static CGFloat sg_cardCoverX = 6, sg_cardCoverY = -1, sg_cardCoverSide = 40, sg_cardTextLeft = 56;
static CGFloat sg_cardTitleY = -1, sg_cardTitleH = 17, sg_cardArtistY = -1, sg_cardArtistH = 15;
static UIFont *sg_cardTitleFont, *sg_cardArtistFont;
static NSString *sg_cardDeviceName;
static NSString *sg_cardDeviceIconName;
static UIColor *sg_cardDeviceColor;
static UIImage *sg_cardDeviceIcon;
static CGSize sg_cardDeviceIconSize;
static UIImage *sg_cardAccessoriesImage;
static NSString *sg_cardAccessoriesTrackURI;
static CGRect sg_cardAccessoriesRect;
static UIImage *sg_cardPlayImage, *sg_cardPauseImage;
static CGFloat sg_cardPlayRightOffset = 28, sg_cardPlayCenterY = -1;
static BOOL sg_lastWatchedPaused;
static CFTimeInterval sg_lastPlayStateChangeAt;
static CGFloat sg_cardRefWidth = 366, sg_pillRefWidth = 246;

CGRect SGRNowPlayingCardFrameIn(UIView *host, CGFloat *radius) {
    UIVisualEffectView *glass = sg_cardGlass;
    if (!glass.superview || !glass.window || !host) return CGRectNull;
    if (radius) *radius = MIN(kCardRadius, glass.bounds.size.height / 2);
    return [host convertRect:glass.bounds fromView:glass];
}

CGRect SGRNowPlayingArtworkFrameIn(UIView *host) {
    UIView *artwork = sg_cardArtwork;
    if (!artwork.window || !host) return CGRectNull;
    return [host convertRect:artwork.bounds fromView:artwork];
}

static UIImage *sg_cachedBarContentSnap;

UIImage *SGRNowPlayingBarContentSnapshot(void) {
    UIVisualEffectView *glass = sg_cardGlass;
    UIView *bar = glass.superview;
    if (!bar || !glass || CGRectIsEmpty(glass.bounds)) return sg_cachedBarContentSnap;

    CGRect cardRect = glass.frame;
    if (cardRect.size.width < 40 || cardRect.size.height < 24) return sg_cachedBarContentSnap;

    UIView *artwork = sg_cardArtwork;
    __block UIImage *img = nil;
    [UIView performWithoutAnimation:^{
        BOOL barHidden = bar.hidden;
        CGFloat barAlpha = bar.alpha;
        BOOL glassHidden = glass.hidden;
        BOOL artHidden = artwork.hidden;

        bar.hidden = NO;
        bar.alpha = 1.0;
        glass.hidden = YES;
        if (artwork) artwork.hidden = YES;

        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:cardRect.size format:fmt];
        img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextTranslateCTM(ctx.CGContext, -cardRect.origin.x, -cardRect.origin.y);
            [bar.layer renderInContext:ctx.CGContext];
        }];

        if (artwork) artwork.hidden = artHidden;
        glass.hidden = glassHidden;
        bar.alpha = barAlpha;
        bar.hidden = barHidden;
    }];
    if (img) sg_cachedBarContentSnap = img;
    return img ?: sg_cachedBarContentSnap;
}

static UIView *detectColoredCard(UIView *bar) {
    __block UIView *best = nil;
    __block CGFloat bestArea = 0;
    SGForEachView(bar, ^(UIView *v) {
        if ([v isKindOfClass:UIVisualEffectView.class] || SGKeepsColor(v) || !SGLooksLikeCard(v, v.layer.backgroundColor)) return;
        CGFloat area = v.bounds.size.width * v.bounds.size.height;
        if (area > bestArea) { bestArea = area; best = v; }
    });
    return best;
}

// Fallback when nothing is painted: the box around artwork, text and the small buttons.
static CGRect contentBounds(UIView *bar, UIView *target) {
    __block CGRect box = CGRectNull;
    SGForEachView(bar, ^(UIView *v) {
        if (v.hidden || v.alpha == 0) return;
        CGFloat width = v.bounds.size.width;
        BOOL content = ([v isKindOfClass:UIImageView.class] && width >= 20 && width <= 120)
            || [v isKindOfClass:UILabel.class]
            || ([v isKindOfClass:UIControl.class] && width <= 100);
        if (content) box = CGRectUnion(box, SGFrameIn(v, target));
    });
    return CGRectIsNull(box) ? box : CGRectInset(box, -10, -8);
}

static void roundView(UIView *view, CGFloat radius) {
    view.layer.cornerRadius = radius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
}

static CGFloat progressThickness(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [defaults objectForKey:SGRKeyNowPlayingProgressThickness]
        ? MIN(5, MAX(0, [defaults doubleForKey:SGRKeyNowPlayingProgressThickness])) : 2;
}

@interface SGRMiniProgressView : UIView
- (void)setProgress:(CGFloat)progress thickness:(CGFloat)thickness;
@end

@implementation SGRMiniProgressView {
    UIView *_track;
    UIView *_fill;
    CGFloat _progress;
    CGFloat _thickness;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = NO;
    self.clipsToBounds = YES;
    _track = [UIView new];
    _track.backgroundColor = [UIColor colorWithWhite:1 alpha:0.24];
    _fill = [UIView new];
    _fill.backgroundColor = UIColor.whiteColor;
    [self addSubview:_track];
    [self addSubview:_fill];
    return self;
}

- (void)layoutProgress {
    CGFloat horizontalInset = 8;
    CGFloat width = MAX(0, self.bounds.size.width - horizontalInset * 2);
    if (width <= 0 || self.bounds.size.height <= 0) return;
    CGFloat fillY = self.bounds.size.height - 3 - _thickness / 2;
    _track.frame = CGRectMake(horizontalInset, fillY, width, _thickness);
    _fill.frame = CGRectMake(horizontalInset, fillY, width * _progress, _thickness);
    _track.layer.cornerRadius = _thickness / 2;
    _fill.layer.cornerRadius = _thickness / 2;
}

- (void)setProgress:(CGFloat)progress thickness:(CGFloat)thickness {
    _progress = MIN(1, MAX(0, progress));
    _thickness = MIN(5, MAX(0, thickness));
    self.hidden = _thickness <= 0;
    [self layoutProgress];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutProgress];
}
@end

static BOOL isProgressLine(UIView *view, UIView *card) {
    if (view == card || !view.superview) return NO;
    CGSize size = view.bounds.size;
    if (size.height <= 0 || size.height > 10 || size.width < MAX(200, card.bounds.size.width * 0.7)) return NO;
    CGRect frame = [view convertRect:view.bounds toView:card];
    return CGRectGetMaxY(frame) >= card.bounds.size.height - 14;
}

static NSString *sg_progTrackURI;
static double sg_progReportedPos = -1;
static CFTimeInterval sg_progReportedAt;

static CGFloat livePlaybackProgress(void) {
    id player = SGKaraokePlayer();
    SPTPlayerState *live = [player respondsToSelector:@selector(state)] ? [(id<SPTPlayer>)player state] : nil;
    SPTPlayerState *state = live ?: SGPlayerState();
    if (!state) return 0;
    double duration = state.duration;
    if (duration <= 0) duration = SGPlayerState().duration;
    if (duration <= 0) return 0;

    NSInteger karaokeMs = SGKaraokePositionMs();
    double reported = karaokeMs >= 0 ? (karaokeMs / 1000.0) : (state.isPaused ? state.positionAsOfTimestamp : state.position);
    if (!isfinite(reported) || reported < 0) reported = 0;

    NSString *uri = SGURIString(state.track.URI) ?: @"";
    CFTimeInterval now = CACurrentMediaTime();
    BOOL trackChanged = ![uri isEqualToString:sg_progTrackURI];
    if (trackChanged || fabs(reported - sg_progReportedPos) > 0.02 || state.isPaused) {
        sg_progTrackURI = [uri copy];
        sg_progReportedPos = reported;
        sg_progReportedAt = now;
    } else if (!state.isPaused && sg_progReportedAt > 0) {
        // Fallback smooth clock in case SPTPlayerState.position stays static between stateDidChange callbacks.
        double speed = [state respondsToSelector:@selector(playbackSpeed)] ? state.playbackSpeed : 1.0;
        if (!isfinite(speed) || speed <= 0) speed = 1.0;
        reported = sg_progReportedPos + (now - sg_progReportedAt) * speed;
    }
    return (CGFloat)MIN(1.0, MAX(0.0, reported / duration));
}

static void updateMiniProgressBarOnPill(CGFloat progress, CGFloat thickness);

static void updateMiniProgress(void) {
    UIView *line = sg_progressLine;
    UIView *custom = sg_miniProgressView;
    CGFloat thickness = progressThickness();
    CGFloat progress = livePlaybackProgress();
    updateMiniProgressBarOnPill(progress, thickness);
    if (!custom) return;
    BOOL transitioning = !SGIsInside(custom, sgr_nowPlayingRoot) || SGPlayerTransitionEnds() > 0;
    if (line) {
        NSNumber *originalAlpha = objc_getAssociatedObject(line, &kProgressAlphaKey);
        BOOL hideOriginal = !transitioning && SGIsInside(line, sgr_nowPlayingRoot);
        if (originalAlpha) line.alpha = hideOriginal ? 0 : originalAlpha.doubleValue;
    }
    custom.hidden = transitioning || thickness <= 0;
    if (transitioning) return;

    [(SGRMiniProgressView *)custom setProgress:progress thickness:thickness];
}

static void ensureMiniProgress(UIView *card) {
    __block UIView *line = nil;
    SGForEachView(card, ^(UIView *view) {
        if (!line && isProgressLine(view, card)) line = view;
    });

    if (sg_progressLine && sg_progressLine != line) {
        NSNumber *oldAlpha = objc_getAssociatedObject(sg_progressLine, &kProgressAlphaKey);
        if (oldAlpha) sg_progressLine.alpha = oldAlpha.doubleValue;
    }
    sg_progressLine = line;
    if (line && !objc_getAssociatedObject(line, &kProgressAlphaKey)) {
        objc_setAssociatedObject(line, &kProgressAlphaKey, @(line.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    SGRMiniProgressView *progress = objc_getAssociatedObject(card, &kProgressViewKey);
    if (!progress) {
        progress = [[SGRMiniProgressView alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(card, &kProgressViewKey, progress, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (progress.superview != card) [card addSubview:progress];
    [card bringSubviewToFront:progress];
    progress.frame = card.bounds;
    progress.layer.cornerRadius = MIN(kCardRadius, card.bounds.size.height / 2);
    sg_miniProgressView = progress;
    updateMiniProgress();
    if (!sg_progressTimer) {
        sg_progressTimer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *timer) {
            updateMiniProgress();
        }];
        [NSRunLoop.mainRunLoop addTimer:sg_progressTimer forMode:NSRunLoopCommonModes];
    }
}

static UIImage *customCardCover(void) {
    SPTPlayerTrack *track = SGPlayerState().track;
    NSString *uri = SGURIString(track.URI);
    if (!uri.length) return nil;
    NSDictionary *metadata = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    NSString *albumURI = [metadata[@"album_uri"] isKindOfClass:NSString.class] ? metadata[@"album_uri"] : nil;
    NSString *path = SGTrackArtworkCoverPath(SGTrackEditFor(uri, albumURI));
    return path.length ? [UIImage imageWithContentsOfFile:path] : nil;
}

static void restyleCardContent(UIView *card) {
    if (!card || !SGIsInside(card, sgr_nowPlayingRoot)) return;
    sg_cardContent = card;
    UIImage *customCover = customCardCover();
    SPTPlayerTrack *track = SGPlayerState().track;
    if (track) {
        NSDictionary *metadata = [track.metadata isKindOfClass:NSDictionary.class] ? track.metadata : nil;
        NSString *albumURI = [metadata[@"album_uri"] isKindOfClass:NSString.class] ? metadata[@"album_uri"] : nil;
        NSDictionary *edit = SGTrackEditFor(SGURIString(track.URI), albumURI);
        NSString *customTitle = [edit[@"title"] isKindOfClass:NSString.class] && ((NSString *)edit[@"title"]).length ? edit[@"title"] : nil;
        NSString *customArtist = [edit[@"artist"] isKindOfClass:NSString.class] && ((NSString *)edit[@"artist"]).length ? edit[@"artist"] : nil;
        // Only override Spotify's own labels when the user actually saved a custom title/artist edit.
        // Blindly writing to marquee sub-labels on stock tracks can overwrite the title with the artist.
        if (customTitle.length || customArtist.length) {
            UILabel *title = (UILabel *)SGRFindByIdentifier(card, @"now-playing-title-label", &kNowPlayingBarTitleKey);
            UILabel *artist = (UILabel *)SGRFindByIdentifier(card, @"now-playing-subtitle-label", &kNowPlayingBarArtistKey);
            if ([title isKindOfClass:UILabel.class] && customTitle.length && ![title.text isEqualToString:customTitle]) title.text = customTitle;
            if ([artist isKindOfClass:UILabel.class] && customArtist.length && ![artist.text isEqualToString:customArtist]) artist.text = customArtist;
            if (!title || !artist) {
                NSMutableArray<UILabel *> *labels = [NSMutableArray array];
                SGForEachView(card, ^(UIView *v) {
                    if ([v isKindOfClass:UILabel.class] && v.window && !v.hidden && v.alpha > 0.01 && ((UILabel *)v).text.length)
                        [labels addObject:(UILabel *)v];
                });
                [labels sortUsingComparator:^NSComparisonResult(UILabel *a, UILabel *b) {
                    CGRect af = [a convertRect:a.bounds toView:card];
                    CGRect bf = [b convertRect:b.bounds toView:card];
                    return af.origin.y < bf.origin.y ? NSOrderedAscending : (af.origin.y > bf.origin.y ? NSOrderedDescending : NSOrderedSame);
                }];
                if (labels.count > 0) {
                    CGFloat topY = [labels.firstObject convertRect:labels.firstObject.bounds toView:card].origin.y;
                    if (![title isKindOfClass:UILabel.class] && customTitle.length) {
                        for (UILabel *l in labels) {
                            if (fabs([l convertRect:l.bounds toView:card].origin.y - topY) <= 6) l.text = customTitle;
                        }
                    }
                    if (![artist isKindOfClass:UILabel.class] && customArtist.length) {
                        for (UILabel *l in labels) {
                            if ([l convertRect:l.bounds toView:card].origin.y > topY + 6) l.text = customArtist;
                        }
                    }
                }
            }
        }
    }
    if (customCover) {
        SGForEachView(card, ^(UIView *v) {
            if ([v isKindOfClass:UIImageView.class]) {
                UIImageView *image = (UIImageView *)v;
                if (CGRectGetWidth(image.bounds) >= 36 && CGRectGetWidth(image.bounds) <= 500) {
                    image.image = customCover;
                    image.contentMode = UIViewContentModeScaleAspectFill;
                    image.clipsToBounds = YES;
                }
            }
        });
    }
    SGForEachView(card, ^(UIView *v) {
        CGSize size = v.bounds.size;
        BOOL square = size.width >= 36 && size.width <= 48 && fabs(size.width - size.height) < 1;
        if (!square || v.layer.cornerRadius <= 0) return;
        CGFloat radius = SGFlag(SGRKeyNowPlayingRoundedArtwork, NO) ? MIN(9, size.width * 0.22) : size.width / 2;
        UIView *outer = v;
        for (UIView *u = v; u && u != card && CGSizeEqualToSize(u.bounds.size, size); u = u.superview) {
            roundView(u, radius);
            u.clipsToBounds = YES;
            outer = u;
        }
        // Only record the leading-side artwork view (never let right-side circular buttons like Liked ✓ overwrite it).
        CGRect inCard = [card convertRect:outer.bounds fromView:outer];
        if (inCard.origin.x >= -2 && inCard.origin.x < 40 && ![outer isKindOfClass:UIControl.class]) {
            sg_cardArtwork = outer;
        }
    });
    ensureMiniProgress(card);
}


#pragma mark - docked beside the tab bar's buttons

// Minimized, the card does not shrink into the row: scaled to fit it, its text and cover came out too small to read
// (about 0.7 of their size). The row gets a pill of the mod's own, as high as the round buttons beside it, with only
// what is needed at that size: the cover, the title on one line and play/pause. It reads the track off the player and
// the cover off the card, and every tap on it is passed on to Spotify's own card or to the player.

static const CGFloat kPillHeight = 48, kPillInset = 4, kPillGap = 10, kToggleWidth = 44;

@interface SGRMiniPlayer : UIVisualEffectView
@property (nonatomic, readonly) UIImageView *cover;
@property (nonatomic, readonly) UILabel *title;
@property (nonatomic, readonly) UILabel *artist;
@property (nonatomic, readonly) UIView *titleClip;
@property (nonatomic, readonly) UIImageView *accessories;
@property (nonatomic, readonly) SGRMiniProgressView *progressBar;
@property (nonatomic, readonly) UIButton *toggle;
@property (nonatomic, readonly) UIButton *open;
@property (nonatomic) BOOL paused;
- (void)showTitle:(NSString *)title artist:(NSString *)artist cover:(UIImage *)cover paused:(BOOL)paused;
// Starts a long title scrolling again (an animation does not outlive the app in the background or the pill being off screen).
- (void)resumeMarquee;
@end

static void openPlayer(void);
static void togglePlayback(void);

@implementation SGRMiniPlayer {
    NSString *_marqueeKey;
    NSString *_renderKey;
}

- (instancetype)init {
    UIVisualEffect *effect = SGGlassEffect();
    if ([effect respondsToSelector:@selector(setInteractive:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, @selector(setInteractive:), YES);
    if (!(self = [super initWithEffect:effect])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    // Match sg_cardGlass's exact kCardRadius (24pt, capsule=NO): at 48pt docked height 24pt is a full pill,
    // and at 56pt expanded height it matches Spotify's card corners 1:1 with zero shape jump at handoff!
    SGShapeGlass(self, kCardRadius, NO);
    self.contentView.clipsToBounds = YES;

    // Behind everything: a touch anywhere on the pill but the button opens the player, and VoiceOver finds one element.
    _open = [UIButton buttonWithType:UIButtonTypeCustom];
    [_open addTarget:self action:@selector(opened) forControlEvents:UIControlEventTouchUpInside];
    _open.accessibilityTraits = UIAccessibilityTraitButton;
    [self.contentView addSubview:_open];

    _cover = [UIImageView new];
    _cover.contentMode = UIViewContentModeScaleAspectFill;
    _cover.clipsToBounds = YES;
    _cover.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    _cover.userInteractionEnabled = NO;
    [self.contentView addSubview:_cover];

    // The title sits in a clip: a title that fits stays put, a longer one slides to its end and back so it can be read whole.
    _titleClip = [UIView new];
    _titleClip.clipsToBounds = YES;
    _titleClip.userInteractionEnabled = NO;
    [self.contentView addSubview:_titleClip];
    _title = [UILabel new];
    _title.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    _title.textColor = SGRPrimary();
    _title.lineBreakMode = NSLineBreakByTruncatingTail;
    _title.numberOfLines = 1;
    _title.userInteractionEnabled = NO;
    [_titleClip addSubview:_title];

    _artist = [UILabel new];
    _artist.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _artist.textColor = [UIColor colorWithWhite:1 alpha:0.68];
    _artist.lineBreakMode = NSLineBreakByTruncatingTail;
    _artist.numberOfLines = 1;
    _artist.userInteractionEnabled = NO;
    [self.contentView addSubview:_artist];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(resumeMarquee) name:UIApplicationDidBecomeActiveNotification object:nil];

    _accessories = [UIImageView new];
    _accessories.contentMode = UIViewContentModeScaleAspectFit;
    _accessories.userInteractionEnabled = NO;
    _accessories.alpha = 0;
    [self.contentView addSubview:_accessories];

    _progressBar = [[SGRMiniProgressView alloc] initWithFrame:CGRectZero];
    _progressBar.alpha = 0;
    [self.contentView addSubview:_progressBar];

    _toggle = [UIButton buttonWithType:UIButtonTypeCustom];
    _toggle.tintColor = SGRPrimary();
    [_toggle addTarget:self action:@selector(toggled) forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:_toggle];
    [self setPaused:YES];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    // Smoothly interpolate cover & text X between compact docked spacing and Spotify's exact measured card layout
    // so at the top of the glide the cover, title, and artist align 1:1 with Spotify's card (zero text jump!).
    CGFloat span = MAX(1, sg_cardRefWidth - sg_pillRefWidth);
    CGFloat expandT = MIN(1, MAX(0, (bounds.size.width - sg_pillRefWidth) / span));
    BOOL rounded = SGFlag(SGRKeyNowPlayingRoundedArtwork, NO);
    CGFloat dockedSide = MIN(40, MAX(28, bounds.size.height - 2 * kPillInset));
    CGFloat side = dockedSide + (sg_cardCoverSide - dockedSide) * expandT;
    CGFloat dockedCoverY = (bounds.size.height - side) / 2;
    CGFloat targetCoverY = sg_cardCoverY >= 0 ? sg_cardCoverY : dockedCoverY;
    CGFloat coverY = dockedCoverY + (targetCoverY - dockedCoverY) * expandT;
    _open.frame = bounds;
    _progressBar.frame = bounds;
    _progressBar.layer.cornerRadius = MIN(kCardRadius, bounds.size.height / 2);
    CGFloat dockedCoverX = kPillInset + (rounded ? 2 : 0);
    CGFloat coverX = dockedCoverX + (sg_cardCoverX - dockedCoverX) * expandT;
    _cover.frame = CGRectMake(coverX, coverY, side, side);
    _cover.layer.cornerRadius = rounded ? MIN(9, side * 0.22) : side / 2;
    _cover.layer.cornerCurve = kCACornerCurveContinuous;
    CGFloat toggleWidth = MIN(kToggleWidth, bounds.size.width / 3);
    CGFloat dockedToggleCenterX = bounds.size.width - 6 - toggleWidth / 2;
    CGFloat expandedToggleCenterX = bounds.size.width - sg_cardPlayRightOffset;
    CGFloat toggleCenterX = dockedToggleCenterX + (expandedToggleCenterX - dockedToggleCenterX) * expandT;
    CGFloat dockedToggleCenterY = bounds.size.height / 2;
    CGFloat targetToggleCenterY = sg_cardPlayCenterY >= 0 ? sg_cardPlayCenterY : dockedToggleCenterY;
    CGFloat toggleCenterY = dockedToggleCenterY + (targetToggleCenterY - dockedToggleCenterY) * expandT;
    _toggle.bounds = CGRectMake(0, 0, toggleWidth, bounds.size.height);
    _toggle.center = CGPointMake(toggleCenterX, toggleCenterY);
    CGFloat toggleScale = 0.86 + 0.14 * expandT;
    _toggle.transform = CGAffineTransformMakeScale(toggleScale, toggleScale);
    CGFloat dockedLeft = CGRectGetMaxX(_cover.frame) + kPillGap;
    CGFloat left = dockedLeft + (sg_cardTextLeft - dockedLeft) * expandT;
    CGFloat toggleMinX = toggleCenterX - toggleWidth / 2;
    CGFloat accReserve = 0;
    if (sg_cardAccessoriesImage && sg_cardAccessoriesRect.size.width > 14 && sg_cardRefWidth > 100) {
        if (_accessories.image != sg_cardAccessoriesImage) _accessories.image = sg_cardAccessoriesImage;
        CGFloat rightGap = sg_cardRefWidth - CGRectGetMaxX(sg_cardAccessoriesRect);
        CGFloat accX = bounds.size.width - rightGap - sg_cardAccessoriesRect.size.width;
        CGFloat accCenterY = bounds.size.height / 2 + (CGRectGetMidY(sg_cardAccessoriesRect) - bounds.size.height / 2) * expandT;
        _accessories.bounds = (CGRect){CGPointZero, sg_cardAccessoriesRect.size};
        _accessories.center = CGPointMake(accX + sg_cardAccessoriesRect.size.width / 2, accCenterY);
        accReserve = MAX(0, toggleMinX - accX) * expandT;
    } else {
        _accessories.image = nil;
    }
    CGFloat textWidth = MAX(0, toggleMinX - accReserve - kPillGap - left);
    if (sg_cardTitleFont && ![_title.font isEqual:sg_cardTitleFont]) _title.font = sg_cardTitleFont;
    if (sg_cardArtistFont && ![_artist.font isEqual:sg_cardArtistFont]) _artist.font = sg_cardArtistFont;
    if (_artist.text.length) {
        CGFloat dockedTitleH = 17, dockedArtistH = 15, dockedTotal = dockedTitleH + dockedArtistH;
        CGFloat dockedTopY = (bounds.size.height - dockedTotal) / 2;
        CGFloat targetTitleY = sg_cardTitleY >= 0 ? sg_cardTitleY : dockedTopY;
        CGFloat targetTitleH = sg_cardTitleY >= 0 ? sg_cardTitleH : dockedTitleH;
        CGFloat targetArtistY = sg_cardArtistY >= 0 ? sg_cardArtistY : (dockedTopY + dockedTitleH);
        CGFloat targetArtistH = sg_cardArtistY >= 0 ? sg_cardArtistH : dockedArtistH;
        CGFloat titleY = dockedTopY + (targetTitleY - dockedTopY) * expandT;
        CGFloat titleH = dockedTitleH + (targetTitleH - dockedTitleH) * expandT;
        CGFloat artistY = (dockedTopY + dockedTitleH) + (targetArtistY - (dockedTopY + dockedTitleH)) * expandT;
        CGFloat artistH = dockedArtistH + (targetArtistH - dockedArtistH) * expandT;
        _titleClip.frame = CGRectMake(left, titleY, textWidth, titleH);
        _artist.frame = CGRectMake(left, artistY, textWidth, artistH);
        _artist.hidden = NO;
    } else {
        _titleClip.frame = CGRectMake(left, 0, textWidth, bounds.size.height);
        _artist.frame = CGRectZero;
        _artist.hidden = YES;
    }
    [self layoutTitle];
}

static const CGFloat kMarqueeSpeed = 32, kMarqueePause = 1.4, kMarqueeFade = 18;

- (void)layoutTitle {
    CGFloat clip = _titleClip.bounds.size.width, height = _titleClip.bounds.size.height;
    CGFloat text = ceil([_title.text ?: @"" sizeWithAttributes:@{NSFontAttributeName: _title.font}].width);
    BOOL overflows = text > clip + 0.5 && clip > 0;
    BOOL moves = overflows && !UIAccessibilityIsReduceMotionEnabled();
    // Under Reduce Motion a long title is cut with an ellipsis instead, as before.
    CGRect frame = CGRectMake(0, 0, moves ? text : clip, height);
    NSString *key = [NSString stringWithFormat:@"%@|%.1f|%d", _title.text, clip, moves];
    if (!CGRectEqualToRect(_title.frame, frame)) _title.frame = frame;
    BOOL running = [_title.layer animationForKey:@"marquee"] != nil;
    if ([key isEqualToString:_marqueeKey] && running == moves) return;
    _marqueeKey = key;
    [_title.layer removeAnimationForKey:@"marquee"];
    // The right edge fades out while a title runs on past it.
    if (moves) {
        CAGradientLayer *mask = [CAGradientLayer layer];
        mask.frame = _titleClip.bounds;
        mask.startPoint = CGPointMake(0, 0.5);
        mask.endPoint = CGPointMake(1, 0.5);
        mask.colors = @[(id)UIColor.blackColor.CGColor, (id)UIColor.blackColor.CGColor, (id)UIColor.clearColor.CGColor];
        mask.locations = @[@0, @(MAX(0.5, 1 - kMarqueeFade / clip)), @1];
        _titleClip.layer.mask = mask;
    } else {
        _titleClip.layer.mask = nil;
    }
    if (!moves) return;
    CGFloat travel = text - clip + kMarqueeFade / 2;
    CGFloat run = travel / kMarqueeSpeed, total = 2 * kMarqueePause + 2 * run;
    CAKeyframeAnimation *slide = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    slide.values = @[@0, @0, @(-travel), @(-travel), @0];
    slide.keyTimes = @[@0, @(kMarqueePause / total), @((kMarqueePause + run) / total), @((2 * kMarqueePause + run) / total), @1];
    slide.timingFunctions = @[
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear],
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear],
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
    ];
    slide.duration = total;
    slide.repeatCount = HUGE_VALF;
    slide.removedOnCompletion = NO;
    [_title.layer addAnimation:slide forKey:@"marquee"];
}

- (void)resumeMarquee {
    _marqueeKey = nil;
    [self setNeedsLayout];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

static UIImage *bluetoothGlyphImage(UIColor *color) {
    // Slender 4.5x9.6pt geometric Bluetooth rune matching Spotify's exact Connect subtitle icon proportions.
    CGSize size = CGSizeMake(6, 10.5);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        UIBezierPath *p = [UIBezierPath bezierPath];
        p.lineWidth = 1.0;
        p.lineCapStyle = kCGLineCapRound;
        p.lineJoinStyle = kCGLineJoinRound;
        [p moveToPoint:CGPointMake(1.0, 3.0)];
        [p addLineToPoint:CGPointMake(5.0, 7.5)];
        [p addLineToPoint:CGPointMake(3.0, 9.7)];
        [p addLineToPoint:CGPointMake(3.0, 0.8)];
        [p addLineToPoint:CGPointMake(5.0, 3.0)];
        [p addLineToPoint:CGPointMake(1.0, 7.5)];
        [(color ?: SGRAccent()) setStroke];
        [p stroke];
    }];
}

- (void)applyToggleGlyph {
    UIImage *glyph = _paused ? sg_cardPlayImage : sg_cardPauseImage;
    if (!glyph) {
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
        glyph = [UIImage systemImageNamed:_paused ? @"play.fill" : @"pause.fill" withConfiguration:config];
    }
    if (_toggle.currentImage != glyph) [_toggle setImage:glyph forState:UIControlStateNormal];
    _toggle.accessibilityLabel = _paused ? @"Play" : @"Pause";
}

- (void)setPaused:(BOOL)paused {
    _paused = paused;
    [self applyToggleGlyph];
}

- (void)showTitle:(NSString *)title artist:(NSString *)artist cover:(UIImage *)cover paused:(BOOL)paused {
    NSString *titleText = title ?: @"";
    NSString *artistText = artist ?: @"";
    NSString *deviceText = sg_cardDeviceName ?: @"";
    BOOL hasRealIcon = sg_cardDeviceIcon != nil && sg_cardDeviceIconSize.width > 4;
    NSString *renderKey = [NSString stringWithFormat:@"%@|%@|%@|%d", titleText, artistText, deviceText, hasRealIcon];
    if (![renderKey isEqualToString:_renderKey]) {
        _renderKey = renderKey;
        UIFont *titleFont = sg_cardTitleFont ?: _title.font;
        UIFont *subFont = sg_cardArtistFont ?: _artist.font;
        UIColor *muted = [UIColor colorWithWhite:1 alpha:0.68];
        if (deviceText.length) {
            // Bluetooth / Spotify Connect active: mirror Spotify's exact 2-line card layout so
            // Line 1 ("Title • Artist") and Line 2 ("ᛒ DeviceName") morph 1:1 with zero jump.
            NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:titleText
                attributes:@{NSFontAttributeName: titleFont, NSForegroundColorAttributeName: UIColor.whiteColor}];
            if (artistText.length) {
                [attr appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@" • %@", artistText]
                    attributes:@{NSFontAttributeName: titleFont, NSForegroundColorAttributeName: muted}]];
            }
            _title.attributedText = attr;

            UIColor *devColor = sg_cardDeviceColor ?: SGRAccent();
            NSTextAttachment *bt = [NSTextAttachment new];
            if (hasRealIcon) {
                // Exact 1:1 snapshot of Spotify's device icon + leading/trailing padding (zero size shift!).
                bt.image = sg_cardDeviceIcon;
                CGFloat dy = round((subFont.capHeight - sg_cardDeviceIconSize.height) / 2.0) - 0.5;
                bt.bounds = CGRectMake(0, dy, sg_cardDeviceIconSize.width, sg_cardDeviceIconSize.height);
            } else {
                bt.image = bluetoothGlyphImage(devColor);
                bt.bounds = CGRectMake(0, -1.6, 6, 10.5);
            }
            NSMutableAttributedString *devAttr = [[NSMutableAttributedString alloc] initWithAttributedString:[NSAttributedString attributedStringWithAttachment:bt]];
            NSString *prefix = hasRealIcon ? @"" : @"  ";
            [devAttr appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@%@", prefix, deviceText]
                attributes:@{NSFontAttributeName: subFont, NSForegroundColorAttributeName: devColor}]];
            _artist.attributedText = devAttr;
        } else {
            _title.attributedText = nil;
            _title.text = titleText;
            _title.textColor = UIColor.whiteColor;
            _artist.attributedText = nil;
            _artist.text = artistText;
            _artist.textColor = muted;
        }
        [self setNeedsLayout];
    }
    _open.accessibilityLabel = artistText.length ? [NSString stringWithFormat:@"%@, %@", titleText, artistText] : titleText;
    if (_cover.image != cover) _cover.image = cover;
    if (_paused != paused) {
        // The glyph swaps in place, so the button does not jump while the track goes on.
        [UIView transitionWithView:_toggle duration:SGRReduceMotion() ? 0 : 0.15 options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:^{ [self setPaused:paused]; } completion:nil];
    } else {
        // Upgrade fallback SF Symbol to Spotify's exact captured Play/Pause pixels as soon as captured.
        [self applyToggleGlyph];
    }
}

- (void)opened { openPlayer(); }
- (void)toggled { togglePlayback(); }
@end

static SGRMiniPlayer *sg_mini;
static void refreshMini(void);

static void updateMiniProgressBarOnPill(CGFloat progress, CGFloat thickness) {
    if (sg_mini && sg_mini.progressBar) {
        [sg_mini.progressBar setProgress:progress thickness:thickness];
    }
}

static SGRMiniPlayer *miniPlayer(void) {
    if (!sg_mini) {
        sg_mini = [SGRMiniPlayer new];
        sg_mini.alpha = 0;
        sg_mini.hidden = YES;
        sg_mini.userInteractionEnabled = NO;
    }
    return sg_mini;
}

// The cover the card shows, which Spotify loads a moment after a new track: read off the card on each of its layout passes.
static UIImage *cardCover(void) {
    __block UIImage *image = nil;
    SGForEachView(sg_cardArtwork, ^(UIView *v) {
        if (!image && [v isKindOfClass:UIImageView.class]) image = ((UIImageView *)v).image;
    });
    return image;
}

static UIImage *currentCover(void) {
    SPTPlayerState *state = SGPlayerState();
    UIImage *custom = customCardCover();
    if (custom) return custom;
    NSString *artworkTrack = nil;
    UIImage *artwork = SGRNowPlayingArtwork(&artworkTrack, NULL);
    if (artwork && [artworkTrack isEqualToString:SGURIString(state.track.URI)]) return artwork;
    return cardCover();
}

static BOOL hasTrack(void) {
    return SGPlayerState().track.trackTitle.length > 0;
}

void SGRNowPlayingBarRefresh(void) {
    if (sg_cardContent && SGIsInside(sg_cardContent, sgr_nowPlayingRoot)) restyleCardContent(sg_cardContent);
    updateMiniProgress();
    [sg_mini setNeedsLayout];
    [sg_mini layoutIfNeeded];
    refreshMini();
}

BOOL SGRNowPlayingAvailable(void) {
    return hasTrack();
}

static void syncCardMetrics(UIVisualEffectView *glass, UIView *cardRoot, BOOL captureAccessories);

static void refreshMini(void) {
    SGRMiniPlayer *mini = sg_mini;
    if (!mini) return;
    if (sg_cardGlass) syncCardMetrics(sg_cardGlass, sgr_nowPlayingCard ?: sgr_nowPlayingRoot, NO);
    SPTPlayerState *state = SGPlayerState();
    SPTPlayerTrack *track = state.track;
    NSString *title = track.trackTitle;
    NSString *artist = track.artistName;
    if (track) {
        NSDictionary *metadata = [track.metadata isKindOfClass:NSDictionary.class] ? track.metadata : nil;
        if (metadata) {
            // Collect ALL credited artists (artist_name, artist_name:1, artist_name:2, ...) so multi-artist
            // tracks match Spotify's card 1:1 and the 2nd artist never pops in abruptly on expand!
            NSMutableArray<NSString *> *artists = [NSMutableArray array];
            NSString *first = [metadata[@"artist_name"] isKindOfClass:NSString.class] ? metadata[@"artist_name"] : nil;
            if (first.length) [artists addObject:first];
            for (NSUInteger i = 1; i < 16; i++) {
                id next = metadata[[NSString stringWithFormat:@"artist_name:%lu", (unsigned long)i]];
                if (![next isKindOfClass:NSString.class] || !((NSString *)next).length) break;
                if (![artists containsObject:next]) [artists addObject:next];
            }
            if (artists.count) artist = [artists componentsJoinedByString:@", "];
        }
        NSString *albumURI = [metadata[@"album_uri"] isKindOfClass:NSString.class] ? metadata[@"album_uri"] : nil;
        NSDictionary *edit = SGTrackEditFor(SGURIString(track.URI), albumURI);
        if ([edit[@"title"] isKindOfClass:NSString.class] && ((NSString *)edit[@"title"]).length) title = edit[@"title"];
        if ([edit[@"artist"] isKindOfClass:NSString.class] && ((NSString *)edit[@"artist"]).length) artist = edit[@"artist"];
    }
    [mini showTitle:title artist:artist cover:currentCover() paused:state.isPaused];
}

static void togglePlayback(void) {
    id<SPTPlayer> player = SGKaraokePlayer();
    if (!player) return;
    if (SGPlayerState().isPaused) [player resume:nil];
    else [player pause:nil];
}

// A tap on the pill is the card's own: Spotify's tap recognizer sits on the card or on a view around it, and is fired
// from the card outwards so the play button's own recognizer is never reached.
static void openPlayer(void) {
    UIView *stop = sg_container.viewIfLoaded;
    for (UIView *v = sgr_nowPlayingCard ?: sg_cardArtwork; v; v = v.superview) {
        if (SGRFireTapRecognizers(v)) return;
        if (v == stop) break;
    }
    SGLog(@"now playing pill: no tap recognizer found on the card to open the player with");
}

@interface SGRMiniPlayerWatcher : NSObject <SGPlayerStateObserver>
@end

static NSUInteger sg_miniRefreshGeneration, sg_miniTrackGeneration;
static NSString *sg_miniTrackURI;

@implementation SGRMiniPlayerWatcher
- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSUInteger refreshGeneration = ++sg_miniRefreshGeneration;
    NSString *trackURI = SGURIString(state.track.URI);
    BOOL trackChanged = ![trackURI isEqualToString:sg_miniTrackURI];
    BOOL pausedChanged = (state.isPaused != sg_lastWatchedPaused);
    if (pausedChanged) {
        sg_lastWatchedPaused = state.isPaused;
        sg_lastPlayStateChangeAt = CACurrentMediaTime();
        // Re-snapshot Spotify's Play/Pause button after its 150ms crossfade finishes so we never capture a stale state.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (sg_cardGlass && !sg_docked && !sg_dockAnimating) {
                syncCardMetrics(sg_cardGlass, sgr_nowPlayingCard ?: sgr_nowPlayingRoot, YES);
            }
            refreshMini();
        });
    }
    if (trackChanged) {
        sg_miniTrackURI = [trackURI copy];
        sg_miniTrackGeneration++;
        // Clear cached accessory buttons so the new track never flashes the previous track's Liked/Add icon.
        sg_cardAccessoriesImage = nil;
        sg_cardAccessoriesTrackURI = nil;
    }
    NSUInteger generation = sg_miniTrackGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (refreshGeneration != sg_miniRefreshGeneration) return;
        // The queue ended with the bar minimized: the pill has nothing left to show, so the whole bar comes back.
        if (!hasTrack() && SGRTabBarMinimized()) SGRSetTabBarMinimized(NO, YES);
        refreshMini();
    });
    if (!trackChanged) return;
    // A new track's cover and Liked/Connect button state reach the card a little after the state does.
    for (NSNumber *delay in @[@0.3, @1, @2.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != sg_miniTrackGeneration) return;
            if (sg_cardGlass && !sg_docked && !sg_dockAnimating) {
                syncCardMetrics(sg_cardGlass, sgr_nowPlayingCard ?: sgr_nowPlayingRoot, YES);
            }
            refreshMini();
        });
    }
}
@end

static SGRMiniPlayerWatcher *sg_miniWatcher;
static id sg_artworkObserver;

static void stopDockAnimator(UIViewPropertyAnimator *animator) {
    if (!animator) return;
    if (animator.state == UIViewAnimatingStateActive) [animator stopAnimation:NO];
    if (animator.state == UIViewAnimatingStateStopped) [animator finishAnimationAtPosition:UIViewAnimatingPositionCurrent];
}

static void placeMini(UIView *view, CGRect frame) {
    CGRect bounds = (CGRect){CGPointZero, frame.size};
    CGPoint center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    if (!CGRectEqualToRect(view.bounds, bounds)) view.bounds = bounds;
    if (!CGPointEqualToPoint(view.center, center)) view.center = center;
}

static void freezeDockAlpha(UIView *view) {
    if (!view) return;
    CALayer *pres = view.layer.presentationLayer;
    CGFloat liveAlpha = pres ? pres.opacity : view.alpha;
    [view.layer removeAllAnimations];
    view.alpha = liveAlpha;
}

static UIColor *resolvedBrightColor(UILabel *label) {
    if (!label) return nil;
    UIColor *raw = nil;
    if (label.attributedText.length) {
        raw = [label.attributedText attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL];
    }
    if (!raw) raw = label.textColor;
    if (!raw) return nil;
    UITraitCollection *dark = [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleDark];
    UIColor *resolved = [raw resolvedColorWithTraitCollection:dark];
    CGFloat h = 0, s = 0, b = 0, a = 0;
    if ([resolved getHue:&h saturation:&s brightness:&b alpha:&a]) {
        return (b >= 0.25 && a >= 0.3) ? resolved : nil;
    }
    CGFloat w = 0;
    if ([resolved getWhite:&w alpha:&a]) {
        return (w >= 0.25 && a >= 0.3) ? resolved : nil;
    }
    return nil;
}

static void syncCardMetrics(UIVisualEffectView *glass, UIView *cardRoot, BOOL captureAccessories) {
    if (!glass || glass.bounds.size.width < 100) return;
    sg_cardRefWidth = glass.bounds.size.width;
    BOOL gotArtwork = NO;
    if (sg_cardArtwork && sg_cardArtwork.window) {
        CGRect art = [glass convertRect:sg_cardArtwork.bounds fromView:sg_cardArtwork];
        if (art.size.width >= 28 && art.size.width <= 52 && art.origin.x >= 0 && art.origin.x <= 24) {
            sg_cardCoverX = art.origin.x;
            sg_cardCoverY = art.origin.y;
            sg_cardCoverSide = art.size.width;
            gotArtwork = YES;
        }
    }
    if (!gotArtwork && cardRoot) {
        __block CGRect bestArt = CGRectNull;
        SGForEachView(cardRoot, ^(UIView *v) {
            if (!CGRectIsNull(bestArt) || ![v isKindOfClass:UIImageView.class] || !((UIImageView *)v).image) return;
            CGRect r = [glass convertRect:v.bounds fromView:v];
            if (r.size.width >= 32 && r.size.width <= 52 && fabs(r.size.width - r.size.height) < 2
                && r.origin.x >= 0 && r.origin.x <= 24) {
                bestArt = r;
            }
        });
        if (!CGRectIsNull(bestArt)) {
            sg_cardCoverX = bestArt.origin.x;
            sg_cardCoverY = bestArt.origin.y;
            sg_cardCoverSide = bestArt.size.width;
        }
    }
    if (cardRoot) {
        CGFloat textZoneMinX = sg_cardCoverX + sg_cardCoverSide - 2;
        CGFloat textZoneMaxX = glass.bounds.size.width * 0.65;
        NSMutableArray<UILabel *> *labels = [NSMutableArray array];
        SGForEachView(cardRoot, ^(UIView *v) {
            if (![v isKindOfClass:UILabel.class] || !((UILabel *)v).text.length) return;
            // Check every ancestor up to `cardRoot` so labels inside hidden badge containers (e.g. "Live") are ignored.
            for (UIView *p = v; p && p != cardRoot; p = p.superview) {
                if (p.hidden || p.alpha < 0.01) return;
            }
            CGRect r = [glass convertRect:v.bounds fromView:v];
            // A scrolled marquee title can temporarily have r.origin.x < textZoneMinX while its clip superview
            // remains inside the current track cell; check both label & superview intersection with the text zone.
            CGRect sv = v.superview ? [glass convertRect:v.superview.bounds fromView:v.superview] : r;
            if (CGRectGetMaxX(r) > textZoneMinX && r.origin.x < textZoneMaxX
                && CGRectGetMaxX(sv) > textZoneMinX && sv.origin.x < textZoneMaxX
                && r.origin.y >= -2 && CGRectGetMaxY(r) <= glass.bounds.size.height + 2
                && r.size.height >= 10 && r.size.height <= 28) {
                [labels addObject:(UILabel *)v];
            }
        });
        [labels sortUsingComparator:^NSComparisonResult(UILabel *a, UILabel *b) {
            CGFloat ay = [glass convertRect:a.bounds fromView:a].origin.y;
            CGFloat by = [glass convertRect:b.bounds fromView:b].origin.y;
            return ay < by ? NSOrderedAscending : (ay > by ? NSOrderedDescending : NSOrderedSame);
        }];
        if (labels.count > 0) {
            UILabel *titleLabel = labels.firstObject;
            CGRect tr = [glass convertRect:titleLabel.bounds fromView:titleLabel];
            CGRect tsv = titleLabel.superview ? [glass convertRect:titleLabel.superview.bounds fromView:titleLabel.superview] : tr;
            // If the title marquee is currently scrolled left, anchor textLeft to its clip container instead of negative X.
            sg_cardTextLeft = tr.origin.x >= textZoneMinX ? tr.origin.x : MAX(textZoneMinX + 4, tsv.origin.x);
            sg_cardTitleY = tr.origin.y;
            sg_cardTitleH = tr.size.height;
            if (titleLabel.font) sg_cardTitleFont = titleLabel.font;
            UILabel *subLabel = nil;
            CGFloat bestSubW = 0;
            for (UILabel *l in labels) {
                CGRect ar = [glass convertRect:l.bounds fromView:l];
                if (ar.origin.y > tr.origin.y + 6 && ar.size.width > bestSubW) {
                    NSString *t = l.text ?: @"";
                    if ([t.lowercaseString isEqualToString:@"live"]) continue;
                    bestSubW = ar.size.width;
                    sg_cardArtistY = ar.origin.y;
                    sg_cardArtistH = ar.size.height;
                    if (l.font) sg_cardArtistFont = l.font;
                    subLabel = l;
                }
            }
            NSString *titleText = titleLabel.text ?: @"";
            NSString *subText = subLabel.text ?: @"";
            // Spotify ONLY puts a Bluetooth/Connect device name on Line 2 when Line 1 combines
            // "Title • Artist" with a bullet separator. Requiring `topHasSeparator` prevents badges
            // like "Live" / "Lyrics" from ever being mistaken for a Bluetooth device.
            BOOL topHasSeparator = [titleText containsString:@"•"] || [titleText containsString:@"·"];
            BOOL isDeviceRow = topHasSeparator && subLabel && subText.length > 0 && bestSubW > 20;
            if (isDeviceRow) {
                BOOL deviceChanged = ![subText isEqualToString:sg_cardDeviceIconName];
                if (deviceChanged) {
                    sg_cardDeviceIcon = nil;
                    sg_cardDeviceIconSize = CGSizeZero;
                }
                sg_cardDeviceName = [subText copy];
                sg_cardDeviceColor = resolvedBrightColor(subLabel) ?: SGRAccent();
                // Capture Spotify's exact Bluetooth/Connect icon + spacing directly from the slot left of subLabel
                // so collapsed & expanded icon sizes are 100% pixel-identical (zero snap after animation!).
                CGRect subRect = [glass convertRect:subLabel.bounds fromView:subLabel];
                CGFloat slotW = subRect.origin.x - sg_cardTextLeft;
                if ((captureAccessories || !sg_cardDeviceIcon) && slotW >= 8 && slotW <= 26 && subRect.size.height >= 10
                    && cardRoot.window && sg_container.viewIfLoaded.alpha > 0.5 && !sg_dockAnimating) {
                    CGRect iconClip = CGRectMake(sg_cardTextLeft, subRect.origin.y - 1, slotW, subRect.size.height + 2);
                    CGRect cardInGlass = [glass convertRect:cardRoot.bounds fromView:cardRoot];
                    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
                    fmt.opaque = NO;
                    sg_cardDeviceIcon = [[[UIGraphicsImageRenderer alloc] initWithSize:iconClip.size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                        CGContextTranslateCTM(ctx.CGContext, cardInGlass.origin.x - iconClip.origin.x, cardInGlass.origin.y - iconClip.origin.y);
                        [cardRoot.layer renderInContext:ctx.CGContext];
                    }];
                    sg_cardDeviceIconSize = iconClip.size;
                    sg_cardDeviceIconName = [subText copy];
                }
            } else {
                sg_cardDeviceName = nil;
                sg_cardDeviceIconName = nil;
                sg_cardDeviceColor = nil;
                sg_cardDeviceIcon = nil;
                sg_cardDeviceIconSize = CGSizeZero;
            }
        }
        // Snapshot the transparent right-side accessory icons (Connect headphones, Liked/Add button)
        // when the real card is visible so SGRMiniPlayer fades them smoothly out on collapse and in on expand!
        NSString *currentURI = SGURIString(SGPlayerState().track.URI) ?: @"";
        BOOL accStale = !sg_cardAccessoriesImage || ![currentURI isEqualToString:sg_cardAccessoriesTrackURI];
        if ((captureAccessories || accStale) && cardRoot.window && sg_container.viewIfLoaded.alpha > 0.5 && !sg_dockAnimating) {
            __block CGRect accRect = CGRectNull;
            SGForEachView(cardRoot, ^(UIView *v) {
                if (v == cardRoot || [v isKindOfClass:UILabel.class] || v == sg_miniProgressView) return;
                for (UIView *p = v; p && p != cardRoot; p = p.superview) {
                    if (p.hidden || p.alpha < 0.01) return;
                }
                BOOL isAccessory = [v isKindOfClass:UIControl.class] || [v isKindOfClass:UIImageView.class]
                    || [NSStringFromClass(v.class) containsString:@"Icon"]
                    || [NSStringFromClass(v.class) containsString:@"Button"];
                if (!isAccessory) return;
                CGRect r = [glass convertRect:v.bounds fromView:v];
                if (r.size.width < 14 || r.size.width > 54 || r.size.height < 14 || r.size.height > 54) return;
                if (CGRectGetMidX(r) <= glass.bounds.size.width * 0.52 || CGRectGetMaxX(r) > glass.bounds.size.width - 48) return;
                accRect = CGRectIsNull(accRect) ? r : CGRectUnion(accRect, r);
            });
            if (!CGRectIsNull(accRect) && accRect.size.width >= 16) {
                accRect = CGRectInset(accRect, -2, -2);
                CGFloat minY = MAX(2, accRect.origin.y);
                CGFloat maxY = MIN(glass.bounds.size.height - 6, CGRectGetMaxY(accRect));
                CGFloat minX = MAX(glass.bounds.size.width * 0.50, accRect.origin.x);
                CGFloat maxX = MIN(glass.bounds.size.width - 50, CGRectGetMaxX(accRect));
                if (maxX > minX + 14 && maxY > minY + 14) {
                    CGRect clip = CGRectMake(minX, minY, maxX - minX, maxY - minY);
                    CGRect cardInGlass = [glass convertRect:cardRoot.bounds fromView:cardRoot];
                    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
                    fmt.opaque = NO;
                    sg_cardAccessoriesImage = [[[UIGraphicsImageRenderer alloc] initWithSize:clip.size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                        CGContextTranslateCTM(ctx.CGContext, cardInGlass.origin.x - clip.origin.x, cardInGlass.origin.y - clip.origin.y);
                        [cardRoot.layer renderInContext:ctx.CGContext];
                    }];
                    sg_cardAccessoriesRect = clip;
                    sg_cardAccessoriesTrackURI = [currentURI copy];
                }
            } else {
                sg_cardAccessoriesImage = nil;
                sg_cardAccessoriesRect = CGRectZero;
                sg_cardAccessoriesTrackURI = [currentURI copy];
            }
        }
        // Snapshot Spotify's exact Play / Pause button glyph & center from the rightmost slot so the
        // pause bars (||) and play triangle match Spotify's real button 1:1 with zero resize or bar-shift!
        // Wait 0.35s after a play/pause state change so we never capture Spotify's button mid-crossfade.
        BOOL pausedNow = SGPlayerState().isPaused;
        BOOL needPlaySnap = pausedNow ? !sg_cardPlayImage : !sg_cardPauseImage;
        BOOL playStateSettled = (CACurrentMediaTime() - sg_lastPlayStateChangeAt) > 0.35;
        if ((captureAccessories || needPlaySnap) && playStateSettled
            && cardRoot.window && sg_container.viewIfLoaded.alpha > 0.5 && !sg_dockAnimating) {
            __block CGRect playRect = CGRectNull;
            SGForEachView(cardRoot, ^(UIView *v) {
                if (v == cardRoot || [v isKindOfClass:UILabel.class] || v == sg_miniProgressView) return;
                for (UIView *p = v; p && p != cardRoot; p = p.superview) {
                    if (p.hidden || p.alpha < 0.01) return;
                }
                BOOL isBtn = [v isKindOfClass:UIControl.class] || [v isKindOfClass:UIImageView.class]
                    || [NSStringFromClass(v.class) containsString:@"Icon"]
                    || [NSStringFromClass(v.class) containsString:@"Button"];
                if (!isBtn) return;
                CGRect r = [glass convertRect:v.bounds fromView:v];
                if (r.size.width < 14 || r.size.width > 56 || r.size.height < 14 || r.size.height > 56) return;
                if (CGRectGetMidX(r) <= glass.bounds.size.width - 52) return;
                if (CGRectIsNull(playRect) || r.size.width * r.size.height < playRect.size.width * playRect.size.height) {
                    playRect = r;
                }
            });
            if (!CGRectIsNull(playRect)) {
                CGFloat cx = CGRectGetMidX(playRect), cy = CGRectGetMidY(playRect);
                CGFloat side = MIN(34, MAX(24, MAX(playRect.size.width, playRect.size.height) + 4));
                CGFloat clipY = MAX(2, MIN(glass.bounds.size.height - 6 - side, cy - side / 2));
                CGRect clip = CGRectMake(cx - side / 2, clipY, side, MIN(side, glass.bounds.size.height - 6));
                CGRect cardInGlass = [glass convertRect:cardRoot.bounds fromView:cardRoot];
                UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
                fmt.opaque = NO;
                UIImage *snap = [[[[UIGraphicsImageRenderer alloc] initWithSize:clip.size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                    CGContextTranslateCTM(ctx.CGContext, cardInGlass.origin.x - clip.origin.x, cardInGlass.origin.y - clip.origin.y);
                    [cardRoot.layer renderInContext:ctx.CGContext];
                }] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
                if (pausedNow) sg_cardPlayImage = snap;
                else sg_cardPauseImage = snap;
                // Anchor to clip's exact geometric center so UIButton centers the pixels with 0.00px error.
                sg_cardPlayRightOffset = glass.bounds.size.width - CGRectGetMidX(clip);
                sg_cardPlayCenterY = CGRectGetMidY(clip);
            }
        }
    }
}

// Resets Spotify's own marquee animation inside the expanded Now Playing card back to x = 0
// so every expand starts cleanly from the beginning of the title with zero desync.
// IMPORTANT: NEVER touch UIScrollView / UICollectionView contentOffset — Spotify uses a paged
// horizontal scroll view ([prev | current | next]) for swipe-to-skip, and zeroing its offset
// jumps the title/artist back to the previous track!
static void resetCardMarquee(UIView *cardRoot) {
    if (!cardRoot) return;
    SEL restartSel = NSSelectorFromString(@"restartLabel");
    SEL resetSel = NSSelectorFromString(@"resetLabel");
    SGForEachView(cardRoot, ^(UIView *v) {
        if ([v isKindOfClass:UIScrollView.class]) return;
        NSString *cls = NSStringFromClass(v.class).lowercaseString;
        if ([cls containsString:@"marquee"]) {
            [v.layer removeAllAnimations];
            for (UIView *sub in v.subviews) {
                if (![sub isKindOfClass:UIScrollView.class]) [sub.layer removeAllAnimations];
            }
            if ([v respondsToSelector:restartSel]) {
                ((void (*)(id, SEL))objc_msgSend)(v, restartSel);
            } else if ([v respondsToSelector:resetSel]) {
                ((void (*)(id, SEL))objc_msgSend)(v, resetSel);
            } else if (!v.hidden) {
                v.hidden = YES;
                v.hidden = NO;
            }
            [v setNeedsLayout];
            [v layoutIfNeeded];
        } else if ([v isKindOfClass:UILabel.class]) {
            UILabel *l = (UILabel *)v;
            if (l.layer.animationKeys.count) {
                [l.layer removeAllAnimations];
                if (l.attributedText.length) {
                    NSAttributedString *copy = [l.attributedText copy];
                    l.attributedText = nil;
                    l.attributedText = copy;
                } else if (l.text.length) {
                    NSString *copy = [l.text copy];
                    l.text = nil;
                    l.text = copy;
                }
            }
        }
    });
}

static void applyDock(BOOL animated) {
    if (!animated && sg_dockAnimating) return;
    UIView *view = sg_container.viewIfLoaded;
    UIView *host = sg_dockHost;
    UIVisualEffectView *glass = sg_cardGlass;
    if (!view || !host || !host.window || glass.superview != view) return;

    // Nothing is playing (or the player has not reported): there is no pill, and the card stays as Spotify has it.
    BOOL docked = sg_docked && hasTrack();
    SGRMiniPlayer *mini = miniPlayer();
    if (mini.superview != host) [host addSubview:mini];
    else if (host.subviews.lastObject != mini) [host bringSubviewToFront:mini];

    view.transform = CGAffineTransformIdentity;
    syncCardMetrics(glass, sgr_nowPlayingCard ?: sgr_nowPlayingRoot, docked);
    refreshMini();
    CGRect card = [host convertRect:glass.bounds fromView:glass];
    CGRect row = [host convertRect:sg_dockRow fromView:nil];
    if (row.size.width > 80) sg_pillRefWidth = row.size.width;
    // The pill is as high as the buttons beside it, and keeps their middle.
    CGRect pill = CGRectMake(row.origin.x, CGRectGetMidY(row) - kPillHeight / 2, row.size.width, kPillHeight);
    CGRect target = docked ? pill : card;
    CGFloat pillAlpha = docked ? 1 : 0, cardAlpha = docked ? 0 : 1;

    BOOL settled = !sg_dockAnimating && (mini.hidden == !docked) && CGRectEqualToRect(mini.frame, target)
        && mini.alpha == pillAlpha && view.alpha == cardAlpha;
    mini.userInteractionEnabled = docked;
    view.userInteractionEnabled = !docked;
    if (settled) return;

    BOOL wasAnimating = sg_dockAnimating;
    stopDockAnimator(sg_dockAnimator);
    sg_dockAnimator = nil;
    if (wasAnimating) {
        freezeDockAlpha(mini);
        freezeDockAlpha(mini.accessories);
        freezeDockAlpha(mini.progressBar);
        freezeDockAlpha(view);
    }
    sg_dockAnimating = NO;
    NSUInteger generation = ++sg_dockAnimGeneration;
    BOOL showProgress = progressThickness() > 0;
    updateMiniProgress();

    // Start from the exact card silhouette at t=0 with pixel-matched cover, accessories, progress & text (zero scale shift!).
    // Atomic 1-frame handoff on dock: hide `view` in the exact same transaction `mini` becomes opaque so two
    // UIGlassEffect cards are NEVER stacked (eliminating the bright white double-glass flash).
    if (docked) {
        [mini resumeMarquee];
        [UIView performWithoutAnimation:^{
            mini.hidden = NO;
            if (!wasAnimating) {
                placeMini(mini, card);
                [mini layoutIfNeeded];
                mini.accessories.alpha = sg_cardAccessoriesImage ? 1 : 0;
                mini.accessories.transform = CGAffineTransformIdentity;
                mini.progressBar.alpha = showProgress ? 1 : 0;
            }
            mini.alpha = 1;
            view.alpha = 0;
        }];
    } else {
        // Reset SGRMiniPlayer's marquee to the start during expand so it matches the reset expanded card 1:1.
        [mini.title.layer removeAnimationForKey:@"marquee"];
        [mini resumeMarquee];
        [UIView performWithoutAnimation:^{
            mini.hidden = NO;
            if (!wasAnimating) {
                mini.accessories.alpha = 0;
                mini.accessories.transform = CGAffineTransformMakeScale(0.80, 0.80);
                mini.progressBar.alpha = 0;
            }
            mini.alpha = 1;
            view.alpha = 0;
        }];
    }
    void (^settle)(void) = ^{
        placeMini(mini, target);
        [mini layoutIfNeeded];
        mini.accessories.alpha = 0;
        mini.accessories.transform = CGAffineTransformIdentity;
        mini.progressBar.alpha = 0;
        mini.alpha = pillAlpha;
        mini.hidden = !docked;
        if (!docked) {
            resetCardMarquee(sgr_nowPlayingCard ?: sgr_nowPlayingRoot);
            updateMiniProgress();
        }
        view.alpha = cardAlpha;
    };
    if (!animated) {
        [UIView performWithoutAnimation:settle];
        return;
    }
    // Mark animating BEFORE [CATransaction flush] so any re-entrant non-animated layout pass
    // triggered by flush cannot cancel/teleport the collapse animation!
    sg_dockAnimating = YES;
    [CATransaction flush];

    // Snappy near-critically-damped Apple Music Liquid Glass spring (ζ ≈ 0.854, 99.8% settled at 0.275s)
    // staggered by 15ms behind the dock bar so both arrive and hand off in unison with zero cooldown!
    UISpringTimingParameters *spring = [[UISpringTimingParameters alloc] initWithMass:1.0
                                                                            stiffness:340.0
                                                                              damping:31.5
                                                                      initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *morph = [[UIViewPropertyAnimator alloc] initWithDuration:0 timingParameters:spring];
    [morph addAnimations:^{
        placeMini(mini, target);
        [mini layoutIfNeeded];
    }];
    [morph addCompletion:^(UIViewAnimatingPosition finalPosition) {
        if (generation != sg_dockAnimGeneration) return;
        sg_dockAnimating = NO;
        sg_dockAnimator = nil;
        if (finalPosition == UIViewAnimatingPositionEnd) {
            [UIView performWithoutAnimation:settle];
        }
    }];

    if (docked) {
        // Smoothly fade & shrink the right-side accessory icons and bottom progress bar as the pill narrows into the dock.
        if (sg_cardAccessoriesImage || showProgress) {
            [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
                if (sg_cardAccessoriesImage) {
                    mini.accessories.alpha = 0;
                    mini.accessories.transform = CGAffineTransformMakeScale(0.80, 0.80);
                }
                mini.progressBar.alpha = 0;
            } completion:nil];
        }
    } else {
        // Smoothly bloom the right-side accessory icons (Connect, Liked/Add) and bottom progress bar into place
        // as the card expands, so by the 0.29s handoff everything is already at 100% alpha in its exact position!
        if (sg_cardAccessoriesImage || showProgress) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.07 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (generation != sg_dockAnimGeneration) return;
                [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
                    if (sg_cardAccessoriesImage) {
                        mini.accessories.alpha = 1;
                        mini.accessories.transform = CGAffineTransformIdentity;
                    }
                    if (showProgress) mini.progressBar.alpha = 1;
                } completion:nil];
            });
        }
        // At 0.29s (0.275s into spring after 15ms stagger), mini is within 0.2% (<0.3pt) of `card`:
        // perform immediate atomic 1-frame handoff in sync with the dock bar (zero cooldown, zero jump, zero flash!).
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.29 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != sg_dockAnimGeneration) return;
            sg_dockAnimGeneration++;
            stopDockAnimator(sg_dockAnimator);
            sg_dockAnimator = nil;
            sg_dockAnimating = NO;
            [UIView performWithoutAnimation:settle];
        });
    }

    sg_dockAnimator = morph;
    if (wasAnimating) {
        // Mid-flight reversal starts immediately with zero stagger so direction flips feel instantaneous.
        [morph startAnimation];
    } else {
        [morph startAnimationAfterDelay:0.015];
    }
}

void SGRDockNowPlayingCard(BOOL docked, CGRect row, UIView *host, BOOL animated) {
    sg_docked = docked;
    if (docked) sg_dockRow = row;
    if (host) sg_dockHost = host;
    applyDock(animated && !UIAccessibilityIsReduceMotionEnabled());
}

static void styleNowPlayingBar(UIViewController *container) {
    UIViewController *barVC = container.childViewControllers.firstObject;
    UIView *bar = barVC.viewIfLoaded ?: container.view;
    sgr_nowPlayingRoot = bar;
    sg_container = container;

    UIView *card = sgr_nowPlayingCard;
    if (!card || !SGIsInside(card, bar)) card = sgr_nowPlayingCard = detectColoredCard(bar);

    container.view.layer.backgroundColor = NULL;
    SGStripBackgrounds(bar);

    CGRect frame = card ? SGFrameIn(card, container.view) : contentBounds(bar, container.view);
    if (CGRectIsNull(frame)) return;
    frame.size.height = MIN(frame.size.height, 80);
    if (frame.size.height < 30 || frame.size.width < 100) return;

    CGFloat radius = MIN(kCardRadius, frame.size.height / 2);
    if (card) {
        roundView(card, radius);
    }
    restyleCardContent(card ?: bar);

    UIVisualEffectView *glass = SGGlassFor(container.view, &kGlassKey);
    if (glass.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    sg_cardGlass = glass;
    glass.frame = frame;
    SGShapeGlass(glass, radius, NO);
    // A new track can change the card's size and brings its cover; the pill follows them.
    if (!sg_docked) syncCardMetrics(glass, card ?: bar, NO);
    if (sg_docked && !sg_dockAnimating) applyDock(NO);
    else refreshMini();

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLog(@"now playing card %@ at %@ (bar %@, container %@)", card.class, NSStringFromCGRect(frame),
              NSStringFromCGRect(bar.frame), NSStringFromCGRect(container.view.bounds));
    });
}

%hook _TtC18NowPlaying_BarImpl36NowPlayingBarContainerViewController
- (void)viewDidLayoutSubviews {
    %orig;
    styleNowPlayingBar((UIViewController *)self);
}
%end

%hook _TtC18NowPlaying_BarImpl27NowPlayingBarViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIViewController *parent = ((UIViewController *)self).parentViewController;
    if ([NSStringFromClass(parent.class) containsString:@"NowPlayingBarContainer"]) styleNowPlayingBar(parent);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    [NSNotificationCenter.defaultCenter addObserverForName:SGPlayerTransitionNotification
                                                       object:nil
                                                       queue:NSOperationQueue.mainQueue
                                                  usingBlock:^(NSNotification *note) {
        updateMiniProgress();
    }];
    sg_miniWatcher = [SGRMiniPlayerWatcher new];
    SGAddPlayerStateObserver(sg_miniWatcher);
    [NSNotificationCenter.defaultCenter addObserverForName:SGLocalFileEditsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        refreshMini();
        dispatch_async(dispatch_get_main_queue(), ^{ refreshMini(); });
    }];
    sg_artworkObserver = [NSNotificationCenter.defaultCenter addObserverForName:SGRNowPlayingArtworkDidChangeNotification
                                                                          object:nil
                                                                           queue:NSOperationQueue.mainQueue
                                                                      usingBlock:^(NSNotification *note) {
        NSString *trackURI = SGURIString(SGPlayerState().track.URI);
        if ([note.userInfo[@"trackURI"] isEqualToString:trackURI]) refreshMini();
    }];
    SGRequireClasses(@[
        @"_TtC18NowPlaying_BarImpl36NowPlayingBarContainerViewController",
        @"_TtC18NowPlaying_BarImpl27NowPlayingBarViewController",
    ]);
}
