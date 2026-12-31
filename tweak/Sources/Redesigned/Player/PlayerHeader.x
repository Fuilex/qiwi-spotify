#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"

static char kGlassKey, kCloseKey, kMoreKey, kWatchKey, kHandleLineKey;
static __weak UIViewController *sg_headerUnit;

static void restoreTintChain(UIView *host) {
    if (!host || !host.window) return;
    for (UIView *v = host; v && ![v isKindOfClass:UIWindow.class]; v = v.superview) {
        if (v.tintAdjustmentMode == UIViewTintAdjustmentModeDimmed) {
            v.tintAdjustmentMode = UIViewTintAdjustmentModeNormal;
        }
        if (v.layer.shouldRasterize) v.layer.shouldRasterize = NO;
    }
}

BOOL SGRPlayerHeaderGlassEnabled(void) {
    return !SGRMusicStyle() && SGFlag(SGRKeyPlayerHeaderGlass, YES);
}

// Own the material at header level. Spotify can rebuild or composite its
// controls independently during an interactive dismissal.
static char kCloseDiscKey, kMoreDiscKey;
static __weak UIView *sg_coveredButton;

void SGRPlayerHeaderCoverButton(UIView *button, BOOL covered) {
    if (!button || (!covered && sg_coveredButton != button)) return;
    sg_coveredButton = covered ? button : nil;
    SGRPlayerHeaderRefreshGlass(NO);
}

