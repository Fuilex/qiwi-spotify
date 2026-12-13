#import "Core/SGCore.h"
#import "Navbar.h"
#import "Redesigned/Kit/SGRTokens.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Settings/SGPage.h"
#import "Shared/Navigation/TabIcons.h"
#import "Headers/SPTEncoreIconView.h"
#import <objc/message.h>

static char kBarKey, kHostKey, kDockKey, kDockContainerKey, kTravelGlyphsKey, kMiddleGlyphsKey, kTabLabelsKey, kSelectionPillKey;
static __weak UIView *sg_stockBar;
static CGFloat sg_room, sg_glassHeight;   // see "room for the glass bar"

@interface SGRSystemTabBar : UITabBar <UITabBarDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *stockBar;
@property (nonatomic, copy) NSArray<UIView *> *sources;
@property (nonatomic, weak) UILongPressGestureRecognizer *hold;
@property (nonatomic) BOOL holding;
@end

static void syncBar(UIView *stockBar);
static void applyMinimized(UIView *stockBar, BOOL animated);

// The mod's own tab the user last opened a page with; it overrides Spotify's label whites until a stock
// tab is tapped, because Spotify has no idea one of the mod's tabs is showing a page.
static __weak UIView *sg_customSource;

void SGRTabBarMarkCustomSelected(UIView *customItem) {
    sg_customSource = customItem;
    UIView *stockBar = sg_stockBar;
    if (customItem && stockBar) syncBar(stockBar);
}

#pragma mark - minimizing the glass bar

// TabBarMinimize.x decides this from a page's scroll. Minimized, the bar gives way to its first and last tab as two
// round glass buttons at its ends, and the now playing card takes the row between them (applyMinimized).
static BOOL sg_minimized;
static BOOL sg_barAnimating;

BOOL SGRTabBarMinimized(void) {
    return sg_minimized;
}

void SGRSetTabBarMinimized(BOOL minimized, BOOL animated) {
    // Allow a non-animated request (e.g. full-screen player opening mid-expand) to immediately
    // settle an in-flight animation even when sg_minimized already equals minimized.
    if (sg_minimized == minimized && (animated || !sg_barAnimating)) return;
    // With nothing playing there is no pill for the row between the buttons: the bar stays whole.
    if (minimized && !SGRNowPlayingAvailable()) return;
    sg_minimized = minimized;
    UIView *stockBar = sg_stockBar;
    if (stockBar) applyMinimized(stockBar, animated);
}

#pragma mark - reading Spotify's items

// The items the bar shows, left to right as Navbar/Navbar.x placed them.
static NSArray<UIView *> *tabItems(UIView *tabBar) {
    NSMutableArray<UIView *> *items = [NSMutableArray array];
    for (UIView *item in SGRowIn(tabBar).arrangedSubviews) {
        if (!item.hidden && item.bounds.size.width >= 20) [items addObject:item];
    }
    return [items sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return [@(SGFrameIn(a, tabBar).origin.x) compare:@(SGFrameIn(b, tabBar).origin.x)];
    }];
}

// Navbar.x never reorders Spotify's row and appends the mod's own tabs after it, so Home stays first.
static BOOL isHome(UIView *item, UIView *tabBar) {
    return item && item == SGRowIn(tabBar).arrangedSubviews.firstObject;
}

static UILabel *labelIn(UIView *item) {
    __block UILabel *label = nil;
    SGForEachView(item, ^(UIView *v) {
        if (!label && [v isKindOfClass:UILabel.class] && ((UILabel *)v).text.length) label = (UILabel *)v;
    });
    return label;
}

static UIView *iconIn(UIView *item) {
    __block UIView *icon = nil;
    SGForEachView(item, ^(UIView *v) {
        if (icon || v.bounds.size.width < 2) return;
        if ([v isKindOfClass:UIImageView.class] || [NSStringFromClass(v.class) containsString:@"IconView"]) icon = v;
    });
    return icon;
}

// Spotify paints the selected tab's label white and the rest #B3B3B3.
static BOOL isActive(UIView *item) {
    UIColor *color = labelIn(item).textColor;
    CGFloat white = 0, alpha = 0, r, g, b;
    if (![color getWhite:&white alpha:&alpha] && [color getRed:&r green:&g blue:&b alpha:&alpha]) white = MIN(r, MIN(g, b));
    return white > 0.95;
}

static BOOL hasInk(UIImage *image) {
    CGImageRef cg = image.CGImage;
    size_t width = CGImageGetWidth(cg), height = CGImageGetHeight(cg);
    if (!width || !height) return NO;
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height];
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, width, height, 8, width, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), cg);
    CGContextRelease(context);
    const uint8_t *alpha = pixels.bytes;
    for (size_t i = 0; i < pixels.length; i++) if (alpha[i] > 16) return YES;
    return NO;
}

static UIImage *renderLayer(CALayer *layer, CGSize size) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [layer renderInContext:context.CGContext];
    }];
    return hasInk(image) ? [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] : nil;
}

// The SPTEncoreIcon an icon view was built with. Encore keeps it in a Swift ivar with no getter.
static id encoreIconOf(UIView *view) {
    Ivar ivar = class_getInstanceVariable(view.class, "icon");
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return type && type[0] == '@' ? object_getIvar(view, ivar) : nil;
}

static UIImage *customGlyph(NSString *name, BOOL symbols) {
    if (!name.length) return nil;
    static NSCache<NSString *, UIImage *> *cache;
    if (!cache) cache = [NSCache new];
    NSString *key = [NSString stringWithFormat:@"%@:%@", symbols ? @"symbols" : @"encore", name];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;
    UIView *custom = SGTabIconView(name, symbols, UIColor.whiteColor);
    CGSize size = CGSizeMake(24, 24);
    custom.translatesAutoresizingMaskIntoConstraints = YES;
    custom.frame = (CGRect){CGPointZero, size};
    [custom layoutIfNeeded];
    UIImage *image = renderLayer(custom.layer, size);
    if (image) [cache setObject:image forKey:key];
    return image;
}

static UIImage *stockGlyph(NSString *name, BOOL active) {
    if (!name.length) return nil;
    static NSCache<NSString *, UIImage *> *cache;
    if (!cache) cache = [NSCache new];
    NSString *key = [NSString stringWithFormat:@"%@:%d", name, active];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;
    Class iconClass = NSClassFromString(@"SPTEncoreIcon");
    Class viewClass = NSClassFromString(@"SPTEncoreIconView");
    SEL selector = NSSelectorFromString(name);
    if (!iconClass || !viewClass || ![iconClass respondsToSelector:selector]) return nil;
    id icon = ((id (*)(id, SEL))objc_msgSend)(iconClass, selector);
    if (!icon) return nil;
    SPTEncoreIconView *view = [[viewClass alloc] initWithIcon:icon];
    view.frame = CGRectMake(0, 0, 24, 24);
    [view setForegroundColor:UIColor.whiteColor];
    if ([view respondsToSelector:@selector(setActiveForegroundColor:)]) [view setActiveForegroundColor:UIColor.whiteColor];
    if ([view respondsToSelector:@selector(setIsActive:)]) [view setIsActive:active];
    [view layoutIfNeeded];
    UIImage *image = renderLayer(view.layer, view.bounds.size);
    if (image) [cache setObject:image forKey:key];
    return image;
}

static NSString *appleMusicSymbolForTab(NSString *title) {
    static NSDictionary<NSString *, NSString *> *symbols;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        symbols = @{
            @"home": @"house.fill",
            @"listen now": @"house.fill",
            @"search": @"magnifyingglass",
            @"your library": @"square.stack.fill",
            @"library": @"square.stack.fill",
            @"browse": @"square.grid.2x2.fill",
            @"radio": @"dot.radiowaves.left.and.right",
        };
    });
    return symbols[title.lowercaseString];
}

