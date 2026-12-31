#import "Redesigned/Kit/SGMusicLook.h"
#import "Settings/SGModLanguage.h"
#import "Core/SGCore.h"
#import "Core/SGMotionRate.h"
#import "Redesigned/Kit/SGRRepaint.h"
#import "Redesigned/Kit/SGRTokens.h"
#import "Redesigned/Kit/SGRBridges.h"
#import "Redesigned/Kit/SGRRestyle.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Redesigned/Player/Player.h"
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

// Inset only the visible surface. Spotify retains the original hit area.
static CGRect visibleCard(CGRect frame) {
    if (SGMusicDock() && frame.size.width >= 300) {
        CGFloat width = MIN(frame.size.width, UIScreen.mainScreen.bounds.size.width-40);
        return CGRectInset(frame,(frame.size.width-width)/2,MAX(0,(frame.size.height-48)/2));
    }
    CGFloat dy = MIN(5, MAX(0, (frame.size.height - 48) / 2));
    return CGRectInset(frame, frame.size.width >= 300 ? 4 : 0, dy);
}
static char kGlassKey, kProgressViewKey, kNowPlayingBarTitleKey, kNowPlayingBarArtistKey;
static __weak UIVisualEffectView *sg_cardGlass;
static __weak UIView *sg_cardArtwork;
static __weak UIView *sg_cardContent;
static NSMapTable<CALayer *, NSNumber *> *sg_nativeProgress;
static __weak UIView *sg_miniProgressView;
static __weak UIViewController *sg_container;
static BOOL sg_docked;
static CGRect sg_dockRow;   // window coordinates
static __weak UIView *sg_dockHost;
static NSTimer *sg_progressTimer;
static BOOL sg_dockAnimating, sg_dockRounded;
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
static __weak UIImageView *sg_nativePlayIcon;
static UIImage *miniPlaybackIcon(BOOL paused) {
    static UIImage *play, *pause;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:21 weight:UIImageSymbolWeightSemibold];
        play = [UIImage systemImageNamed:@"play.fill" withConfiguration:config];
        pause = [UIImage systemImageNamed:@"pause.fill" withConfiguration:config];
    });
    return paused ? play : pause;
}
static CGFloat sg_cardPlayRightOffset = 28, sg_cardPlayCenterY = -1;
static BOOL sg_lastWatchedPaused;
static CFTimeInterval sg_lastPlayStateChangeAt;
static CGFloat sg_cardRefWidth = 366, sg_pillRefWidth = 246;
@class SGMusicMiniControls;
static __weak SGMusicMiniControls *musicControls;
static void installMusicMini(UIView *card);
static UIImage *sg_cachedBarContentSnap;
static NSString *sg_snapshotURI;
static BOOL sg_snapshotPaused;

CGRect SGRNowPlayingCardFrameIn(UIView *host, CGFloat *radius) {
    UIVisualEffectView *glass = sg_cardGlass;
    if (!glass.superview || !glass.window || !host) return CGRectNull;
    if (radius) *radius = MIN(kCardRadius, glass.bounds.size.height / 2);
    return [host convertRect:glass.bounds fromView:glass];
}

CGRect SGRNowPlayingArtworkFrameIn(UIView *host) {
    if (!host) return CGRectNull;
    UIView *musicArt = nil;
    if (SGMusicDock() && musicControls) {
        musicArt = [(UIView *)musicControls valueForKey:@"art"];
        if (musicArt.window && !musicArt.hidden && !CGRectIsEmpty(musicArt.bounds))
            return [host convertRect:musicArt.bounds fromView:musicArt];
    }
    UIView *artwork = sg_cardArtwork;
    if (artwork.window && !CGRectIsEmpty(artwork.bounds))
        return [host convertRect:artwork.bounds fromView:artwork];
    // On cold presentation Spotify can detach the thumbnail before it
    // hands over the transition. Reuse the last measured card geometry.
    CGRect card = SGRNowPlayingCardFrameIn(host, NULL);
    if (CGRectIsNull(card) || CGRectIsEmpty(card)) return CGRectNull;
    CGFloat side = MIN(sg_cardCoverSide, card.size.height);
    CGFloat y = sg_cardCoverY < 0 ? (card.size.height - side) / 2 : sg_cardCoverY;
    return CGRectMake(card.origin.x + sg_cardCoverX, card.origin.y + y, side, side);
}

UIImage *SGRNowPlayingBarContentSnapshot(void) {
    SPTPlayerState *state = SGPlayerState();
    NSString *uri = SGURIString(state.track.URI);
    BOOL paused = state.isPaused;
    if (!uri.length || ![uri isEqualToString:sg_snapshotURI] || paused != sg_snapshotPaused) {
        sg_cachedBarContentSnap = nil;
        sg_snapshotURI = [uri copy];
        sg_snapshotPaused = paused;
    }
    // Return cached snapshot immediately on frame 0 so open/close never stalls 35ms on CPU renderInContext:.
    if (sg_cachedBarContentSnap) return sg_cachedBarContentSnap;
    UIVisualEffectView *glass = sg_cardGlass;
    UIView *bar = glass.superview;
    if (!bar || !glass || CGRectIsEmpty(glass.bounds)) return sg_cachedBarContentSnap;

    CGRect cardRect = glass.frame;
    if (cardRect.size.width < 40 || cardRect.size.height < 24) return sg_cachedBarContentSnap;

    // In Apple Music Dock mode, render ONLY our own SGMusicMiniControls layer (with its cover hidden)
    // so Spotify's native mini-bar text or artwork can NEVER leak into the morph snapshot.
    UIView *controls = (UIView *)musicControls;
    if (SGMusicDock() && controls && !CGRectIsEmpty(controls.bounds)) {
        UIView *musicArt = [controls valueForKey:@"art"];
        __block UIImage *img = nil;
        [UIView performWithoutAnimation:^{
            BOOL artHidden = musicArt.hidden;
            if (musicArt) musicArt.hidden = YES;
            UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
            fmt.opaque = NO;
            UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:controls.bounds.size format:fmt];
            img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                [controls.layer renderInContext:ctx.CGContext];
            }];
            if (musicArt) musicArt.hidden = artHidden;
        }];
        if (img) sg_cachedBarContentSnap = img;
        return img ?: sg_cachedBarContentSnap;
    }

    UIView *artwork = sg_cardArtwork;
    UIView *progress = sg_miniProgressView;
    __block UIImage *img = nil;
    [UIView performWithoutAnimation:^{
        BOOL barHidden = bar.hidden;
        CGFloat barAlpha = bar.alpha;
        BOOL glassHidden = glass.hidden;
        BOOL artHidden = artwork.hidden;
        BOOL progressHidden = progress.hidden;
        // The moving track is rendered live, never baked into the text snapshot.
        progress.hidden = YES;

        bar.hidden = NO;
        bar.alpha = 1.0;
        glass.hidden = YES;
        if (artwork) artwork.hidden = YES;

        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:cardRect.size format:fmt];
        img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            // Some Spotify versions draw the native progress directly into
            // a layer. Keep the entire bottom track out of the text image.
            CGContextClipToRect(ctx.CGContext, CGRectMake(0, 0, cardRect.size.width, cardRect.size.height - 6));
            CGContextTranslateCTM(ctx.CGContext, -cardRect.origin.x, -cardRect.origin.y);
            [bar.layer renderInContext:ctx.CGContext];
        }];

        progress.hidden = progressHidden;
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
    if ([defaults objectForKey:SGRKeyNowPlayingProgressThickness]) {
        return MIN(5, MAX(0, [defaults doubleForKey:SGRKeyNowPlayingProgressThickness]));
    }
    return SGMusicDock() ? 0 : 2;
}

