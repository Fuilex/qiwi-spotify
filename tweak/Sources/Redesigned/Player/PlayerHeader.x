#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"

@interface SGRPlayerGlassSurface : UIView
@end

@implementation SGRPlayerGlassSurface {
    UIVisualEffectView *_blur;
    UIView *_tint;
    CAGradientLayer *_rim;
    CAShapeLayer *_rimMask;
    BOOL _lastReduceTransparency;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.clipsToBounds = YES;
    self.layer.cornerCurve = kCACornerCurveContinuous;

    _blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _blur.userInteractionEnabled = NO;
    _blur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self addSubview:_blur];

    _tint = [UIView new];
    _tint.userInteractionEnabled = NO;
    _tint.backgroundColor = [UIColor colorWithWhite:1 alpha:0.09];
    [self addSubview:_tint];

    _rim = [CAGradientLayer layer];
    _rim.startPoint = CGPointMake(0.32, 0.0);
    _rim.endPoint = CGPointMake(0.68, 1.0);
    _rim.colors = @[
        (id)[UIColor colorWithWhite:1 alpha:0.44].CGColor,
        (id)[UIColor colorWithWhite:1 alpha:0.11].CGColor,
        (id)[UIColor colorWithWhite:1 alpha:0.28].CGColor,
    ];
    _rim.locations = @[@0.0, @0.48, @1.0];

    _rimMask = [CAShapeLayer layer];
    _rimMask.fillColor = UIColor.clearColor.CGColor;
    _rimMask.strokeColor = UIColor.whiteColor.CGColor;
    _rimMask.lineWidth = 0.85;
    _rim.mask = _rimMask;
    [self.layer addSublayer:_rim];

    _lastReduceTransparency = !SGRReduceTransparency();
    [self syncTransparency];
    return self;
}

- (void)syncTransparency {
    BOOL solid = SGRReduceTransparency();
    if (solid == _lastReduceTransparency) return;
    _lastReduceTransparency = solid;
    _blur.hidden = solid;
    _tint.hidden = solid;
    _rim.hidden = solid;
    self.backgroundColor = solid ? SGRSolidGlassFill() : UIColor.clearColor;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self syncTransparency];
    CGRect b = self.bounds;
    CGFloat radius = MIN(b.size.width, b.size.height) * 0.5;
    self.layer.cornerRadius = radius;
    _blur.frame = b;
    _tint.frame = b;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _rim.frame = b;
    _rimMask.frame = b;
    CGRect inset = CGRectInset(b, 0.45, 0.45);
    CGFloat r = MAX(0, MIN(inset.size.width, inset.size.height) * 0.5);
    _rimMask.path = [UIBezierPath bezierPathWithRoundedRect:inset cornerRadius:r].CGPath;
    [CATransaction commit];
}

@end

UIView *SGRPlayerResilientGlass(UIView *host, const void *key, CGSize size) {
    if (!host || !key) return nil;
    SGRPlayerGlassSurface *surface = objc_getAssociatedObject(host, key);
    if (![surface isKindOfClass:SGRPlayerGlassSurface.class]) {
        if ([surface isKindOfClass:UIView.class]) [surface removeFromSuperview];
        surface = [[SGRPlayerGlassSurface alloc] initWithFrame:CGRectMake(0, 0, size.width, size.height)];
        surface.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
                                 | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        objc_setAssociatedObject(host, key, surface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (surface.superview != host) [host insertSubview:surface atIndex:0];
    else if (host.subviews.firstObject != surface) [host insertSubview:surface atIndex:0];
    surface.hidden = size.width <= 0 || size.height <= 0;
    surface.alpha = 1;
    CGRect bounds = CGRectMake(0, 0, size.width, size.height);
    if (!CGRectEqualToRect(surface.bounds, bounds)) surface.bounds = bounds;
    CGPoint middle = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds));
    if (!CGPointEqualToPoint(surface.center, middle)) surface.center = middle;
    return surface;
}

static char kGlassKey, kCloseKey, kMoreKey, kWatchKey;
static __weak UIViewController *sg_headerUnit;

static void keepGlass(UIView *button) {
    if (!button) return;
    SGRPlayerResilientGlass(button, &kGlassKey, CGSizeMake(SGRGlassCircleSize, SGRGlassCircleSize));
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
    (void)resetEffect;
    UIViewController *unit = sg_headerUnit;
    if (!unit) return;
    static const void *keys[] = {&kCloseKey, &kMoreKey};
    glassInside(unit, @[@"now-playing-minimize-button", @"Context menu"], keys);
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
    SGRequireClasses(@[@"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit"]);
}