static UIImage *glyphOf(UIView *item, BOOL active) {
    if ([NSStringFromClass(item.class) isEqualToString:@"SGRTabItemView"]) {
        NSArray<NSString *> *parts = [item.accessibilityIdentifier componentsSeparatedByString:@":"];
        if (parts.count >= 2) return customGlyph(parts[1], [parts[0] isEqualToString:@"symbols"]);
    } else {
        NSString *title = labelIn(item).text;
        NSDictionary *stockEntry = nil;
        for (NSDictionary *entry in SGRNavbarLayout()) {
            if ([entry[SGRNavbarID] isEqualToString:title] && !entry[SGRNavbarURI]) {
                stockEntry = entry;
                NSString *name = entry[SGRNavbarIcon];
                if (SGRNavbarEntryHasCustomIcon(entry) && [name isKindOfClass:NSString.class]) {
                    return customGlyph(name, [entry[SGRNavbarIconSet] isEqual:SGTabIconSetSymbols]);
                }
                break;
            }
        }
        if (SGFlag(SGRKeyNavbarAppleIcons, NO)) {
            NSString *symbol = appleMusicSymbolForTab(title);
            if (symbol) return customGlyph(symbol, YES);
        }
        UIImage *defaultIcon = stockGlyph(SGRNavbarDefaultIcon(stockEntry[SGRNavbarID] ?: title), active);
        if (defaultIcon) return defaultIcon;
    }

    UIView *live = iconIn(item);
    if (!live) return nil;
    CGSize size = live.bounds.size;
    id icon = encoreIconOf(live);
    Class viewClass = NSClassFromString(@"SPTEncoreIconView");
    if (icon && viewClass) {
        static NSCache<NSString *, UIImage *> *cache;
        if (!cache) cache = [NSCache new];
        NSString *key = [NSString stringWithFormat:@"%@ %d %@", [icon respondsToSelector:@selector(name)] ? [icon name] : icon, active, NSStringFromCGSize(size)];
        UIImage *cached = [cache objectForKey:key];
        if (cached) return cached;
        SPTEncoreIconView *view = [[viewClass alloc] initWithIcon:icon];
        view.frame = (CGRect){CGPointZero, size};
        [view setForegroundColor:UIColor.whiteColor];
        if ([view respondsToSelector:@selector(setActiveForegroundColor:)]) [view setActiveForegroundColor:UIColor.whiteColor];
        if ([view respondsToSelector:@selector(setIsActive:)]) [view setIsActive:active];
        [view layoutIfNeeded];
        UIImage *image = renderLayer(view.layer, size);
        if (image) {
            [cache setObject:image forKey:key];
            return image;
        }
    }
    // Tabs of the mod's own draw a UIImageView, or an icon Encore would not draw off screen.
    return size.width >= 2 ? renderLayer(live.layer, size) : nil;
}

#pragma mark - passing a tap on

static BOOL fireTapRecognizers(UIView *view) {
    Ivar targetsIvar = class_getInstanceVariable(UIGestureRecognizer.class, "_targets");
    if (!targetsIvar) return NO;
    BOOL fired = NO;
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        if (![recognizer isKindOfClass:UITapGestureRecognizer.class] || !recognizer.enabled) continue;
        for (id pair in object_getIvar(recognizer, targetsIvar)) {
            Ivar targetIvar = class_getInstanceVariable([pair class], "_target");
            Ivar actionIvar = class_getInstanceVariable([pair class], "_action");
            if (!targetIvar || !actionIvar) continue;
            id target = object_getIvar(pair, targetIvar);
            SEL action = *(SEL *)((char *)(__bridge void *)pair + ivar_getOffset(actionIvar));
            if (!target || !action || ![target respondsToSelector:action]) continue;
            SGLog(@"tab bar: tap -> %@ %@", NSStringFromClass([target class]), NSStringFromSelector(action));
            ((void (*)(id, SEL, id))objc_msgSend)(target, action, recognizer);
            fired = YES;
        }
    }
    return fired;
}

BOOL SGRFireTapRecognizers(UIView *view) {
    return fireTapRecognizers(view);
}

