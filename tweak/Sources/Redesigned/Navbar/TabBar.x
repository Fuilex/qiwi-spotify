#import "Settings/SGModLanguage.h"
#import "Redesigned/Kit/SGMusicLook.h"
#import "Core/SGCore.h"
#import "Navbar.h"
#import "DockMotion.h"
#import "Core/SGMotionRate.h"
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
@property (nonatomic) NSUInteger iconRetries;
@property (nonatomic) BOOL retryPending;
@property (nonatomic, copy) NSArray<NSValue *> *measuredIconOffsets;
@property (nonatomic) CGSize measuredPillSize;
@property (nonatomic) BOOL measuredWithLabels;
@property (nonatomic) UIUserInterfaceLayoutDirection measuredDirection;
@end

static void syncBar(UIView *stockBar);
static void applyMinimized(UIView *stockBar, BOOL animated);

// The mod's own tab the user last opened a page with; it overrides Spotify's label whites until a stock
// tab is tapped, because Spotify has no idea one of the mod's tabs is showing a page.
static __weak UIView *sg_customSource;
// Spotify can rebuild the source views during navigation. Keep the requested
// tab by title while its label colors still describe the previous screen.
static NSString *sg_pendingDockTitle;
static NSUInteger sg_dockTapID;
static __weak UIViewController *sg_lastTabController;
static __weak UIViewController *sg_dockChoiceController;

static void clearDockChoice(void) {
    sg_pendingDockTitle = nil;
    sg_dockChoiceController = nil;
    ++sg_dockTapID;
}

void SGRTabBarMarkCustomSelected(UIView *customItem) {
    clearDockChoice();
    sg_customSource = customItem;
    UIView *stockBar = sg_stockBar;
    if (customItem && stockBar) syncBar(stockBar);
}

#pragma mark - minimizing the glass bar

// TabBarMinimize.x decides this from a page's scroll. Minimized, the bar gives way to its first and last tab as two
// round glass buttons at its ends, and the now playing card takes the row between them (applyMinimized).
static BOOL sg_minimized;
static BOOL sg_barAnimating;
static __weak UIView *sg_deferredBar;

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
    UIStackView *stack = SGRowIn(tabBar);
    // On the first pass the frames still describe Spotify's original order.
    // Use the same composition as placeRow even before the next layout pass.
    NSArray<UIView *> *order = SGRNavbarOrderedItems(stack) ?: stack.arrangedSubviews;
    NSMutableArray<UIView *> *items = [NSMutableArray array];
    for (UIView *item in order) {
        if (item.superview == stack && !item.hidden && item.bounds.size.width >= 20) [items addObject:item];
    }
    return items;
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
    UILabel *label = labelIn(item);
    if (sg_pendingDockTitle.length) return [label.text isEqualToString:sg_pendingDockTitle];
    UIColor *color = label.textColor;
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
    if (size.width <= 0 || size.height <= 0) return nil;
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

static NSString *musicTabTitle(NSString *title) {
    if (!SGMusicDock() && !SGMusicLibrary()) return title;
    NSString *key = [title.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([key isEqual:@"your library"] || [key isEqual:@"library"] || [key isEqual:@"моя медиатека"] ||
        [key isEqual:@"медиатека"] || [key isEqual:@"ваша медиатека"]) return SGModText(@"Library");
    return title;
}

static NSString *appleMusicSymbolForTab(NSString *title) {
    if (!title.length) return nil;
    static NSDictionary<NSString *, NSString *> *symbols;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        symbols = @{
            @"home": @"house.fill",
            @"главная": @"house.fill",
            @"listen now": @"house.fill",
            @"search": @"magnifyingglass",
            @"поиск": @"magnifyingglass",
            @"your library": @"square.stack.fill",
            @"library": @"square.stack.fill",
            @"create": @"plus.circle.fill",
            @"создать": @"plus.circle.fill",
            @"browse": @"square.grid.2x2.fill",
            @"radio": @"dot.radiowaves.left.and.right",
        };
    });
    return symbols[title.lowercaseString];
}

static UIImage *musicLibraryGlyph(void) {
    static UIImage *symbol;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(24,26)];
        UIImage *drawing = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [UIColor.whiteColor setFill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(6,0,12,1.5) cornerRadius:.75] fill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4,3,16,1.5) cornerRadius:.75] fill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(2,6,20,20) cornerRadius:3.6] fill];
            UIImage *notes = [UIImage systemImageNamed:@"music.note" withConfiguration:
                [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold]];
            [notes drawInRect:CGRectMake(6,9,12,14) blendMode:kCGBlendModeDestinationOut alpha:1];
        }];
        symbol = [drawing imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    });
    return symbol;
}

