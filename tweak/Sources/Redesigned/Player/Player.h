#import <UIKit/UIKit.h>

// Both compact transition hooks must leave gesture-driven presentations to Spotify.
FOUNDATION_EXPORT BOOL SGRNativePlayerOpening(id<UIViewControllerContextTransitioning> context);
FOUNDATION_EXPORT BOOL SGRPlayerMorphActive(void);

@class SGRArtworkField;
@class SGModSection;

// The field behind the player.
#define SGRKeyPlayerStyle @"qiwi.player.style"
BOOL SGRMusicStyle(void);
UIColor *SGRMusicVibrantColor(CGFloat alpha);
void SGRApplyMusicVibrancy(CALayer *layer);
void SGRRefreshLyricPreviews(void);
BOOL SGRUseArtistLyricPreview(void);
// Use the same playing size in the cover carousel and the row layout.
// On a short screen the gap above the title limits the square first.
static inline CGFloat SGMusicArtSide(CGSize screen, CGFloat top) {
    CGFloat side = screen.width - 2*round(screen.width*.06);
    return screen.height >= 700 && screen.height > screen.width ?
        MIN(side, MAX(1, floor(screen.height*.591 - 36 - top))) : side;
}
UIView *SGMusicMakeQueue(void);
BOOL SGMusicQueueOpen(void);
void SGMusicToggleQueue(void);
void SGMusicOpenNativeQueue(void);
void SGMusicQueueIndicator(BOOL on);
#define SGRKeyPlayerBackground (SGRMusicStyle() ? @"qiwi.player.music.background" : @"spotifyglass.redesign.player.background")
#define SGRKeyPlayerAnimatedFallback @"spotifyglass.redesign.player.animatedFallback"
typedef NS_ENUM(NSInteger, SGRPlayerBackgroundKind) {
    SGRPlayerBackgroundStill,
    SGRPlayerBackgroundColours,
    SGRPlayerBackgroundFluid,
    SGRPlayerBackgroundAnimated,
    SGRPlayerBackgroundVisualiser,
    SGRPlayerBackgroundFill,
};
SGRPlayerBackgroundKind SGRPlayerBackground(void);
SGRPlayerBackgroundKind SGRPlayerAnimatedFallback(void);
NSArray<NSString *> *SGRPlayerBackgroundNames(void);

#define SGRKeyPlayerBackdropOpacity @"spotifyglass.redesign.player.backdropOpacity"
#define SGRKeyPlayerFillOpacity @"spotifyglass.redesign.player.fillOpacity"
#define SGRKeyPlayerFluidOpacity @"spotifyglass.redesign.player.fluidOpacity"
#define SGRKeyPlayerCanvasBlurOpacity @"spotifyglass.redesign.player.canvasBlurOpacity"
#define SGRKeyPlayerLyricsBlurOpacity @"spotifyglass.redesign.player.lyricsBlurOpacity"
#define SGRKeyPlayerVisualiserBlurOpacity @"spotifyglass.redesign.player.visualiserBlurOpacity"
extern NSNotificationName const SGRPlayerBlurOpacityDidChangeNotification;
void SGRPlayerApplyBackgroundToField(SGRArtworkField *field, SGRPlayerBackgroundKind kind);

#define SGRKeyPlayerMotion @"spotifyglass.redesign.player.movingBackground"
#pragma mark - the ⋯ menu (PlayerMenu.x)

#define SGRKeyPlayerHeaderGlass @"spotifyglass.redesign.player.headerGlass"
BOOL SGRPlayerHeaderGlassEnabled(void);
#define SGRKeyPlayerMenuDarkFilm @"spotifyglass.redesign.player.menuDarkFilm"
void SGRPlayerMenuWatchMoreButton(UIView *button);
void SGRPlayerMenuWatch(UIView *button);
void SGRPlayerMenuAnchor(UIView *anchor);
void SGRPlayerMenuDetach(UIView *anchor);
NSArray<UIMenuElement *> *SGRPlayerNativeItems(void);
#define SGRKeyInlineLyrics @"qiwi.music.inlineLyricsOptIn"
CGFloat SGRLayoutTrackActions(UIView *host, UIView *title, BOOL expanded);
BOOL SGRPlayerHasBanAction(void);
void SGRPlayerTriggerBanAction(void);
void SGRPlayerHeaderRefreshGlass(BOOL resetEffect);
void SGRPlayerHeaderCoverButton(UIView *button, BOOL covered);
void SGRPlayerMixPillRefreshGlass(void);