static void forwardTap(UIView *item) {
    __block BOOL sent = NO;
    SGForEachView(item, ^(UIView *v) {
        if (!sent) sent = fireTapRecognizers(v);
    });
    SGForEachView(item, ^(UIView *v) {
        if (sent || ![v isKindOfClass:UIControl.class]) return;
        SGLog(@"tab bar: tap -> control %@", NSStringFromClass(v.class));
        [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
        sent = YES;
    });
    if (!sent) {
        NSMutableString *out = [NSMutableString stringWithFormat:@"tab bar: nothing to tap in %@", NSStringFromClass(item.class)];
        SGForEachView(item, ^(UIView *v) {
            for (UIGestureRecognizer *r in v.gestureRecognizers) [out appendFormat:@"\n  %@ on %@", r, NSStringFromClass(v.class)];
        });
        SGLogLong(@"navbar", out);
    }
}

#pragma mark - the two round buttons

static const CGFloat kDockSize = 48, kDockGap = 8, kDockContainerTopPad = 120;
// Snappy near-critically-damped Apple Music Liquid Glass spring (ζ ≈ 0.856, 99.5% settled by 0.25s, zero long tail).
static const CGFloat kDockSpringMass = 1.0, kDockSpringStiffness = 360.0, kDockSpringDampingVal = 32.5;
static UIViewPropertyAnimator *sg_barAnimator;
static NSUInteger sg_barAnimGeneration;

// Hosts the two dock buttons and the docked mini player in one UIGlassContainerEffect so iOS 26 morphs
// and pinches their Liquid Glass shapes continuously, like Apple Music's tab bar.
@interface SGRGlassDockContainer : UIVisualEffectView
@end

@implementation SGRGlassDockContainer
- (instancetype)init {
    Class containerClass = NSClassFromString(@"UIGlassContainerEffect");
    UIVisualEffect *effect = containerClass ? [containerClass new] : nil;
    if (effect && [effect respondsToSelector:@selector(setSpacing:)]) {
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(effect, @selector(setSpacing:), (CGFloat)kDockGap);
    }
    if (!(self = [super initWithEffect:effect])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.clipsToBounds = NO;
    self.contentView.clipsToBounds = NO;
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self || hit == self.contentView) ? nil : hit;
}
@end

@interface SGRDockButton : UIVisualEffectView
@property (nonatomic, weak) UIView *source;
@property (nonatomic, readonly) UIImageView *glyph;
@property (nonatomic) BOOL alignTrailing;
@property (nonatomic) BOOL useCustomGlyphX;
@property (nonatomic) CGFloat customGlyphX;
@end

@implementation SGRDockButton
- (instancetype)init {
    UIVisualEffect *effect = SGGlassEffect();
    if ([effect respondsToSelector:@selector(setInteractive:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, @selector(setInteractive:), YES);
    if (!(self = [super initWithEffect:effect])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    SGShapeGlass(self, kDockSize / 2, YES);
    _glyph = [UIImageView new];
    _glyph.contentMode = UIViewContentModeCenter;
    [self.contentView addSubview:_glyph];
    [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapped)]];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    // Slide the glyph smoothly from its exact tab slot to the circle's center during morphs.
    CGFloat size = MIN(self.bounds.size.width, self.bounds.size.height);
    CGFloat defaultX = self.alignTrailing ? CGRectGetMaxX(self.bounds) - size : 0;
    CGFloat x = self.useCustomGlyphX ? MAX(0, MIN(self.bounds.size.width - size, self.customGlyphX - size / 2)) : defaultX;
    _glyph.frame = CGRectMake(x, (self.bounds.size.height - size) / 2, size, size);
}
// Tapping an inactive circle switches to its tab and expands the bar; tapping the active tab's circle
// simply expands the bar in place without popping the current navigation stack (like Apple Music).
- (void)tapped {
    UIView *source = self.source;
    BOOL active = source && (source == sg_customSource || isActive(source));
    if (source && !active) forwardTap(source);
    SGRSetTabBarMinimized(NO, YES);
}
@end

// The bar's glass platter, in the host's coordinates: the widest view of a bar's height inside the system bar.
static CGRect sg_cachedPill;
static CGSize sg_cachedPillHostSize;

static CGRect pillIn(UIView *host, UITabBar *bar) {
    if (!CGAffineTransformIsIdentity(bar.transform) && !CGRectIsEmpty(sg_cachedPill)
        && CGSizeEqualToSize(sg_cachedPillHostSize, host.bounds.size)) {
        return sg_cachedPill;
    }
    __block CGRect best = CGRectNull;
    __block CGFloat widest = 0;
    SGForEachView(bar, ^(UIView *v) {
        CGSize size = v.bounds.size;
        if (v == bar || size.width < bar.bounds.size.width * 0.5 || size.height < 44 || size.height > 72) return;
        if (size.width > widest) {
            widest = size.width;
            best = SGFrameIn(v, host);
        }
    });
    if (!CGRectIsNull(best)) {
        if (CGAffineTransformIsIdentity(bar.transform)) {
            sg_cachedPill = best;
            sg_cachedPillHostSize = host.bounds.size;
        }
        return best;
    }
    CGFloat bottom = host.window.safeAreaInsets.bottom;
    CGFloat height = 62;
    return CGRectMake(20, host.bounds.size.height - bottom - height, host.bounds.size.width - 40, height);
}

// Sets a view's place without its frame, which means nothing while it is scaled.
static void place(UIView *view, CGRect frame) {
    CGRect bounds = (CGRect){CGPointZero, frame.size};
    CGPoint center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    if (!CGRectEqualToRect(view.bounds, bounds)) view.bounds = bounds;
    if (!CGPointEqualToPoint(view.center, center)) view.center = center;
}

static SGRGlassDockContainer *dockContainer(UIView *stockBar, UIView *host) {
    SGRGlassDockContainer *container = objc_getAssociatedObject(stockBar, &kDockContainerKey);
    if (!container) {
        container = [SGRGlassDockContainer new];
        objc_setAssociatedObject(stockBar, &kDockContainerKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGRect frame = CGRectMake(0, -kDockContainerTopPad, host.bounds.size.width, host.bounds.size.height + kDockContainerTopPad);
    if (!CGRectEqualToRect(container.frame, frame)) container.frame = frame;
    if (container.superview != host) [host addSubview:container];
    // Keep selection pill, labels, middle glyphs, and travel glyphs stacked in order above dockContainer.
    UIView *selPill = objc_getAssociatedObject(stockBar, &kSelectionPillKey);
    if (selPill && selPill.superview == host) [host bringSubviewToFront:selPill];
    NSArray<UIImageView *> *middle = objc_getAssociatedObject(stockBar, &kMiddleGlyphsKey);
    for (UIImageView *g in middle) if (g.superview == host) [host bringSubviewToFront:g];
    NSArray<UILabel *> *labels = objc_getAssociatedObject(stockBar, &kTabLabelsKey);
    for (UILabel *l in labels) if (l.superview == host) [host bringSubviewToFront:l];
    NSArray<UIImageView *> *travel = objc_getAssociatedObject(stockBar, &kTravelGlyphsKey);
    for (UIImageView *g in travel) if (g.superview == host) [host bringSubviewToFront:g];
    return container;
}

static NSArray<SGRDockButton *> *dockButtons(UIView *stockBar) {
    NSArray *buttons = objc_getAssociatedObject(stockBar, &kDockKey);
    if (!buttons) {
        SGRDockButton *left = [SGRDockButton new];
        SGRDockButton *right = [SGRDockButton new];
        right.alignTrailing = YES;
        buttons = @[left, right];
        // Hidden until the bar minimizes so zero-alpha glass panes don't affect the container at rest.
        for (SGRDockButton *button in buttons) {
            button.alpha = 0;
            button.glyph.alpha = 0;
            button.hidden = YES;
            button.userInteractionEnabled = NO;
        }
        objc_setAssociatedObject(stockBar, &kDockKey, buttons, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return buttons;
}

static BOOL isSearchTab(UIView *item) {
    NSString *rawTitle = labelIn(item).text;
    if (!rawTitle.length) return NO;
    NSString *title = rawTitle.lowercaseString;
    if ([title isEqualToString:@"search"] || [title isEqualToString:@"поиск"]) return YES;
    NSString *defaultIcon = SGRNavbarDefaultIcon(rawTitle);
    return [defaultIcon isEqualToString:@"search"];
}

// The active tab on the left and Search (or last tab) on the right, matching Apple Music's minimized dock.
static CGRect layoutDock(UIView *stockBar, UIView *host, UITabBar *bar, CGRect circles[2], CGRect shapes[2], UIView **glassHostOut) {
    NSArray<UIView *> *sources = ((SGRSystemTabBar *)bar).sources;
    SGRGlassDockContainer *container = dockContainer(stockBar, host);
    UIView *glassHost = container.contentView;
    if (glassHostOut) *glassHostOut = glassHost;
    NSArray<SGRDockButton *> *buttons = dockButtons(stockBar);
    CGRect pill = pillIn(host, bar);
    CGFloat middle = CGRectGetMidY(pill);
    CGRect left = CGRectMake(CGRectGetMinX(pill), middle - kDockSize / 2, kDockSize, kDockSize);
    CGRect right = CGRectOffset(left, CGRectGetMaxX(pill) - CGRectGetMinX(pill) - kDockSize, 0);
    // Expanded shape0 spans the FULL pill width so it matches the system UITabBar 1:1 with zero hourglass pinch;
    // shape1 is a horizontally stretched liquid droplet (76x56) at the right end of `pill`, creating Apple Music's
    // signature elastic droplet pinch-off on minimize and liquid reach-in merge on expand inside UIGlassContainerEffect.
    CGFloat dropletW = MIN(76, pill.size.width * 0.25), dropletH = MIN(56, pill.size.height);
    CGRect fullRight = CGRectMake(CGRectGetMaxX(pill) - dropletW, middle - dropletH / 2, dropletW, dropletH);
    CGRect fullPill = pill;

    CGRect leftInGlass = [glassHost convertRect:left fromView:host];
    CGRect rightInGlass = [glassHost convertRect:right fromView:host];
    CGRect shape0InGlass = [glassHost convertRect:fullPill fromView:host];
    CGRect shape1InGlass = [glassHost convertRect:fullRight fromView:host];
    if (circles) { circles[0] = leftInGlass; circles[1] = rightInGlass; }
    if (shapes) { shapes[0] = shape0InGlass; shapes[1] = shape1InGlass; }

    UIView *rightSource = nil;
    if (sources.count > 1) {
        for (UIView *s in sources) {
            if (isSearchTab(s)) { rightSource = s; break; }
        }
        if (!rightSource) rightSource = sources.lastObject;
    }
    UIView *activeSource = nil;
    if (sg_customSource && [sources containsObject:sg_customSource]) activeSource = sg_customSource;
    else {
        for (UIView *s in sources) {
            if (isActive(s)) { activeSource = s; break; }
        }
    }
    UIView *leftSource = (activeSource && activeSource != rightSource) ? activeSource : sources.firstObject;
    if (leftSource == rightSource && sources.count > 1) {
        for (UIView *s in sources) {
            if (s != rightSource) { leftSource = s; break; }
        }
    }

    UIColor *accent = SGRAccent();
    for (NSUInteger i = 0; i < 2; i++) {
        SGRDockButton *button = buttons[i];
        UIView *source = (i == 0) ? leftSource : rightSource;
        button.source = source;
        if (button.superview != glassHost) [glassHost insertSubview:button atIndex:0];
        if (!circles) place(button, sg_minimized ? (i == 0 ? leftInGlass : rightInGlass) : (i == 0 ? shape0InGlass : shape1InGlass));
        else if (CGRectIsEmpty(button.bounds)) place(button, sg_minimized ? (i == 0 ? shape0InGlass : shape1InGlass) : (i == 0 ? leftInGlass : rightInGlass));
        if (!source) continue;
        BOOL active = (source == sg_customSource) || isActive(source);
        UIImage *image = glyphOf(source, active);
        if (image && button.glyph.image != image) button.glyph.image = image;
        UIColor *tint = active ? accent : [UIColor colorWithWhite:1 alpha:0.92];
        if (![button.glyph.tintColor isEqual:tint]) button.glyph.tintColor = tint;
        button.accessibilityLabel = labelIn(source).text;
    }
    // One tab alone has no second button to stand at the right.
    if (sources.count < 2) buttons[1].hidden = YES;
    else if (sg_minimized || sg_barAnimating) buttons[1].hidden = NO;
    CGRect row = CGRectMake(CGRectGetMaxX(left) + kDockGap, middle - kDockSize / 2,
                            CGRectGetMinX(right) - CGRectGetMaxX(left) - 2 * kDockGap, kDockSize);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLog(@"tab bar: pill %@, buttons %@ / %@, row %@ (host %@)", NSStringFromCGRect(pill), NSStringFromCGRect(left),
              NSStringFromCGRect(right), NSStringFromCGRect(row), NSStringFromCGRect(host.bounds));
    });
    return [host convertRect:row toView:nil];
}

static void stopBarAnimator(UIViewPropertyAnimator *animator) {
    if (!animator) return;
    if (animator.state == UIViewAnimatingStateActive) [animator stopAnimation:NO];
    if (animator.state == UIViewAnimatingStateStopped) [animator finishAnimationAtPosition:UIViewAnimatingPositionCurrent];
}

// Two free-moving glyph views hosted above both the system tab bar and the glass dock container so
// the left (active) and right (Search) icons physically glide between their exact UITabBar icon positions
// and the two minimized circles without ever being clipped, deleted, or recreated.
static NSArray<UIImageView *> *travelGlyphs(UIView *stockBar, UIView *host) {
    NSArray<UIImageView *> *glyphs = objc_getAssociatedObject(stockBar, &kTravelGlyphsKey);
    if (!glyphs) {
        UIImageView *left = [UIImageView new];
        UIImageView *right = [UIImageView new];
        for (UIImageView *g in @[left, right]) {
            g.contentMode = UIViewContentModeCenter;
            g.userInteractionEnabled = NO;
            g.hidden = YES;
            g.alpha = 0;
        }
        glyphs = @[left, right];
        objc_setAssociatedObject(stockBar, &kTravelGlyphsKey, glyphs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIImageView *g in glyphs) {
        if (g.superview != host) [host addSubview:g];
        else [host bringSubviewToFront:g];
    }
    return glyphs;
}

// Non-endpoint tab icons (e.g. Your Library, Create) bloom smoothly in on expand and fade cleanly out on collapse
// at their exact UITabBar positions so they never pop in abruptly or vanish on frame 0.
static NSArray<UIImageView *> *middleGlyphs(UIView *stockBar, UIView *host, NSUInteger count) {
    NSMutableArray<UIImageView *> *glyphs = objc_getAssociatedObject(stockBar, &kMiddleGlyphsKey);
    if (!glyphs) {
        glyphs = [NSMutableArray array];
        objc_setAssociatedObject(stockBar, &kMiddleGlyphsKey, glyphs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    while (glyphs.count < count) {
        UIImageView *g = [UIImageView new];
        g.contentMode = UIViewContentModeCenter;
        g.userInteractionEnabled = NO;
        g.hidden = YES;
        g.alpha = 0;
        [glyphs addObject:g];
    }
    for (UIImageView *g in glyphs) {
        if (g.superview != host) [host addSubview:g];
        else [host bringSubviewToFront:g];
    }
    return glyphs;
}

// Active-tab dark selection capsule matching iOS 26 UITabBar's highlight pill (RGB 13 over 29 -> black @ 0.55)
// so it blooms smoothly with the expanding bar instead of popping in at the end.
static UIView *selectionPillView(UIView *stockBar, UIView *host) {
    UIView *pill = objc_getAssociatedObject(stockBar, &kSelectionPillKey);
    if (!pill) {
        pill = [UIView new];
        pill.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        pill.layer.cornerCurve = kCACornerCurveContinuous;
        pill.userInteractionEnabled = NO;
        pill.hidden = YES;
        pill.alpha = 0;
        objc_setAssociatedObject(stockBar, &kSelectionPillKey, pill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (pill.superview != host) [host addSubview:pill];
    else [host bringSubviewToFront:pill];
    return pill;
}

// Tab bar text labels shown during expand/collapse when "Hide tab bar labels" is OFF so labels bloom
// smoothly right alongside the icons instead of appearing with a delay after handoff.
static NSArray<UILabel *> *tabLabelViews(UIView *stockBar, UIView *host, NSUInteger count) {
    NSMutableArray<UILabel *> *labels = objc_getAssociatedObject(stockBar, &kTabLabelsKey);
    if (!labels) {
        labels = [NSMutableArray array];
        objc_setAssociatedObject(stockBar, &kTabLabelsKey, labels, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    while (labels.count < count) {
        UILabel *l = [UILabel new];
        l.textAlignment = NSTextAlignmentCenter;
        l.userInteractionEnabled = NO;
        l.hidden = YES;
        l.alpha = 0;
        [labels addObject:l];
    }
    for (UILabel *l in labels) {
        if (l.superview != host) [host addSubview:l];
        else [host bringSubviewToFront:l];
    }
    return labels;
}

static CGRect barSelectionRect(SGRSystemTabBar *bar, CGPoint activeCenter, NSUInteger tabCount, UIView *host, CGRect pillInHost) {
    // Try to locate iOS 26 UITabBar's real selection indicator view centered near the active tab.
    __block CGRect best = CGRectNull;
    __block CGFloat bestDist = CGFLOAT_MAX;
    SGForEachView(bar, ^(UIView *v) {
        if (v == bar) return;
        CGSize s = v.bounds.size;
        if (s.width < 56 || s.width > pillInHost.size.width * 0.55 || s.height < 42 || s.height > pillInHost.size.height + 2) return;
        if (v.layer.cornerRadius < 14 && (![v respondsToSelector:@selector(cornerConfiguration)] || ![(id)v cornerConfiguration])) return;
        CGRect r = [host convertRect:v.bounds fromView:v];
        CGFloat d = fabs(CGRectGetMidX(r) - activeCenter.x);
        if (d < 24 && d < bestDist) {
            bestDist = d;
            best = r;
        }
    });
    if (!CGRectIsNull(best)) return best;
    CGRect inset = CGRectInset(pillInHost, 4, 4);
    CGFloat w = tabCount > 0 ? MIN(inset.size.width * 0.32, inset.size.width / (CGFloat)tabCount + 14) : inset.size.width;
    CGFloat x = MAX(CGRectGetMinX(inset), MIN(CGRectGetMaxX(inset) - w, activeCenter.x - w / 2));
    return CGRectMake(x, inset.origin.y, w, inset.size.height);
}

static CGRect barLabelRect(SGRSystemTabBar *bar, UIView *source, NSUInteger idx, CGPoint iconCenter, UIView *host, CGRect pillInHost, UIFont **fontOut, NSString **textOut) {
    NSArray<UIView *> *sources = bar.sources;
    if (idx != NSNotFound && sources.count > 0) {
        NSMutableArray<UILabel *> *found = [NSMutableArray array];
        SGForEachView(bar, ^(UIView *v) {
            if (![v isKindOfClass:UILabel.class]) return;
            UILabel *l = (UILabel *)v;
            if (!l.text.length || l.bounds.size.width < 4 || l.bounds.size.height < 6 || l.bounds.size.height > 22) return;
            [found addObject:l];
        });
        [found sortUsingComparator:^NSComparisonResult(UILabel *a, UILabel *b) {
            CGFloat ax = [bar convertPoint:CGPointMake(CGRectGetMidX(a.bounds), 0) fromView:a].x;
            CGFloat bx = [bar convertPoint:CGPointMake(CGRectGetMidX(b.bounds), 0) fromView:b].x;
            return ax < bx ? NSOrderedAscending : (ax > bx ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableArray<UILabel *> *unique = [NSMutableArray array];
        for (UILabel *l in found) {
            CGFloat x = [bar convertPoint:CGPointMake(CGRectGetMidX(l.bounds), 0) fromView:l].x;
            UILabel *prev = unique.lastObject;
            CGFloat prevX = prev ? [bar convertPoint:CGPointMake(CGRectGetMidX(prev.bounds), 0) fromView:prev].x : -1000;
            if (fabs(x - prevX) > 12) [unique addObject:l];
        }
        if (unique.count == sources.count && idx < unique.count) {
            UILabel *m = unique[idx];
            if (fontOut) *fontOut = m.font;
            if (textOut) *textOut = m.text;
            return [host convertRect:m.bounds fromView:m];
        }
    }
    UIFont *fallback = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
    NSString *title = labelIn(source).text ?: @"";
    if (fontOut) *fontOut = fallback;
    if (textOut) *textOut = title;
    CGFloat w = ceil([title sizeWithAttributes:@{NSFontAttributeName: fallback}].width) + 6;
    return CGRectMake(iconCenter.x - w / 2, CGRectGetMaxY(pillInHost) - 18, w, 13);
}

static void freezeAlphaAtPresentation(UIView *view) {
    if (!view) return;
    CALayer *pres = view.layer.presentationLayer;
    CGFloat liveAlpha = pres ? pres.opacity : view.alpha;
    [view.layer removeAllAnimations];
    view.alpha = liveAlpha;
}

// Finds the exact pixel center and size of tab `idx`'s real UIImageView inside the system UITabBar
// by sorting UITabBar's actual rendered glyph image views left-to-right (immune to UIImage copies).
static CGPoint barIconCenter(SGRSystemTabBar *bar, UIView *source, UIView *host, CGRect pillInHost) {
    NSArray<UIView *> *sources = bar.sources;
    NSUInteger idx = source ? [sources indexOfObject:source] : NSNotFound;
    if (idx != NSNotFound && sources.count > 0) {
        NSMutableArray<UIImageView *> *icons = [NSMutableArray array];
        SGForEachView(bar, ^(UIView *v) {
            if (![v isKindOfClass:UIImageView.class]) return;
            CGSize s = v.bounds.size;
            if (s.width < 12 || s.width > 42 || s.height < 12 || s.height > 42) return;
            if (!((UIImageView *)v).image) return;
            [icons addObject:(UIImageView *)v];
        });
        [icons sortUsingComparator:^NSComparisonResult(UIImageView *a, UIImageView *b) {
            CGFloat ax = [bar convertPoint:CGPointMake(CGRectGetMidX(a.bounds), 0) fromView:a].x;
            CGFloat bx = [bar convertPoint:CGPointMake(CGRectGetMidX(b.bounds), 0) fromView:b].x;
            return ax < bx ? NSOrderedAscending : (ax > bx ? NSOrderedDescending : NSOrderedSame);
        }];
        // Deduplicate paired image views belonging to the same tab item (within 12pt X).
        NSMutableArray<UIImageView *> *unique = [NSMutableArray array];
        for (UIImageView *iv in icons) {
            CGFloat x = [bar convertPoint:CGPointMake(CGRectGetMidX(iv.bounds), 0) fromView:iv].x;
            UIImageView *prev = unique.lastObject;
            CGFloat prevX = prev ? [bar convertPoint:CGPointMake(CGRectGetMidX(prev.bounds), 0) fromView:prev].x : -1000;
            if (fabs(x - prevX) > 12) [unique addObject:iv];
        }
        if (unique.count == sources.count && idx < unique.count) {
            UIImageView *match = unique[idx];
            CGRect r = [host convertRect:match.bounds fromView:match];
            return CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
        }
    }
    CGFloat slot = (idx != NSNotFound && sources.count > 0) ? ((CGFloat)idx + 0.5) / (CGFloat)sources.count : 0.5;
    BOOL hideLabels = SGFlag(SGRKeyNavbarHideLabels, YES);
    return CGPointMake(CGRectGetMinX(pillInHost) + CGRectGetWidth(pillInHost) * slot,
                       CGRectGetMidY(pillInHost) - (hideLabels ? 0 : 8));
}

// Minimizing gathers the bar into its two ends; expanding is the reverse, and both side icons physically
// glide between their exact centers in the system tab bar and the two minimized glass circles.
static void applyMinimized(UIView *stockBar, BOOL animated) {
    UIView *host = objc_getAssociatedObject(stockBar, &kHostKey);
    SGRSystemTabBar *bar = objc_getAssociatedObject(stockBar, &kBarKey);
    if (!host || !bar || !host.window) return;
    BOOL minimized = sg_minimized;

    NSArray<SGRDockButton *> *buttons = dockButtons(stockBar);
    NSArray<UIImageView *> *travel = travelGlyphs(stockBar, host);
    NSArray<UIImageView *> *existingMiddle = objc_getAssociatedObject(stockBar, &kMiddleGlyphsKey);
    NSArray<UILabel *> *existingLabels = objc_getAssociatedObject(stockBar, &kTabLabelsKey);
    UIView *existingSelPill = objc_getAssociatedObject(stockBar, &kSelectionPillKey);

    // Freeze any in-flight spring and opacity animations at their exact live presentation values.
    BOOL wasAnimating = sg_barAnimating;
    stopBarAnimator(sg_barAnimator);
    sg_barAnimator = nil;
    if (wasAnimating) {
        freezeAlphaAtPresentation(bar);
        freezeAlphaAtPresentation(existingSelPill);
        for (SGRDockButton *b in buttons) {
            freezeAlphaAtPresentation(b);
            freezeAlphaAtPresentation(b.glyph);
        }
        for (UIImageView *g in travel) freezeAlphaAtPresentation(g);
        for (UIImageView *g in existingMiddle) freezeAlphaAtPresentation(g);
        for (UILabel *l in existingLabels) freezeAlphaAtPresentation(l);
    }
    sg_barAnimating = NO;
    NSUInteger generation = ++sg_barAnimGeneration;

    CGRect circles[2], shapes[2];
    UIView *glassHost = nil;
    CGRect row = layoutDock(stockBar, host, bar, circles, shapes, &glassHost);
    NSArray<UIView *> *allSources = ((SGRSystemTabBar *)bar).sources;
    // Collect middle tab sources (everything except left active tab and right Search tab).
    NSMutableArray<UIView *> *midSources = [NSMutableArray array];
    for (UIView *s in allSources) {
        if (s != buttons[0].source && s != buttons[1].source) [midSources addObject:s];
    }
    BOOL showLabels = !SGFlag(SGRKeyNavbarHideLabels, YES);
    UIView *selPill = selectionPillView(stockBar, host);
    NSArray<UIImageView *> *midViews = middleGlyphs(stockBar, host, midSources.count);
    NSArray<UILabel *> *labelViews = tabLabelViews(stockBar, host, showLabels ? allSources.count : 0);
    // Keep z-order clean above dockContainer: selectionPill < middleGlyphs < tabLabels < travelGlyphs.
    [host bringSubviewToFront:selPill];
    for (UIImageView *g in midViews) [host bringSubviewToFront:g];
    for (UILabel *l in labelViews) [host bringSubviewToFront:l];
    for (UIImageView *g in travel) [host bringSubviewToFront:g];

    CGRect circle0 = circles[0], circle1 = circles[1];
    CGRect shape0 = shapes[0], shape1 = shapes[1];
    BOOL hasRight = ((SGRSystemTabBar *)bar).sources.count >= 2;
    bar.userInteractionEnabled = !minimized;
    for (SGRDockButton *button in buttons) button.userInteractionEnabled = minimized;
    BOOL reduced = UIAccessibilityIsReduceMotionEnabled();
    BOOL willAnimate = animated && !reduced;
    // Mark animating BEFORE calling SGRDockNowPlayingCard / [CATransaction flush] so re-entrant
    // TabBarView layout passes inside syncBar() cannot teleport the buttons or mini-player mid-setup!
    sg_barAnimating = willAnimate;
    SGRDockNowPlayingCard(minimized, row, glassHost ?: host, animated);

    // Measure exact icon centers inside the unscaled system UITabBar and circle centers in `host`.
    bar.transform = CGAffineTransformIdentity;
    CGRect pillInHost = pillIn(host, bar);
    CGPoint barCenter0 = barIconCenter(bar, buttons[0].source, host, pillInHost);
    CGPoint barCenter1 = hasRight ? barIconCenter(bar, buttons[1].source, host, pillInHost) : barCenter0;
    CGRect circle0InHost = glassHost ? [host convertRect:circle0 fromView:glassHost] : circle0;
    CGRect circle1InHost = glassHost ? [host convertRect:circle1 fromView:glassHost] : circle1;
    CGPoint dockCenter0 = CGPointMake(CGRectGetMidX(circle0InHost), CGRectGetMidY(circle0InHost));
    CGPoint dockCenter1 = CGPointMake(CGRectGetMidX(circle1InHost), CGRectGetMidY(circle1InHost));
    // Track whichever endpoint (left active tab or right Search tab) is actually selected so the
    // dark selection capsule and green active label highlight the right tab (including Search!).
    BOOL rightActive = hasRight && (buttons[1].source == sg_customSource || isActive(buttons[1].source));
    UIView *activeSrc = rightActive ? buttons[1].source : buttons[0].source;
    CGPoint activeBarCenter = rightActive ? barCenter1 : barCenter0;
    CGRect activeCircleInHost = rightActive ? circle1InHost : circle0InHost;
    CGRect selRect = barSelectionRect(bar, activeBarCenter, allSources.count, host, pillInHost);
    NSMutableArray<NSValue *> *midCenters = [NSMutableArray arrayWithCapacity:midSources.count];
    for (UIView *s in midSources) {
        [midCenters addObject:[NSValue valueWithCGPoint:barIconCenter(bar, s, host, pillInHost)]];
    }

    void (^syncTravelImages)(void) = ^{
        for (NSUInteger i = 0; i < 2; i++) {
            UIImageView *g = travel[i];
            SGRDockButton *b = buttons[i];
            g.image = b.glyph.image;
            g.tintColor = b.glyph.tintColor;
            g.bounds = CGRectMake(0, 0, kDockSize, kDockSize);
        }
        UIColor *accent = SGRAccent();
        UIColor *inactiveTint = [UIColor colorWithWhite:1 alpha:0.92];
        for (NSUInteger i = 0; i < midViews.count; i++) {
            UIImageView *g = midViews[i];
            if (i < midSources.count) {
                UIView *s = midSources[i];
                g.image = glyphOf(s, NO);
                g.tintColor = inactiveTint;
                g.bounds = CGRectMake(0, 0, kDockSize, kDockSize);
                g.center = midCenters[i].CGPointValue;
            } else {
                g.hidden = YES;
                g.alpha = 0;
            }
        }
        for (NSUInteger i = 0; i < labelViews.count; i++) {
            UILabel *l = labelViews[i];
            if (showLabels && i < allSources.count) {
                UIView *s = allSources[i];
                CGPoint ic = barIconCenter(bar, s, host, pillInHost);
                UIFont *font = nil;
                NSString *text = nil;
                CGRect lr = barLabelRect(bar, s, i, ic, host, pillInHost, &font, &text);
                l.font = font;
                l.text = text;
                l.textColor = (s == activeSrc) ? accent : inactiveTint;
                l.bounds = (CGRect){CGPointZero, CGSizeMake(lr.size.width + 4, lr.size.height + 2)};
                l.center = CGPointMake(CGRectGetMidX(lr), CGRectGetMidY(lr));
            } else {
                l.hidden = YES;
                l.alpha = 0;
            }
        }
    };

    void (^move)(void) = ^{
        for (NSUInteger i = 0; i < 2; i++) {
            SGRDockButton *button = buttons[i];
            button.useCustomGlyphX = NO;
            place(button, minimized ? (i == 0 ? circle0 : circle1) : (i == 0 ? shape0 : shape1));
            [button layoutIfNeeded];
        }
        travel[0].center = minimized ? dockCenter0 : barCenter0;
        if (hasRight) travel[1].center = minimized ? dockCenter1 : barCenter1;
        CGRect selTarget = minimized ? activeCircleInHost : selRect;
        place(selPill, selTarget);
        selPill.layer.cornerRadius = MIN(selTarget.size.width, selTarget.size.height) / 2;
    };
    void (^start)(void) = ^{
        syncTravelImages();
        // Atomic 1-frame handoff on minimize: hide `bar` in the exact same transaction `buttons[0]` appears at
        // `fullPill` so two UIGlassEffect pills are NEVER stacked (eliminating the bright white double-glass flash).
        if (minimized) bar.alpha = 0;
        for (NSUInteger i = 0; i < 2; i++) {
            SGRDockButton *button = buttons[i];
            BOOL enabled = (i == 0 || hasRight);
            button.hidden = !enabled;
            // Only the travel layer draws the two side icons during motion so they are never doubled or clipped.
            button.glyph.alpha = 0;
            if (!wasAnimating) {
                place(button, minimized ? (i == 0 ? shape0 : shape1) : (i == 0 ? circle0 : circle1));
                // On minimize, buttons[1] starts at alpha 0 inside fullPill so no inner circle ring appears,
                // then pinches into view as buttons[0] shrinks leftward.
                button.alpha = !enabled ? 0 : (minimized && i == 1 ? 0 : 1);
                [button layoutIfNeeded];
            } else if (minimized && i == 0) {
                button.alpha = 1;
            }
            UIImageView *g = travel[i];
            g.hidden = !enabled;
            if (!wasAnimating) {
                g.center = minimized ? (i == 0 ? barCenter0 : barCenter1) : (i == 0 ? dockCenter0 : dockCenter1);
                g.alpha = enabled ? 1 : 0;
            }
        }
        selPill.hidden = NO;
        if (!wasAnimating) {
            CGRect selStart = minimized ? selRect : activeCircleInHost;
            place(selPill, selStart);
            selPill.layer.cornerRadius = MIN(selStart.size.width, selStart.size.height) / 2;
            selPill.alpha = minimized ? 1 : 0;
        }
        for (NSUInteger i = 0; i < midSources.count; i++) {
            UIImageView *g = midViews[i];
            g.hidden = NO;
            if (!wasAnimating) {
                g.transform = minimized ? CGAffineTransformIdentity : CGAffineTransformMakeScale(0.74, 0.74);
                g.alpha = minimized ? 1 : 0;
            }
        }
        if (showLabels) {
            for (NSUInteger i = 0; i < allSources.count; i++) {
                UILabel *l = labelViews[i];
                l.hidden = NO;
                if (!wasAnimating) {
                    l.transform = minimized ? CGAffineTransformIdentity : CGAffineTransformMakeScale(0.80, 0.80);
                    l.alpha = minimized ? 1 : 0;
                }
            }
        }
    };
    void (^settle)(void) = ^{
        bar.transform = CGAffineTransformIdentity;
        bar.alpha = minimized ? 0 : 1;
        selPill.alpha = 0;
        selPill.hidden = YES;
        for (NSUInteger i = 0; i < 2; i++) {
            SGRDockButton *button = buttons[i];
            button.useCustomGlyphX = NO;
            button.alpha = (minimized && (i == 0 || hasRight)) ? 1 : 0;
            button.glyph.alpha = (minimized && (i == 0 || hasRight)) ? 1 : 0;
            button.hidden = !minimized || (i == 1 && !hasRight);
            UIImageView *g = travel[i];
            g.transform = CGAffineTransformIdentity;
            g.alpha = 0;
            g.hidden = YES;
        }
        for (UIImageView *g in midViews) {
            g.transform = CGAffineTransformIdentity;
            g.alpha = 0;
            g.hidden = YES;
        }
        for (UILabel *l in labelViews) {
            l.transform = CGAffineTransformIdentity;
            l.alpha = 0;
            l.hidden = YES;
        }
    };
    if (!willAnimate) {
        [UIView performWithoutAnimation:^{ start(); move(); settle(); }];
        return;
    }
    [UIView performWithoutAnimation:start];
    // Flush the start state to CoreAnimation BEFORE starting the spring!
    [CATransaction flush];

    UISpringTimingParameters *spring = [[UISpringTimingParameters alloc] initWithMass:kDockSpringMass
                                                                            stiffness:kDockSpringStiffness
                                                                              damping:kDockSpringDampingVal
                                                                      initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *morph = [[UIViewPropertyAnimator alloc] initWithDuration:0 timingParameters:spring];
    [morph addAnimations:move];
    [morph addCompletion:^(UIViewAnimatingPosition finalPosition) {
        if (generation != sg_barAnimGeneration) return;
        sg_barAnimating = NO;
        sg_barAnimator = nil;
        if (finalPosition == UIViewAnimatingPositionEnd) {
            [UIView performWithoutAnimation:settle];
        }
    }];

    // Subtle organic mid-flight breath on the gliding side icons (1.0 -> 1.07 -> 1.0), completing before 0.28s handoff.
    for (NSUInteger i = 0; i < 2; i++) {
        if (i == 1 && !hasRight) continue;
        UIImageView *g = travel[i];
        [UIView animateWithDuration:0.10 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            g.transform = CGAffineTransformMakeScale(1.07, 1.07);
        } completion:^(BOOL finished) {
            if (generation != sg_barAnimGeneration) return;
            [UIView animateWithDuration:0.16 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0
                                options:UIViewAnimationOptionAllowUserInteraction animations:^{
                g.transform = CGAffineTransformIdentity;
            } completion:nil];
        }];
    }

    UIViewAnimationOptions curveOpt = UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseInOut;
    if (minimized) {
        // Active selection capsule, middle tab icons, and labels smoothly fade out as the pill collapses.
        [UIView animateWithDuration:0.10 delay:0 options:curveOpt animations:^{
            selPill.alpha = 0;
            for (NSUInteger i = 0; i < midSources.count; i++) {
                midViews[i].alpha = 0;
                midViews[i].transform = CGAffineTransformMakeScale(0.74, 0.74);
            }
            if (showLabels) {
                for (NSUInteger i = 0; i < allSources.count; i++) {
                    labelViews[i].alpha = 0;
                    labelViews[i].transform = CGAffineTransformMakeScale(0.80, 0.80);
                }
            }
        } completion:nil];
        // `bar` was already swapped out atomically in `start()` so only one glass pill is ever visible.
        // Right glass droplet pinches into view smoothly inside the same UIGlassContainerEffect (native merge, zero double-stack).
        if (hasRight) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (generation != sg_barAnimGeneration) return;
                [UIView animateWithDuration:0.11 delay:0 options:curveOpt animations:^{
                    buttons[1].alpha = 1;
                } completion:nil];
            });
        }
    } else {
        // Right droplet merges into buttons[0] inside UIGlassContainerEffect while expanding.
        if (hasRight) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (generation != sg_barAnimGeneration) return;
                [UIView animateWithDuration:0.10 delay:0 options:curveOpt animations:^{
                    buttons[1].alpha = 0;
                } completion:nil];
            });
        }
        // Active selection capsule & tab text labels bloom in immediately (0.04s -> 0.21s) with zero delay!
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != sg_barAnimGeneration) return;
            [UIView animateWithDuration:0.17 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
                selPill.alpha = 1;
                if (showLabels) {
                    for (NSUInteger i = 0; i < allSources.count; i++) {
                        labelViews[i].alpha = 1;
                        labelViews[i].transform = CGAffineTransformIdentity;
                    }
                }
            } completion:nil];
        });
        // Middle tab icons (Your Library, Create) bloom smoothly into place as the expanding pill sweeps over them.
        if (midSources.count) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (generation != sg_barAnimGeneration) return;
                [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
                    for (NSUInteger i = 0; i < midSources.count; i++) {
                        midViews[i].alpha = 1;
                        midViews[i].transform = CGAffineTransformIdentity;
                    }
                } completion:nil];
            });
        }
        // At 0.28s the ζ=0.856 spring is within 0.3% (<0.7pt) of `fullPill`: perform an immediate atomic 1-frame
        // handoff to `bar` so all tab icons & labels appear the instant the pill opens (zero 400ms cooldown, zero flash!).
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.28 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != sg_barAnimGeneration) return;
            sg_barAnimGeneration++;
            stopBarAnimator(sg_barAnimator);
            sg_barAnimator = nil;
            sg_barAnimating = NO;
            [UIView performWithoutAnimation:settle];
        });
    }

    sg_barAnimator = morph;
    [morph startAnimation];
}

