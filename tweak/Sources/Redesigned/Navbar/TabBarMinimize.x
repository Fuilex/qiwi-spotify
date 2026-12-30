#import "Redesigned/Kit/SGMusicLook.h"
// What minimizes the glass bar and what brings it back (TabBar.x draws it, and NowPlayingBar.x docks the card): a page scrolled down by a
// finger or the fling after it, and scrolled back up or to its top (MinimizeStep.h). After the bar changes some
// other way (a tap on its circle, a tab, the player), only a new touch minimizes it again: the fling still
// running would otherwise undo the tap at once; another tab (TabBar.x);
// and the full screen player opening or closing, which takes Spotify's pictures of the bars to move with it
// and would have moved the card from the tab bar's row back up to its place above the bar.
//
// Only a page's own scroll views count: those inside Spotify's tab bar container. The player and the now
// playing bar are outside it, and a shelf scrolling sideways has nothing to scroll down.
#import "Core/SGCore.h"
#import "Navbar.h"
#import "MinimizeStep.h"
#import "Shared/Player/PlayerEvents.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"

static Class sg_containerClass;
static __weak UIScrollView *sg_page, *sg_other;
static SGRMinimizeTrack sg_track;
static BOOL sg_waitForTouch;
static CFTimeInterval sg_trackReadyAt;

static BOOL inContainer(UIView *view) {
    for (UIResponder *r = view.nextResponder; r; r = r.nextResponder) if ([r isKindOfClass:sg_containerClass]) return YES;
    return NO;
}

static void scrolled(UIScrollView *scrollView) {
    if (scrollView == sg_other || !scrollView.window) return;
    // Nothing playing: the pill has nothing to show, so the bar is never minimized (one already minimized can come back).
    if (!SGRTabBarMinimized() && !SGRNowPlayingAvailable()) return;
    if (SGRNowPlayingAvailable() && sg_trackReadyAt == 0) sg_trackReadyAt = CACurrentMediaTime();
    // Ignore cold-launch Home layout scroll adjustments before the dock & mini-player settle.
    if (!SGRTabBarMinimized() && sg_trackReadyAt > 0 && CACurrentMediaTime() - sg_trackReadyAt < 2.0) return;
    UIEdgeInsets inset = scrollView.adjustedContentInset;
    CGFloat top = -inset.top, bottom = scrollView.contentSize.height + inset.bottom - scrollView.bounds.size.height;
    CGFloat offset = scrollView.contentOffset.y;

    // Status-bar tap or programmatic scroll-to-top always expands the bar (even when not tracking/decelerating).
    if (!scrollView.isTracking && !scrollView.isDecelerating) {
        if (scrollView == sg_page && SGRTabBarMinimized() && offset <= top + 10) {
            sg_track = (SGRMinimizeTrack){offset, false};
            SGRSetTabBarMinimized(NO, YES);
        }
        return;
    }

    // Ignore horizontal shelves, carousels, and short nested scroll views before touching sg_page/sg_track.
    if (bottom - top < kSGRMinimizeRange) return;
    if (scrollView.bounds.size.height < scrollView.window.bounds.size.height * 0.45) return;
    if (scrollView != sg_page) {
        if (!inContainer(scrollView)) {
            sg_other = scrollView;
            return;
        }
        sg_page = scrollView;
        // Landing at the top of a newly opened page expands the dock bar like Apple Music.
        if (SGRTabBarMinimized() && offset <= top + 12) {
            sg_track = (SGRMinimizeTrack){offset, false};
            sg_waitForTouch = NO;
            SGRSetTabBarMinimized(NO, YES);
            return;
        }
        sg_track = (SGRMinimizeTrack){offset, SGRTabBarMinimized()};
    }
    // The bar changed some other way (a tab, the player): the scroll counts from here.
    if (sg_track.minimized != SGRTabBarMinimized()) {
        sg_track = (SGRMinimizeTrack){offset, SGRTabBarMinimized()};
        sg_waitForTouch = YES;
    }
    if (scrollView.isTracking) sg_waitForTouch = NO;

    // Fast upward flick expands immediately like Apple Music without waiting for full travel distance.
    if (SGRTabBarMinimized() && scrollView.isTracking) {
        CGFloat velocityY = [scrollView.panGestureRecognizer velocityInView:scrollView].y;
        if (velocityY > 420 && offset < bottom - 4) {
            sg_track = (SGRMinimizeTrack){offset, false};
            SGRSetTabBarMinimized(NO, YES);
            return;
        }
    }

    BOOL minimized = SGRMinimizeStep(&sg_track, offset, top, bottom);
    if (minimized == SGRTabBarMinimized() || (minimized && !SGMusicDock() && !SGEnabled(SGRKeyNavbarMinimize))) return;
    if (minimized && sg_waitForTouch) return;
    SGRSetTabBarMinimized(minimized, YES);
}

extern void SGMusicNotifyScroll(UIScrollView *scrollView);

%hook UIScrollView
- (void)setContentOffset:(CGPoint)offset {
    %orig;
    SGMusicNotifyScroll(self);
    scrolled(self);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    sg_containerClass = NSClassFromString(@"_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl");
    if (!sg_containerClass) return;
    %init;
    [NSNotificationCenter.defaultCenter addObserverForName:SGPlayerTransitionNotification object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) { SGRSetTabBarMinimized(NO, NO); }];
}