static UIImage *glyphOf(UIView *item, BOOL active) {
    if (SGMusicDock()) {
        NSString *tabTitle = labelIn(item).text.lowercaseString;
        if ([tabTitle isEqual:@"library"] || [tabTitle isEqual:@"your library"] ||
            [tabTitle containsString:@"медиатек"] || [tabTitle containsString:@"библиотек"]) return musicLibraryGlyph();
    }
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
        if ((SGMusicDock() || SGFlag(SGRKeyNavbarAppleIcons, NO))) {
            NSString *symbol = appleMusicSymbolForTab(title);
            if (symbol) return customGlyph(symbol, YES);
        }
        UIImage *defaultIcon = stockGlyph(SGRNavbarDefaultIcon(stockEntry[SGRNavbarID] ?: title), active);
        if (defaultIcon) return defaultIcon;
    }

    UIView *live = iconIn(item);
    if (!live) return nil;
    CGSize size = live.bounds.size;
    if (size.width <= 0 || size.height <= 0) return nil;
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

static BOOL forwardTap(UIView *item) {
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
    return sent;
}

#pragma mark - the two round buttons

static const CGFloat kDockSize = 48, kDockContainerTopPad = 120;
typedef void (^SGRDockRenderer)(SGRDockPose pose, BOOL finished);

@interface SGRDockTimeline : NSObject
@property (nonatomic, readonly) SGRDockPose pose;
@property (nonatomic, readonly) SGRDockPose velocity;
- (void)startFrom:(SGRDockPose)pose velocity:(SGRDockPose)velocity compact:(BOOL)compact render:(SGRDockRenderer)render;
- (void)stop;
@end

@implementation SGRDockTimeline {
    CADisplayLink *_link;
    SGRDockPose _from, _initialVelocity;
    CFTimeInterval _start, _duration, _previous;
    BOOL _compact;
    SGRDockRenderer _render;
}

- (void)stop {
    [_link invalidate];
    _link = nil;
    _render = nil;
}

- (void)tick:(CADisplayLink *)link {
    if (link != _link) return;
    double gap = link.targetTimestamp - _previous;
    if (gap <= 0) return;
    double dt = SGRDockFrameStep(gap, link.targetTimestamp - link.timestamp);
    _start += gap - dt;
    double t = gap >= 0.25 ? 1 : MIN(1, (link.targetTimestamp - _start) / _duration);
    SGRDockPose next = SGRDockSample(_from, _initialVelocity, _compact, t);
    if (dt > 0.001) {
        _velocity = (SGRDockPose){(next.tabs - _pose.tabs) / dt,
                                 (next.squeeze - _pose.squeeze) / dt,
                                 (next.drop - _pose.drop) / dt};
    }
    _previous = link.targetTimestamp;
    _pose = next;
    SGRDockRenderer render = _render;
    if (t >= 1.0) [self stop];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{ render(self->_pose, t >= 1.0); }];
    [CATransaction commit];
}