#pragma mark - the system bar

@implementation SGRSystemTabBar

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSUInteger index = [self.items indexOfObject:item];
    if (index == NSNotFound || index >= self.sources.count) return;
    // A stock tab chosen for real takes the highlight back from the mod's own tab.
    if (sg_customSource) sg_customSource = nil;
    // Home tapped while on Home pops Spotify's stack, which would take Mod Settings straight off it.
    if (!self.holding) forwardTap(self.sources[index]);
    // Spotify repaints its labels a moment later; a tap it did not take snaps the selection back.
    UIView *stockBar = self.stockBar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (stockBar) syncBar(stockBar);
    });
}

- (UITabBarItem *)itemAt:(CGPoint)point {
    __block UITabBarItem *nearest = nil;
    __block CGFloat best = CGFLOAT_MAX;
    SGForEachView(self, ^(UIView *v) {
        BOOL label = [v isKindOfClass:UILabel.class], glyph = [v isKindOfClass:UIImageView.class];
        if ((!label && !glyph) || v.bounds.size.width < 1) return;
        CGFloat distance = fabs([v convertPoint:CGPointMake(CGRectGetMidX(v.bounds), 0) toView:self].x - point.x);
        if (distance >= best) return;
        for (UITabBarItem *item in self.items) {
            UIImage *image = glyph ? ((UIImageView *)v).image : nil;
            if (label ? ![((UILabel *)v).text isEqualToString:item.title] : !image || (image != item.image && image != item.selectedImage)) continue;
            best = distance;
            nearest = item;
            break;
        }
    });
    return nearest;
}