// The field behind the player, nil until the player has laid out once (PlayerField.x).
SGRArtworkField *SGRPlayerField(void);
void SGRPlayerHoldField(void);

#pragma mark - the cover (PlayerArtwork.x)

// The sideways list of covers behind the player, nil until one has laid out.
UIView *SGRPlayerCoverList(void);
CGRect SGRPlayerCoverFrameIn(UIView *host);
CGRect SGRPlayerArtworkAreaIn(UIView *host);
void SGRPlayerSetCoverHidden(BOOL hidden);
CGFloat SGRPlayerCoverScale(void);

#pragma mark - the lyrics in the player (PlayerLyrics.x)

// Allow the lyrics screen to rotate into its two-column landscape layout.
#define SGRKeyLandscapeLyrics @"spotifyglass.redesign.landscapeLyrics"
void SGRPlayerLyricsOrientationChanged(void);
void SGRPlayerForceLandscapeLyrics(void);

// Whether the playing track has lyrics the player can show.
BOOL SGRPlayerLyricsAvailable(void);
// Whether the player is showing them.
BOOL SGRPlayerLyricsOpen(void);
// Shows them, or puts the cover back; does nothing when there are none to show.
void SGRPlayerToggleLyrics(void);
void SGRPlayerLyricsChanged(void);
#define SGRKeyLyricsAutoHide @"spotifyglass.redesign.lyrics.autoHide"
#define SGRKeyLyricsLandscapeAutoHide @"spotifyglass.redesign.lyrics.landscapeAutoHide"
#define SGRKeyPlayerAllowAutoLock @"spotifyglass.redesign.player.allowAutoLock"
#define SGRKeyPlayerVolumeMatchSlider @"spotifyglass.redesign.player.volume.matchSlider"
#define SGRKeyPlayerKaraokeButton @"spotifyglass.redesign.player.karaokeButton"
#define SGRKeyPlayerTranslateButton @"spotifyglass.redesign.player.translateButton"

// The system volume slider below the player controls.
#define SGRKeyPlayerVolume @"spotifyglass.redesign.player.volume"
#define SGRKeyHidePlayerVolume @"spotifyglass.redesign.player.hideVolume"
#define SGRKeyHidePlayerVolumeThumb @"spotifyglass.redesign.player.hideVolumeThumb"
BOOL SGRPlayerVolumeOn(void);
BOOL SGRPlayerPlaceVolume(UIView *stack, UIView *controls, UIView *row, CGFloat margin);
void SGRPlayerRefreshFooterLayout(void);
void SGRPlayerAlignMusicCover(void);
void SGRPlayerAlignMusicCoverIn(UIView *host);
// PlayerLyrics.x: whether the lyrics fade holds the given bottom-stack view; while it does,
// the lyrics own that view's alpha and the player's own layout passes leave it be.
BOOL SGRLyricsFadedView(UIView *view);

// The cover's color may tint the player's controls.
#define SGRKeyPlayerFollowsCover @"spotifyglass.redesign.player.followsCover"
BOOL SGRPlayerFollowsCover(void);
void SGRPlayerSetCoverAccent(UIColor *cover);
void SGRPlayerPaintCover(UIView *stack);

// Landscape lyrics take over the player when enabled.
#define SGRKeyLyricsLandscape @"spotifyglass.redesign.lyrics.landscape"
void SGRPlayerShowLandscape(BOOL show);

void SGRPlayerMotionLyricsChanged(void);
BOOL SGRPlayerMotionLyricsBlurEnabled(void);
void SGRPlayerMotionSetLyricsBlurEnabled(BOOL enabled);
void SGRPlayerMotionFieldLaidOut(void);
void SGRPlayerMotionCoverLaidOut(void);
BOOL SGRPlayerMotionShowing(void);
// An animated backdrop replaces the full-sized album cover.
BOOL SGRPlayerUsesFullCover(void);
void SGRPlayerMotionOpening(uint64_t session, BOOL opening);
UIView *SGRPlayerMotionPreview(void (^arrived)(void));
CGFloat SGRPlayerClipDim(CGFloat luminance, BOOL contrast, BOOL lyrics);

BOOL SGRPlayerVisualiserShowing(void);
void SGRPlayerVisualiserUpdate(void);
UIView *SGRPlayerVisualiserPreview(void);
void SGRPlayerMenuSetBackground(SGRPlayerBackgroundKind kind);

void SGRPlayerVanish(UIView *view);
void SGRAnimatePlaybackPress(UIView *glyph, BOOL down);

UIViewController *SGRPlayerSettingsPage(NSArray<SGModSection *> *more);
