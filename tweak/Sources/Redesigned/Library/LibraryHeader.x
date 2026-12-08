#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Navigation/Links.h"
#import "Library.h"

NSString *const SGRLibraryListIdentifier = @"YourLibraryContent.collectionView";

static const CGFloat kRowInset = 8;
static char kTitleKey, kRowWatchedKey;
static char kRecentsKey, kSearchKey, kPlusKey, kHeaderTitleKey, kFaceKey;
static char kBackKey, kMenuKey, kFolderPlusKey, kPlayKey, kPauseKey, kFolderTitleKey;
static char kFollowingChipKey, kFilterBaseInsetKey, kFilterWatchedKey;

static UIView *childNamed(UIView *host, NSString *marker);

@interface SGRFollowingChipButton : UIButton
@property (nonatomic) BOOL flashActive;
@end

@implementation SGRFollowingChipButton

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.clipsToBounds = YES;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [self setTitle:@"Following" forState:UIControlStateNormal];
    self.accessibilityLabel = @"Following, new releases from artists you follow";
    [self addTarget:self action:@selector(sgr_openFollowing) forControlEvents:UIControlEventTouchUpInside];
    [self applyAppearanceAnimated:NO];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = CGRectGetHeight(self.bounds) * 0.5;
}

- (void)setHighlighted:(BOOL)highlighted {
    BOOL changed = self.highlighted != highlighted;
    [super setHighlighted:highlighted];
    if (changed) [self applyAppearanceAnimated:YES];
}

- (void)applyAppearanceAnimated:(BOOL)animated {
    BOOL lit = self.highlighted || self.flashActive;
    UIColor *bg = lit ? SGRAccent() : [UIColor colorWithWhite:1 alpha:0.13];
    UIColor *fg = lit ? UIColor.blackColor : UIColor.whiteColor;
    CGColorRef border = lit ? UIColor.clearColor.CGColor : [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    CGAffineTransform xf = self.highlighted ? CGAffineTransformMakeScale(0.95, 0.95) : CGAffineTransformIdentity;
    void (^work)(void) = ^{
        self.backgroundColor = bg;
        [self setTitleColor:fg forState:UIControlStateNormal];
        [self setTitleColor:fg forState:UIControlStateHighlighted];
        self.layer.borderWidth = lit ? 0 : 0.5;
        self.layer.borderColor = border;
        self.transform = xf;
    };
    if (animated && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:work completion:nil];
    } else {
        work();
    }
}

- (void)sgr_openFollowing {
    self.flashActive = YES;
    [self applyAppearanceAnimated:YES];
    // Open Spotify's native "What's New" feed showing new releases from artists you follow.
    NSArray<NSString *> *candidates = @[
        @"spotify:content-feed",
        @"spotify:whats-new-feed",
        @"spotify:internal:content-feed",
    ];
    NSURL *chosen = nil;
    for (NSString *raw in candidates) {
        NSURL *uri = [NSURL URLWithString:raw];
        if (SGSpotifyURIRoute(uri, NULL) == SGLinkRouteOpens) {
            chosen = uri;
            break;
        }
    }
    SGOpenSpotifyURI(chosen ?: [NSURL URLWithString:@"spotify:content-feed"]);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        weakSelf.flashActive = NO;
        [weakSelf applyAppearanceAnimated:YES];
    });
}

@end