// UIView asks itself this for its own recognizers too, so only the hold is answered here.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    if (recognizer != self.hold) return [super gestureRecognizerShouldBegin:recognizer];
    NSUInteger index = [self.items indexOfObject:[self itemAt:[recognizer locationInView:self]]];
    return index < self.sources.count && isHome(self.sources[index], self.stockBar);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)held:(UILongPressGestureRecognizer *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) {
        self.holding = YES;
        SGOpenModSettings(self);
    } else if (hold.state != UIGestureRecognizerStateChanged) {
        // The bar may still pick Home as the finger lifts, after this.
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            weakSelf.holding = NO;
        });
    }
}

@end

static const CGFloat kFadeRise = 112;
static const NSUInteger kFadeStops = 7;

@interface SGRTabBarHost : UIView
- (void)setFadeVisible:(BOOL)visible;
@end

@implementation SGRTabBarHost {
    CAGradientLayer *_fade;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _fade = [CAGradientLayer layer];
    NSNull *off = NSNull.null;
    _fade.actions = @{@"bounds": off, @"position": off, @"frame": off};
    // Smoothstep black bottom gradient (0.0 -> 0.85) so toggling "Bottom navbar gradient" ON/OFF is clearly visible.
    NSMutableArray *colors = [NSMutableArray array], *locations = [NSMutableArray array];
    for (NSUInteger i = 0; i < kFadeStops; i++) {
        CGFloat t = (CGFloat)i / (kFadeStops - 1);
        [colors addObject:(id)[UIColor colorWithWhite:0 alpha:0.85 * t * t * (3 - 2 * t)].CGColor];
        [locations addObject:@(t)];
    }
    _fade.colors = colors;
    _fade.locations = locations;
    self.clipsToBounds = NO;
    _fade.hidden = !SGFlag(SGRKeyNavbarBottomGradient, YES);
    [self.layer insertSublayer:_fade atIndex:0];
    return self;
}