static void keepGlass(UIView *host, UIView *button, const void *key, BOOL renew) {
    if (!host) return;
    UIView *disc = objc_getAssociatedObject(host, key);
    if (!SGRPlayerHeaderGlassEnabled()) {
        [disc removeFromSuperview];
        objc_setAssociatedObject(host, key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    // Visibility on the row can change after the transition completion, without
    // another layout. Inherit it from the same parent instead of caching it.
    UIView *row = button.superview;
    if (!row || button.hidden || button.alpha <= 0.01 ||
        button == sg_coveredButton || CGRectIsEmpty(button.bounds)) {
        if (disc && !disc.hidden) disc.hidden = YES;
        return;
    }

    CGFloat side = SGRGlassCircleSize;
    if (!disc) {
        disc = [[UIView alloc] initWithFrame:CGRectMake(0, 0, side, side)];
        disc.userInteractionEnabled = NO;
        disc.accessibilityElementsHidden = YES;
        // A faint base keeps the circle readable while UIKit rebinds the backdrop.
        disc.layer.cornerRadius = side / 2;
        disc.backgroundColor = [UIColor colorWithWhite:1 alpha:0.075];
        disc.layer.borderWidth = 1.0 / MAX(1, host.traitCollection.displayScale);
        disc.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.12].CGColor;
        objc_setAssociatedObject(host, key, disc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (disc.superview != row || [row.subviews indexOfObjectIdenticalTo:disc] >
                                 [row.subviews indexOfObjectIdenticalTo:button])
        [row insertSubview:disc belowSubview:button];
    CGPoint center = [button convertPoint:CGPointMake(CGRectGetMidX(button.bounds), CGRectGetMidY(button.bounds))
                                   toView:row];
    if (!CGPointEqualToPoint(disc.center, center)) disc.center = center;
    if (disc.hidden) disc.hidden = NO;

    UIView *old = objc_getAssociatedObject(disc, &kGlassKey);
    BOOL replace = [old isKindOfClass:UIVisualEffectView.class] &&
                   (renew || !((UIVisualEffectView *)old).effect);
    if (replace) objc_setAssociatedObject(disc, &kGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView *glass = SGRGlassInside(disc, &kGlassKey, side);
    if (replace && glass != old) [old removeFromSuperview];
}

static void glassInside(UIViewController *unit, NSArray<NSString *> *identifiers, const void **findKeys, BOOL renew) {
    UIView *host = unit.viewIfLoaded;
    if (!host) return;
    static char handleKey;
    if (SGRMusicStyle()) {
        UIView *close = SGRFindByIdentifier(host, @"now-playing-minimize-button", &kCloseKey);
        UIButton *handle = objc_getAssociatedObject(host, &handleKey);
        if (!handle && close) {
            handle = [UIButton buttonWithType:UIButtonTypeCustom];
            UIView *line = [[UIView alloc] initWithFrame:CGRectMake(17, 19.5, 62, 5)];
            line.userInteractionEnabled = NO;
            line.backgroundColor = SGRMusicVibrantColor(0.46);
            line.layer.cornerRadius = 2.5;
            SGRApplyMusicVibrancy(line.layer);
            objc_setAssociatedObject(handle, &kHandleLineKey, line, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [handle addSubview:line];
            __weak UIView *weakHost = host;
            [handle addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
                UIView *source = SGRFindByIdentifier(weakHost, @"now-playing-minimize-button", &kCloseKey);
                if ([source isKindOfClass:UIControl.class]) {
                    UIControl *control = (UIControl *)source;
                    [control sendActionsForControlEvents:(control.allControlEvents & UIControlEventTouchUpInside)
                        ? UIControlEventTouchUpInside : UIControlEventPrimaryActionTriggered];
                } else [source accessibilityActivate];
            }] forControlEvents:UIControlEventTouchUpInside];
            objc_setAssociatedObject(host, &handleKey, handle, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [host addSubview:handle];
        }
        if (handle && close) {
            UIView *line = objc_getAssociatedObject(handle, &kHandleLineKey);
            if (line) {
                line.backgroundColor = SGRMusicVibrantColor(0.46);
                SGRApplyMusicVibrancy(line.layer);
            }
            handle.accessibilityLabel = close.accessibilityLabel;
            close.alpha = 0;
            handle.bounds = CGRectMake(0,0,96,44);
            static char handleYKey;
            NSNumber *cachedY = objc_getAssociatedObject(handle, &handleYKey);
            CGFloat middle = cachedY ? cachedY.doubleValue : CGRectGetMidY(SGFrameIn(close, host));
            if (!SGRPlayerIsTransitioning()) {
                middle = CGRectGetMidY(SGFrameIn(close, host));
                if (host.window && host.window.bounds.size.height > 700) {
                    CGFloat y = [host convertPoint:CGPointMake(0, host.window.safeAreaInsets.top + 10) fromView:host.window].y;
                    if (y >= 0 && y <= host.bounds.size.height && fabs(y - middle) < 28) middle = y;
                }
                objc_setAssociatedObject(handle, &handleYKey, @(middle), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            handle.center = CGPointMake(CGRectGetMidX(host.bounds), middle);
            static char headerHiddenKey;
            if (!objc_getAssociatedObject(host, &headerHiddenKey)) {
                objc_setAssociatedObject(host, &headerHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                SGForEachView(host, ^(UIView *v) {
                    if ([v isKindOfClass:UILabel.class] && ![v isDescendantOfView:handle]) {
                        v.alpha = 0;
                        for (UIView *p = v.superview; p && p != host; p = p.superview) {
                            if ([p isKindOfClass:UIControl.class] && p != close && p != handle) {
                                p.userInteractionEnabled = NO;
                                break;
                            }
                        }
                    }
                });
            }
            if (host.subviews.lastObject != handle) [host bringSubviewToFront:handle];
        }
    }
    NSUInteger found = 0;
    for (NSUInteger i = 0; i < identifiers.count; i++) {
        UIView *button = SGRFindByIdentifier(host, identifiers[i], findKeys[i]);
        const void *discKey = findKeys[i] == &kCloseKey ? &kCloseDiscKey : &kMoreDiscKey;
        if (!button) {
            keepGlass(host, nil, discKey, NO);
            static NSMutableSet<NSString *> *missing;
            if (!missing) missing = [NSMutableSet set];
            if (![missing containsObject:identifiers[i]]) {
                [missing addObject:identifiers[i]];
                SGLog(@"redesign player: %@ not found in %@, left as Spotify's", identifiers[i], NSStringFromClass(host.class));
            }
            continue;
        }
        [UIView performWithoutAnimation:^{
            keepGlass(host, button, discKey, renew);
        }];
        if (!objc_getAssociatedObject(button, &kWatchKey)) {
            objc_setAssociatedObject(button, &kWatchKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak UIView *weakHost = host;
            const void *lookupKey = findKeys[i];
            NSString *identifier = identifiers[i];
            SGRObserveLayout(button, ^(UIView *v) {
                UIView *root = weakHost;
                if (root && SGRFindByIdentifier(root, identifier, lookupKey) == v)
                    keepGlass(root, v, discKey, NO);
            });
        }
        if ([identifiers[i] isEqualToString:@"Context menu"]) {
            SGRPlayerMenuWatch(button);
        }
        found++;
    }

    static NSMutableSet<NSString *> *logged;
    if (!logged) logged = [NSMutableSet set];
    NSString *unitName = NSStringFromClass(unit.class);
    if (![logged containsObject:unitName]) {
        [logged addObject:unitName];
        SGLog(@"redesign player: glass behind %lu of %lu buttons in %@", (unsigned long)found, (unsigned long)identifiers.count, unitName);
    }
}

static NSUInteger sg_refreshTicket;

static void refreshHeader(BOOL resetEffect, NSUInteger retries, NSUInteger ticket) {
    UIViewController *unit = sg_headerUnit;
    if (!unit) return;
    UIView *host = unit.viewIfLoaded;
    if (!host || !host.window) return;
    restoreTintChain(host);
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    NSArray<NSString *> *ids = @[@"now-playing-minimize-button", @"Context menu"];
    glassInside(unit, ids, keys, resetEffect && !unit.transitionCoordinator.isInteractive);

    // A replacement control can still be hidden or have empty bounds at completion.
    // Recheck only missing decorations. Never remove a working effect while waiting.
    if (!retries || !SGRPlayerHeaderGlassEnabled()) return;
    UIView *close = objc_getAssociatedObject(host, &kCloseDiscKey);
    UIView *more = objc_getAssociatedObject(host, &kMoreDiscKey);
    if (close && !close.hidden && (sg_coveredButton || (more && !more.hidden))) return;
    __weak UIViewController *expected = unit;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 60), dispatch_get_main_queue(), ^{
        if (ticket == sg_refreshTicket && expected && expected == sg_headerUnit)
            refreshHeader(NO, retries - 1, ticket);
    });
}

void SGRPlayerHeaderRefreshGlass(BOOL resetEffect) {
    refreshHeader(resetEffect, 12, ++sg_refreshTicket);
}

%hook _TtC20NowPlaying_ModesImpl18HeaderElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    sg_headerUnit = (UIViewController *)self;
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    glassInside((UIViewController *)self, @[@"now-playing-minimize-button", @"Context menu"], keys, NO);
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    UIViewController *unit = (UIViewController *)self;
    id<UIViewControllerTransitionCoordinator> driver = unit.transitionCoordinator;
    if (!driver.initiallyInteractive && !driver.isInteractive) return;
    // The gesture can end long before the player settles back into place.
    // Re-resolve both anchors on the returning header after UIKit finishes.
    __weak UIViewController *weakUnit = unit;
    [driver animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> result) {
        UIViewController *returning = weakUnit;
        if (!result.isCancelled || !returning.viewIfLoaded.window) return;
        sg_headerUnit = returning;
        SGRPlayerHeaderRefreshGlass(NO);
    }];
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    sg_headerUnit = (UIViewController *)self;
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    glassInside((UIViewController *)self, @[@"now-playing-minimize-button", @"Context menu"], keys, NO);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    static NSObject *transitionOwner;
    transitionOwner = [NSObject new];
    SGRObservePlayerTransition(transitionOwner, nil, ^(id owner) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRPlayerHeaderRefreshGlass(NO);
        });
    });
    [NSNotificationCenter.defaultCenter addObserverForName:SGRFieldColorDidChangeNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        if (SGRMusicStyle()) SGRPlayerHeaderRefreshGlass(NO);
    }];
    SGRequireClasses(@[@"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit"]);
}
