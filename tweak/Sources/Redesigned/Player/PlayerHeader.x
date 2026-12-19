#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"

static char kGlassKey, kCloseKey, kMoreKey, kWatchKey;
static __weak UIViewController *sg_headerUnit;
static NSUInteger sg_refreshGen;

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

static void keepGlass(UIView *button) {
    if (!button) return;
    if (!SGRPlayerHeaderGlassEnabled()) {
        UIView *existing = objc_getAssociatedObject(button, &kGlassKey);
        // A hidden effect can resurface when UIKit snapshots the header for a drag.
        if (existing) {
            objc_setAssociatedObject(button, &kGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [existing removeFromSuperview];
        }
        return;
    }
    UIView *shape = SGRGlassInside(button, &kGlassKey, SGRGlassCircleSize);
    if (!shape) return;
    if (shape.hidden) shape.hidden = NO;
    if (shape.alpha < 1) shape.alpha = 1;
}

static void rebindGlassPortal(UIView *button, NSUInteger gen) {
    if (!button || SGRReduceTransparency()) return;
    if (@available(iOS 26.0, *)) {
        UIView *shape = objc_getAssociatedObject(button, &kGlassKey);
        if (![shape isKindOfClass:UIVisualEffectView.class]) {
            keepGlass(button);
            return;
        }
        UIVisualEffectView *vev = (UIVisualEffectView *)shape;
        // Two-frame portal re-bind: detach on this CA commit, then re-attach a fresh UIGlassEffect
        // on the next frame so WindowServer allocates a live backdrop portal without touching flush.
        [UIView performWithoutAnimation:^{
            vev.effect = nil;
        }];
        __weak UIView *weakButton = button;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *b = weakButton;
            if (!b || !b.window || gen != sg_refreshGen || !SGRPlayerHeaderGlassEnabled()) return;
            UIView *s = SGRGlassInside(b, &kGlassKey, SGRGlassCircleSize);
            if ([s isKindOfClass:UIVisualEffectView.class]) {
                UIVisualEffectView *v = (UIVisualEffectView *)s;
                [UIView performWithoutAnimation:^{
                    v.effect = SGGlassEffect();
                    SGShapeGlass(v, SGRGlassCircleSize / 2, YES);
                    v.hidden = NO;
                    v.alpha = 1;
                    [v setNeedsLayout];
                }];
            }
        });
    }
}

static void glassInside(UIViewController *unit, NSArray<NSString *> *identifiers, const void **findKeys) {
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
        keepGlass(button);
        if (!objc_getAssociatedObject(button, &kWatchKey)) {
            objc_setAssociatedObject(button, &kWatchKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            SGRObserveLayout(button, ^(UIView *v) {
                keepGlass(v);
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
    if (!SGRPlayerHeaderGlassEnabled()) ++sg_refreshGen;
    UIViewController *unit = sg_headerUnit;
    if (!unit) return;
    UIView *host = unit.viewIfLoaded;
    if (!host || !host.window) return;
    restoreTintChain(host);
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    NSArray<NSString *> *ids = @[@"now-playing-minimize-button", @"Context menu"];
    glassInside(unit, ids, keys);
    if (resetEffect && SGRPlayerHeaderGlassEnabled()) {
        NSUInteger gen = ++sg_refreshGen;
        for (NSUInteger i = 0; i < ids.count; i++) {
            UIView *button = SGRFindByIdentifier(host, ids[i], keys[i]);
            if (button) rebindGlassPortal(button, gen);
        }
    }
}

%hook _TtC20NowPlaying_ModesImpl18HeaderElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    sg_headerUnit = (UIViewController *)self;
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    glassInside((UIViewController *)self, @[@"now-playing-minimize-button", @"Context menu"], keys);
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    sg_headerUnit = (UIViewController *)self;
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    glassInside((UIViewController *)self, @[@"now-playing-minimize-button", @"Context menu"], keys);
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