static void placeFollowingChipIn(UIScrollView *scroll) {
    if (!scroll || scroll.bounds.size.height < 20 || scroll.bounds.size.width < 60) return;
    SGRFollowingChipButton *chip = objc_getAssociatedObject(scroll, &kFollowingChipKey);
    BOOL isNew = NO;
    if (!chip) {
        chip = [[SGRFollowingChipButton alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(scroll, &kFollowingChipKey, chip, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        isNew = YES;
    }
    if (chip.superview != scroll) [scroll addSubview:chip];

    NSNumber *baseNum = objc_getAssociatedObject(scroll, &kFilterBaseInsetKey);
    CGFloat baseLeft = baseNum ? baseNum.doubleValue : MIN(scroll.contentInset.left, 24.0);
    if (!baseNum) {
        objc_setAssociatedObject(scroll, &kFilterBaseInsetKey, @(baseLeft), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    CGFloat chipH = 32.0;
    CGFloat textW = ceil([@"Following" sizeWithAttributes:@{NSFontAttributeName: chip.titleLabel.font}].width);
    CGFloat chipW = textW + 28.0;
    CGFloat slot = chipW + 8.0;
    CGFloat wantedLeft = baseLeft + slot;

    UIEdgeInsets inset = scroll.contentInset;
    if (fabs(inset.left - wantedLeft) > 0.5) {
        BOOL atStart = scroll.contentOffset.x <= -inset.left + 4.0;
        inset.left = wantedLeft;
        scroll.contentInset = inset;
        if (isNew || atStart) {
            scroll.contentOffset = CGPointMake(-wantedLeft, scroll.contentOffset.y);
        }
    }
    CGFloat chipX = (baseLeft < 8.0) ? (-slot + 16.0) : (-slot);
    CGRect bounds = CGRectMake(0, 0, chipW, chipH);
    CGPoint center = CGPointMake(chipX + chipW * 0.5, round(scroll.bounds.size.height * 0.5));
    if (!CGRectEqualToRect(chip.bounds, bounds)) chip.bounds = bounds;
    if (!CGPointEqualToPoint(chip.center, center)) chip.center = center;
}

static void attachFollowingChip(UIView *header) {
    __block UIView *filters = childNamed(header, @"YourLibraryHeaderContentFiltersView");
    if (!filters) {
        SGForEachView(header, ^(UIView *v) {
            if (!filters && [NSStringFromClass(v.class) containsString:@"YourLibraryHeaderContentFiltersView"]) {
                filters = v;
            }
        });
    }
    if (!filters) return;
    __block UIScrollView *chipScroll = nil;
    SGForEachView(filters, ^(UIView *v) {
        if (!chipScroll && [v isKindOfClass:UIScrollView.class] && v.bounds.size.width > 60) {
            chipScroll = (UIScrollView *)v;
        }
    });
    if (!chipScroll) return;
    placeFollowingChipIn(chipScroll);
    if (!objc_getAssociatedObject(chipScroll, &kFilterWatchedKey)) {
        objc_setAssociatedObject(chipScroll, &kFilterWatchedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SGRObserveLayout(chipScroll, ^(UIView *v) {
            if ([v isKindOfClass:UIScrollView.class]) placeFollowingChipIn((UIScrollView *)v);
        });
    }
}

static void vanish(UIView *view) {
    if (!view) return;
    if (view.alpha != 0) view.alpha = 0;
    if (view.userInteractionEnabled) view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
}

static UIView *childNamed(UIView *host, NSString *marker) {
    for (UIView *sub in host.subviews) {
        if ([NSStringFromClass(sub.class) containsString:marker]) return sub;
    }
    return nil;
}

void SGRLibraryClearScrim(UIView *header) {
    vanish(childNamed(header, @"GradientView"));
}

#pragma mark - the controls

static NSMutableArray<UIView *> *controlsIn(UIView *header, NSArray<NSString *> *identifiers, const void **keys) {
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    for (NSUInteger i = 0; i < identifiers.count; i++) {
        UIView *control = SGRFindByIdentifier(header, identifiers[i], keys[i]);
        if (control && !control.hidden && control.alpha > 0.01 && control.bounds.size.width > 1) [found addObject:control];
    }
    return found;
}

static CGFloat placeTrailing(UIView *header, NSArray<UIView *> *controls) {
    CGFloat right = header.bounds.size.width - kRowInset;
    for (UIView *control in controls.reverseObjectEnumerator) {
        CGFloat width = control.bounds.size.width;
        // The centre is where Auto Layout put the control, whatever transform is on it; its frame is not.
        CGFloat natural = [control.superview convertPoint:CGPointZero toView:header].x + control.center.x - width / 2;
        CGAffineTransform move = CGAffineTransformMakeTranslation(right - width - natural, 0);
        if (!CGAffineTransformEqualToTransform(control.transform, move)) control.transform = move;
        right -= width;
    }
    return right;
}

static void watchRow(UIView *row, UIView *header, NSArray<UIView *> *(*place)(UIView *header)) {
    if (!row || objc_getAssociatedObject(row, &kRowWatchedKey)) return;
    objc_setAssociatedObject(row, &kRowWatchedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIView *weakHeader = header;
    SGRObserveLayout(row, ^(UIView *view) {
        UIView *owner = weakHeader;
        if (!owner || ![view isDescendantOfView:owner]) return;
        // Once, the first time the row's pass finds a control away from where the page's pass left it.
        static BOOL logged;
        NSMutableArray<NSNumber *> *before = logged ? nil : [NSMutableArray array];
        for (UIView *sub in before ? view.subviews : @[]) [before addObject:@(sub.transform.tx)];
        NSArray<UIView *> *placed = place(owner);
        if (!before || !owner.window) return;
        for (NSUInteger i = 0; i < before.count && i < view.subviews.count; i++) {
            if (fabs(view.subviews[i].transform.tx - before[i].doubleValue) < 0.5) continue;
            logged = YES;
            SGLog(@"redesign library: the header's row laid out on its own after the page, its %lu controls placed again",
                  (unsigned long)placed.count);
            break;
        }
    });
}

#pragma mark - the title

static NSString *textIn(UIView *label) {
    __block NSString *text = nil;
    SGForEachView(label, ^(UIView *view) {
        if (!text && [view isKindOfClass:UILabel.class] && ((UILabel *)view).text.length) text = ((UILabel *)view).text;
    });
    return text;
}

static UILabel *titleIn(UIView *header) {
    UILabel *title = objc_getAssociatedObject(header, &kTitleKey);
    if (!title) {
        title = [UILabel new];
        title.textColor = SGRPrimary();
        title.accessibilityTraits = UIAccessibilityTraitHeader;
        title.adjustsFontSizeToFitWidth = YES;
        title.minimumScaleFactor = 0.6;
        title.userInteractionEnabled = NO;
        objc_setAssociatedObject(header, &kTitleKey, title, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (title.superview != header) [header addSubview:title];
    return title;
}

// The title Spotify's own says, so it follows the app's language, in the Music app's size on the row's middle.
static void layoutTitle(UIView *header, UIView *spotifyTitle, CGFloat leading, CGFloat trailing, CGFloat middle) {
    UILabel *title = titleIn(header);
    NSString *text = textIn(spotifyTitle);
    if (text.length && ![title.text isEqualToString:text]) {
        title.text = text;
        title.accessibilityLabel = text;
    }
    UIFont *font = SGRFont(UIFontTextStyleLargeTitle, UIFontWeightBold, UIContentSizeCategoryLarge);
    if (![title.font isEqual:font]) title.font = font;

    CGFloat height = ceil(font.lineHeight);
    CGRect frame = CGRectMake(leading, round(middle - height / 2), MAX(0, trailing - SGRGrid - leading), height);
    if (!CGRectEqualToRect(title.frame, frame)) title.frame = frame;
}

#pragma mark - the two headers

static BOOL isFace(UIView *view) {
    static Class faceClass;
    if (!faceClass) faceClass = NSClassFromString(@"_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer");
    return faceClass && [view isKindOfClass:faceClass];
}

static UIView *faceIn(UIView *header) {
    // Spotify 9.1.90 renamed AdaptiveFaceContainer to Components.UI.SideDrawerButton (same as HomeHeader.x).
    UIView *button = SGRFindByIdentifier(header, @"Components.UI.SideDrawerButton", &kFaceKey);
    if (button && !button.hidden && button.bounds.size.width > 1) return button;
    __block UIView *face = nil;
    SGForEachView(header, ^(UIView *view) {
        if (!face && isFace(view) && view.bounds.size.width > 1) face = view;
    });
    return face;
}

static NSArray<UIView *> *placeRoot(UIView *header) {
    UIView *spotifyTitle = SGRFindByIdentifier(header, @"YourLibraryHeader.title", &kHeaderTitleKey);
    vanish(spotifyTitle);
    static const void *keys[] = {&kRecentsKey, &kSearchKey, &kPlusKey};
    NSMutableArray<UIView *> *trailing = controlsIn(header, @[
        @"YourLibraryHeader.recents", @"YourLibraryHeader.search", @"YourLibraryHeader.plus",
    ], keys);
    UIView *face = faceIn(header);
    if (face) [trailing addObject:face];
    CGFloat trailingEdge = trailing.count ? placeTrailing(header, trailing) : header.bounds.size.width - kRowInset;
    CGRect rowFrame = SGFrameIn(trailing.firstObject ?: spotifyTitle, header);
    CGFloat leading = face ? SGRSideMargin : MAX(SGRSideMargin, CGRectGetMinX(SGFrameIn(spotifyTitle, header)));
    layoutTitle(header, spotifyTitle, leading, trailingEdge, CGRectGetMidY(rowFrame));
    for (UIView *control in trailing) watchRow(control.superview, header, placeRoot);
    return trailing;
}

static NSArray<UIView *> *placeFolder(UIView *header) {
    UIView *spotifyTitle = SGRFindByIdentifier(header, @"YourLibraryFolderHeader.title", &kFolderTitleKey);
    vanish(spotifyTitle);
    UIView *back = SGRFindByIdentifier(header, @"YourLibraryFolderHeader.back", &kBackKey);
    static const void *keys[] = {&kMenuKey, &kFolderPlusKey, &kPlayKey, &kPauseKey};
    NSMutableArray<UIView *> *placed = controlsIn(header, @[
        @"YourLibraryFolderHeader.contextMenu", @"YourLibraryFolderHeader.plus",
        @"YourLibraryFolderHeader.play", @"YourLibraryFolderHeader.pause",
    ], keys);
    if (!placed.count && !back) return placed;

    CGFloat trailingEdge = placed.count ? placeTrailing(header, placed) : header.bounds.size.width - kRowInset;
    if (back) [placed insertObject:back atIndex:0];
    CGRect rowFrame = SGFrameIn(placed.firstObject, header);
    CGFloat leading = back ? CGRectGetMaxX(rowFrame) + SGRGrid : SGRSideMargin;
    layoutTitle(header, spotifyTitle, leading, trailingEdge, CGRectGetMidY(rowFrame));
    for (UIView *control in placed) watchRow(control.superview, header, placeFolder);
    return placed;
}

static void layoutRoot(UIView *page) {
    UIView *header = childNamed(page, @"YourLibraryHeaderView");
    if (!header) return;
    [header layoutIfNeeded];
    SGRLibraryClearScrim(header);

    NSArray<UIView *> *trailing = placeRoot(header);
    attachFollowingChip(header);
    if (!trailing.count) return;

    UIView *face = isFace(trailing.lastObject) ? trailing.lastObject : nil;
    static BOOL logged;
    if (!logged && header.window && face) {
        logged = YES;
        SGLog(@"redesign library: header %@, %lu controls at the trailing edge, avatar %@, chips %@",
              NSStringFromCGRect(header.frame), (unsigned long)trailing.count, face ? @"found" : @"not found",
              childNamed(header, @"YourLibraryHeaderContentFiltersView") ? @"Spotify's" : @"not found");
    }
}

static void layoutFolder(UIView *page) {
    UIView *header = childNamed(page, @"FolderHeaderView");
    if (!header) return;
    [header layoutIfNeeded];
    SGRLibraryClearScrim(header);

    NSArray<UIView *> *placed = placeFolder(header);
    if (!placed.count) return;

    UIView *back = SGRFindByIdentifier(header, @"YourLibraryFolderHeader.back", &kBackKey);
    NSUInteger trailing = placed.count - (back ? 1 : 0);
    static BOOL logged;
    if (!logged && header.window && trailing) {
        logged = YES;
        SGLog(@"redesign library: folder header %@, back %@, %lu controls at the trailing edge, chips %@",
              NSStringFromCGRect(header.frame), back ? @"found" : @"not found", (unsigned long)trailing,
              childNamed(header, @"YourLibraryHeaderContentFiltersView") ? @"Spotify's" : @"not found");
    }
}

%hook _TtC28YourLibrary_YourLibraryXImpl15YourLibraryView
- (void)layoutSubviews {
    %orig;
    layoutRoot((UIView *)self);
}
%end

%hook _TtC22YourLibrary_FolderImpl10FolderView
- (void)layoutSubviews {
    %orig;
    layoutFolder((UIView *)self);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[
        @"_TtC28YourLibrary_YourLibraryXImpl15YourLibraryView",
        @"_TtC22YourLibrary_FolderImpl10FolderView",
        @"_TtC21YourLibrary_CommonKit35YourLibraryHeaderContentFiltersView",
        @"_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer",
    ]);
}