static UIViewController *containerOf(UIView *stockBar);

static char kSavedBottomMaskKey;

static void walkBottomScrims(UIView *view, UIView *stockBar, UIView *host, UIWindow *window, BOOL visible) {
    if (!view || view == stockBar || view == host || [view isKindOfClass:UITableViewCell.class] || [view isKindOfClass:UICollectionViewCell.class]) return;
    if ([view isKindOfClass:UIVisualEffectView.class]) return;
    CGFloat screenW = window.bounds.size.width;
    CGFloat screenH = window.bounds.size.height;
    if (screenW > 0 && screenH > 0) {
        CGRect inWin = [view convertRect:view.bounds toView:window];
        NSString *cls = NSStringFromClass(view.class);
        BOOL bottomBand = (CGRectGetMaxY(inWin) >= screenH - 40 && inWin.size.height >= 30 && inWin.size.height <= 300
                           && inWin.size.width >= screenW * 0.85);
        if (bottomBand) {
            BOOL isGrad = [cls containsString:@"Gradient"] || [cls containsString:@"Scrim"] || [cls containsString:@"Fade"]
                || [view.layer isKindOfClass:CAGradientLayer.class];
            if (isGrad) {
                view.hidden = !visible;
                view.alpha = visible ? 1 : 0;
            }
            for (CALayer *layer in view.layer.sublayers) {
                if ([layer isKindOfClass:CAGradientLayer.class] && layer.bounds.size.width >= screenW * 0.85) {
                    layer.hidden = !visible;
                    layer.opacity = visible ? 1 : 0;
                }
            }
        }
        // Also handle full-screen containers whose layer.mask is a bottom-fading CAGradientLayer.
        if (inWin.size.width >= screenW * 0.85 && inWin.size.height >= screenH * 0.5) {
            CALayer *saved = objc_getAssociatedObject(view, &kSavedBottomMaskKey);
            if (!visible && [view.layer.mask isKindOfClass:CAGradientLayer.class]) {
                CAGradientLayer *grad = (CAGradientLayer *)view.layer.mask;
                id lastColor = grad.colors.lastObject;
                if (lastColor && CGColorGetAlpha((__bridge CGColorRef)lastColor) < 0.5) {
                    objc_setAssociatedObject(view, &kSavedBottomMaskKey, grad, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    view.layer.mask = nil;
                }
            } else if (visible && saved && !view.layer.mask) {
                view.layer.mask = saved;
            }
        }
    }
    for (UIView *sub in view.subviews) {
        walkBottomScrims(sub, stockBar, host, window, visible);
    }
}

static void applyBottomGradientToStockBar(UIView *stockBar, BOOL visible) {
    if (!stockBar) return;
    stockBar.clipsToBounds = NO;
    UIView *host = objc_getAssociatedObject(stockBar, &kHostKey);
    UIWindow *window = stockBar.window;
    if (!window) return;
    // Walk from TabBarContainerImpl's root view so Spotify 9.1.90's wrapped LiquidGlass.GradientView
    // bottom scrims (siblings of stockBar's superview or inside child containers) are toggled cleanly.
    UIViewController *container = containerOf(stockBar);
    UIView *root = container.viewIfLoaded ?: stockBar.superview;
    if (root) {
        for (UIView *sub in root.subviews) {
            walkBottomScrims(sub, stockBar, host, window, visible);
        }
        // Also check root's direct sublayers for any bottom CAGradientLayer scrim.
        for (CALayer *layer in root.layer.sublayers) {
            if ([layer isKindOfClass:CAGradientLayer.class]
                && CGRectGetMaxY(layer.frame) >= root.bounds.size.height - 40
                && layer.frame.size.width >= window.bounds.size.width * 0.85) {
                layer.hidden = !visible;
                layer.opacity = visible ? 1 : 0;
            }
        }
    }
}

- (void)setFadeVisible:(BOOL)visible {
    _fade.hidden = !visible;
    _fade.opacity = visible ? 1 : 0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    BOOL visible = SGFlag(SGRKeyNavbarBottomGradient, YES);
    _fade.hidden = !visible;
    _fade.opacity = visible ? 1 : 0;
    CGRect bounds = self.bounds;
    CGRect fade = CGRectMake(0, -kFadeRise, bounds.size.width, bounds.size.height + kFadeRise);
    if (!CGRectEqualToRect(_fade.frame, fade)) _fade.frame = fade;
}

- (UIEdgeInsets)safeAreaInsets {
    UIEdgeInsets insets = [super safeAreaInsets];
    insets.bottom = MAX(0, insets.bottom - sg_room);
    return insets;
}

// Minimized, the row between the two buttons is the now playing card's: a touch there is not the host's.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return sg_minimized && hit == self ? nil : hit;
}
@end

