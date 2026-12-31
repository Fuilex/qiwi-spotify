#import "SGMusicLook.h"
#import "SGRTokens.h"
#import "Core/SGCore.h"

static BOOL theme, libraryStyle, dock;
BOOL SGMusicTheme(void) { return theme; }
BOOL SGMusicLibrary(void) { return libraryStyle; }
BOOL SGMusicDock(void) { return dock; }
UIColor *SGMusicTabTint(void) {
    return [UIColor colorWithRed:.12 green:.66 blue:1 alpha:1];
}

void SGMusicAvatar(UIView *photo) {
    static char glassKey;
    UIView *parent = photo.superview;
    if (!parent || CGRectIsEmpty(photo.bounds)) return;
    UIVisualEffectView *disc = objc_getAssociatedObject(photo,&glassKey);
    if (!disc) {
        disc = [[UIVisualEffectView alloc] initWithEffect:SGRReduceTransparency() ? nil : SGGlassEffect()];
        disc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        if (SGRReduceTransparency()) disc.backgroundColor = SGRSolidGlassFill();
        disc.userInteractionEnabled = NO;
        disc.accessibilityElementsHidden = YES;
        objc_setAssociatedObject(photo,&glassKey,disc,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (disc.superview != parent) [parent insertSubview:disc belowSubview:photo];
    CGFloat size = MAX(44, MAX(photo.bounds.size.width,photo.bounds.size.height)+6);
    disc.bounds = CGRectMake(0,0,size,size);
    disc.center = photo.center;
    SGShapeGlass(disc,size/2,YES);
    disc.hidden = photo.hidden;
    disc.alpha = photo.alpha;
}

// Keep icon fonts, monospaced time counters and Dynamic Type sizing intact.
static UIFont *systemFace(UIFont *font) {
    NSString *name = font.fontName.lowercaseString;
    if (![name containsString:@"spotify"] && ![name containsString:@"circular"] &&
        ![name containsString:@"lineto"]) return font;
    if ([name containsString:@"icon"] || [name containsString:@"mono"]) return font;
    UIFontWeight weight = [name containsString:@"black"] || [name containsString:@"heavy"] ? UIFontWeightHeavy :
        [name containsString:@"semibold"] ? UIFontWeightSemibold : [name containsString:@"bold"] ? UIFontWeightBold :
        [name containsString:@"medium"] ? UIFontWeightMedium : UIFontWeightRegular;
    if (font.fontDescriptor.fontAttributes[UIFontDescriptorFeatureSettingsAttribute]) {
        return [UIFont monospacedDigitSystemFontOfSize:font.pointSize weight:weight];
    }
    return [UIFont systemFontOfSize:font.pointSize weight:weight];
}
void SGClearLaunchSnapshots(void) {
    NSString *lib = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    if (!lib.length) return;
    NSString *splash = [lib stringByAppendingPathComponent:@"SplashBoard"];
    [NSFileManager.defaultManager removeItemAtPath:splash error:nil];
}

static void blackoutLaunchView(UIView *view) {
    if (!view) return;
    view.backgroundColor = UIColor.blackColor;
    for (UIView *sub in view.subviews) {
        sub.hidden = YES;
        sub.alpha = 0;
    }
}

static char kLaunchStoryboardKey;

%group LaunchLogo
%hook _TtC30ContainerUI_RootUIInternalImpl20LaunchViewController
- (void)viewDidLoad {
    %orig;
    blackoutLaunchView(((UIViewController *)self).view);
}
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    blackoutLaunchView(((UIViewController *)self).viewIfLoaded);
}
- (void)viewDidLayoutSubviews {
    %orig;
    blackoutLaunchView(((UIViewController *)self).viewIfLoaded);
}
%end

%hook UIStoryboard
+ (UIStoryboard *)storyboardWithName:(NSString *)name bundle:(NSBundle *)storyboardBundleOrNil {
    UIStoryboard *sb = %orig;
    if (sb && [name isEqualToString:@"LaunchScreen"]) {
        objc_setAssociatedObject(sb, &kLaunchStoryboardKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return sb;
}
- (UIViewController *)instantiateInitialViewController {
    UIViewController *vc = %orig;
    if (vc && objc_getAssociatedObject(self, &kLaunchStoryboardKey)) {
        blackoutLaunchView(vc.view);
    }
    return vc;
}
%end
%end

static UIColor *musicSwitchTint(UIColor *color) {
    if (!color) return color;
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([color getHue:&h saturation:&s brightness:&b alpha:&a] && b > 0.88 && s < 0.12) {
        // Apple systemBlue (#0A84FF): matches Apple Music theme accents and contrasts crisply with white thumb.
        return [UIColor colorWithRed:0.039 green:0.518 blue:1.0 alpha:1.0];
    }
    return color;
}

%group MusicTheme
%hook UISwitch
- (void)setOnTintColor:(UIColor *)color {
    %orig(musicSwitchTint(color));
}
- (void)didMoveToWindow {
    %orig;
    UISwitch *sw = (UISwitch *)self;
    if (!sw.window) return;
    UIColor *fixed = musicSwitchTint(sw.onTintColor);
    if (fixed && fixed != sw.onTintColor) sw.onTintColor = fixed;
}
%end

%hook UILabel
- (void)setFont:(UIFont *)font { %orig(systemFace(font)); }
- (void)setAttributedText:(NSAttributedString *)text {
    __block NSMutableAttributedString *copy = nil;
    [text enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0,text.length) options:0
        usingBlock:^(id font,NSRange range,BOOL *stop) {
            if (![font isKindOfClass:UIFont.class]) return;
            UIFont *next = systemFace(font);
            if (next == font) return;
            if (!copy) copy = [text mutableCopy];
            [copy addAttribute:NSFontAttributeName value:next range:range];
        }];
    %orig(copy ?: text);
}
%end
%end

static BOOL isSlowConnectionSnackbar(UIView *view) {
    if (!view) return NO;
    __block BOOL match = NO;
    SGForEachView(view, ^(UIView *v) {
        if (match || ![v isKindOfClass:UILabel.class]) return;
        NSString *txt = ((UILabel *)v).text.lowercaseString;
        if (!txt.length) return;
        if ([txt containsString:@"slow connection"] || [txt containsString:@"poor connection"] ||
            [txt containsString:@"weak connection"] || [txt containsString:@"медленное соединен"] ||
            [txt containsString:@"медленный интернет"] || [txt containsString:@"слабое соединен"] ||
            [txt containsString:@"низкая скорость"]) {
            match = YES;
        }
    });
    return match;
}

static BOOL isSlowConnectionMessageBarItem(id item) {
    if (!item) return NO;
    // Block all connectivity/slow/offline message bars (and inspect title/description safely).
    NSString *desc = [item description].lowercaseString ?: @"";
    if ([desc containsString:@"slow"] || [desc containsString:@"offline"] ||
        [desc containsString:@"connection"] || [desc containsString:@"network"] ||
        [desc containsString:@"internet"] || [desc containsString:@"соединен"] ||
        [desc containsString:@"интернет"] || [desc containsString:@"офлайн"] ||
        [desc containsString:@"подключен"]) {
        return YES;
    }
    SEL titleSel = NSSelectorFromString(@"title");
    if ([item respondsToSelector:titleSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id title = [item performSelector:titleSel];
#pragma clang diagnostic pop
        if ([title isKindOfClass:NSString.class]) {
            NSString *t = ((NSString *)title).lowercaseString;
            if ([t containsString:@"slow"] || [t containsString:@"offline"] ||
                [t containsString:@"connection"] || [t containsString:@"network"] ||
                [t containsString:@"internet"] || [t containsString:@"соединен"] ||
                [t containsString:@"интернет"] || [t containsString:@"офлайн"] ||
                [t containsString:@"подключен"]) {
                return YES;
            }
        }
    }
    return YES; // Suppress Spotify's bottom LimitedExperienceIndicator message bar completely.
}

static void hideMessageBarView(UIView *v) {
    if (!v) return;
    if (!v.hidden) v.hidden = YES;
    if (v.alpha != 0) v.alpha = 0;
    v.userInteractionEnabled = NO;
    for (NSLayoutConstraint *c in v.constraints) {
        if (c.firstItem == v && c.firstAttribute == NSLayoutAttributeHeight && c.constant != 0) {
            c.constant = 0;
        }
    }
}

%group SlowConnectionBanner
%hook _TtC44LimitedExperienceIndicator_MessageBarRuntime15MessageBarModel
- (void)presentMessageBarItem:(id)item animated:(BOOL)animated {
    if (isSlowConnectionMessageBarItem(item)) return;
    %orig;
}
%end

%hook _TtC44LimitedExperienceIndicator_MessageBarRuntime24MessageBarViewController
- (void)presentMessageBarItem:(id)item animated:(BOOL)animated {
    if (isSlowConnectionMessageBarItem(item)) return;
    %orig;
}
- (void)viewDidLoad {
    %orig;
    hideMessageBarView(((UIViewController *)self).view);
}
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    hideMessageBarView(((UIViewController *)self).viewIfLoaded);
}
- (void)viewDidLayoutSubviews {
    %orig;
    hideMessageBarView(((UIViewController *)self).viewIfLoaded);
}
%end

%hook _TtC44LimitedExperienceIndicator_MessageBarRuntime29LimitedExperienceIndicatorBar
- (void)didMoveToWindow {
    %orig;
    hideMessageBarView((UIView *)self);
}
- (void)layoutSubviews {
    %orig;
    hideMessageBarView((UIView *)self);
}
%end

%hook SPTSnackbarViewPresenter
- (void)showSnackbarView:(UIView *)view completion:(void (^)(BOOL))completion {
    if (isSlowConnectionSnackbar(view)) {
        if (completion) completion(NO);
        return;
    }
    %orig;
}
%end

%hook SPTSnackbarView
- (void)didMoveToWindow {
    %orig;
    UIView *v = (UIView *)self;
    if (v.window && isSlowConnectionSnackbar(v)) {
        v.hidden = YES;
        v.alpha = 0;
    }
}
%end

%hook SPTSnackbarViewFactoryView
- (void)didMoveToWindow {
    %orig;
    UIView *v = (UIView *)self;
    if (v.window && isSlowConnectionSnackbar(v)) {
        v.hidden = YES;
        v.alpha = 0;
    }
}
%end
%end

%ctor {
    %init(SlowConnectionBanner);
    if (SGFlag(SGHideLaunchLogoKey, NO)) {
        %init(LaunchLogo);
    }
    if (!SGRedesignedUI()) return;
    theme = SGFlag(SGMusicThemeKey, NO);
    if (theme && ![NSUserDefaults.standardUserDefaults objectForKey:SGMusicLibraryKey])
        SGSetEnabled(SGMusicLibraryKey, YES);
    libraryStyle = SGFlag(SGMusicLibraryKey, NO);
    dock = SGFlag(SGMusicDockKey, NO);
    if (theme) %init(MusicTheme);
}