- (void)startFrom:(SGRDockPose)pose velocity:(SGRDockPose)velocity compact:(BOOL)compact render:(SGRDockRenderer)render {
    _from = _pose = pose;
    _initialVelocity = _velocity = velocity;
    _compact = compact;
    _render = [render copy];
    _duration = MAX(0.001, SGRDockDuration(pose, compact));
    _start = _previous = CACurrentMediaTime();
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    _link.preferredFrameRateRange = SGMotionRate(sg_stockBar.window);
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
@end

static SGRDockTimeline *sg_barAnimator;

// Hosts the two dock buttons and the docked mini player in one UIGlassContainerEffect so iOS 26 morphs
// and pinches their Liquid Glass shapes continuously, like Apple Music's tab bar.
@interface SGRGlassDockContainer : UIVisualEffectView
@end

@implementation SGRGlassDockContainer
- (instancetype)init {
    Class containerClass = NSClassFromString(@"UIGlassContainerEffect");
    UIVisualEffect *effect = containerClass ? [containerClass new] : nil;
    if (effect && [effect respondsToSelector:@selector(setSpacing:)]) {
        // Only the two navigation surfaces share this glass. Keep their neck
        // connected briefly after Search moves beyond the edge of the row.
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(effect, @selector(setSpacing:), (CGFloat)38);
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

// Tapping an inactive circle switches to its tab and expands the bar; tapping the active tab's circle
// simply expands the bar in place without popping the current navigation stack (like Apple Music).
static void activateDockSource(UIView *source) {
    BOOL active = sg_customSource ? source == sg_customSource : isActive(source);
    if (source && !active) {
        UIView *oldCustom = sg_customSource;
        sg_customSource = nil;
        sg_dockChoiceController = nil;
        sg_pendingDockTitle = [labelIn(source).text copy];
        NSUInteger tapID = ++sg_dockTapID;
        // Set the real UITabBar selection before a synchronous expansion.
        if (sg_stockBar) syncBar(sg_stockBar);
        if (!forwardTap(source)) {
            clearDockChoice();
            sg_customSource = oldCustom;
            if (sg_stockBar) syncBar(sg_stockBar);
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.80 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (tapID != sg_dockTapID) return;
                clearDockChoice();
                if (sg_stockBar) syncBar(sg_stockBar);
            });
        }
    }
    SGRSetTabBarMinimized(NO, YES);
}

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
- (void)tapped {
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        static char kBounceAnimKey;
        UIViewPropertyAnimator *old = objc_getAssociatedObject(_glyph, &kBounceAnimKey);
        if (old.isRunning) [old stopAnimation:YES];
        _glyph.transform = CGAffineTransformMakeScale(0.84, 0.84);
        UIViewPropertyAnimator *anim = SGSpringAnimator(0.42, 0.30, CGVectorMake(0, 0), ^{
            self->_glyph.transform = CGAffineTransformIdentity;
        }, nil);
        objc_setAssociatedObject(_glyph, &kBounceAnimKey, anim, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [anim startAnimation];
    }
    activateDockSource(self.source);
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
    return SGRNavbarIsSearchTitle(labelIn(item).text);
}

// The active tab on the left and Search (or last tab) on the right, matching Apple Music's minimized dock.
static CGRect layoutDock(UIView *stockBar, UIView *host, UITabBar *bar, CGRect circles[2], CGRect shapes[2], UIView **glassHostOut) {
    NSArray<UIView *> *sources = ((SGRSystemTabBar *)bar).sources;
    SGRGlassDockContainer *container = dockContainer(stockBar, host);
    UIView *glassHost = container.contentView;
    if (glassHostOut) *glassHostOut = glassHost;
    NSArray<SGRDockButton *> *buttons = dockButtons(stockBar);
    CGRect pill = pillIn(host, bar);
    CGFloat inset = SGMusicDock() ? MIN(8,SGRDockInset(pill.size.width,kDockSize)) : SGRDockInset(pill.size.width, kDockSize);
    CGFloat gap = SGMusicDock() ? 14 : 8 + 0.75 * inset;
    CGFloat middle = CGRectGetMidY(pill);
    CGRect left = CGRectMake(CGRectGetMinX(pill) + inset, middle - kDockSize / 2, kDockSize, kDockSize);
    CGRect right = CGRectOffset(left, pill.size.width - 2 * inset - kDockSize, 0);
    // The same native panes remain mounted throughout the transition.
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
    UIView *previousLeft = buttons.firstObject.source;
    if (sg_pendingDockTitle && activeSource == rightSource && previousLeft &&
        previousLeft != rightSource && [sources containsObject:previousLeft]) {
        leftSource = previousLeft;
    }
    if (leftSource == rightSource && sources.count > 1) {
        for (UIView *s in sources) {
            if (s != rightSource) { leftSource = s; break; }
        }
    }

    UIColor *accent = ((SGMusicDock() || SGMusicTheme()) ? SGMusicTabTint() : SGRAccent());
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
        NSUInteger index = [sources indexOfObjectIdenticalTo:source];
        if (!image && index < bar.items.count) {
            UITabBarItem *item = bar.items[index];
            image = active ? (item.selectedImage ?: item.image) : item.image;
        }
        if (button.glyph.image != image) button.glyph.image = image;
        UIColor *tint = active ? accent : UIColor.whiteColor;
        if (![button.glyph.tintColor isEqual:tint]) button.glyph.tintColor = tint;
        button.accessibilityLabel = musicTabTitle(labelIn(source).text);
    }
    // One tab alone has no second button to stand at the right.
    if (sources.count < 2) buttons[1].hidden = YES;
    else if (sg_minimized || sg_barAnimating) buttons[1].hidden = NO;
    CGRect row = CGRectMake(CGRectGetMaxX(left) + gap, middle - kDockSize / 2,
                            CGRectGetMinX(right) - CGRectGetMaxX(left) - 2 * gap, kDockSize);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLog(@"tab bar: pill %@, buttons %@ / %@, row %@ (host %@)", NSStringFromCGRect(pill), NSStringFromCGRect(left),
              NSStringFromCGRect(right), NSStringFromCGRect(row), NSStringFromCGRect(host.bounds));
    });
    return [host convertRect:row toView:nil];
}

static CGPoint dockPoint(CGPoint a, CGPoint b, CGFloat t) {
    return CGPointMake(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t);
}