void SGRSetTabBarGradientVisible(BOOL visible) {
    UIView *stockBar = sg_stockBar;
    if (stockBar) {
        applyBottomGradientToStockBar(stockBar, visible);
        syncBar(stockBar);
    }
    UIView *host = objc_getAssociatedObject(stockBar, &kHostKey);
    if ([host isKindOfClass:SGRTabBarHost.class]) {
        [(SGRTabBarHost *)host setFadeVisible:visible];
        [host setNeedsLayout];
        [host layoutIfNeeded];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:@"spotifyglass.redesign.navbar.bottomGradientChanged" object:nil];
    SGRRefreshTabBar();
}

@interface SGRHomeHold : UILongPressGestureRecognizer
@end

@implementation SGRHomeHold
+ (void)held:(SGRHomeHold *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) SGOpenModSettings(hold.view);
}
@end

// On Spotify's own bar a hold that begins fails the item's tap recognizer, so Home is not tapped too.
static void holdHome(UIView *stockBar) {
    UIView *home = SGRowIn(stockBar).arrangedSubviews.firstObject;
    if (!home) return;
    for (UIGestureRecognizer *recognizer in home.gestureRecognizers) {
        if ([recognizer isKindOfClass:SGRHomeHold.class]) return;
    }
    [home addGestureRecognizer:[[SGRHomeHold alloc] initWithTarget:SGRHomeHold.class action:@selector(held:)]];
}

static void logBarOnce(UITabBar *bar) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SGLogLong(@"navbar", [NSString stringWithFormat:@"system tab bar %@\n%@", NSStringFromCGRect(bar.superview.frame), [bar recursiveDescription]]);
        });
    });
}

#pragma mark - room for the glass bar

static const CGFloat kStockRow = 49;

static CGFloat glassHeight(UITabBar *bar, UIView *stockBar) {
    if (sg_room < 0.5 || sg_glassHeight <= 0) sg_glassHeight = [bar sizeThatFits:CGSizeMake(stockBar.bounds.size.width, kStockRow)].height;
    return sg_glassHeight;
}

static UIViewController *containerOf(UIView *stockBar) {
    Class containerClass = NSClassFromString(@"_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl");
    for (UIResponder *r = stockBar.nextResponder; r; r = r.nextResponder) {
        if ([r isKindOfClass:containerClass]) return (UIViewController *)r;
    }
    return nil;
}

static void makeRoom(UIViewController *container) {
    UIView *stockBar = sg_stockBar;
    UITabBar *bar = stockBar ? objc_getAssociatedObject(stockBar, &kBarKey) : nil;
    if (!bar.window || !container.isViewLoaded || ![stockBar isDescendantOfView:container.view]) return;
    UIEdgeInsets extra = container.additionalSafeAreaInsets;
    CGFloat inset = container.view.safeAreaInsets.bottom - extra.bottom;
    CGFloat height = glassHeight(bar, stockBar);
    // Spotify's regular width bar is a fixed 76 pt that ignores the inset.
    BOOL compact = container.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassCompact;
    CGFloat room = compact ? MAX(0, ceil(height - kStockRow - inset)) : 0;
    if (fabs(extra.bottom - room) < 0.5) return;
    sg_room = extra.bottom = room;
    container.additionalSafeAreaInsets = extra;
    SGLog(@"tab bar: %.0f pt of room made under Spotify's bar for the glass bar's %.0f, over an inset of %.0f", room, height, inset);
}

