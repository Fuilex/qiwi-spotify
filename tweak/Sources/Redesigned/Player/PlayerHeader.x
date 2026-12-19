#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"

static char kGlassKey, kCloseKey, kMoreKey, kWatchKey;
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
    return SGFlag(SGRKeyPlayerHeaderGlass, YES);
}

static void keepGlass(UIView *button, BOOL renew) {
    if (!button) return;
    UIView *old = objc_getAssociatedObject(button, &kGlassKey);
    if (!SGRPlayerHeaderGlassEnabled()) {
        if (old) {
            objc_setAssociatedObject(button, &kGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [old removeFromSuperview];
        }
        return;
    }

    // UIKit can leave a live button with an empty effect after a cancelled pull.
    // Install a fully configured replacement before removing the old backdrop.
    // Only the decoration changes, never the button, gesture targets or menu mask.
    BOOL effectView = [old isKindOfClass:UIVisualEffectView.class];
    BOOL missing = effectView && !((UIVisualEffectView *)old).effect;
    if (missing || (renew && effectView && button.window)) {
        [UIView performWithoutAnimation:^{
            objc_setAssociatedObject(button, &kGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UIView *fresh = SGRGlassInside(button, &kGlassKey, SGRGlassCircleSize);
            if (fresh && fresh != old) {
                [old removeFromSuperview];
            } else if (!fresh) {
                objc_setAssociatedObject(button, &kGlassKey, old, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }];
        return;
    }
    UIView *shape = SGRGlassInside(button, &kGlassKey, SGRGlassCircleSize);
    if (shape.hidden) shape.hidden = NO;
    if (shape.alpha < 1) shape.alpha = 1;
}

static void glassInside(UIViewController *unit, NSArray<NSString *> *identifiers, const void **findKeys, BOOL renew) {
    UIView *host = unit.viewIfLoaded;
    if (!host) return;
    NSUInteger found = 0;
    for (NSUInteger i = 0; i < identifiers.count; i++) {
        UIView *button = SGRFindByIdentifier(host, identifiers[i], findKeys[i]);
        if (!button) {
            static NSMutableSet<NSString *> *missing;
            if (!missing) missing = [NSMutableSet set];
            if (![missing containsObject:identifiers[i]]) {
                [missing addObject:identifiers[i]];
                SGLog(@"redesign player: %@ not found in %@, left as Spotify's", identifiers[i], NSStringFromClass(host.class));
            }
            continue;
        }
        keepGlass(button, renew);
        if (!objc_getAssociatedObject(button, &kWatchKey)) {
            objc_setAssociatedObject(button, &kWatchKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            SGRObserveLayout(button, ^(UIView *v) {
                keepGlass(v, NO);
            });
        }
        if ([identifiers[i] isEqualToString:@"Context menu"]) {
            SGPlayerMenuWatchMoreButton(button);
            SGRPlayerMenuWatchMoreButton(button);
        }
        found++;
    }

    static NSMutableSet<NSString *> *logged;
    if (!logged) logged = [NSMutableSet set];
    NSString *unitName = NSStringFromClass(unit.class);
    if (![logged containsObject:unitName]) {
        [logged addObject:unitName];
        SGLog(@"redesign player: glass inside %lu of %lu buttons in %@", (unsigned long)found, (unsigned long)identifiers.count, unitName);
    }
}

void SGRPlayerHeaderRefreshGlass(BOOL resetEffect) {
    UIViewController *unit = sg_headerUnit;
    if (!unit) return;
    UIView *host = unit.viewIfLoaded;
    if (!host || !host.window) return;
    restoreTintChain(host);
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    NSArray<NSString *> *ids = @[@"now-playing-minimize-button", @"Context menu"];
    glassInside(unit, ids, keys, resetEffect && !unit.transitionCoordinator.isInteractive);
}

%hook _TtC20NowPlaying_ModesImpl18HeaderElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    sg_headerUnit = (UIViewController *)self;
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    glassInside((UIViewController *)self, @[@"now-playing-minimize-button", @"Context menu"], keys, NO);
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
    SGRequireClasses(@[@"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit"]);
}