@interface SGRMiniProgressView : UIView
- (void)setProgress:(CGFloat)progress thickness:(CGFloat)thickness;
@end

@implementation SGRMiniProgressView {
    CALayer *_track;
    CALayer *_fill;
    CGFloat _progress;
    CGFloat _thickness;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = NO;
    self.clipsToBounds = YES;
    // Dedicated layers are not subject to the card's subview restyling.
    _track = [CALayer layer];
    _track.backgroundColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
    _fill = [CALayer layer];
    _fill.backgroundColor = UIColor.whiteColor.CGColor;
    [self.layer addSublayer:_track];
    [self.layer addSublayer:_fill];
    return self;
}

- (void)layoutProgress {
    CGFloat horizontalInset = MAX(18, self.layer.cornerRadius * 0.72);
    CGFloat width = MAX(0, self.bounds.size.width - horizontalInset * 2);
    if (width <= 0 || self.bounds.size.height <= 0) return;
    CGFloat fillY = self.bounds.size.height - 3 - _thickness / 2;
    CGRect rail = CGRectMake(horizontalInset, fillY, width, _thickness);
    CGRect fill = CGRectMake(horizontalInset, fillY, width * _progress, _thickness);
    if (CGRectEqualToRect(_track.frame, rail) && CGRectEqualToRect(_fill.frame, fill)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!CGRectEqualToRect(_track.frame, rail)) {
        _track.frame = rail;
        _track.cornerRadius = _thickness / 2;
    }
    _fill.frame = fill;
    _fill.cornerRadius = MIN(_thickness, fill.size.width) / 2;
    [CATransaction commit];
}

- (void)setProgress:(CGFloat)progress thickness:(CGFloat)thickness {
    _progress = MIN(1, MAX(0, progress));
    _thickness = MIN(5, MAX(0, thickness));
    if (self.hidden != (_thickness <= 0)) self.hidden = _thickness <= 0;
    [self layoutProgress];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutProgress];
}
@end

// The rail and fill can be siblings, including standalone CALayers. A
// partially filled track does not pass a full-width-only size test.
static BOOL isProgressSegment(CGRect rect, CGSize card) {
    CGFloat h = rect.size.height, w = rect.size.width;
    if (card.width < 100 || card.height < 30 || h <= 0 || h > 10 || w <= 0) return NO;
    CGFloat bottom = card.height - CGRectGetMaxY(rect);
    if (bottom < -1 || bottom > 14) return NO;
    if (w >= card.width * 0.70) return YES;
    CGFloat leading = MIN(CGRectGetMinX(rect), card.width - CGRectGetMaxX(rect));
    return h <= 5 && bottom <= 6 && leading >= -1 && leading <= 18;
}

static void suppressStockProgress(UIView *card) {
    if (!sg_nativeProgress) sg_nativeProgress = [NSMapTable weakToStrongObjectsMapTable];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *old in sg_nativeProgress.keyEnumerator.allObjects) {
        CALayer *host = old.superlayer;
        while (host && host != card.layer) host = host.superlayer;
        BOOL stillTrack = NO;
        if (host) {
            CGRect frame = [host convertRect:old.bounds fromLayer:old];
            stillTrack = isProgressSegment(CGRectOffset(frame, -card.bounds.origin.x, -card.bounds.origin.y), card.bounds.size);
        }
        if (!stillTrack) {
            old.opacity = [sg_nativeProgress objectForKey:old].floatValue;
            [sg_nativeProgress removeObjectForKey:old];
        }
    }
    void (^suppress)(CALayer *) = ^(CALayer *layer) {
        CGFloat height = layer.bounds.size.height;
        if (height <= 0 || height > 10 || ([sg_nativeProgress objectForKey:layer] && layer.opacity == 0)) return;
        CGRect rect = [card.layer convertRect:layer.bounds fromLayer:layer];
        rect = CGRectOffset(rect, -card.bounds.origin.x, -card.bounds.origin.y);
        if (!isProgressSegment(rect, card.bounds.size)) return;
        if (![sg_nativeProgress objectForKey:layer])
            [sg_nativeProgress setObject:@(layer.opacity) forKey:layer];
        if (layer.opacity != 0) layer.opacity = 0;
    };
    SGForEachView(card, ^(UIView *view) {
        if ([view isKindOfClass:SGRMiniProgressView.class] || [view isKindOfClass:UILabel.class] ||
            [view isKindOfClass:UIImageView.class] || [view isKindOfClass:UIControl.class] ||
            [view isKindOfClass:UIVisualEffectView.class]) return;
        if (view != card) suppress(view.layer);
        if (view.bounds.size.width < card.bounds.size.width * 0.7) return;
        for (CALayer *layer in view.layer.sublayers) {
            if (![layer.delegate isKindOfClass:UIView.class]) suppress(layer);
        }
    });
    [CATransaction commit];
}

// Read position, playback flags and duration from ONE Spotify state.
// The platform observer is updated on position reports even when the
// track metadata hasn't changed. The lyrics player may be a different
// session (for example after reconnecting a playback device).
static CGFloat livePlaybackProgress(void) {
    SPTPlayerState *state = SGPlayerState();
    if (!state) {
        id player = SGKaraokePlayer();
        if ([player respondsToSelector:@selector(state)]) state = [(id<SPTPlayer>)player state];
    }
    if (!state.track) return 0;
    double duration = state.duration;
    if (!isfinite(duration) || duration <= 0) return 0;
    BOOL frozen = state.isPaused || !state.isPlaying ||
        ([state respondsToSelector:@selector(isLoading)] && state.isLoading);
    // position already extrapolates the timestamp, including playback speed.
    double seconds = frozen ? state.positionAsOfTimestamp : state.position;
    if (!isfinite(seconds) || seconds < 0) seconds = state.positionAsOfTimestamp;
    if (!isfinite(seconds) || seconds <= 0) return 0;
    return (CGFloat)MIN(1.0, seconds / duration);
}

static void updateMiniProgressBarOnPill(CGFloat progress, CGFloat thickness);
static __weak SGRMiniProgressView *sg_transitionProgress;

static void updateMiniProgress(void) {
    UIView *custom = sg_miniProgressView;
    CGFloat thickness = progressThickness();
    CGFloat progress = livePlaybackProgress();
    updateMiniProgressBarOnPill(progress, thickness);
    [sg_transitionProgress setProgress:progress thickness:thickness];
    // A native layout callback can restore a track's opacity mid-flight.
    for (CALayer *layer in sg_nativeProgress) {
        if (layer.opacity == 0) continue;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.opacity = 0;
        [CATransaction commit];
    }
    [(SGRMiniProgressView *)custom setProgress:progress thickness:thickness];
}

UIView *SGRNowPlayingTransitionProgress(void) {
    UIVisualEffectView *glass = sg_cardGlass;
    UIView *live = sg_miniProgressView;
    CGRect frame = glass.bounds;
    if (live.superview && glass.window && live.window == glass.window && !CGRectIsEmpty(live.bounds)) {
        CGRect local = [glass convertRect:live.bounds fromView:live];
        if (!CGRectIsEmpty(local) && CGRectIntersectsRect(glass.bounds, local)) frame = local;
    }
    SGRMiniProgressView *track = [[SGRMiniProgressView alloc] initWithFrame:frame];
    track.layer.cornerRadius = live ? live.layer.cornerRadius : MIN(kCardRadius, frame.size.height / 2);
    sg_transitionProgress = track;
    updateMiniProgress();
    return track;
}

