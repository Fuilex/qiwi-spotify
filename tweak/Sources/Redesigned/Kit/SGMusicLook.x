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
%ctor {
    if (!SGRedesignedUI()) return;
    theme = SGFlag(SGMusicThemeKey, NO);
    if (theme && ![NSUserDefaults.standardUserDefaults objectForKey:SGMusicLibraryKey])
        SGSetEnabled(SGMusicLibraryKey, YES);
    libraryStyle = SGFlag(SGMusicLibraryKey, NO);
    dock = SGFlag(SGMusicDockKey, NO);
    if (theme) %init;
}