static CGRect dockRect(CGRect a, CGRect b, CGFloat t) {
    return (CGRect){dockPoint(a.origin, b.origin, t),
                    CGSizeMake(a.size.width + (b.size.width - a.size.width) * t,
                               a.size.height + (b.size.height - a.size.height) * t)};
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

// Active-tab dark translucent selection capsule matching iOS 26 dark UITabBar's resting pill
// so it stays consistently dark without flashing white or darkening abruptly at handoff.
static UIView *selectionPillView(UIView *stockBar, UIView *host) {
    UIView *pill = objc_getAssociatedObject(stockBar, &kSelectionPillKey);
    if (!pill) {
        pill = [UIView new];
        pill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.34];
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

// Read UIKit's real icon geometry only once per transition. The system
// sometimes detaches the image views while its tab bar is transparent.
static NSArray<NSValue *> *barIconOffsets(SGRSystemTabBar *bar, UIView *host, CGRect pill, BOOL labels) {
    NSArray<UIView *> *sources = bar.sources;
    if (sources.count) {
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
        if (unique.count == sources.count) {
            NSMutableArray<NSValue *> *offsets = [NSMutableArray arrayWithCapacity:unique.count];
            for (UIImageView *icon in unique) {
                CGRect rect = [host convertRect:icon.bounds fromView:icon];
                CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
                if (!CGRectContainsPoint(pill, center)) break;
                [offsets addObject:[NSValue valueWithCGPoint:CGPointMake(
                    center.x - pill.origin.x, center.y - pill.origin.y)]];
            }
            if (offsets.count == sources.count) {
                bar.measuredIconOffsets = offsets;
                bar.measuredPillSize = pill.size;
                bar.measuredWithLabels = labels;
                bar.measuredDirection = bar.effectiveUserInterfaceLayoutDirection;
            }
        }
    }
    if (bar.measuredIconOffsets.count == sources.count &&
        CGSizeEqualToSize(bar.measuredPillSize, pill.size) && bar.measuredWithLabels == labels &&
        bar.measuredDirection == bar.effectiveUserInterfaceLayoutDirection)
        return bar.measuredIconOffsets;
    return nil;
}

// Minimizing gathers the bar into its two ends; expanding is the reverse, and both side icons physically
// glide between their exact centers in the system tab bar and the two minimized glass circles.
@interface SGRTabBarHost : UIView <UIGestureRecognizerDelegate>
// Only installed while the real tab bar is invisible.
@property (nonatomic, copy) UIView *(^motionTarget)(CGPoint);
- (void)setFadeVisible:(BOOL)visible;
- (void)updateFadeForDrop:(CGFloat)drop;
@end

static void applyMinimized(UIView *stockBar, BOOL animated) {
    SGRTabBarHost *host = objc_getAssociatedObject(stockBar, &kHostKey);
    SGRSystemTabBar *bar = objc_getAssociatedObject(stockBar, &kBarKey);
    if (!host || !bar || !host.window) return;
    BOOL minimized = sg_minimized;

    NSArray<SGRDockButton *> *buttons = dockButtons(stockBar);
    NSArray<UIImageView *> *travel = travelGlyphs(stockBar, host);
    CGFloat rest = minimized ? 0 : 1;
    SGRDockPose initial = sg_barAnimator ? sg_barAnimator.pose : (SGRDockPose){rest, rest, rest};
    SGRDockPose velocity = sg_barAnimator ? sg_barAnimator.velocity : (SGRDockPose){0};
    [sg_barAnimator stop];
    sg_barAnimator = nil;

    CGRect circles[2], shapes[2];
    UIView *glassHost = nil;
    CGRect row = layoutDock(stockBar, host, bar, circles, shapes, &glassHost);
    NSArray<UIView *> *allSources = ((SGRSystemTabBar *)bar).sources;
    // Collect middle tab sources (everything except left active tab and right Search tab).
    NSMutableArray<UIView *> *midSources = [NSMutableArray array];
    for (UIView *s in allSources) {
        if (s != buttons[0].source && s != buttons[1].source) [midSources addObject:s];
    }
    BOOL showLabels = SGMusicDock() || !SGFlag(SGRKeyNavbarHideLabels, YES);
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
    // A widening pane can span multiple icons. Route taps by displayed
    // glyph instead of letting the left pane intercept all of them.
    for (SGRDockButton *button in buttons) button.userInteractionEnabled = NO;
    BOOL reduced = UIAccessibilityIsReduceMotionEnabled();
    BOOL willAnimate = animated && !reduced;
    sg_barAnimating = willAnimate;
    // The mini player passes OVER the expanding row. Putting it into the
    // navigation glass container fuses it with the moving tab and its icon.
    SGRDockCardRenderer renderCard = SGRDockNowPlayingCard(minimized, row, host, willAnimate);

    bar.transform = CGAffineTransformIdentity;
    CGRect pillInHost = pillIn(host, bar);
    NSArray<NSValue *> *offsets = barIconOffsets(bar, host, pillInHost, showLabels);
    CGPoint (^iconCenter)(UIView *) = ^CGPoint(UIView *source) {
        NSUInteger index = source ? [allSources indexOfObjectIdenticalTo:source] : NSNotFound;
        if (index < offsets.count) {
            CGPoint offset = offsets[index].CGPointValue;
            return CGPointMake(pillInHost.origin.x + offset.x, pillInHost.origin.y + offset.y);
        }
        CGFloat slot = index < allSources.count ? (index + 0.5) / allSources.count : 0.5;
        CGPoint center = CGPointMake(pillInHost.origin.x + pillInHost.size.width * slot,
                                     CGRectGetMidY(pillInHost) - (showLabels ? 8 : 0));
        if (showLabels && index < allSources.count) {
            CGRect label = barLabelRect(bar, source, index, center, host, pillInHost, NULL, NULL);
            if (CGRectContainsRect(pillInHost, label)) center.x = CGRectGetMidX(label);
        }
        return center;
    };
    CGPoint barCenter0 = iconCenter(buttons[0].source);
    CGPoint barCenter1 = hasRight ? iconCenter(buttons[1].source) : barCenter0;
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
        [midCenters addObject:[NSValue valueWithCGPoint:iconCenter(s)]];
    }

    NSMutableArray<NSValue *> *labelCenters = [NSMutableArray arrayWithCapacity:allSources.count];
    void (^syncTravelImages)(void) = ^{
        for (NSUInteger i = 0; i < 2; i++) {
            UIImageView *g = travel[i];
            SGRDockButton *b = buttons[i];
            g.image = b.glyph.image;
            g.tintColor = b.glyph.tintColor;
            g.bounds = CGRectMake(0, 0, kDockSize, kDockSize);
        }
        UIColor *accent = ((SGMusicDock() || SGMusicTheme()) ? SGMusicTabTint() : SGRAccent());
        UIColor *inactiveTint = UIColor.whiteColor;
        for (NSUInteger i = 0; i < midViews.count; i++) {
            UIImageView *g = midViews[i];
            if (i < midSources.count) {
                UIView *s = midSources[i];
                NSUInteger index = [allSources indexOfObjectIdenticalTo:s];
                g.image = glyphOf(s, NO) ?: (index < bar.items.count ? bar.items[index].image : nil);
                g.tintColor = inactiveTint;
                g.bounds = CGRectMake(0, 0, kDockSize, kDockSize);

            } else {
                g.hidden = YES;
                g.alpha = 0;
            }
        }
        for (NSUInteger i = 0; i < labelViews.count; i++) {
            UILabel *l = labelViews[i];
            if (showLabels && i < allSources.count) {
                UIView *s = allSources[i];
                CGPoint ic = iconCenter(s);
                UIFont *font = nil;
                NSString *text = nil;
                CGRect lr = barLabelRect(bar, s, i, ic, host, pillInHost, &font, &text);
                if (SGMusicDock() || SGMusicLibrary()) {
                    font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
                    text = musicTabTitle(text);
                    lr.size.width = MAX(lr.size.width,ceil([text sizeWithAttributes:@{NSFontAttributeName:font}].width));
                }
                l.font = font;
                l.text = text;
                l.textColor = (s == activeSrc) ? accent : inactiveTint;
                l.bounds = (CGRect){CGPointZero, CGSizeMake(lr.size.width + 4, lr.size.height + 2)};
                [labelCenters addObject:[NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(lr), CGRectGetMidY(lr))]];
            } else {
                l.hidden = YES;
                l.alpha = 0;
            }
        }
    };

    BOOL unified = willAnimate && hasRight && !CGRectIsEmpty(pillInHost) &&
        pillInHost.size.width >= 2 * MAX(kDockSize, pillInHost.size.height);
    NSUInteger searchIndex = buttons[1].source ? [allSources indexOfObjectIdenticalTo:buttons[1].source] : NSNotFound;
    void (^prepare)(void) = ^{
        syncTravelImages();
        host.motionTarget = ^UIView *(CGPoint point) {
            UIView *target = nil;
            CGFloat closest = CGFLOAT_MAX;
            for (NSUInteger i = 0; i < 2 + midCenters.count; i++) {
                UIImageView *g = i < 2 ? travel[i] : midViews[i - 2];
                if (g.hidden || g.alpha < 0.25) continue;
                CGFloat dx = fabs(point.x - g.center.x), dy = fabs(point.y - g.center.y);
                if (dx > kDockSize / 2 || dy > kDockSize / 2 + 5 || dx >= closest) continue;
                closest = dx;
                target = i < 2 ? buttons[i].source : midSources[i - 2];
            }
            return target;
        };
        bar.alpha = 0;
        for (NSUInteger i = 0; i < 2; i++) {
            BOOL enabled = (i == 0 || hasRight);
            buttons[i].hidden = !enabled;
            buttons[i].useCustomGlyphX = NO;
            buttons[i].glyph.alpha = 0;
            travel[i].hidden = !enabled;
            travel[i].alpha = enabled ? 1 : 0;
        }
        selPill.hidden = NO;
        for (NSUInteger i = 0; i < midCenters.count; i++) {
            midViews[i].hidden = NO;
            midViews[i].alpha = 1;
            midViews[i].transform = CGAffineTransformIdentity;
            midViews[i].center = midCenters[i].CGPointValue;
        }
        for (NSUInteger i = 0; i < labelCenters.count; i++) {
            labelViews[i].hidden = NO;
            labelViews[i].alpha = 1;
            labelViews[i].transform = CGAffineTransformIdentity;
            labelViews[i].center = labelCenters[i].CGPointValue;
        }
    };

    void (^settle)(void) = ^{
        bar.transform = CGAffineTransformIdentity;
        host.motionTarget = nil;
        bar.alpha = minimized ? 0 : 1;
        selPill.alpha = 0;
        selPill.hidden = YES;
        for (NSUInteger i = 0; i < 2; i++) {
            SGRDockButton *button = buttons[i];
            button.userInteractionEnabled = minimized;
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
    SGRDockRenderer render = ^(SGRDockPose pose, BOOL finished) {
        CGFloat t = pose.tabs;
        CGFloat bounded = MAX(0, MIN(1, t));
        CGFloat pressure = 4 * bounded * (1 - bounded);
        CGFloat peel = 0.60 * bounded + 0.40 * SGRDockRamp(0, 1, t);
        CGFloat fade = 1 - SGRDockRamp(0.045, 0.50, t);
        CGFloat labelFade = 1 - SGRDockRamp(0.030, 0.42, t);
        CGFloat dx = circle0InHost.origin.x - circle0.origin.x;
        CGFloat dy = circle0InHost.origin.y - circle0.origin.y;

        CGRect leftInHost;
        // Let the flying icons carry subtle physical spring overshoot as they land in their target slots.
        CGFloat iconT = MAX(-0.022, MIN(1.022, t));
        CGPoint search = dockPoint(barCenter1, dockCenter1, iconT);
        if (unified) {
            CGFloat inset = (CGRectGetMinX(circle0) - CGRectGetMinX(shape0)) * bounded;
            CGRect span = CGRectInset(shape0, inset, 0);
            SGRDockOutline outline = SGRDockOutlineAt(span.size.width, span.size.height,
                kDockSize, t, CGRectGetMaxX(pillInHost) - inset - search.x);
            CGFloat h = 2 * outline.radius;
            CGFloat y = CGRectGetMidY(span) - outline.radius;
            CGRect left = CGRectMake(CGRectGetMinX(span), y, outline.leftWidth, h);
            CGRect right = CGRectMake(CGRectGetMaxX(span) - outline.rightWidth, y, outline.rightWidth, h);
            place(buttons[0], left);
            place(buttons[1], right);
            buttons[0].alpha = buttons[1].alpha = 1;
            leftInHost = CGRectOffset(left, dx, dy);
        } else {
            CGRect left = dockRect(shape0, circle0, t);
            place(buttons[0], left);
            buttons[0].alpha = 1;
            leftInHost = CGRectOffset(left, dx, dy);
            if (hasRight) {
                place(buttons[1], dockRect(shape1, circle1, peel));
                buttons[1].alpha = 1;
            }
        }
        CGFloat landOvershoot = (t < 0.0 ? -t : (t > 1.0 ? (t - 1.0) : 0.0));
        if (hasRight) {
            travel[1].center = search;
            CGFloat sx = 1.0 + 0.050 * pressure + landOvershoot * 0.70;
            CGFloat sy = 1.0 + 0.030 * pressure + landOvershoot * 0.45;
            travel[1].transform = CGAffineTransformMakeScale(sx, sy);
        }
        CGFloat follow = SGRDockFocus(pose);
        CGPoint active = dockPoint(barCenter0, dockCenter0, iconT);
        active.x = MIN(active.x, CGRectGetMaxX(leftInHost) - MIN(18, leftInHost.size.width * 0.5));
        travel[0].center = active;
        CGFloat asx = 1.0 + 0.055 * pressure + landOvershoot * 0.75;
        CGFloat asy = 1.0 + 0.035 * pressure + landOvershoot * 0.45;
        travel[0].transform = CGAffineTransformMakeScale(asx, asy);
        CGRect selection = dockRect(selRect, activeCircleInHost, rightActive ? bounded : follow);
        place(selPill, selection);
        selPill.layer.cornerRadius = MIN(selection.size.width, selection.size.height) * 0.5;
        selPill.alpha = 1 - SGRDockRamp(0, 0.48, t);
        // Middle tab icons & labels bloom out with elastic spring scale (overshooting ~1.04 on expand)
        CGFloat midScale = MAX(0.68, 0.68 + 0.32 * (1.0 - t));
        CGFloat lblScale = MAX(0.84, 0.84 + 0.16 * (1.0 - t));
        for (NSUInteger i = 0; i < midCenters.count; i++) {
            UIImageView *glyph = midViews[i];
            CGPoint center = midCenters[i].CGPointValue;
            glyph.center = CGPointMake(center.x - 7 * pressure, center.y);
            glyph.transform = CGAffineTransformMakeScale(midScale, midScale);
            CGFloat room = CGRectGetMaxX(leftInHost) - glyph.center.x;
            glyph.alpha = unified ? fade * SGRDockRamp(-6, 18, room) : fade;
        }
        for (NSUInteger i = 0; i < labelCenters.count; i++) {
            UILabel *label = labelViews[i];
            CGPoint center = labelCenters[i].CGPointValue;
            BOOL isSearch = unified && i == searchIndex;
            label.center = CGPointMake(isSearch ? search.x : center.x - 7 * pressure, center.y);
            label.transform = CGAffineTransformMakeScale(lblScale, lblScale);
            CGFloat room = CGRectGetMaxX(leftInHost) - label.center.x;
            label.alpha = unified && !isSearch ? labelFade * SGRDockRamp(-6, 18, room) : labelFade;
        }
        [host updateFadeForDrop:pose.drop];
        if (renderCard) renderCard(pose.squeeze, pose.drop, finished);
        if (finished) {
            settle();
            sg_barAnimating = NO;
            sg_barAnimator = nil;
            if (sg_deferredBar == stockBar) {
                sg_deferredBar = nil;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (stockBar.window && sg_stockBar == stockBar) syncBar(stockBar);
                });
            }
        }
    };
    if (!willAnimate) {
        CGFloat end = minimized ? 1 : 0;
        [UIView performWithoutAnimation:^{ render((SGRDockPose){end, end, end}, YES); }];
        return;
    }
    sg_barAnimator = [SGRDockTimeline new];
    [UIView performWithoutAnimation:^{
        prepare();
        render(initial, NO);
    }];
    [sg_barAnimator startFrom:initial velocity:velocity compact:minimized render:render];
}

