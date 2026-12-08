#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"

static char kGlassKey, kCloseKey, kMoreKey, kWatchKey;
static __weak UIViewController *sg_headerUnit;

static void sanitizeGlassAncestors(UIView *host) {
    if (!host || !host.window) return;
    CGSize screen = UIScreen.mainScreen.bounds.size;
    for (UIView *v = host; v && ![v isKindOfClass:UIWindow.class]; v = v.superview) {
        CALayer *layer = v.layer;
        if (layer.shouldRasterize) layer.shouldRasterize = NO;
        if (v.alpha > 0.95 && v.alpha < 1.0) v.alpha = 1.0;
        if (layer.opacity > 0.95f && layer.opacity < 1.0f) layer.opacity = 1.0f;
        if (!CATransform3DIsIdentity(layer.sublayerTransform)) layer.sublayerTransform = CATransform3DIdentity;
        if (layer.mask && v.bounds.size.width >= screen.width - 2 && v.bounds.size.height >= screen.height - 2) {
            layer.mask = nil;
        }
    }
}

static void keepGlass(UIView *button, BOOL resetEffect) {
    if (!button) return;
    if (resetEffect && !SGRReduceTransparency()) {
        if (@available(iOS 26.0, *)) {
            UIView *old = objc_getAssociatedObject(button, &kGlassKey);
            if ([old isKindOfClass:UIVisualEffectView.class]) {
                [UIView performWithoutAnimation:^{
                    [old removeFromSuperview];
                    objc_setAssociatedObject(button, &kGlassKey, nil, OBJC_ASSOCIATION_ASSIGN);
                }];
                [CATransaction flush];
            }
        }
    }
    UIView *shape = SGRGlassInside(button, &kGlassKey, SGRGlassCircleSize);
    if (!shape) return;
    if (shape.hidden) shape.hidden = NO;
    if (shape.alpha < 1) shape.alpha = 1;
}

static void glassInside(UIViewController *unit, NSArray<NSString *> *identifiers, const void **findKeys, BOOL resetEffect) {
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
        keepGlass(button, resetEffect);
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
    if (resetEffect) sanitizeGlassAncestors(unit.viewIfLoaded);
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    glassInside(unit, @[@"now-playing-minimize-button", @"Context menu"], keys, resetEffect);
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
    glassInside((UIViewController *)self, @[@"now-playing-minimize-button", @"Context menu"], keys, YES);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    static NSObject *transitionOwner;
    transitionOwner = [NSObject new];
    SGRObservePlayerTransition(transitionOwner, nil, ^(id owner) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRPlayerHeaderRefreshGlass(YES);
            SGRPlayerMixPillRefreshGlass();
        });
    });
    SGRequireClasses(@[@"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit"]);
}
