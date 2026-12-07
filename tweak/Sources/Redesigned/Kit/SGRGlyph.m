#import "Core/SGCore.h"
#import "SGRGlyph.h"
#import "SGRTokens.h"

static const CGFloat kMinTouch = 44, kPressAlpha = 0.5, kPressScale = 0.9, kDisabledAlpha = 0.35;

@implementation SGRGlyphView {
    NSString *_symbol;
}

- (instancetype)initWithSymbol:(NSString *)symbol pointSize:(CGFloat)size weight:(UIImageSymbolWeight)weight {
    CGFloat box = ceil(size * 1.35);
    if (!(self = [super initWithFrame:CGRectMake(0, 0, box, box)])) return nil;
    _symbol = [symbol copy];
    self.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:size weight:weight];
    self.image = symbol ? ([UIImage systemImageNamed:symbol withConfiguration:self.preferredSymbolConfiguration]
                           ?: [UIImage systemImageNamed:symbol]) : nil;
    self.tintColor = SGRPrimary();
    self.contentMode = UIViewContentModeCenter;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = NO;
    self.accessibilityElementsHidden = YES;
    return self;
}

- (NSString *)symbol {
    return _symbol;
}

- (void)setSymbol:(NSString *)symbol animated:(BOOL)animated {
    if (!symbol || ([symbol isEqualToString:_symbol] && self.image != nil)) return;
    _symbol = [symbol copy];
    UIImage *image = [UIImage systemImageNamed:symbol withConfiguration:self.preferredSymbolConfiguration]
        ?: [UIImage systemImageNamed:symbol];
    if (!animated || !self.window || SGRReduceMotion()) {
        self.image = image;
        return;
    }
    // Direct image swap with cross-dissolve + subtle Apple Music spring pulse.
    // Avoids setSymbolImage:withContentTransition:[NSSymbolReplaceContentTransition transition],
    // which silently leaves self.image unchanged on iOS 26 while mutating _symbol.
    [UIView transitionWithView:self duration:0.15
                       options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                    animations:^{ self.image = image; }
                    completion:nil];
    self.transform = CGAffineTransformMakeScale(0.84, 0.84);
    [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.76 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self.transform = CGAffineTransformIdentity; }
                     completion:nil];
}

@end

@implementation SGRGlyphButton {
    SGRGlyphView *_glyph;
}

+ (instancetype)buttonWithSymbol:(NSString *)symbol pointSize:(CGFloat)size title:(NSString *)accessibilityTitle {
    SGRGlyphButton *button = [[self alloc] initWithFrame:CGRectMake(0, 0, kMinTouch, kMinTouch)];
    button->_glyph = [[SGRGlyphView alloc] initWithSymbol:symbol pointSize:size weight:UIImageSymbolWeightRegular];
    [button addSubview:button->_glyph];
    button.isAccessibilityElement = YES;
    button.accessibilityLabel = accessibilityTitle;
    button.accessibilityTraits = UIAccessibilityTraitButton;
    button.showsLargeContentViewer = YES;
    button.largeContentTitle = accessibilityTitle;
    button.largeContentImage = button->_glyph.image;
    [button addInteraction:[UILargeContentViewerInteraction new]];
    [button addTarget:button action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (SGRGlyphView *)glyph {
    return _glyph;
}

- (void)tapped {
    if (self.onTap) self.onTap();
}

// VoiceOver's double tap, which reaches a UIControl of one's own no other way.
- (BOOL)accessibilityActivate {
    if (!self.enabled) return NO;
    [self tapped];
    return YES;
}

- (CGSize)intrinsicContentSize {
    CGSize glyph = _glyph.intrinsicContentSize;
    return CGSizeMake(MAX(kMinTouch, glyph.width), MAX(kMinTouch, glyph.height));
}

- (CGSize)sizeThatFits:(CGSize)size {
    return self.intrinsicContentSize;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _glyph.bounds = (CGRect){CGPointZero, _glyph.intrinsicContentSize};
    _glyph.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
}

// However small the frame it is given, a touch 44pt around its centre counts.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    CGRect bounds = self.bounds;
    CGFloat dx = MAX(0, (kMinTouch - bounds.size.width) / 2), dy = MAX(0, (kMinTouch - bounds.size.height) / 2);
    return CGRectContainsPoint(CGRectInset(bounds, -dx, -dy), point);
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    SGRGlyphView *glyph = _glyph;
    SGRAnimate(SGRMotionPress, ^{
        glyph.alpha = highlighted ? kPressAlpha : 1;
        glyph.transform = highlighted ? CGAffineTransformMakeScale(kPressScale, kPressScale) : CGAffineTransformIdentity;
    }, nil);
}

- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    self.alpha = enabled ? 1 : kDisabledAlpha;
    self.accessibilityTraits = enabled ? UIAccessibilityTraitButton : UIAccessibilityTraitButton | UIAccessibilityTraitNotEnabled;
}

@end