#pragma mark - the system bar

@implementation SGRSystemTabBar

- (void)bounceIconForItem:(UITabBarItem *)item {
    if (UIAccessibilityIsReduceMotionEnabled() || !item) return;
    NSUInteger index = [self.items indexOfObject:item];
    if (index == NSNotFound || !self.items.count) return;
    CGFloat slotX = self.bounds.size.width * ((index + 0.5) / (CGFloat)self.items.count);
    __block UIView *targetIcon = nil;
    __block CGFloat bestDist = CGFLOAT_MAX;
    SGForEachView(self, ^(UIView *v) {
        if (![v isKindOfClass:UIImageView.class]) return;
        CGSize s = v.bounds.size;
        if (s.width < 12 || s.width > 42 || s.height < 12 || s.height > 42) return;
        if (!((UIImageView *)v).image) return;
        CGFloat x = [self convertPoint:CGPointMake(CGRectGetMidX(v.bounds), 0) fromView:v].x;
        CGFloat d = fabs(x - slotX);
        if (d < bestDist) {
            bestDist = d;
            targetIcon = v;
        }
    });
    if (!targetIcon) return;
    static char kTabBounceAnimKey;
    UIViewPropertyAnimator *old = objc_getAssociatedObject(targetIcon, &kTabBounceAnimKey);
    if (old.isRunning) [old stopAnimation:YES];
    targetIcon.transform = CGAffineTransformMakeScale(0.82, 0.82);
    UIViewPropertyAnimator *anim = SGSpringAnimator(0.46, 0.32, CGVectorMake(0, 0), ^{
        targetIcon.transform = CGAffineTransformIdentity;
    }, nil);
    objc_setAssociatedObject(targetIcon, &kTabBounceAnimKey, anim, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [anim startAnimation];
}

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSUInteger index = [self.items indexOfObject:item];
    if (index == NSNotFound || index >= self.sources.count) return;
    [self bounceIconForItem:item];
    // A stock tab chosen for real takes the highlight back from the mod's own tab.
    clearDockChoice();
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

static const NSUInteger kFadeStops = 7;

@implementation SGRTabBarHost {
    CAGradientLayer *_fade;
    CGFloat _fadeDrop;
    __weak UIView *_pressedTab;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    UITapGestureRecognizer *movingTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tappedMovingTab:)];
    movingTap.delegate = self;
    [self addGestureRecognizer:movingTap];
    _fadeDrop = sg_minimized ? 1 : 0;
    _fade = [CAGradientLayer layer];
    NSNull *off = NSNull.null;
    _fade.actions = @{@"bounds": off, @"position": off, @"frame": off};
    // Smoothstep black bottom gradient (0.0 -> 0.85) so toggling "Bottom navbar gradient" ON/OFF is clearly visible.
    NSMutableArray *colors = [NSMutableArray array], *locations = [NSMutableArray array];
    for (NSUInteger i = 0; i < kFadeStops; i++) {
        CGFloat t = (CGFloat)i / (kFadeStops - 1);
        CGFloat u = MIN(1, t * 1.24);
        [colors addObject:(id)[UIColor colorWithWhite:0 alpha:0.85 * u * u * (3 - 2 * u)].CGColor];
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
    [self updateFadeForDrop:_fadeDrop];
}

