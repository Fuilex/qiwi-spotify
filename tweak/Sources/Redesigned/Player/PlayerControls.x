// Player redesign: previous, play and next as bare glyphs, the way the Music app draws them, and the
// timestamps under the slider in digits of one width, so they stop twitching every second.
//
// The glyphs are drawn over Spotify's controls rather than instead of them: each button keeps its
// action, its enabled state, its accessibility and the Gestures zones around it, and the glyph takes no
// touches. Previous and next get theirs inside the button's content view, so the button's own press
// and disabled look carry over; Spotify's icon under it goes transparent on every pass (SPTEncoreIconView
// is a Swift class, which SGRSuppress cannot keep). Play loses its white disc, a plain UIImageView the
// size of the button, which SGRSuppress keeps transparent, and the glyph over it follows the player's state.
//
// Tree (trees/clean/player/01.txt): PlaybackControlsElementsUnit's view holds
// id=SPTNowPlayingPreviousTrackButton 56x56 > UIView > StackView > StackView > SPTEncoreIconView (:257),
// id=SPTNowPlayingPlayButton (PlayButtonView 64x64, :266) > CondensedButton (a UIButton,
// objc-meta-Spotify.txt:207312) > UIImageView 64x64 and a hidden SpinnerView, next to a hidden UIView
// holding a UIImageView (:277), and id=SPTNowPlayingNextTrackButton. DurationElementUnit's view holds
// id=now-playing-time-take-label and id=now-playing-time-remaning-label, SPTEncoreLabels whose UILabel
// is id=...-internal (:227). The sticky header has a play button of its own (:492), which a search
// inside the unit's view never reaches.
#import <UIKit/UIGestureRecognizerSubclass.h>
#import "Core/SGCore.h"
#import "Core/SGMotionRate.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Player.h"

static const CGFloat kSkipGlyphSize = 32, kPlayGlyphSize = 44;
// A spinner that is still up this long after a state change is buffering, not a track starting.
static const NSTimeInterval kSpinnerCheck = 0.6;

// After a tap the glyph shows what the tap asked for, and a state still saying the opposite is taken for
// one sent before the player caught up, for this long; after it the player's word is final.
static const NSTimeInterval kTapTrust = 1.2;

static char kPreviousKey, kNextKey, kPlayKey, kGlyphKey, kTargetBoundKey, kTakeKey, kRemainingKey;
static NSHashTable<UIView *> *sg_playViews;
static CFTimeInterval sg_tappedUntil;
static CFTimeInterval sg_lastTapEvent;
static BOOL sg_tappedPaused;
static __weak UIView *sg_controlsHost;
static __weak SGRGlyphView *sg_pressedGlyph;
static BOOL sg_pressedTargetPaused;

// The glyph follows the finger. Spotify still owns playback, hit testing,
// accessibility and any haptics attached to the control.
static void pressGlyph(SGRGlyphView *glyph, BOOL down) {
    if (!glyph) return;
    if (down && sg_pressedGlyph && sg_pressedGlyph != glyph) pressGlyph(sg_pressedGlyph, NO);
    if (!down && sg_pressedGlyph != glyph) return;
    // A synchronous Spotify callback can change the icon before touch-up.
    // Keep the intent from the visible state at touch-down.
    if (down && sg_pressedGlyph != glyph)
        sg_pressedTargetPaused = ![glyph.symbol isEqualToString:@"play.fill"];
    sg_pressedGlyph = down ? glyph : nil;
    SGRAnimatePlaybackPress(glyph, down);
}

static char kPressAnimatorKey;