static void ensureMiniProgress(UIView *card) {
    suppressStockProgress(card);
    // The fallback bar and a later detected colored card can be nested.
    // Leaving the old progress attached would freeze its last fill on top.
    UIView *previous = sg_miniProgressView;
    if (previous && previous.superview != card) [previous removeFromSuperview];
    SGRMiniProgressView *progress = objc_getAssociatedObject(card, &kProgressViewKey);
    if (!progress) {
        progress = [[SGRMiniProgressView alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(card, &kProgressViewKey, progress, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (progress.superview != card) [card addSubview:progress];
    if (card.subviews.lastObject != progress) [card bringSubviewToFront:progress];
    CGRect rail = visibleCard(card.bounds);
    if (!CGRectEqualToRect(progress.frame, rail)) progress.frame = rail;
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

static void resolveTrackText(SPTPlayerTrack *track, NSString **titleOut, NSString **artistOut) {
    NSString *title = track.trackTitle;
    NSString *artist = track.artistName;
    if (track) {
        NSDictionary *metadata = [track.metadata isKindOfClass:NSDictionary.class] ? track.metadata : nil;
        if (metadata) {
            // Collect ALL credited artists (artist_name, artist_name:1, artist_name:2, ...) so multi-artist
            // tracks match identically across expanded and minimized states.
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
    if (titleOut) *titleOut = title;
    if (artistOut) *artistOut = artist;
}

static void togglePlayback(void);
@interface SGMusicMiniControls : UIView <SGPlayerStateObserver>
@property (nonatomic, readonly) UIImageView *art;
- (void)syncArtwork:(UIImage *)image;
@end
@implementation SGMusicMiniControls {
    UIView *_trackStage;
    UIButton *_play, *_skip;
    UILabel *_song, *_by;
    UIImageView *_art;
    UIViewPropertyAnimator *_trackSwitchAnim;
    UIViewPropertyAnimator *_playIconAnim;
    UIView *_oldTrackSnap;
    NSString *_artURI;
    NSString *_shownTrackURI;
    CGFloat _skipDir;
}
@synthesize art = _art;
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self=[super initWithFrame:frame])) return nil;
    _skipDir = 1.0;
    _trackStage = [UIView new];
    _trackStage.clipsToBounds = YES;
    _trackStage.userInteractionEnabled = NO;
    [self addSubview:_trackStage];

    _play = [UIButton buttonWithType:UIButtonTypeCustom];
    _skip = [UIButton buttonWithType:UIButtonTypeCustom];
    _skip.accessibilityLabel = SGModText(@"Next track");
    [_skip setImage:[UIImage systemImageNamed:@"forward.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium]] forState:UIControlStateNormal];
    __weak SGMusicMiniControls *weakSelf = self;
    [_skip addAction:[UIAction actionWithHandler:^(__unused UIAction *a){
        SGMusicMiniControls *strong = weakSelf;
        if (strong) strong->_skipDir = 1.0;
        id<SPTPlayer> player = SGKaraokePlayer();
        if ([player respondsToSelector:@selector(skipToNextTrack)]) [player skipToNextTrack];
        else if ([player respondsToSelector:@selector(skipToNextTrackWithOptions:)]) [player skipToNextTrackWithOptions:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [_play addAction:[UIAction actionWithHandler:^(__unused UIAction *a){ togglePlayback(); }] forControlEvents:UIControlEventTouchUpInside];
    for (UIButton *btn in @[_play,_skip]) {
        btn.tintColor = UIColor.whiteColor;
        __weak UIButton *weakBtn = btn;
        [btn addAction:[UIAction actionWithHandler:^(__unused UIAction *a){ SGRAnimatePlaybackPress(weakBtn, YES); }]
              forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
        [btn addAction:[UIAction actionWithHandler:^(__unused UIAction *a){ SGRAnimatePlaybackPress(weakBtn, NO); }]
              forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
        [self addSubview:btn];
    }
    _art = [UIImageView new];
    _art.contentMode = UIViewContentModeScaleAspectFill;
    _art.clipsToBounds = YES;
    _art.layer.cornerCurve = kCACornerCurveContinuous;
    _art.backgroundColor = [UIColor colorWithWhite:1 alpha:.12];
    [_trackStage addSubview:_art];
    _song = [UILabel new];
    _by = [UILabel new];
    _song.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _by.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _song.lineBreakMode = NSLineBreakByTruncatingTail;
    _by.lineBreakMode = NSLineBreakByTruncatingTail;
    _song.textColor = UIColor.whiteColor;
    _by.textColor = [UIColor colorWithWhite:1 alpha:0.72];
    [_trackStage addSubview:_song]; [_trackStage addSubview:_by];
    SGAddPlayerStateObserver(self);
    [self playerStateDidChange:SGPlayerState()];
    return self;
}
- (void)syncArtwork:(UIImage *)image {
    NSString *uri = SGURIString(SGPlayerState().track.URI);
    BOOL trackChanged = uri.length && ![uri isEqualToString:_artURI];
    if (trackChanged) {
        _artURI = [uri copy];
        if (!image) _art.image = nil;
    }
    if (image && _art.image != image) _art.image = image;
    _art.hidden = NO;
}
- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *uri = SGURIString(state.track.URI);
    BOOL trackChanged = uri.length && _shownTrackURI.length && ![uri isEqualToString:_shownTrackURI];
    UIView *oldSnap = nil;
    if (trackChanged && self.window && !self.hidden && !SGRReduceMotion() && !CGRectIsEmpty(_trackStage.bounds)) {
        oldSnap = [_trackStage snapshotViewAfterScreenUpdates:NO];
    }
    if (uri.length) _shownTrackURI = [uri copy];

    [self syncArtwork:SGRNowPlayingTransitionArtwork()];
    NSString *title = nil, *artist = nil;
    resolveTrackText(state.track, &title, &artist);
    BOOL textChanged = ![_song.text isEqualToString:(title ?: @"")] || ![_by.text isEqualToString:(artist ?: @"")];
    _song.text = title;
    _by.text = artist;

    if (oldSnap) {
        if (_trackSwitchAnim.isRunning) {
            [_trackSwitchAnim stopAnimation:YES];
            _trackSwitchAnim = nil;
        }
        [_oldTrackSnap removeFromSuperview];
        _oldTrackSnap = oldSnap;
        CGFloat dir = _skipDir >= 0 ? 1.0 : -1.0;
        oldSnap.frame = _trackStage.frame;
        oldSnap.userInteractionEnabled = NO;
        [self insertSubview:oldSnap aboveSubview:_trackStage];
        _trackStage.transform = CGAffineTransformMakeTranslation(dir * 26.0, 0);
        _trackStage.alpha = 0.0;
        __weak SGMusicMiniControls *weakCtrl = self;
        _trackSwitchAnim = SGSpringAnimator(0.44, 0.14, CGVectorMake(0, 0), ^{
            oldSnap.transform = CGAffineTransformMakeTranslation(-dir * 26.0, 0);
            oldSnap.alpha = 0.0;
            self->_trackStage.transform = CGAffineTransformIdentity;
            self->_trackStage.alpha = 1.0;
        }, ^(__unused UIViewAnimatingPosition pos) {
            [oldSnap removeFromSuperview];
            SGMusicMiniControls *strong = weakCtrl;
            if (strong && strong->_oldTrackSnap == oldSnap) strong->_oldTrackSnap = nil;
        });
        [_trackSwitchAnim startAnimation];
    }

    _play.accessibilityLabel = SGModText(state.isPaused ? @"Play":@"Pause");
    UIImage *icon = miniPlaybackIcon(state.isPaused);
    BOOL iconChanged = (_play.currentImage != icon);
    if (iconChanged) {
        if (_playIconAnim.isRunning) {
            [_playIconAnim stopAnimation:YES];
            _playIconAnim = nil;
        }
        if (!SGRReduceMotion() && self.window) {
            [UIView transitionWithView:_play duration:0.14
                options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                animations:^{ [self->_play setImage:icon forState:UIControlStateNormal]; } completion:nil];
            _play.imageView.transform = CGAffineTransformMakeScale(0.76, 0.76);
            _playIconAnim = SGSpringAnimator(0.38, 0.28, CGVectorMake(0, 0), ^{
                self->_play.imageView.transform = CGAffineTransformIdentity;
            }, nil);
            [_playIconAnim startAnimation];
        } else {
            [_play setImage:icon forState:UIControlStateNormal];
        }
    }
    if (textChanged || iconChanged) sg_cachedBarContentSnap = nil;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w=self.bounds.size.width, h=self.bounds.size.height, y=CGRectGetMidY(self.bounds);
    CGRect stageFrame = CGRectMake(0, 0, MAX(0, w - 98), h);
    if (!CGRectEqualToRect(_trackStage.bounds, (CGRect){CGPointZero, stageFrame.size})) {
        _trackStage.bounds = (CGRect){CGPointZero, stageFrame.size};
        _trackStage.center = CGPointMake(CGRectGetMidX(stageFrame), CGRectGetMidY(stageFrame));
    }
    _art.frame = CGRectMake(15,y-SGRMiniCoverSide/2,SGRMiniCoverSide,SGRMiniCoverSide);
    _art.layer.cornerRadius = SGRMiniArtworkRadius(SGRMiniCoverSide,SGFlag(SGRKeyNowPlayingRoundedArtwork,YES));
    _play.frame=CGRectMake(w-98,y-22,44,44);
    _skip.frame=CGRectMake(w-54,y-22,44,44);
    _song.frame=CGRectMake(54,y-15,MAX(0,w-156),16);
    _by.frame=CGRectMake(54,y,MAX(0,w-156),15);
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v=[super hitTest:point withEvent:event];
    return v==self ? nil : v;
}
@end

static char kMusicBarMaskKey, kMusicControlsHostKey;
static void maskNativeView(UIView *view) {
    if (!view) return;
    CALayer *mask = objc_getAssociatedObject(view, &kMusicBarMaskKey);
    if (!mask) {
        mask = [CALayer layer];
        objc_setAssociatedObject(view, &kMusicBarMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (view.layer.mask != mask) view.layer.mask = mask;
}

static void unmaskNativeView(UIView *view) {
    if (!view) return;
    CALayer *mask = objc_getAssociatedObject(view, &kMusicBarMaskKey);
    if (mask && view.layer.mask == mask) view.layer.mask = nil;
}

static void unmountMusicMiniOnContainer(UIView *containerView, UIView *bar, UIView *card) {
    unmaskNativeView(bar);
    unmaskNativeView(card);
    if (!containerView) return;
    SGMusicMiniControls *buttons = objc_getAssociatedObject(containerView, &kMusicControlsHostKey);
    if (buttons && !buttons.hidden) buttons.hidden = YES;
}

// Mount SGMusicMiniControls directly on containerView above Spotify's native bar,
// and clip Spotify's native bar to a 0x0 layer mask so zero native pixels (labels,
// marquees, icons, buttons) can ever render while all tap/swipe gestures stay intact.
static void mountMusicMiniOnContainer(UIView *containerView, UIView *bar, UIView *card, CGRect frame) {
    if (!SGMusicDock()) {
        unmountMusicMiniOnContainer(containerView, bar, card);
        return;
    }
    if (!containerView || frame.size.width < 100 || frame.size.height < 30) return;
    SGMusicMiniControls *buttons = objc_getAssociatedObject(containerView, &kMusicControlsHostKey);
    if (!buttons) {
        buttons = [[SGMusicMiniControls alloc] initWithFrame:frame];
        objc_setAssociatedObject(containerView, &kMusicControlsHostKey, buttons, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [containerView addSubview:buttons];
    }
    buttons.hidden = NO;
    musicControls = buttons;
    if (buttons.superview != containerView) [containerView addSubview:buttons];
    if (!CGRectEqualToRect(buttons.frame, frame)) buttons.frame = frame;
    [buttons syncArtwork:SGRNowPlayingTransitionArtwork()];

    // Mask Spotify's native bar view (never containerView itself) so zero native subviews render.
    if (bar && bar != containerView) {
        maskNativeView(bar);
    } else if (card && card != containerView) {
        maskNativeView(card);
    }

    // Keep our progress bar above musicControls (and outside masked bar) in Music Dock mode.
    if (sg_miniProgressView) {
        if (sg_miniProgressView.superview != containerView) [containerView addSubview:sg_miniProgressView];
        if (!CGRectEqualToRect(sg_miniProgressView.frame, frame)) sg_miniProgressView.frame = frame;
        sg_miniProgressView.layer.cornerRadius = MIN(kCardRadius, frame.size.height / 2);
    }
    [containerView bringSubviewToFront:buttons];
    if (sg_miniProgressView && sg_miniProgressView.superview == containerView) {
        [containerView bringSubviewToFront:sg_miniProgressView];
    }
}

static void installMusicMini(UIView *card) {
    UIView *containerView = sg_container.viewIfLoaded;
    if (!SGMusicDock()) {
        unmountMusicMiniOnContainer(containerView, sgr_nowPlayingRoot, card);
        return;
    }
    if (!containerView || !sg_cardGlass || CGRectIsEmpty(sg_cardGlass.frame)) return;
    mountMusicMiniOnContainer(containerView, sgr_nowPlayingRoot, card, sg_cardGlass.frame);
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
        CGFloat radius = SGRMiniArtworkRadius(size.width, SGFlag(SGRKeyNowPlayingRoundedArtwork, YES));
        UIView *outer = v;
        for (UIView *u = v; u && u != card && CGSizeEqualToSize(u.bounds.size, size); u = u.superview) {
            roundView(u, radius);
            u.clipsToBounds = YES;
            outer = u;
        }
        // Only record the leading-side artwork view (never let right-side circular buttons like Liked ✓ overwrite it).
        CGRect inCard = [card convertRect:outer.bounds fromView:outer];
        if (inCard.origin.x >= -2 && inCard.origin.x < 40 && ![outer isKindOfClass:UIControl.class]) {
            // Keep the original bounds for layout and use the rendered size
            // for the hand-off to the dock and the full player.
            CGFloat scale = MIN(1, SGRMiniCoverSide / MAX(1, outer.bounds.size.width));
            CGAffineTransform compact = CGAffineTransformMakeScale(scale, scale);
            if (SGMusicDock()) {
                CGFloat x = CGRectGetMinX(visibleCard(card.bounds))+30;
                compact.tx = outer.transform.tx + x - CGRectGetMidX(inCard);
                if (!CGAffineTransformEqualToTransform(outer.transform,compact)) outer.transform = compact;
            } else if (CGAffineTransformIsIdentity(outer.transform)) outer.transform = compact;
            sg_cardArtwork = outer;
        }
    });
    ensureMiniProgress(card);
    installMusicMini(card);
}


#pragma mark - docked beside the tab bar's buttons

// Minimized, the card does not shrink into the row: scaled to fit it, its text and cover came out too small to read
// (about 0.7 of their size). The row gets a pill of the mod's own, as high as the round buttons beside it, with only
// what is needed at that size: the cover, the title on one line and play/pause. It reads the track off the player and
// the cover off the card, and every tap on it is passed on to Spotify's own card or to the player.

static const CGFloat kPillHeight = 48, kPillGap = 10, kToggleWidth = 44;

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
    NSString *_measuredTitle;
    UIFont *_measuredFont;
    CGFloat _measuredWidth;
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
    _artist.textColor = [UIColor colorWithWhite:1 alpha:0.72];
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
    [_toggle addTarget:self action:@selector(toggleDown)
      forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [_toggle addTarget:self action:@selector(toggleUp)
      forControlEvents:UIControlEventTouchDragExit | UIControlEventTouchCancel | UIControlEventTouchUpOutside];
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
    BOOL rounded = sg_dockAnimating ? sg_dockRounded : SGFlag(SGRKeyNowPlayingRoundedArtwork, YES);
    // Keep the compact artwork centred in its leading inset. On narrow
    // phones trade the outside margin for the title, not for the play target.
    CGFloat dockedSide = SGRMiniCoverSide;
    CGFloat side = SGMusicDock() ? SGRMiniCoverSide : dockedSide + (sg_cardCoverSide - dockedSide) * expandT;
    CGFloat dockedCoverY = (bounds.size.height - side) / 2;
    CGFloat targetCoverY = sg_cardCoverY >= 0 ? sg_cardCoverY : dockedCoverY;
    CGFloat coverY = SGMusicDock() ? dockedCoverY : dockedCoverY + (targetCoverY - dockedCoverY) * expandT;
    _open.frame = bounds;
    _progressBar.frame = bounds;
    _progressBar.layer.cornerRadius = MIN(kCardRadius, bounds.size.height / 2);
    CGFloat dockedCoverX = SGMusicDock() ? 15 : MIN(15, MAX(9, (sg_pillRefWidth - 160) * 0.25));
    CGFloat coverX = SGMusicDock() ? 15 : dockedCoverX + (sg_cardCoverX - dockedCoverX) * expandT;
    _cover.frame = CGRectMake(coverX, coverY, side, side);
    _cover.layer.cornerRadius = SGRMiniArtworkRadius(side, rounded);
    _cover.layer.cornerCurve = kCACornerCurveContinuous;
    CGFloat toggleWidth = MIN(kToggleWidth, bounds.size.width / 3);
    CGFloat dockedToggleCenterX = bounds.size.width - 6 - toggleWidth / 2;
    CGFloat expandedToggleCenterX = bounds.size.width - (SGMusicDock() ? 76 : sg_cardPlayRightOffset);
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
    if (SGMusicDock()) {
        if (!_accessories.image) _accessories.image = [UIImage systemImageNamed:@"forward.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium]];
        _accessories.tintColor = UIColor.whiteColor;
        _accessories.contentMode = UIViewContentModeCenter;
        _accessories.bounds = CGRectMake(0,0,44,44);
        _accessories.center = CGPointMake(bounds.size.width-32,CGRectGetMidY(bounds));
    } else if (sg_cardAccessoriesImage && sg_cardAccessoriesRect.size.width > 14 && sg_cardRefWidth > 100) {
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
    if (SGMusicDock()) textWidth += 6 * expandT;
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
    NSString *title = _title.text ?: @"";
    if (![_measuredTitle isEqualToString:title] || ![_measuredFont isEqual:_title.font]) {
        _measuredTitle = [title copy];
        _measuredFont = _title.font;
        _measuredWidth = ceil([title sizeWithAttributes:@{NSFontAttributeName: _measuredFont}].width);
    }
    CGFloat text = _measuredWidth;
    BOOL overflows = text > clip + 0.5 && clip > 0;
    BOOL canScroll = overflows && !UIAccessibilityIsReduceMotionEnabled();
    BOOL moves = canScroll && !sg_dockAnimating;
    // Under Reduce Motion a long title is cut with an ellipsis instead, as before.
    // Clip the same full-width title throughout the transition and at rest.
    // Only its horizontal scrolling waits for the dock to settle.
    CGRect frame = CGRectMake(0, 0, canScroll ? text : clip, height);
    NSString *key = sg_dockAnimating ? nil : [NSString stringWithFormat:@"%@|%.1f|%d|%d", title, clip, canScroll, moves];
    if (!CGRectEqualToRect(_title.frame, frame)) _title.frame = frame;
    BOOL running = [_title.layer animationForKey:@"marquee"] != nil;
    if ([key isEqualToString:_marqueeKey] && running == moves) return;
    _marqueeKey = key;
    if (running) [_title.layer removeAnimationForKey:@"marquee"];
    // The right edge fades out while a title runs on past it.
    if (canScroll) {
        CAGradientLayer *mask = (CAGradientLayer *)_titleClip.layer.mask;
        if (!mask) {
            mask = [CAGradientLayer layer];
            mask.startPoint = CGPointMake(0, 0.5);
            mask.endPoint = CGPointMake(1, 0.5);
            mask.colors = @[(id)UIColor.blackColor.CGColor, (id)UIColor.blackColor.CGColor, (id)UIColor.clearColor.CGColor];
            _titleClip.layer.mask = mask;
        }
        mask.frame = _titleClip.bounds;
        mask.locations = @[@0, @(MAX(0.5, 1 - kMarqueeFade / clip)), @1];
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
    UIImage *glyph = miniPlaybackIcon(_paused);
    _toggle.tintColor = UIColor.whiteColor;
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
    NSString *deviceText = SGMusicDock() ? @"" : (sg_cardDeviceName ?: @"");
    BOOL hasRealIcon = sg_cardDeviceIcon != nil && sg_cardDeviceIconSize.width > 4;
    NSString *renderKey = [NSString stringWithFormat:@"%@|%@|%@|%d", titleText, artistText, deviceText, hasRealIcon];
    if (![renderKey isEqualToString:_renderKey]) {
        _renderKey = renderKey;
        UIFont *titleFont = sg_cardTitleFont ?: _title.font;
        UIFont *subFont = sg_cardArtistFont ?: _artist.font;
        UIColor *muted = [UIColor colorWithWhite:1 alpha:0.72];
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
        [UIView transitionWithView:_toggle duration:SGRReduceMotion() ? 0 : 0.15
                           options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                        animations:^{ [self setPaused:paused]; } completion:nil];
    } else {
        // Upgrade fallback SF Symbol to Spotify's exact captured Play/Pause pixels as soon as captured.
        [self applyToggleGlyph];
    }
}

- (void)opened { openPlayer(); }
// The dock owns the button transform. Animate only the glyph inside it.
- (void)toggleDown { SGRAnimatePlaybackPress(_toggle.imageView, YES); }
- (void)toggleUp { SGRAnimatePlaybackPress(_toggle.imageView, NO); }
- (void)toggled {
    [self toggleUp];
    togglePlayback();
}
@end

static SGRMiniPlayer *sg_mini;
static void refreshMini(void);
static void refreshMiniContent(void);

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
    if ([sg_cardArtwork isKindOfClass:UIImageView.class] && ((UIImageView *)sg_cardArtwork).image)
        return ((UIImageView *)sg_cardArtwork).image;
    __block UIImage *image = nil;
    SGForEachView(sg_cardArtwork, ^(UIView *v) {
        if (!image && [v isKindOfClass:UIImageView.class]) image = ((UIImageView *)v).image;
    });
    if (image) return image;
    UIView *root = sgr_nowPlayingCard ?: sgr_nowPlayingRoot;
    if (root) {
        SGForEachView(root, ^(UIView *v) {
            if (image || ![v isKindOfClass:UIImageView.class]) return;
            UIImage *img = ((UIImageView *)v).image;
            if (!img) return;
            CGRect r = [root convertRect:v.bounds fromView:v];
            if (r.size.width >= 24 && r.size.width <= 64 && fabs(r.size.width - r.size.height) < 3 && r.origin.x < 60) {
                image = img;
            }
        });
    }
    if (!image && SGMusicDock() && musicControls) {
        image = musicControls.art.image;
    }
    return image;
}

static NSString *sg_thumbnailURI, *sg_thumbnailAlbumURI;
static UIImage *sg_thumbnail, *sg_prevTrackCardImage;

UIImage *SGRNowPlayingTransitionArtwork(void) {
    SPTPlayerState *state = SGPlayerState();
    UIImage *custom = customCardCover();
    if (custom) return custom;
    NSString *artworkTrack = nil;
    UIImage *artwork = SGRNowPlayingArtwork(&artworkTrack, NULL);
    NSString *uri = SGURIString(state.track.URI);
    NSDictionary *metadata = [state.track.metadata isKindOfClass:NSDictionary.class] ? state.track.metadata : nil;
    NSString *albumURI = [metadata[@"album_uri"] isKindOfClass:NSString.class] ? metadata[@"album_uri"] : nil;
    if (![uri isEqualToString:sg_thumbnailURI]) {
        BOOL sameAlbum = albumURI.length && [albumURI isEqualToString:sg_thumbnailAlbumURI];
        sg_prevTrackCardImage = sameAlbum ? nil : (cardCover() ?: sg_thumbnail);
        sg_thumbnail = nil;
        sg_thumbnailURI = [uri copy];
        sg_thumbnailAlbumURI = [albumURI copy];
    }
    if (artwork && [artworkTrack isEqualToString:uri]) return artwork;
    UIImage *thumb = cardCover();
    // Never adopt the previous track's stale card image when switching to a different album.
    if (thumb && thumb == sg_prevTrackCardImage) thumb = nil;
    if (thumb && uri.length) {
        sg_thumbnail = thumb;
        sg_prevTrackCardImage = nil;
    }
    return thumb ?: sg_thumbnail;
}

static BOOL hasTrack(void) {
    return SGPlayerState().track.trackTitle.length > 0;
}

void SGRNowPlayingBarRefresh(void) {
    UIView *containerView = sg_container.viewIfLoaded;
    if (!sg_docked && !sg_dockAnimating && containerView) {
        if (containerView.hidden) containerView.hidden = NO;
        if (containerView.alpha < 0.99) containerView.alpha = 1;
        containerView.userInteractionEnabled = YES;
    }
    if (sg_cardContent && SGIsInside(sg_cardContent, sgr_nowPlayingRoot)) restyleCardContent(sg_cardContent);
    if (SGMusicDock()) [musicControls syncArtwork:SGRNowPlayingTransitionArtwork()];
    updateMiniProgress();
    [sg_mini setNeedsLayout];
    if (!sg_dockAnimating) [sg_mini layoutIfNeeded];
    refreshMini();
}

BOOL SGRNowPlayingAvailable(void) {
    return hasTrack();
}

static void styleNowPlayingBar(UIViewController *container);
static void syncCardMetrics(UIVisualEffectView *glass, UIView *cardRoot, BOOL captureAccessories);

static void refreshMini(void) {
    if (sg_container && hasTrack() && (sg_cardGlass.hidden || (SGMusicDock() && ((UIView *)musicControls).hidden))) {
        styleNowPlayingBar(sg_container);
    }
    if (SGMusicDock()) [musicControls syncArtwork:SGRNowPlayingTransitionArtwork()];
    SGRMiniPlayer *mini = sg_mini;
    if (!mini) return;
    if (sg_cardGlass && !sg_dockAnimating)
        syncCardMetrics(sg_cardGlass, sgr_nowPlayingCard ?: sgr_nowPlayingRoot, NO);
    refreshMiniContent();
}

// Geometry comes from the current layout pass or the dock transition's start.
static void refreshMiniContent(void) {
    UIImage *image = SGRNowPlayingTransitionArtwork();
    if (SGMusicDock()) [musicControls syncArtwork:image];
    SGRMiniPlayer *mini = sg_mini;
    if (!mini) return;
    SPTPlayerState *state = SGPlayerState();
    NSString *title = nil, *artist = nil;
    resolveTrackText(state.track, &title, &artist);
    [mini showTitle:title artist:artist cover:image paused:state.isPaused];
}

static void togglePlayback(void) {
    id<SPTPlayer> player = SGKaraokePlayer();
    if (!player) return;
    if (SGPlayerState().isPaused) [player resume:nil];
    else [player pause:nil];
}

// Spotify resets the dock before its presentation animator asks for geometry.
// Capture the tapped view in window coordinates before forwarding that tap.
static __weak UIWindow *sg_openWindow;
static CGRect sg_openCard, sg_openCover;
static CGFloat sg_openProgress;
static UIImage *sg_openContent;
static NSString *sg_openURI;
static NSUInteger sg_openSequence;

static void clearDockOpening(void) {
    sg_openWindow = nil;
    sg_openContent = nil;
    sg_openURI = nil;
}

static void recordDockOpening(void) {
    clearDockOpening();
    SGRMiniPlayer *mini = sg_mini;
    UIWindow *window = mini.window;
    if (!window || mini.hidden || mini.alpha < 0.01 || CGRectIsEmpty(mini.bounds)) return;
    [mini layoutIfNeeded];
    if (CGRectIsEmpty(mini.cover.bounds)) return;
    sg_openWindow = window;
    sg_openCard = [mini convertRect:mini.bounds toView:window];
    sg_openCover = [mini.cover convertRect:mini.cover.bounds toView:window];
    sg_openProgress = mini.progressBar.alpha;
    sg_openURI = [SGURIString(SGPlayerState().track.URI) copy];

    // Render just the small foreground. The glass, cover and progress are live
    // during the transition and must never appear a second time in the image.
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:mini.bounds.size];
    sg_openContent = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        for (UIView *part in @[mini.titleClip, mini.artist, mini.accessories, mini.toggle]) {
            if (part.hidden || part.alpha <= 0.01 || CGRectIsEmpty(part.bounds)) continue;
            CGContextSaveGState(ctx.CGContext);
            CGContextTranslateCTM(ctx.CGContext, part.center.x, part.center.y);
            CGContextConcatCTM(ctx.CGContext, part.transform);
            CGContextTranslateCTM(ctx.CGContext, -CGRectGetMidX(part.bounds), -CGRectGetMidY(part.bounds));
            [part.layer renderInContext:ctx.CGContext];
            CGContextRestoreGState(ctx.CGContext);
        }
    }];
    NSUInteger token = ++sg_openSequence;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (sg_openSequence == token) clearDockOpening();
    });
}

BOOL SGRConsumeDockOpening(UIView *host, CGRect *card, CGRect *artwork,
                           CGFloat *radius, UIImage **contents, CGFloat *progressAlpha) {
    UIWindow *window = sg_openWindow;
    BOOL valid = window && window == host.window && sg_openContent &&
                 [sg_openURI isEqualToString:SGURIString(SGPlayerState().track.URI)];
    if (valid) {
        *card = [host convertRect:sg_openCard fromView:window];
        *artwork = [host convertRect:sg_openCover fromView:window];
        *radius = MIN(kCardRadius, sg_openCard.size.height / 2);
        *contents = sg_openContent;
        *progressAlpha = sg_openProgress;
    }
    clearDockOpening();
    return valid;
}

// A tap on the pill is the card's own: Spotify's tap recognizer sits on the card or on a view around it, and is fired
// from the card outwards so the play button's own recognizer is never reached.
static void openPlayer(void) {
    recordDockOpening();
    UIView *stop = sg_container.viewIfLoaded;
    for (UIView *v = sgr_nowPlayingCard ?: sg_cardArtwork; v; v = v.superview) {
        if (SGRFireTapRecognizers(v)) return;
        if (v == stop) break;
    }
    clearDockOpening();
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
    BOOL trackChanged = trackURI != sg_miniTrackURI && ![trackURI isEqualToString:sg_miniTrackURI];
    BOOL pausedChanged = (state.isPaused != sg_lastWatchedPaused);
    if (pausedChanged) {
        sg_lastWatchedPaused = state.isPaused;
        sg_nativePlayIcon.image = miniPlaybackIcon(state.isPaused);
        sg_lastPlayStateChangeAt = CACurrentMediaTime();
        sg_cachedBarContentSnap = nil;
        // Re-snapshot Spotify's Play/Pause button and re-hide native labels after Spotify's pause animation.
        for (NSNumber *delay in @[@0.05, @0.18, @0.40]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (sg_cardContent && SGIsInside(sg_cardContent, sgr_nowPlayingRoot)) installMusicMini(sg_cardContent);
                if (delay.doubleValue >= 0.35) {
                    if (sg_cardGlass && !sg_docked && !sg_dockAnimating) {
                        syncCardMetrics(sg_cardGlass, sgr_nowPlayingCard ?: sgr_nowPlayingRoot, YES);
                        refreshMiniContent();
                        if (!sg_cachedBarContentSnap && !SGRPlayerIsTransitioning()) SGRNowPlayingBarContentSnapshot();
                    } else refreshMini();
                }
            });
        }
    }
    if (trackChanged) {
        sg_miniTrackURI = [trackURI copy];
        sg_miniTrackGeneration++;
        // Clear cached accessory buttons so the new track never flashes the previous track's Liked/Add icon.
        sg_cardAccessoriesImage = nil;
        sg_cardAccessoriesTrackURI = nil;
        sg_cachedBarContentSnap = nil;
    }
    NSUInteger generation = sg_miniTrackGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (refreshGeneration != sg_miniRefreshGeneration) return;
        // The queue ended with the bar minimized: the pill has nothing left to show, so the whole bar comes back.
        if (!hasTrack() && SGRTabBarMinimized()) SGRSetTabBarMinimized(NO, YES);
        if (sg_cardContent && SGIsInside(sg_cardContent, sgr_nowPlayingRoot)) installMusicMini(sg_cardContent);
        refreshMini();
    });
    if (!trackChanged) return;
    // A new track's cover and Liked/Connect button state reach the card a little after the state does.
    for (NSNumber *delay in @[@0.08, @0.3, @1, @2.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != sg_miniTrackGeneration) return;
            if (sg_cardContent && SGIsInside(sg_cardContent, sgr_nowPlayingRoot)) installMusicMini(sg_cardContent);
            if (sg_cardGlass && !sg_docked && !sg_dockAnimating) {
                syncCardMetrics(sg_cardGlass, sgr_nowPlayingCard ?: sgr_nowPlayingRoot, YES);
                refreshMiniContent();
                if (!sg_cachedBarContentSnap && delay.doubleValue >= 0.25) SGRNowPlayingBarContentSnapshot();
            } else refreshMini();
        });
    }
}
@end

static SGRMiniPlayerWatcher *sg_miniWatcher;
static id sg_artworkObserver;

static void placeMini(UIView *view, CGRect frame) {
    CGRect bounds = (CGRect){CGPointZero, frame.size};
    CGPoint center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    if (!CGRectEqualToRect(view.bounds, bounds)) view.bounds = bounds;
    if (!CGPointEqualToPoint(view.center, center)) view.center = center;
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
    if (SGMusicDock()) {
        sg_cardCoverX = 15;
        sg_cardCoverSide = SGRMiniCoverSide;
        sg_cardCoverY = (glass.bounds.size.height-SGRMiniCoverSide)/2;
        sg_cardPlayCenterY = CGRectGetMidY(glass.bounds);
        sg_cardTitleFont = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        sg_cardArtistFont = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
        sg_cardTextLeft = 54;
        sg_cardDeviceIcon = nil;
        sg_cardTitleY = CGRectGetMidY(glass.bounds)-15; sg_cardTitleH = 16;
        sg_cardArtistY = CGRectGetMidY(glass.bounds); sg_cardArtistH = 15;
        return;
    }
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
        BOOL needPlaySnap = !sg_nativePlayIcon.window;
        BOOL playStateSettled = (CACurrentMediaTime() - sg_lastPlayStateChangeAt) > 0.35;
        if ((captureAccessories || needPlaySnap) && playStateSettled
            && cardRoot.window && sg_container.viewIfLoaded.alpha > 0.5 && !sg_dockAnimating) {
            __block CGRect playRect = CGRectNull;
            __block UIImageView *nativeIcon = nil;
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
                    if ([v isKindOfClass:UIImageView.class]) nativeIcon = (UIImageView *)v;
                }
            });
            if (!CGRectIsNull(playRect)) {
                CGFloat cx = CGRectGetMidX(playRect), cy = CGRectGetMidY(playRect);
                CGFloat side = MIN(34, MAX(24, MAX(playRect.size.width, playRect.size.height) + 4));
                CGFloat clipY = MAX(2, MIN(glass.bounds.size.height - 6 - side, cy - side / 2));
                CGRect clip = CGRectMake(cx - side / 2, clipY, side, MIN(side, glass.bounds.size.height - 6));
                if (nativeIcon && nativeIcon.bounds.size.width >= 12) {
                    sg_nativePlayIcon = nativeIcon;
                    nativeIcon.tintColor = UIColor.whiteColor;
                    nativeIcon.contentMode = nativeIcon.bounds.size.height > 24 ? UIViewContentModeCenter : UIViewContentModeScaleAspectFit;
                    UIImage *icon = miniPlaybackIcon(pausedNow);
                    if (nativeIcon.image != icon) nativeIcon.image = icon;
                }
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

static SGRDockCardRenderer applyDock(BOOL animated) {
    UIView *view = sg_container.viewIfLoaded;
    UIView *host = sg_dockHost;
    UIVisualEffectView *glass = sg_cardGlass;
    if (!view || !host || !host.window || glass.superview != view) return nil;

    // Nothing is playing (or the player has not reported): there is no pill, and the card stays as Spotify has it.
    BOOL available = hasTrack();
    BOOL docked = sg_docked && available;
    SGRMiniPlayer *mini = miniPlayer();
    if (mini.superview != host) [host addSubview:mini];
    else if (host.subviews.lastObject != mini) [host bringSubviewToFront:mini];

    view.transform = CGAffineTransformIdentity;
    // The hidden card has already been measured at collapse. Avoid scanning
    // its complete hierarchy on the first frame of an expansion.
    if (!animated || docked || view.alpha > 0.5 || fabs(glass.bounds.size.width - sg_cardRefWidth) > 0.5)
        syncCardMetrics(glass, sgr_nowPlayingCard ?: sgr_nowPlayingRoot, docked);
    refreshMiniContent();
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
    if (settled) return nil;

    BOOL showProgress = progressThickness() > 0;
    updateMiniProgress();
    void (^settle)(void) = ^{
        sg_dockAnimating = NO;
        [mini resumeMarquee];
        placeMini(mini, target);
        [mini layoutIfNeeded];
        mini.accessories.alpha = SGMusicDock() && !docked ? 1 : 0;
        mini.accessories.transform = CGAffineTransformIdentity;
        mini.progressBar.alpha = showProgress && !docked ? 1 : 0;
        mini.alpha = pillAlpha;
        mini.userInteractionEnabled = docked;
        mini.hidden = !docked;
        if (!docked) {
            resetCardMarquee(sgr_nowPlayingCard ?: sgr_nowPlayingRoot);
            updateMiniProgress();
        }
        view.alpha = cardAlpha;
    };
    if (!animated || !available || CGRectIsEmpty(card) || CGRectIsEmpty(pill)) {
        [UIView performWithoutAnimation:settle];
        return nil;
    }
    sg_dockRounded = SGFlag(SGRKeyNowPlayingRoundedArtwork, YES);
    sg_dockAnimating = YES;
    [UIView performWithoutAnimation:^{
        // During expansion the real card is still transparent. Keep the
        // visible mini player responsive until it hands back its controls.
        mini.userInteractionEnabled = YES;
        [mini resumeMarquee];
        mini.hidden = NO;
        mini.alpha = 1;
        view.alpha = 0;
    }];
    return ^(CGFloat squeeze, CGFloat drop, BOOL finished) {
        if (finished) {
            settle();
            return;
        }
        // Width and height travel together. The center follows a different
        // vertical path so the cover clears the selected tab in both directions.
        CGFloat w = card.size.width + (pill.size.width - card.size.width) * squeeze;
        CGFloat h = card.size.height + (pill.size.height - card.size.height) * squeeze;
        // Compress during vertical travel, releasing at either resting shape.
        CGFloat lift = MAX(0, MIN(1, drop));
        CGFloat pressure = 4 * lift * (1 - lift);
        h -= 2.2 * pressure;
        CGFloat x = CGRectGetMidX(card) + (CGRectGetMidX(pill) - CGRectGetMidX(card)) * squeeze;
        CGFloat y = CGRectGetMidY(card) + (CGRectGetMidY(pill) - CGRectGetMidY(card)) * drop;
        placeMini(mini, CGRectMake(x - w * 0.5, y - h * 0.5, w, h));
        // Bounds changes schedule layout before commit. Let UIKit coalesce it
        // with the two live glass panes instead of flushing inside the tick.
        CGFloat alpha = SGMusicDock() ? MIN(1, MAX(0, (0.48 - squeeze) / 0.38)) : MAX(0, MIN(1, 1.0 - squeeze * 1.7));
        alpha = alpha * alpha * (3 - 2 * alpha);
        CGFloat scale = SGMusicDock() ? .48+.52*alpha : .76+.24*alpha;
        mini.accessories.alpha = (SGMusicDock() || sg_cardAccessoriesImage) ? alpha : 0;
        CGAffineTransform appear = CGAffineTransformMakeScale(scale, scale);
        if (SGMusicDock()) appear.tx = 8*(1-alpha);
        mini.accessories.transform = appear;
        mini.progressBar.alpha = showProgress ? alpha : 0;
    };
}

SGRDockCardRenderer SGRDockNowPlayingCard(BOOL docked, CGRect row, UIView *host, BOOL animated) {
    // The previous display link has stopped, including on an immediate reversal.
    sg_dockAnimating = NO;
    sg_docked = docked;
    if (!CGRectIsEmpty(row)) sg_dockRow = row;
    if (host) sg_dockHost = host;
    return applyDock(animated);
}

static void styleNowPlayingBar(UIViewController *container) {
    UIViewController *barVC = container.childViewControllers.firstObject;
    UIView *bar = barVC.viewIfLoaded ?: container.view;
    sgr_nowPlayingRoot = bar;
    sg_container = container;

    if (SGMusicDock() && bar && bar != container.view) {
        maskNativeView(bar);
    }

    UIView *card = sgr_nowPlayingCard;
    if (!card || !SGIsInside(card, bar)) card = sgr_nowPlayingCard = detectColoredCard(bar);

    container.view.layer.backgroundColor = NULL;
    SGStripBackgrounds(bar);

    CGRect bounds = container.view.bounds;
    CGRect frame = CGRectNull;
    if (SGMusicDock() && bounds.size.width >= 300 && bounds.size.height >= 44) {
        // Deterministic full-width pill geometry on cold launch so the mini-player
        // never jumps or flashes a partial contentBounds box while Spotify boots.
        CGFloat h = MIN(bounds.size.height, 56);
        frame = CGRectMake(0, MAX(0, (bounds.size.height - h) / 2), bounds.size.width, h);
    } else {
        frame = card ? SGFrameIn(card, container.view) : contentBounds(bar, container.view);
    }
    if (CGRectIsNull(frame)) return;
    frame.size.height = MIN(frame.size.height, 80);
    if (frame.size.height < 30 || frame.size.width < MAX(100, bounds.size.width * 0.65)) return;

    frame = visibleCard(frame);
    CGFloat radius = MIN(kCardRadius, frame.size.height / 2);
    if (card) {
        roundView(card, radius);
    }
    restyleCardContent(card ?: bar);

    UIVisualEffectView *glass = SGGlassFor(container.view, &kGlassKey);
    if (glass.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    static char kGlassInteractiveKey, kGlassRadiusKey;
    if (!objc_getAssociatedObject(glass, &kGlassInteractiveKey)) {
        objc_setAssociatedObject(glass, &kGlassInteractiveKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIVisualEffect *eff = glass.effect;
        if (eff && [eff respondsToSelector:@selector(setInteractive:)]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(eff, @selector(setInteractive:), YES);
            glass.effect = eff;
        }
    }
    sg_cardGlass = glass;
    if (!CGRectEqualToRect(glass.frame, frame)) glass.frame = frame;
    NSNumber *prevRadius = objc_getAssociatedObject(glass, &kGlassRadiusKey);
    if (!prevRadius || fabs(prevRadius.doubleValue - radius) > 0.25) {
        SGShapeGlass(glass, radius, NO);
        objc_setAssociatedObject(glass, &kGlassRadiusKey, @(radius), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BOOL ready = hasTrack();
    glass.hidden = !ready;
    if (SGMusicDock()) {
        mountMusicMiniOnContainer(container.view, bar, card, frame);
        UIView *controls = (UIView *)musicControls;
        if (controls) controls.hidden = !ready;
        if (sg_miniProgressView) sg_miniProgressView.hidden = (!ready || progressThickness() <= 0);
    } else {
        unmountMusicMiniOnContainer(container.view, bar, card);
    }
    // A new track can change the card's size and brings its cover; the pill follows them.
    if (sg_dockAnimating) return;
    if (sg_docked) applyDock(NO);
    else {
        if (container.view.alpha < 0.99) container.view.alpha = 1;
        container.view.userInteractionEnabled = YES;
        if (sg_mini && (!sg_mini.hidden || sg_mini.alpha > 0.01)) {
            sg_mini.hidden = YES;
            sg_mini.alpha = 0;
            sg_mini.userInteractionEnabled = NO;
        }
        syncCardMetrics(glass, card ?: bar, NO);
        refreshMiniContent();
    }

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
- (void)viewDidLoad {
    %orig;
    if (SGMusicDock()) maskNativeView(((UIViewController *)self).view);
}
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (SGMusicDock()) maskNativeView(((UIViewController *)self).view);
}
- (void)viewDidLayoutSubviews {
    %orig;
    UIViewController *parent = ((UIViewController *)self).parentViewController;
    if ([NSStringFromClass(parent.class) containsString:@"NowPlayingBarContainer"]) styleNowPlayingBar(parent);
}
%end

%hook _TtC18NowPlaying_BarImpl25BarCoverArtViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (SGMusicDock()) [musicControls syncArtwork:SGRNowPlayingTransitionArtwork()];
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
        if (!SGRPlayerIsTransitioning()) SGRNowPlayingBarRefresh();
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