- (void)updateFadeForDrop:(CGFloat)drop {
    // Track the higher glass surface without darkening the list after collapse.
    _fadeDrop = MAX(0, MIN(1, drop));
    CGFloat rise = 148 - 58 * _fadeDrop;
    CGRect bounds = self.bounds;
    CGRect fade = CGRectMake(0, -rise, bounds.size.width, bounds.size.height + rise);
    if (!CGRectEqualToRect(_fade.frame, fade)) _fade.frame = fade;
}

- (UIEdgeInsets)safeAreaInsets {
    UIEdgeInsets insets = [super safeAreaInsets];
    insets.bottom = MAX(0, insets.bottom - sg_room);
    return insets;
}

// Keep the target from touch-down even if the animation ends before lift-off.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    if (touch.view != self || !_motionTarget) return NO;
    _pressedTab = _motionTarget([touch locationInView:self]);
    return _pressedTab != nil;
}

- (void)tappedMovingTab:(UITapGestureRecognizer *)tap {
    UIView *source = _pressedTab;
    _pressedTab = nil;
    if (source && self.superview == sg_stockBar) activateDockSource(source);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit != self) return hit; // the mini player and its controls take priority
    if (_motionTarget) return _motionTarget(point) ? self : nil;
    return sg_minimized ? nil : self;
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
    if (SGMusicDock()) return 62;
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