void SGRAnimatePlaybackPress(UIView *glyph, BOOL down) {
    if (!glyph) return;
    UIViewPropertyAnimator *old = objc_getAssociatedObject(glyph, &kPressAnimatorKey);
    if (old.isRunning) [old stopAnimation:YES];
    if (SGRReduceMotion() || !glyph.window) {
        glyph.transform = CGAffineTransformIdentity;
        objc_setAssociatedObject(glyph, &kPressAnimatorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    CGAffineTransform target = down ? CGAffineTransformMakeScale(0.86, 0.86) : CGAffineTransformIdentity;
    UIViewPropertyAnimator *anim = SGSpringAnimator(down ? 0.14 : 0.40,
                                                    down ? 0.04 : 0.24,
                                                    CGVectorMake(0, 0),
                                                    ^{ glyph.transform = target; },
                                                    nil);
    objc_setAssociatedObject(glyph, &kPressAnimatorKey, anim, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [anim startAnimation];
}

void SGRPlayerVanish(UIView *view) {
    if (!view) return;
    if (view.alpha != 0) view.alpha = 0;
    view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
}

static void logMissing(NSString *what) {
    static NSMutableSet<NSString *> *logged;
    if (!logged) logged = [NSMutableSet set];
    if ([logged containsObject:what]) return;
    [logged addObject:what];
    SGLog(@"redesign player: %@ not found, left as Spotify's", what);
}

static SGRGlyphView *glyphFor(UIView *owner, NSString *symbol, CGFloat size) {
    SGRGlyphView *glyph = objc_getAssociatedObject(owner, &kGlyphKey);
    if (!glyph) {
        glyph = [[SGRGlyphView alloc] initWithSymbol:symbol pointSize:size weight:UIImageSymbolWeightRegular];
        objc_setAssociatedObject(owner, &kGlyphKey, glyph, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return glyph;
}

// Centered by the autoresizing mask as well as here: the unit lays out before the buttons in its row
// have a size, so a center set then is the middle of nothing, (0, 0), and no later pass of the unit's
// comes to move it (trees/continuous/1.txt, 2026-09-17: glyphs at {-23.7, -14.7} in 56pt buttons).
static void keepOnTop(UIView *view, UIView *host) {
    if (view.superview != host) {
        view.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
                              | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        [host addSubview:view];
    } else if (host.subviews.lastObject != view) {
        [host bringSubviewToFront:view];
    }
    view.center = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds));
}

#pragma mark - previous and next

static void skipGlyph(UIView *host, NSString *identifier, const void *findKey, NSString *symbol) {
    UIView *button = SGRFindByIdentifier(host, identifier, findKey);
    UIView *content = button.subviews.firstObject;
    if (!content) {
        logMissing(identifier);
        return;
    }
    static Class icon;
    if (!icon) icon = NSClassFromString(@"SPTEncoreIconView");
    BOOL portraitMusic = SGRMusicStyle() && host.bounds.size.width > 270 && button.superview &&
        (!host.window || host.window.bounds.size.height >= host.window.bounds.size.width);
    if (portraitMusic) {
        // Keep the tap target centered on its glyph. Leave room for the
        // outer controls when Spotify supplies a compact layout.
        CGFloat fraction = [symbol isEqualToString:@"backward.fill"] ? .235 : .765;
        if (host.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft)
            fraction = 1 - fraction;
        CGFloat delta = round(host.bounds.size.width * fraction) - CGRectGetMidX(SGFrameIn(button, host));
        if (fabs(delta) > .25 && fabs(delta) < 32) {
            CGAffineTransform placement = button.transform;
            placement.tx += delta;
            button.transform = placement;
        }
    } else if (SGRMusicStyle() && !CGAffineTransformIsIdentity(button.transform)) {
        button.transform = CGAffineTransformIdentity;
    }
    SGRGlyphView *glyph = glyphFor(button, symbol, SGRMusicStyle() ? 29 : kSkipGlyphSize);
    SGForEachView(content, ^(UIView *view) {
        if (view != glyph && [view isKindOfClass:icon]) SGRPlayerVanish(view);
    });
    keepOnTop(glyph, content);
}

#pragma mark - play

static BOOL spinnerShowing(UIButton *button) {
    for (UIView *sub in button.subviews) {
        if (!sub.hidden && sub.alpha > 0.01 && [NSStringFromClass(sub.class) containsString:@"SpinnerView"]) return YES;
    }
    return NO;
}

static NSString *symbolFor(BOOL paused) {
    return paused ? @"play.fill" : @"pause.fill";
}

static UIButton *playButtonIn(UIView *play) {
    for (UIView *sub in play.subviews) {
        if ([sub isKindOfClass:UIButton.class]) return (UIButton *)sub;
    }
    return nil;
}

static NSArray<UIView *> *livePlayViews(void) {
    return sg_playViews ? sg_playViews.allObjects : @[];
}

static void refreshPlayGlyph(BOOL animated) {
    SPTPlayerState *state = SGPlayerState();
    if (!state) return;
    CFTimeInterval now = CACurrentMediaTime();
    BOOL useTapped = NO;
    if (now < sg_tappedUntil) {
        if (state.isPaused != sg_tappedPaused) useTapped = YES;
        else sg_tappedUntil = 0;
    }
    NSString *targetSymbol = symbolFor(useTapped ? sg_tappedPaused : state.isPaused);
    for (UIView *play in livePlayViews()) {
        SGRGlyphView *glyph = objc_getAssociatedObject(play, &kGlyphKey);
        UIButton *button = playButtonIn(play);
        if (!glyph) continue;
        glyph.alpha = (button && spinnerShowing(button)) ? 0 : 1;
        if (!glyph.alpha || !button.window) pressGlyph(glyph, NO);
        [glyph setSymbol:targetSymbol animated:animated && glyph != sg_pressedGlyph];
        if (button) keepOnTop(glyph, button);
    }
}

// The player's state reaches the glyph a beat after the tap (the request goes through the player core
// and comes back as a state), which read as a slow button; Spotify's own disc turns at the touch. So the
// glyph turns at the touch too, to the opposite of what it shows, and the state settles it after.
static void playTappedFor(UIView *play) {
    CFTimeInterval now = CACurrentMediaTime();
    // Both UIControlEventTouchUpInside and PlayButtonView.uiButtonTapped can fire for one press; dedupe.
    if (now - sg_lastTapEvent < 0.08) return;
    SGRGlyphView *glyph = play ? objc_getAssociatedObject(play, &kGlyphKey) : nil;
    if (!glyph) {
        for (UIView *candidate in livePlayViews()) {
            SGRGlyphView *g = objc_getAssociatedObject(candidate, &kGlyphKey);
            if (g && g.window) { glyph = g; break; }
        }
    }
    if (!glyph || glyph.alpha == 0) return;
    sg_lastTapEvent = now;
    sg_tappedPaused = glyph == sg_pressedGlyph ? sg_pressedTargetPaused
                                                : ![glyph.symbol isEqualToString:@"play.fill"];
    sg_tappedUntil = now + kTapTrust;
    NSString *target = symbolFor(sg_tappedPaused);
    for (UIView *p in livePlayViews()) {
        SGRGlyphView *g = objc_getAssociatedObject(p, &kGlyphKey);
        if (g && g == sg_pressedGlyph) {
            // Already compressed by touch-down. Crossfade the glyph without
            // the extra scale impulse used for external playback changes.
            if (!SGRReduceMotion() && g.window) {
                CATransition *fade = [CATransition animation];
                fade.type = kCATransitionFade;
                fade.duration = 0.13;
                [g.layer addAnimation:fade forKey:@"sg.play.symbol"];
            }
            [g setSymbol:target animated:NO];
        } else if (g) {
            [g setSymbol:target animated:YES];
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kTapTrust * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ refreshPlayGlyph(YES); });
}

@interface SGRPlayerControlsWatcher : NSObject <SGPlayerStateObserver>
- (void)playButtonPressed:(UIButton *)sender;
- (void)playTouchBegan:(UIButton *)sender;
- (void)playTouchEntered:(UIButton *)sender;
- (void)playTouchCancelled:(UIButton *)sender;
@end

static SGRPlayerControlsWatcher *sg_controlsWatcher;

static void playGlyph(UIView *host) {
    UIView *play = SGRFindByIdentifier(host, @"SPTNowPlayingPlayButton", &kPlayKey);
    if (!play) {
        logMissing(@"SPTNowPlayingPlayButton");
        return;
    }
    // Before the player has reported a state the glyph could only guess, so the disc stays.
    SPTPlayerState *state = SGPlayerState();
    if (!state) return;
    UIButton *button = nil;
    for (UIView *sub in play.subviews) {
        if ([sub isKindOfClass:UIButton.class]) button = (UIButton *)sub;
    }
    UIImageView *disc = nil;
    for (UIView *sub in button.subviews) {
        if ([sub isKindOfClass:UIImageView.class] && ![sub isKindOfClass:SGRGlyphView.class]
            && CGSizeEqualToSize(sub.bounds.size, button.bounds.size)) disc = (UIImageView *)sub;
    }
    if (!disc) {
        logMissing(@"the play button's disc");
        return;
    }
    SGRSuppress(disc);
    // The holder Spotify crossfades a snapshot of the disc in when play turns to pause.
    for (UIView *sub in play.subviews) {
        if (object_getClass(sub) != UIView.class) continue;
        for (UIView *image in sub.subviews) {
            if ([image isKindOfClass:UIImageView.class]) SGRSuppress(image);
        }
    }

    // Inside the button, over the disc it replaces, so it follows the button's own press.
    SGRGlyphView *glyph = glyphFor(play, symbolFor(state.isPaused), SGRMusicStyle() ? 44 : kPlayGlyphSize);
    keepOnTop(glyph, button);
    if (!objc_getAssociatedObject(button, &kTargetBoundKey) && sg_controlsWatcher) {
        objc_setAssociatedObject(button, &kTargetBoundKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [button addTarget:sg_controlsWatcher action:@selector(playTouchBegan:) forControlEvents:UIControlEventTouchDown];
        [button addTarget:sg_controlsWatcher action:@selector(playTouchEntered:) forControlEvents:UIControlEventTouchDragEnter];
        [button addTarget:sg_controlsWatcher action:@selector(playTouchCancelled:)
          forControlEvents:UIControlEventTouchDragExit | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [button addTarget:sg_controlsWatcher action:@selector(playButtonPressed:) forControlEvents:UIControlEventTouchUpInside];
    }
    if (!sg_playViews) sg_playViews = [NSHashTable weakObjectsHashTable];
    [sg_playViews addObject:play];
    refreshPlayGlyph(NO);

    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: play glyph over %@ (disc %@ suppressed), spinner %@", NSStringFromClass(play.class), NSStringFromClass(disc.class), spinnerShowing(button) ? @"showing" : @"hidden"); });
}

%hook _TtC20NowPlaying_ModesImpl28PlaybackControlsElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host) return;
    // The unit lays out before its row does, and the glyphs are centered on the buttons in it.
    [SGRowIn(host) layoutIfNeeded];
    sg_controlsHost = host;
    skipGlyph(host, @"SPTNowPlayingPreviousTrackButton", &kPreviousKey, @"backward.fill");
    skipGlyph(host, @"SPTNowPlayingNextTrackButton", &kNextKey, @"forward.fill");
    playGlyph(host);
    // The row may replace its edge glyphs asynchronously after a state update.
    // Keep a stable aperture on the parent, including during lyrics transitions.
    static char apertureKey;
    CALayer *aperture = objc_getAssociatedObject(host,&apertureKey);
    BOOL compactQueue = SGRMusicStyle() && host.bounds.size.width > 270 &&
        host.window.bounds.size.height >= 700 && host.window.bounds.size.height > host.window.bounds.size.width;
    if (compactQueue && (!host.layer.mask || host.layer.mask == aperture)) {
        if (!aperture) {
            aperture = [CALayer layer];
            aperture.backgroundColor = UIColor.blackColor.CGColor;
            objc_setAssociatedObject(host,&apertureKey,aperture,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        aperture.frame = CGRectInset(host.bounds,round(host.bounds.size.width*.145),-40);
        host.layer.mask = aperture;
        [CATransaction commit];
    } else if (aperture && host.layer.mask == aperture) host.layer.mask = nil;
    if (SGRMusicStyle() && host.bounds.size.width > 270 && host.window &&
        host.window.bounds.size.height > 0) {
        BOOL queueAvailable = host.window.bounds.size.height >= 700 && host.window.bounds.size.height > host.window.bounds.size.width;
        SGForEachView(host, ^(UIView *v) {
            if (v.bounds.size.width > 85 || v.bounds.size.width < 8) return;
            BOOL actionable = [v isKindOfClass:UIControl.class];
            NSString *key = [NSString stringWithFormat:@"%@ %@ %@", v.accessibilityIdentifier ?: @"", NSStringFromClass(v.class), v.accessibilityLabel ?: @""].lowercaseString;
            CGFloat x = CGRectGetMidX(SGFrameIn(v,host)) / host.bounds.size.width;
            if ([key containsString:@"shuffle"] || [key containsString:@"repeat"] ||
                [key containsString:@"повтор"] || [key containsString:@"перемеш"] || (actionable && (x < .135 || x > .865))) {
                static char movedKey;
                NSNumber *previous = objc_getAssociatedObject(v,&movedKey);
                if (queueAvailable) {
                    if (!previous) objc_setAssociatedObject(v,&movedKey,@(v.alpha),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    v.alpha = 0;
                } else if (previous) {
                    v.alpha = previous.doubleValue;
                    objc_setAssociatedObject(v,&movedKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
        });
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    if ([sg_pressedGlyph isDescendantOfView:((UIViewController *)self).viewIfLoaded])
        pressGlyph(sg_pressedGlyph, NO);
}
%end

@implementation SGRPlayerControlsWatcher

- (void)playTouchBegan:(UIButton *)sender {
    // A second real touch may arrive inside the duplicate-callback window.
    sg_lastTapEvent = 0;
    [self playTouchEntered:sender];
}

- (void)playTouchEntered:(UIButton *)sender {
    SGRGlyphView *glyph = objc_getAssociatedObject(sender.superview, &kGlyphKey);
    if (glyph.alpha > 0 && !spinnerShowing(sender)) pressGlyph(glyph, YES);
}

- (void)playTouchCancelled:(UIButton *)sender {
    pressGlyph(objc_getAssociatedObject(sender.superview, &kGlyphKey), NO);
}

- (void)playButtonPressed:(UIButton *)sender {
    playTappedFor(sender.superview);
    [self playTouchCancelled:sender];
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    // The first state can land after the controls laid out, which left the disc for want of one.
    if (!livePlayViews().count) [sg_controlsHost setNeedsLayout];
    refreshPlayGlyph(YES);
    // Spotify raises its spinner a moment after a state says loading, and drops it a moment after.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSpinnerCheck * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ refreshPlayGlyph(YES); });
}

@end

#pragma mark - times

static __weak UILabel *sg_takeTimeLabel, *sg_remainingTimeLabel;

static void styleTimeLabel(UILabel *label) {
    if (!label) return;
    if (SGRMusicStyle()) {
        UIFont *font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
        UIColor *ink = SGRMusicVibrantColor(0.50);
        SGRMonospacedDigitsStyle(label, font, ink);
        SGRApplyMusicVibrancy(label.layer);
    } else {
        SGRMonospacedDigitsStyle(label, nil, nil);
    }
}

static UILabel *monospaced(UIView *host, NSString *identifier, const void *findKey) {
    UILabel *label = (UILabel *)SGRFindByIdentifier(host, identifier, findKey);
    if (![label isKindOfClass:UILabel.class]) {
        logMissing(identifier);
        return nil;
    }
    styleTimeLabel(label);
    return label;
}

// The action the play button's own UIButton sends (objc-methods.txt: -[PlayButtonView uiButtonTapped]).
// Only the player's button turns the glyph: the sticky header and every page with a play button of
// its own use the same class.
%hook _TtC28EncoreConsumerMobile_BaseKit14PlayButtonView
- (void)uiButtonTapped {
    %orig;
    if (!objc_getAssociatedObject(self, &kGlyphKey)) return;
    playTappedFor((UIView *)self);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: play glyph turned at the tap"); });
}
%end

#pragma mark - tap to seek

// Spotify's slider only drags. A tap in the band around it seeks: anywhere across the duration unit's height,
// up to kSeekReach past either end of the bar, moving at most kSeekSlop and lifting within kSeekLongest. A tap
// on the thumb is the thumb's, and a tap on a time is Spotify's, which turns the remaining time into the length.
static const CGFloat kSeekReach = 12, kSeekSlop = 10, kThumbSlop = 6;
static const NSTimeInterval kSeekLongest = 0.5;
// The tap is played to the slider as a short drag, so Spotify's unit seeks the way it does at the end of one.
// Meanwhile the slider says it is still tracking, until the player's position is this near the place tapped or
// for this long at most, so the unit does not put the thumb back to the old place first. A drag that did not
// seek by kSeekCheck is seeked directly.
static const NSInteger kSeekNear = 1500;
static const NSTimeInterval kSeekHold = 2, kSeekCheck = 1;

static char kSliderKey, kSeekTapKey, kTakeTimeKey, kRemainingTimeKey;
static __weak UISlider *sg_seekSlider, *sg_playerSlider;
static NSInteger sg_seekTarget;
static CFTimeInterval sg_seekHeldUntil;

static CGFloat thumbCentre(UISlider *slider, float value) {
    CGRect bounds = slider.bounds;
    return CGRectGetMidX([slider thumbRectForBounds:bounds trackRect:[slider trackRectForBounds:bounds] value:value]);
}

// Where along the song a point on the slider is, over the thumb's travel rather than the slider's width, so
// either end of the bar is the song's start or end exactly.
CGFloat SGRSeekShareAt(UISlider *slider, CGPoint point) {
    CGFloat start = thumbCentre(slider, slider.minimumValue), end = thumbCentre(slider, slider.maximumValue);
    if (end - start < 1) return NAN;
    return MIN(1, MAX(0, (point.x - start) / (end - start)));
}

// Whether a tap at `point` in the duration unit's view seeks.
BOOL SGRSeekTapLands(UIView *unit, UISlider *slider, CGPoint point) {
    if (!slider.window || !slider.enabled || ![slider isDescendantOfView:unit] || !CGRectContainsPoint(unit.bounds, point)) return NO;
    CGRect bar = [unit convertRect:slider.bounds fromView:slider];
    if (point.x < CGRectGetMinX(bar) - kSeekReach || point.x > CGRectGetMaxX(bar) + kSeekReach) return NO;
    CGRect bounds = slider.bounds;
    CGRect thumb = [slider thumbRectForBounds:bounds trackRect:[slider trackRectForBounds:bounds] value:slider.value];
    if (CGRectContainsPoint(CGRectInset([unit convertRect:thumb fromView:slider], -kThumbSlop, -kThumbSlop), point)) return NO;
    for (UIView *time in @[SGRFindByIdentifier(unit, @"now-playing-time-take-label", &kTakeTimeKey) ?: NSNull.null,
                           SGRFindByIdentifier(unit, @"now-playing-time-remaning-label", &kRemainingTimeKey) ?: NSNull.null]) {
        if ([time isKindOfClass:UIView.class] && !time.hidden && CGRectContainsPoint([unit convertRect:time.bounds fromView:time], point)) return NO;
    }
    return YES;
}

static BOOL seekHeld(void) {
    if (!sg_seekHeldUntil) return NO;
    NSInteger at = SGKaraokePositionMs();
    if (CACurrentMediaTime() < sg_seekHeldUntil && (at < 0 || labs(at - sg_seekTarget) >= kSeekNear)) return YES;
    sg_seekHeldUntil = 0;
    return NO;
}

// Whether Spotify listens to the slider's control events, which is how a played drag reaches it.
static BOOL listensToSlider(UISlider *slider) {
    __block BOOL listens = NO;
    [slider enumerateEventHandlers:^(UIAction *action, id target, SEL selector, UIControlEvents events, BOOL *stop) {
        if (events & (UIControlEventTouchUpInside | UIControlEventValueChanged)) listens = *stop = YES;
    }];
    return listens;
}

static void seekTo(UISlider *slider, CGFloat share) {
    SPTPlayerState *state = SGPlayerState();
    if (!state || state.duration <= 0 || isnan(share)) return;
    NSInteger ms = (NSInteger)(share * state.duration * 1000);
    SGPlayFeedback(SGFeedbackSkip);
    BOOL played = listensToSlider(slider);
    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"redesign player: a tap seeks to %.3f of the song, %@", share, played ? @"played to the slider as a drag" : @"directly (nothing listens to the slider)");
    if (!played) {
        SGKaraokeSeek(ms);
        return;
    }
    [slider setValue:slider.minimumValue + share * (slider.maximumValue - slider.minimumValue) animated:NO];
    sg_seekSlider = slider;
    sg_seekTarget = ms;
    sg_seekHeldUntil = CACurrentMediaTime() + kSeekHold;
    [slider sendActionsForControlEvents:UIControlEventTouchDown];
    [slider sendActionsForControlEvents:UIControlEventValueChanged];
    [slider sendActionsForControlEvents:UIControlEventTouchUpInside];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSeekCheck * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSInteger at = SGKaraokePositionMs();
        if (sg_seekTarget != ms || at < 0 || labs(at - ms) < kSeekNear) return;
        SGLog(@"redesign player: the played drag did not seek (at %ld ms, not %ld), seeking directly", (long)at, (long)ms);
        sg_seekHeldUntil = 0;
        SGKaraokeSeek(ms);
    });
}

// A recognizer of its own rather than a tap: UIKit lets a slider keep a single tap from a tap recognizer
// over it, and the band reaches past the slider.
@interface SGRSeekTap : UIGestureRecognizer
@property (nonatomic, weak) UISlider *slider;
@end

@implementation SGRSeekTap {
    CGPoint _start;
    CFTimeInterval _began;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UIView *unit = self.view;
    UITouch *touch = touches.anyObject;
    CGPoint point = [touch locationInView:unit];
    if (touches.count > 1 || [event touchesForGestureRecognizer:self].count > 1 || !SGRSeekTapLands(unit, self.slider, point)) {
        self.state = UIGestureRecognizerStateFailed;
        return;
    }
    _start = point;
    _began = CACurrentMediaTime();
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint point = [touches.anyObject locationInView:self.view];
    if (hypot(point.x - _start.x, point.y - _start.y) > kSeekSlop) self.state = UIGestureRecognizerStateFailed;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    BOOL tap = CACurrentMediaTime() - _began <= kSeekLongest;
    self.state = tap ? UIGestureRecognizerStateEnded : UIGestureRecognizerStateFailed;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.state = UIGestureRecognizerStateFailed;
}

- (void)sgr_seek {
    UISlider *slider = self.slider;
    if (slider) seekTo(slider, SGRSeekShareAt(slider, [self.view convertPoint:_start toView:slider]));
}
@end

static void watchSlider(UIView *host) {
    UISlider *slider = (UISlider *)SGRFindByIdentifier(host, @"SPTNowPlayingSliderV2", &kSliderKey);
    if (![slider isKindOfClass:UISlider.class]) return;
    sg_playerSlider = slider;
    SGRSeekTap *tap = objc_getAssociatedObject(host, &kSeekTapKey);
    if (!tap) {
        tap = [[SGRSeekTap alloc] initWithTarget:nil action:nil];
        [tap addTarget:tap action:@selector(sgr_seek)];
        [host addGestureRecognizer:tap];
        objc_setAssociatedObject(host, &kSeekTapKey, tap, OBJC_ASSOCIATION_ASSIGN);
        SGLog(@"redesign player: a tap around the progress bar seeks");
    }
    tap.slider = slider;
    // Music's look, asked from a pass outside the slider's own layout.
    slider.minimumTrackTintColor = SGRMusicStyle() && !slider.isTracking ? SGRMusicVibrantColor(0.70) : UIColor.whiteColor;
    slider.maximumTrackTintColor = SGRMusicStyle() ? SGRMusicVibrantColor(0.24) : [UIColor colorWithWhite:1 alpha:0.24];
    slider.thumbTintColor = UIColor.clearColor;
    SGRApplyMusicVibrancy(slider.layer);
}

// Keep the track still during a drag or tap seek. Only the thumb changes.
// Tint changes stay outside layout to avoid recursive layout passes.
static const CGFloat kSeekTrackHeight = 7;

%hook _TtCO17NowPlaying_ECMKit11ProgressBar6Slider
- (BOOL)isTracking {
    return ((UISlider *)self == sg_seekSlider && seekHeld()) || %orig;
}
- (CGRect)trackRectForBounds:(CGRect)bounds {
    CGRect track = %orig;
    if (SGRMusicStyle()) {
        CGSize screen = ((UISlider *)self).window.bounds.size;
        if (screen.width > 0 && screen.width < screen.height) {
            CGFloat targetWidth = screen.width - 2 * round(screen.width * .08);
            track = CGRectInset(track, MAX(0, (track.size.width - targetWidth) / 2), 0);
        }
    }
    return CGRectMake(track.origin.x, CGRectGetMidY(track) - kSeekTrackHeight / 2,
                      track.size.width, kSeekTrackHeight);
}
- (void)didMoveToWindow {
    %orig;
    UISlider *slider = (UISlider *)self;
    slider.minimumTrackTintColor = SGRMusicStyle() && !slider.isTracking ? SGRMusicVibrantColor(0.70) : UIColor.whiteColor;
    slider.maximumTrackTintColor = SGRMusicStyle() ? SGRMusicVibrantColor(0.24) : [UIColor colorWithWhite:1 alpha:0.24];
    slider.thumbTintColor = slider.isTracking ? UIColor.whiteColor : UIColor.clearColor;
    SGRApplyMusicVibrancy(slider.layer);
}
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    BOOL began = %orig;
    if (began) {
        UISlider *slider = (UISlider *)self;
        slider.minimumTrackTintColor = SGRMusicStyle() && !slider.isTracking ? SGRMusicVibrantColor(0.70) : UIColor.whiteColor;
        slider.maximumTrackTintColor = SGRMusicStyle() ? SGRMusicVibrantColor(0.24) : [UIColor colorWithWhite:1 alpha:0.24];
        slider.thumbTintColor = UIColor.whiteColor;
        [slider setNeedsLayout];
    }
    return began;
}
- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    %orig;
    UISlider *slider = (UISlider *)self;
    slider.minimumTrackTintColor = SGRMusicStyle() ? SGRMusicVibrantColor(0.70) : UIColor.whiteColor;
    slider.thumbTintColor = UIColor.clearColor;
    [slider setNeedsLayout];
}
- (void)cancelTrackingWithEvent:(UIEvent *)event {
    %orig;
    UISlider *slider = (UISlider *)self;
    slider.minimumTrackTintColor = SGRMusicStyle() ? SGRMusicVibrantColor(0.70) : UIColor.whiteColor;
    slider.thumbTintColor = UIColor.clearColor;
    [slider setNeedsLayout];
}
%end

%hook _TtC20NowPlaying_ModesImpl19DurationElementUnit
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host) return;
    watchSlider(host);
    UILabel *taken = monospaced(host, @"now-playing-time-take-label-internal", &kTakeKey);
    UILabel *remaining = monospaced(host, @"now-playing-time-remaning-label-internal", &kRemainingKey);
    if (taken) sg_takeTimeLabel = taken;
    if (remaining) sg_remainingTimeLabel = remaining;
    // Whether Spotify's font has digits of one width shows in the descriptor's feature settings.
    if (!taken) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: monospaced times in %@ %.0fpt, features %@", taken.font.fontName, taken.font.pointSize, taken.font.fontDescriptor.fontAttributes[UIFontDescriptorFeatureSettingsAttribute]); });
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    sg_controlsWatcher = [SGRPlayerControlsWatcher new];
    SGAddPlayerStateObserver(sg_controlsWatcher);
    [NSNotificationCenter.defaultCenter addObserverForName:SGRFieldColorDidChangeNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        if (!SGRMusicStyle()) return;
        UISlider *slider = sg_playerSlider ?: sg_seekSlider;
        if (slider && !slider.isTracking) {
            slider.minimumTrackTintColor = SGRMusicVibrantColor(0.70);
            slider.maximumTrackTintColor = SGRMusicVibrantColor(0.24);
        }
        styleTimeLabel(sg_takeTimeLabel);
        styleTimeLabel(sg_remainingTimeLabel);
    }];
    SGRequireClasses(@[
        @"_TtC20NowPlaying_ModesImpl28PlaybackControlsElementsUnit",
        @"_TtC20NowPlaying_ModesImpl19DurationElementUnit",
        @"_TtC28EncoreConsumerMobile_BaseKit14PlayButtonView",
        @"SPTEncoreIconView",
        @"_TtCO17NowPlaying_ECMKit11ProgressBar6Slider",
    ]);
}