static void syncBar(UIView *stockBar) {
    sg_stockBar = stockBar;

    SGRSystemTabBar *bar = objc_getAssociatedObject(stockBar, &kBarKey);
    if (!bar) {
        bar = [[SGRSystemTabBar alloc] initWithFrame:stockBar.bounds];
        bar.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        bar.delegate = bar;
        bar.stockBar = stockBar;
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:bar action:@selector(held:)];
        hold.delegate = bar;
        [bar addGestureRecognizer:hold];
        bar.hold = hold;
        objc_setAssociatedObject(stockBar, &kBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SGRTabBarHost *host = [SGRTabBarHost new];
        [host addSubview:bar];
        objc_setAssociatedObject(stockBar, &kHostKey, host, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIColor *accent = SGRAccent();
    if (![bar.tintColor isEqual:accent]) bar.tintColor = accent;
    UIView *host = objc_getAssociatedObject(stockBar, &kHostKey);

    for (UIView *sub in stockBar.subviews) {
        if (sub == host) continue;
        if (sub.alpha != 0) sub.alpha = 0;
        if (sub.userInteractionEnabled) sub.userInteractionEnabled = NO;
    }
    stockBar.superview.layer.backgroundColor = NULL;
    applyBottomGradientToStockBar(stockBar, SGFlag(SGRKeyNavbarBottomGradient, YES));

    NSArray<UIView *> *sources = tabItems(stockBar);
    if (!sources.count) return;
    // An item with no title is drawn by UIKit as its glyph alone, centred, on a bar of the same height.
    BOOL hideLabels = SGFlag(SGRKeyNavbarHideLabels, YES);

    if (![sources isEqualToArray:bar.sources]) {
        NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
        for (UIView *source in sources) [items addObject:[[UITabBarItem alloc] initWithTitle:hideLabels ? nil : labelIn(source).text image:nil tag:items.count]];
        bar.sources = sources;
        [bar setItems:items animated:NO];
        NSMutableString *out = [NSMutableString stringWithString:@"tab bar icons"];
        for (UIView *source in sources) {
            UIView *live = iconIn(source);
            id icon = live ? encoreIconOf(live) : nil;
            id variant = [icon respondsToSelector:NSSelectorFromString(@"active")] ? ((id (*)(id, SEL))objc_msgSend)(icon, NSSelectorFromString(@"active")) : nil;
            [out appendFormat:@"\n  %@: %@ icon %@ active-variant %@ live-isActive %d label-white %d", labelIn(source).text, NSStringFromClass(live.class),
                 [icon respondsToSelector:@selector(name)] ? [icon name] : icon, [variant respondsToSelector:@selector(name)] ? [variant name] : variant,
                 [live respondsToSelector:@selector(isActive)] ? [(SPTEncoreIconView *)live isActive] : -1, isActive(source)];
        }
        SGLogLong(@"navbar", out);
    }

    UITabBarItem *selected = nil;
    // The mod's own tab wins while it is last known as the open one; once the custom item is gone from
    // the row, Spotify's own state takes the lead again.
    if (sg_customSource) {
        for (NSUInteger i = 0; i < sources.count; i++)
            if (sources[i] == sg_customSource) { selected = bar.items[i]; break; }
        if (!selected) sg_customSource = nil;
    }
    BOOL missing = NO;
    for (NSUInteger i = 0; i < sources.count; i++) {
        UITabBarItem *item = bar.items[i];
        UIImage *image = glyphOf(sources[i], sources[i] == sg_customSource);
        UIImage *selectedImage = glyphOf(sources[i], YES);
        if (image) item.image = image;
        if (selectedImage) item.selectedImage = selectedImage;
        missing |= !item.image || !item.selectedImage;
        NSString *title = hideLabels ? nil : labelIn(sources[i]).text;
        if (hideLabels ? item.title != nil : title.length && ![title isEqualToString:item.title]) item.title = title;
        if (!selected && isActive(sources[i])) selected = item;
    }
    if (selected && bar.selectedItem != selected) bar.selectedItem = selected;
    // Deduplicated fast cold-launch retry: poll every 50ms at startup so icons appear immediately
    // instead of waiting 250-500ms, and hide the half-built host briefly until initial icons resolve.
    static NSUInteger retries;
    static BOOL retryScheduled, initialRevealed;
    static CFTimeInterval firstMissingAt;
    if (missing && retries < 40) {
        if (!firstMissingAt) firstMissingAt = CACurrentMediaTime();
        if (!retryScheduled) {
            retryScheduled = YES;
            retries++;
            double delay = retries <= 12 ? 0.05 : 0.15;
            __weak UIView *weakStock = stockBar;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                retryScheduled = NO;
                if (weakStock) syncBar(weakStock);
            });
        }
    }

    CGRect bounds = stockBar.bounds;
    CGFloat width = bounds.size.width;
    CGFloat height = MAX(bounds.size.height, glassHeight(bar, stockBar));
    CGRect frame = CGRectMake(0, CGRectGetMaxY(bounds) - height, width, height);
    if (!CGRectEqualToRect(host.frame, frame)) host.frame = frame;
    place(bar, host.bounds);
    if (host.superview != stockBar) [stockBar addSubview:host];
    else if (stockBar.subviews.lastObject != host) [stockBar bringSubviewToFront:host];
    if (host.window && !sg_barAnimating) {
        UIView *glassHost = nil;
        CGRect row = layoutDock(stockBar, host, bar, NULL, NULL, &glassHost);
        if (sg_minimized) SGRDockNowPlayingCard(YES, row, glassHost ?: host, NO);
    }
    if (!initialRevealed) {
        BOOL ready = (!missing && width > 100) || (firstMissingAt > 0 && CACurrentMediaTime() - firstMissingAt > 0.35);
        if (!ready) {
            host.alpha = 0;
        } else {
            initialRevealed = YES;
            if (host.alpha < 1) {
                [UIView animateWithDuration:0.15 animations:^{ host.alpha = 1; }];
            }
        }
    }
    logBarOnce(bar);
    makeRoom(containerOf(stockBar));
}

#pragma mark - hooks

static UIView *tabBarOf(UIView *item) {
    Class barClass = NSClassFromString(@"_TtC23NavigationUI_TabBarImpl10TabBarView");
    for (UIView *v = item.superview; v; v = v.superview) if ([v isKindOfClass:barClass]) return v;
    return nil;
}

// Set while the bar lays its items out itself, so each item's pass leaves the work to the bar's one.
static BOOL sg_barPass, sg_itemsLaidOut;

%hook _TtC23NavigationUI_TabBarImpl10TabBarView
// Minimized, the middle of the row is the now playing card's, which lies under this view.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = %orig;
    return sg_minimized && hit == (UIView *)self ? nil : hit;
}
- (void)layoutSubviews {
    %orig;
    SGRComposeTabBar((UIView *)self);
    sg_barPass = YES;
    sg_itemsLaidOut = NO;
    for (UIView *sub in ((UIView *)self).subviews) {
        if (![sub isKindOfClass:SGRTabBarHost.class]) [sub layoutIfNeeded];
    }
    sg_barPass = NO;
    if (sg_itemsLaidOut) SGRComposeTabBar((UIView *)self);
    holdHome((UIView *)self);
    syncBar((UIView *)self);
    SGRLogTabBarRow((UIView *)self);
}
%end

// The bar's own pass runs before Spotify has filled the row; the items lay out as they arrive.
static void itemDidLayOut(UIView *item) {
    if (sg_barPass) {
        sg_itemsLaidOut = YES;
        return;
    }
    UIView *bar = tabBarOf(item);
    if (!bar) return;
    SGRComposeTabBar(bar);
    holdHome(bar);
    syncBar(bar);
    SGRLogTabBarRow(bar);
}

%hook _TtC23NavigationUI_TabBarImpl21TabBarItemElementView
- (void)layoutSubviews {
    %orig;
    itemDidLayOut((UIView *)self);
}
%end

%hook _TtC25CreateMenu_TabBarItemImpl24CreateMenuTabBarItemView
- (void)layoutSubviews {
    %orig;
    itemDidLayOut((UIView *)self);
}
%end

// A tab changed from elsewhere (a link, the side drawer) repaints the labels without a layout pass.
%hook _TtC23NavigationUI_TabBarImpl19TabBarContainerImpl
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *bar = sg_stockBar;
    if (bar) applyBottomGradientToStockBar(bar, SGFlag(SGRKeyNavbarBottomGradient, YES));
}
- (void)setSelectedViewController:(UIViewController *)controller {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *bar = sg_stockBar;
        if (bar) syncBar(bar);
    });
}
- (void)viewSafeAreaInsetsDidChange {
    %orig;
    makeRoom((UIViewController *)self);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[
        @"_TtC23NavigationUI_TabBarImpl10TabBarView",
        @"_TtC23NavigationUI_TabBarImpl21TabBarItemElementView",
        @"_TtC25CreateMenu_TabBarItemImpl24CreateMenuTabBarItemView",
        @"_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl",
    ]);
}