// Source views can arrive over several layout passes. Keep the native row usable
// until the replacement can be installed with real bounds and complete icons.
static void retryBarSync(SGRSystemTabBar *bar) {
    if (bar.retryPending || bar.iconRetries >= 24) return;
    bar.retryPending = YES;
    double delay = bar.iconRetries++ < 8 ? 0.05 : 0.20;
    __weak SGRSystemTabBar *weakBar = bar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SGRSystemTabBar *current = weakBar;
        current.retryPending = NO;
        UIView *stock = current.stockBar;
        if (stock && current.iconRetries && objc_getAssociatedObject(stock, &kBarKey) == current) syncBar(stock);
    });
}

static void syncBar(UIView *stockBar) {
    // Defer repeated native layout callbacks. The renderer already owns
    // the geometry and glyphs until the last frame of the transition.
    if (sg_barAnimating && stockBar == sg_stockBar && sg_barAnimator) {
        sg_deferredBar = stockBar;
        return;
    }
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
    UIColor *accent = ((SGMusicDock() || SGMusicTheme()) ? SGMusicTabTint() : SGRAccent());
    if (![bar.tintColor isEqual:accent]) bar.tintColor = accent;
    UIView *host = objc_getAssociatedObject(stockBar, &kHostKey);

    NSArray<UIView *> *sources = tabItems(stockBar);
    if (!sources.count || stockBar.bounds.size.width <= 100 || stockBar.bounds.size.height <= 0) {
        retryBarSync(bar);
        return;
    }
    if (!host.superview) {
        for (UIView *item in SGRowIn(stockBar).arrangedSubviews) {
            if (!item.hidden && item.bounds.size.width < 20 && bar.iconRetries < 8) {
                retryBarSync(bar);
                return;
            }
        }
    }
    BOOL hideLabels = (!SGMusicDock() && SGFlag(SGRKeyNavbarHideLabels, YES));

    if (![sources isEqualToArray:bar.sources]) {
        NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
        for (UIView *source in sources) [items addObject:[[UITabBarItem alloc] initWithTitle:hideLabels ? nil : musicTabTitle(labelIn(source).text) image:nil tag:items.count]];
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
        missing |= !image || !selectedImage;
        if (!image && !selectedImage && !item.image) {
            NSString *symbol = appleMusicSymbolForTab(labelIn(sources[i]).text);
            if (symbol.length) image = customGlyph(symbol, YES);
        }
        UIImage *normal = image ?: selectedImage;
        UIImage *active = selectedImage ?: image;
        if (normal && item.image != normal) item.image = normal;
        if (active && item.selectedImage != active) item.selectedImage = active;
        NSString *title = hideLabels ? nil : musicTabTitle(labelIn(sources[i]).text);
        if (hideLabels ? item.title != nil : title.length && ![title isEqualToString:item.title]) item.title = title;
        if (!selected && isActive(sources[i])) selected = item;
    }
    if (selected && bar.selectedItem != selected) bar.selectedItem = selected;
    if (missing) {
        retryBarSync(bar);
        if (!host.superview) {
            for (UITabBarItem *item in bar.items) if (!item.image) return;
        }
    } else {
        bar.iconRetries = 0;
    }
    BOOL installing = !host.superview;
    for (UIView *sub in stockBar.subviews) {
        if (sub == host) continue;
        if (sub.alpha != 0) sub.alpha = 0;
        if (sub.userInteractionEnabled) sub.userInteractionEnabled = NO;
    }
    stockBar.superview.layer.backgroundColor = NULL;
    applyBottomGradientToStockBar(stockBar, SGFlag(SGRKeyNavbarBottomGradient, YES));

    CGRect bounds = stockBar.bounds;
    CGFloat width = bounds.size.width;
    CGFloat height = MAX(bounds.size.height, glassHeight(bar, stockBar));
    CGRect frame = CGRectMake(0, CGRectGetMaxY(bounds) - height, width, height);
    if (!CGRectEqualToRect(host.frame, frame)) host.frame = frame;
    place(bar, host.bounds);
    if (installing) {
        [UIView performWithoutAnimation:^{
            [stockBar addSubview:host];
            [bar setNeedsLayout];
            [bar layoutIfNeeded];
        }];
    }
    else if (stockBar.subviews.lastObject != host) [stockBar bringSubviewToFront:host];
    if (host.window && !sg_barAnimating) {
        CGRect row = layoutDock(stockBar, host, bar, NULL, NULL, NULL);
        if (sg_minimized) SGRDockNowPlayingCard(YES, row, host, NO);
    }
    if (installing && sg_minimized && host.window) applyMinimized(stockBar, NO);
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
    if (controller && controller != sg_lastTabController && sg_pendingDockTitle) {
        if (sg_dockChoiceController && sg_dockChoiceController != controller) clearDockChoice();
        else sg_dockChoiceController = controller;
    }
    if (controller) sg_lastTabController = controller;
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
