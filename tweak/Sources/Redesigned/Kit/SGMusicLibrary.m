#import "Redesigned/Kit/SGRKit.h"
#import "SGMusicLook.h"
#import "Core/SGCore.h"
#import "Shared/Navigation/Links.h"
#import "Shared/Lossless/SLDownloadsPage.h"
#import "Settings/SGModLanguage.h"
#import <objc/runtime.h>

// Observe only the primary list via a zero-KVO weak map updated on scroll (no KVO dealloc crashes).
static NSMapTable<UIScrollView *, void (^)(UIScrollView *)> *sg_scrollWatchers;
void SGMusicNotifyScroll(UIScrollView *scrollView) {
    if (!sg_scrollWatchers) return;
    void (^update)(UIScrollView *) = [sg_scrollWatchers objectForKey:scrollView];
    if (update) update(scrollView);
}

static UICollectionView *primaryList(UIView *page, UIView *header) {
    __block UICollectionView *best = nil;
    SGForEachView(page, ^(UIView *v) {
        if (![v isKindOfClass:UICollectionView.class] || v.hidden || [v isDescendantOfView:header] ||
            v.bounds.size.width < page.bounds.size.width * 0.7) return;
        if (v.bounds.size.height > MAX(150, best.bounds.size.height)) best = (UICollectionView *)v;
    });
    return best;
}

void SGMusicWatchScroll(UIView *page, UIView *header, void (^update)(UIScrollView *)) {
    UICollectionView *list = primaryList(page, header);
    if (!list || !update) return;
    if (!sg_scrollWatchers) sg_scrollWatchers = [NSMapTable weakToStrongObjectsMapTable];
    [sg_scrollWatchers setObject:[update copy] forKey:list];
    update(list);
}

typedef NS_ENUM(NSInteger, SGMusicSortMode) {
    SGMusicSortRecent = 0,
    SGMusicSortTitle = 1,
    SGMusicSortArtist = 2,
};

static NSString *const kMusicLibOrderKey = @"qiwi.music.library.order";
static NSString *const kMusicLibHiddenKey = @"qiwi.music.library.hidden";
static NSString *const kMusicLibSortKey = @"qiwi.music.library.sort";

@interface SGMusicEntry : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong) NSIndexPath *index;
@property (nonatomic) NSInteger kind; // 0 = playlist, 1 = artist, 2 = album
@property (nonatomic) NSUInteger orderIndex;
@end

@implementation SGMusicEntry
@end

static SGMusicEntry *entryAt(UICollectionView *list, NSIndexPath *index, NSUInteger orderIndex) {
    UIView *cell = [list cellForItemAtIndexPath:index];
    if (!cell) return nil;
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    __block UIView *art = nil;
    __block UIImage *image = nil;
    SGForEachView(cell, ^(UIView *v) {
        if (v.hidden) return;
        if ([v.accessibilityIdentifier isEqual:@"Artwork.Row.Library"] ||
            [v.accessibilityIdentifier isEqual:@"Components.UI.CardLibrary.Artwork"]) art = v;
        if ([v isKindOfClass:UIImageView.class] && v.bounds.size.width >= 38 && !image)
            image = ((UIImageView *)v).image;
        if ([v isKindOfClass:UILabel.class] && ((UILabel *)v).text.length)
            [labels addObject:((UILabel *)v).text];
    });
    if ((!art && !image) || !labels.count) return nil;
    SGMusicEntry *entry = [SGMusicEntry new];
    entry.index = index;
    entry.orderIndex = orderIndex;
    entry.title = labels.firstObject;
    [labels removeObjectAtIndex:0];
    entry.detail = [labels componentsJoinedByString:@" · "];
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@"·•"];
    NSArray<NSString *> *parts = [entry.detail componentsSeparatedByCharactersInSet:seps];
    NSString *type = [parts.firstObject.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *artistPart = parts.count > 1 ? [parts.lastObject stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : entry.detail;
    entry.artist = artistPart.length ? artistPart : entry.title;
    entry.image = image;
    entry.kind = -1;
    NSArray *terms = @[
        @[@"playlist", @"плейлист"],
        @[@"artist", @"исполнитель", @"артист"],
        @[@"album", @"альбом", @"ep", @"single", @"сингл", @"compilation", @"сборник"]
    ];
    for (NSInteger i = 0; i < 3 && entry.kind < 0; i++) {
        for (NSString *term in terms[i]) {
            if ([type isEqualToString:term] || (term.length > 2 && [type containsString:term])) {
                entry.kind = i;
                break;
            }
        }
    }
    return entry;
}

#pragma mark - Tactile Apple Music Grid Tile

@interface SGMusicTileButton : UIControl
@property (nonatomic, readonly) UIImageView *cover;
@property (nonatomic, readonly) UILabel *titleLabel;
@property (nonatomic, readonly) UILabel *subtitleLabel;
@property (nonatomic) BOOL circular;
@end

@implementation SGMusicTileButton {
    UIImageView *_cover;
    UILabel *_titleLabel, *_subtitleLabel;
    UIView *_shade;
}
@synthesize cover = _cover, titleLabel = _titleLabel, subtitleLabel = _subtitleLabel;

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _cover = [UIImageView new];
    _cover.layer.cornerCurve = kCACornerCurveContinuous;
    _cover.clipsToBounds = YES;
    _cover.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1];
    _cover.tintColor = [UIColor colorWithWhite:1 alpha:0.35];
    _cover.layer.borderWidth = 0.5;
    _cover.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.10].CGColor;
    _cover.userInteractionEnabled = NO;
    [self addSubview:_cover];

    _shade = [UIView new];
    _shade.backgroundColor = [UIColor colorWithWhite:0 alpha:0.24];
    _shade.alpha = 0;
    _shade.userInteractionEnabled = NO;
    [_cover addSubview:_shade];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.userInteractionEnabled = NO;
    [self addSubview:_titleLabel];

    _subtitleLabel = [UILabel new];
    _subtitleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    _subtitleLabel.textColor = [UIColor colorWithWhite:1 alpha:0.56];
    _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _subtitleLabel.userInteractionEnabled = NO;
    [self addSubview:_subtitleLabel];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat side = self.bounds.size.width;
    if (side < 20) return;
    _cover.frame = CGRectMake(0, 0, side, side);
    _cover.layer.cornerRadius = _circular ? side * 0.5 : 10.0;
    _shade.frame = _cover.bounds;
    _titleLabel.frame = CGRectMake(0, side + 6, side, 19);
    _subtitleLabel.frame = CGRectMake(0, side + 25, side, 18);
}

- (void)setHighlighted:(BOOL)highlighted {
    if (self.highlighted == highlighted) return;
    [super setHighlighted:highlighted];
    if (SGRReduceMotion()) {
        _shade.alpha = highlighted ? 1 : 0;
        return;
    }
    [UIView animateWithDuration:highlighted ? 0.14 : 0.36
                          delay:0
         usingSpringWithDamping:highlighted ? 0.92 : 0.72
          initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.955, 0.955) : CGAffineTransformIdentity;
        self->_shade.alpha = highlighted ? 1.0 : 0.0;
    } completion:nil];
}
@end

// Reusable 2-column artwork row (used for Recently Added and Albums grid).
@interface SGMusicShelfCell : UITableViewCell
- (void)render:(NSArray<SGMusicEntry *> *)items first:(NSInteger)first target:(id)target;
@end

@implementation SGMusicShelfCell {
    SGMusicTileButton *_tiles[2];
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:identifier])) return nil;
    self.backgroundColor = UIColor.blackColor;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.separatorInset = UIEdgeInsetsMake(0, 2000, 0, 0);
    for (NSInteger i = 0; i < 2; i++) {
        SGMusicTileButton *tile = [SGMusicTileButton new];
        _tiles[i] = tile;
        [self.contentView addSubview:tile];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.contentView.bounds.size.width;
    CGFloat side = floor((width - 16.0 * 2 - 14.0) / 2.0);
    if (side < 40) return;
    for (NSInteger i = 0; i < 2; i++) {
        _tiles[i].frame = CGRectMake(16.0 + i * (side + 14.0), 0, side, side + 48.0);
    }
}

- (void)render:(NSArray<SGMusicEntry *> *)items first:(NSInteger)first target:(id)target {
    for (NSInteger i = 0; i < 2; i++) {
        NSInteger index = first + i;
        SGMusicTileButton *tile = _tiles[i];
        [tile removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
        tile.hidden = index >= (NSInteger)items.count;
        if (tile.hidden) { tile.cover.image = nil; continue; }
        SGMusicEntry *entry = items[index];
        tile.titleLabel.text = entry.title;
        tile.subtitleLabel.text = entry.artist ?: entry.detail;
        tile.cover.image = entry.image ?: [UIImage systemImageNamed:@"music.note"
            withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:34 weight:UIImageSymbolWeightRegular]];
        tile.cover.contentMode = entry.image ? UIViewContentModeScaleAspectFill : UIViewContentModeCenter;
        tile.circular = (entry.kind == 1);
        tile.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", entry.title, entry.detail ?: @""];
        tile.tag = index;
        [tile addTarget:target action:NSSelectorFromString(@"openMusicTile:") forControlEvents:UIControlEventTouchUpInside];
        [tile setNeedsLayout];
    }
}
@end

#pragma mark - Apple Music Action Pill Button (Play / Shuffle)

@interface SGMusicActionPill : UIButton
@end

@implementation SGMusicActionPill
- (void)setHighlighted:(BOOL)highlighted {
    if (self.highlighted == highlighted) return;
    [super setHighlighted:highlighted];
    if (SGRReduceMotion()) return;
    [UIView animateWithDuration:highlighted ? 0.12 : 0.34
                          delay:0
         usingSpringWithDamping:highlighted ? 0.92 : 0.72
          initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.95, 0.95) : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.80 : 1.0;
    } completion:nil];
}
@end

#pragma mark - Apple Music iOS 26 Library View

@interface SGMusicLibraryHeader : UIView <UITableViewDelegate, UITableViewDataSource, UISearchBarDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, weak) UICollectionView *source;
@property (nonatomic, weak) UIView *stockHeader;
@property (nonatomic, copy) NSArray<UIView *> *actions;
@property (nonatomic, copy) NSString *heading;
- (void)refresh;
- (void)loadIfEmpty;
@end

@implementation SGMusicLibraryHeader {
    UITableView *_table;
    NSMutableArray<SGMusicEntry *> *_items;
    NSArray<SGMusicEntry *> *_shown;
    NSArray<NSString *> *_allNames, *_allSymbols;
    NSMutableArray<NSNumber *> *_sectionOrder;
    NSMutableSet<NSNumber *> *_hiddenSections;
    NSInteger _section; // -1 = root, 0 = Playlists, 1 = Artists, 2 = Albums
    SGMusicSortMode _sortMode;
    BOOL _editingCategories;
    CGFloat _rootOffset;
    BOOL _reading, _moving, _partial;
    CGPoint _origin;
    NSUInteger _generation;
    NSMutableSet<NSIndexPath *> *_seen;

    // Navigation chrome
    UIView *_navBackdrop;
    CAGradientLayer *_navFade;
    UIView *_toolbar;
    UILabel *_inlineTitle;
    UIView *_tableHeader;
    UILabel *_largeTitle;
    UISearchBar *_searchBar;
    NSString *_query;
    UIView *_actionRow;
    SGMusicActionPill *_playBtn, *_shuffleBtn;
    UIVisualEffectView *_backGlass;
    UIButton *_backBtn;
    UIVisualEffectView *_toolsCapsule;
    UIButton *_editBtn;
    UIButton *_sortBtn;
    UIButton *_doneBtn;
    NSMutableArray<UIView *> *_icons;
    UIActivityIndicatorView *_spinner;

    // Interactive swipe-back state
    UIPanGestureRecognizer *_edgePan;
    NSInteger _panPrevSection;
    CGFloat _panPrevOffset;
    UIView *_popDim;
    UIView *_popSnapshot;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _allNames = @[@"Playlists", @"Artists", @"Albums", @"Songs", @"Downloaded"];
    _allSymbols = @[@"music.note.list", @"music.mic", @"square.stack", @"music.note", @"arrow.down.circle"];
    [self loadCategoryPrefs];
    _sortMode = (SGMusicSortMode)[NSUserDefaults.standardUserDefaults integerForKey:kMusicLibSortKey];
    _section = -1;
    _query = @"";

    self.backgroundColor = UIColor.blackColor;
    self.clipsToBounds = YES;

    _table = [[UITableView alloc] initWithFrame:self.bounds style:UITableViewStylePlain];
    _table.backgroundColor = UIColor.blackColor;
    _table.estimatedRowHeight = 0;
    _table.showsVerticalScrollIndicator = NO;
    _table.separatorColor = [UIColor colorWithWhite:1 alpha:0.13];
    _table.separatorInset = UIEdgeInsetsMake(0, 58, 0, 16);
    _table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _table.delegate = self;
    _table.dataSource = self;
    _table.alwaysBounceVertical = YES;
    _table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _table.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _table.refreshControl = [UIRefreshControl new];
    [_table.refreshControl addTarget:self action:@selector(refresh) forControlEvents:UIControlEventValueChanged];
    [self addSubview:_table];

    // Table header holds the Large Title (+ Search bar & Play/Shuffle pills on subsections)
    _tableHeader = [[UIView alloc] initWithFrame:CGRectZero];
    _tableHeader.backgroundColor = UIColor.blackColor;

    _largeTitle = [UILabel new];
    _largeTitle.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBold];
    _largeTitle.textColor = UIColor.whiteColor;
    _largeTitle.adjustsFontSizeToFitWidth = YES;
    _largeTitle.minimumScaleFactor = 0.7;
    [_tableHeader addSubview:_largeTitle];

    _searchBar = [[UISearchBar alloc] initWithFrame:CGRectZero];
    _searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _searchBar.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _searchBar.tintColor = UIColor.whiteColor;
    _searchBar.delegate = self;
    _searchBar.hidden = YES;
    [_tableHeader addSubview:_searchBar];

    _actionRow = [UIView new];
    _actionRow.hidden = YES;
    _playBtn = [self makePillWithSymbol:@"play.fill" title:SGModText(@"Play")];
    [_playBtn addTarget:self action:@selector(playFirst) forControlEvents:UIControlEventTouchUpInside];
    _shuffleBtn = [self makePillWithSymbol:@"shuffle" title:SGModText(@"Shuffle")];
    [_shuffleBtn addTarget:self action:@selector(shuffleSection) forControlEvents:UIControlEventTouchUpInside];
    [_actionRow addSubview:_playBtn];
    [_actionRow addSubview:_shuffleBtn];
    [_tableHeader addSubview:_actionRow];
    _table.tableHeaderView = _tableHeader;

    // Translucent top fade behind pinned navigation bar when scrolled
    _navBackdrop = [UIView new];
    _navBackdrop.userInteractionEnabled = NO;
    _navBackdrop.alpha = 0;
    _navFade = [CAGradientLayer layer];
    _navFade.colors = @[
        (id)[UIColor colorWithWhite:0 alpha:0.94].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.84].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.0].CGColor,
    ];
    _navFade.locations = @[@0.0, @0.72, @1.0];
    [_navBackdrop.layer addSublayer:_navFade];
    [self addSubview:_navBackdrop];

    // Pinned top toolbar
    _toolbar = [UIView new];
    [self addSubview:_toolbar];

    _inlineTitle = [UILabel new];
    _inlineTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _inlineTitle.textColor = UIColor.whiteColor;
    _inlineTitle.textAlignment = NSTextAlignmentCenter;
    _inlineTitle.alpha = 0;
    [_toolbar addSubview:_inlineTitle];

    // Liquid Glass circular Back button
    _backGlass = [[UIVisualEffectView alloc] initWithEffect:SGRReduceTransparency() ? nil : SGGlassEffect()];
    _backGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    if (SGRReduceTransparency()) _backGlass.backgroundColor = SGRSolidGlassFill();
    _backGlass.bounds = CGRectMake(0, 0, 40, 40);
    SGShapeGlass(_backGlass, 20, YES);
    _backBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _backBtn.tintColor = UIColor.whiteColor;
    [_backBtn setImage:[UIImage systemImageNamed:@"chevron.left"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold]]
              forState:UIControlStateNormal];
    _backBtn.accessibilityLabel = SGModText(@"Back");
    [_backBtn addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
    _backBtn.frame = _backGlass.bounds;
    [_backGlass.contentView addSubview:_backBtn];
    [_toolbar addSubview:_backGlass];

    // Liquid Glass dual capsule for Sort + Edit (matches Apple Music iOS 26 top-right pill!)
    _toolsCapsule = [[UIVisualEffectView alloc] initWithEffect:SGRReduceTransparency() ? nil : SGGlassEffect()];
    _toolsCapsule.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    if (SGRReduceTransparency()) _toolsCapsule.backgroundColor = SGRSolidGlassFill();
    SGShapeGlass(_toolsCapsule, 20, NO);
    [_toolbar addSubview:_toolsCapsule];

    _sortBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _sortBtn.tintColor = UIColor.whiteColor;
    [_sortBtn setImage:[UIImage systemImageNamed:@"line.3.horizontal.decrease"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium]]
              forState:UIControlStateNormal];
    _sortBtn.accessibilityLabel = SGModText(@"Sort");
    _sortBtn.showsMenuAsPrimaryAction = YES;
    _sortBtn.menu = [self buildSortMenu];
    [_toolsCapsule.contentView addSubview:_sortBtn];

    _editBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _editBtn.tintColor = UIColor.whiteColor;
    [_editBtn setImage:[UIImage systemImageNamed:@"ellipsis"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium]]
              forState:UIControlStateNormal];
    _editBtn.accessibilityLabel = SGModText(@"Edit sections");
    [_editBtn addTarget:self action:@selector(toggleEditCategories) forControlEvents:UIControlEventTouchUpInside];
    [_toolsCapsule.contentView addSubview:_editBtn];

    // Blue checkmark Done button during Edit Sections mode (17.63s in Apple Music reference)
    _doneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _doneBtn.backgroundColor = [UIColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:1.0];
    _doneBtn.tintColor = UIColor.whiteColor;
    _doneBtn.layer.cornerRadius = 20;
    [_doneBtn setImage:[UIImage systemImageNamed:@"checkmark"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightBold]]
              forState:UIControlStateNormal];
    _doneBtn.accessibilityLabel = SGModText(@"Done");
    [_doneBtn addTarget:self action:@selector(toggleEditCategories) forControlEvents:UIControlEventTouchUpInside];
    _doneBtn.hidden = YES;
    [_toolbar addSubview:_doneBtn];

    _icons = [NSMutableArray array];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = UIColor.whiteColor;
    [_toolbar addSubview:_spinner];

    // Interactive left-edge swipe back gesture (Apple Music native feel)
    _edgePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEdgePan:)];
    _edgePan.delegate = self;
    [self addGestureRecognizer:_edgePan];

    return self;
}

- (SGMusicActionPill *)makePillWithSymbol:(NSString *)symbol title:(NSString *)title {
    SGMusicActionPill *btn = [SGMusicActionPill buttonWithType:UIButtonTypeSystem];
    btn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    btn.tintColor = UIColor.whiteColor;
    btn.layer.cornerRadius = 23;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.image = [UIImage systemImageNamed:symbol
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold]];
    cfg.imagePadding = 7;
    cfg.baseForegroundColor = UIColor.whiteColor;
    NSMutableAttributedString *att = [[NSMutableAttributedString alloc] initWithString:title ?: @""
        attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold],
                     NSForegroundColorAttributeName: UIColor.whiteColor}];
    cfg.attributedTitle = att;
    btn.configuration = cfg;
    return btn;
}

- (void)loadCategoryPrefs {
    NSArray *savedOrder = [NSUserDefaults.standardUserDefaults arrayForKey:kMusicLibOrderKey];
    _sectionOrder = [NSMutableArray array];
    if (savedOrder.count == 5) {
        for (id obj in savedOrder) {
            NSInteger idx = [obj integerValue];
            if (idx >= 0 && idx < 5 && ![_sectionOrder containsObject:@(idx)]) [_sectionOrder addObject:@(idx)];
        }
    }
    for (NSInteger i = 0; i < 5; i++) {
        if (![_sectionOrder containsObject:@(i)]) [_sectionOrder addObject:@(i)];
    }
    NSArray *savedHidden = [NSUserDefaults.standardUserDefaults arrayForKey:kMusicLibHiddenKey];
    _hiddenSections = [NSMutableSet set];
    for (id obj in savedHidden) {
        NSInteger idx = [obj integerValue];
        if (idx >= 0 && idx < 5) [_hiddenSections addObject:@(idx)];
    }
}

- (void)saveCategoryPrefs {
    [NSUserDefaults.standardUserDefaults setObject:_sectionOrder forKey:kMusicLibOrderKey];
    [NSUserDefaults.standardUserDefaults setObject:_hiddenSections.allObjects forKey:kMusicLibHiddenKey];
}

- (NSArray<NSNumber *> *)visibleCategories {
    if (_editingCategories) return _sectionOrder;
    NSMutableArray<NSNumber *> *visible = [NSMutableArray array];
    for (NSNumber *idx in _sectionOrder) {
        if (![_hiddenSections containsObject:idx]) [visible addObject:idx];
    }
    return visible.count ? visible : _sectionOrder;
}

- (UIMenu *)buildSortMenu {
    __weak typeof(self) weakSelf = self;
    NSArray<NSString *> *titles = @[SGModText(@"Recently Added"), SGModText(@"Title"), SGModText(@"Artist")];
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        UIAction *a = [UIAction actionWithTitle:titles[i] image:nil identifier:nil handler:^(__unused UIAction *act) {
            SGMusicLibraryHeader *strong = weakSelf;
            if (!strong) return;
            strong->_sortMode = (SGMusicSortMode)i;
            [NSUserDefaults.standardUserDefaults setInteger:i forKey:kMusicLibSortKey];
            strong->_sortBtn.menu = [strong buildSortMenu];
            [strong updateRows];
        }];
        a.state = (_sortMode == (SGMusicSortMode)i) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:a];
    }
    return [UIMenu menuWithTitle:@"" children:actions];
}

- (void)toggleEditCategories {
    if (_section >= 0) return;
    _editingCategories = !_editingCategories;
    [_table setEditing:_editingCategories animated:YES];
    [self setNeedsLayout];
    [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0
                        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        [self layoutIfNeeded];
    } completion:nil];
    [_table reloadData];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _edgePan) {
        if (_section < 0 || _moving) return NO;
        CGPoint loc = [_edgePan locationInView:self];
        CGPoint vel = [_edgePan velocityInView:self];
        return loc.x <= 48.0 && vel.x > fabs(vel.y) && vel.x > 0;
    }
    return YES;
}

- (void)handleEdgePan:(UIPanGestureRecognizer *)pan {
    CGFloat width = MAX(1.0, self.bounds.size.width);
    CGFloat tx = MAX(0.0, [pan translationInView:self].x);
    CGFloat vx = [pan velocityInView:self].x;
    if (pan.state == UIGestureRecognizerStateBegan) {
        _moving = YES;
        _panPrevSection = _section;
        _panPrevOffset = _table.contentOffset.y;
        // Snapshot current subsection on top, render root underneath!
        _popSnapshot = [self snapshotViewAfterScreenUpdates:NO];
        _popSnapshot.layer.shadowColor = UIColor.blackColor.CGColor;
        _popSnapshot.layer.shadowOpacity = 0.45;
        _popSnapshot.layer.shadowRadius = 18;
        _popSnapshot.layer.shadowOffset = CGSizeMake(-6, 0);
        _section = -1;
        _query = @"";
        _searchBar.text = @"";
        [_searchBar resignFirstResponder];
        [self updateRows];
        [self layoutHeaderForCurrentSection];
        _table.contentOffset = CGPointMake(0, _rootOffset);
        [self setNeedsLayout];
        [self layoutIfNeeded];

        _popDim = [[UIView alloc] initWithFrame:self.bounds];
        _popDim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.42];
        _popDim.userInteractionEnabled = NO;
        [self addSubview:_popDim];
        [self addSubview:_popSnapshot];
        _table.transform = CGAffineTransformMakeTranslation(-width * 0.28, 0);
        _toolbar.transform = CGAffineTransformMakeTranslation(-width * 0.28, 0);
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat p = MIN(1.0, MAX(0.0, tx / width));
        _popSnapshot.transform = CGAffineTransformMakeTranslation(tx, 0);
        _popDim.alpha = 1.0 - p;
        CGFloat underX = -width * 0.28 * (1.0 - p);
        _table.transform = CGAffineTransformMakeTranslation(underX, 0);
        _toolbar.transform = CGAffineTransformMakeTranslation(underX, 0);
    } else {
        BOOL finish = (tx > width * 0.34) || (vx > 520.0);
        if (finish) {
            [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:MIN(2.0, MAX(0, vx / width))
                                options:UIViewAnimationOptionBeginFromCurrentState animations:^{
                self->_popSnapshot.transform = CGAffineTransformMakeTranslation(width, 0);
                self->_popDim.alpha = 0;
                self->_table.transform = CGAffineTransformIdentity;
                self->_toolbar.transform = CGAffineTransformIdentity;
            } completion:^(__unused BOOL done) {
                [self->_popSnapshot removeFromSuperview];
                [self->_popDim removeFromSuperview];
                self->_popSnapshot = nil;
                self->_popDim = nil;
                self->_moving = NO;
            }];
        } else {
            // Cancelled swipe-back: spring back into subsection
            [UIView animateWithDuration:0.30 delay:0 usingSpringWithDamping:0.90 initialSpringVelocity:0
                                options:UIViewAnimationOptionBeginFromCurrentState animations:^{
                self->_popSnapshot.transform = CGAffineTransformIdentity;
                self->_popDim.alpha = 1.0;
                self->_table.transform = CGAffineTransformMakeTranslation(-width * 0.28, 0);
                self->_toolbar.transform = CGAffineTransformMakeTranslation(-width * 0.28, 0);
            } completion:^(__unused BOOL done) {
                [self->_popSnapshot removeFromSuperview];
                [self->_popDim removeFromSuperview];
                self->_popSnapshot = nil;
                self->_popDim = nil;
                self->_table.transform = CGAffineTransformIdentity;
                self->_toolbar.transform = CGAffineTransformIdentity;
                self->_section = self->_panPrevSection;
                [self updateRows];
                [self layoutHeaderForCurrentSection];
                self->_table.contentOffset = CGPointMake(0, self->_panPrevOffset);
                self->_moving = NO;
                [self setNeedsLayout];
                [self layoutIfNeeded];
            }];
        }
    }
}

- (void)layoutHeaderForCurrentSection {
    CGFloat width = self.bounds.size.width;
    if (width < 40) return;
    BOOL root = (_section < 0);
    _largeTitle.text = root ? (self.heading ?: SGModText(@"Library")) : SGModText(_allNames[_section]);
    _inlineTitle.text = _largeTitle.text;

    CGFloat y = 6.0;
    _largeTitle.frame = CGRectMake(16.0, y, width - 32.0, 42.0);
    y += 46.0;

    if (!root) {
        _searchBar.hidden = NO;
        _searchBar.placeholder = [NSString stringWithFormat:@"%@ %@", SGModText(@"Search"), SGModText(_allNames[_section])];
        _searchBar.frame = CGRectMake(8.0, y, width - 16.0, 44.0);
        y += 50.0;

        _actionRow.hidden = NO;
        _actionRow.frame = CGRectMake(16.0, y, width - 32.0, 46.0);
        CGFloat pillW = floor((_actionRow.bounds.size.width - 12.0) / 2.0);
        _playBtn.frame = CGRectMake(0, 0, pillW, 46.0);
        _shuffleBtn.frame = CGRectMake(pillW + 12.0, 0, pillW, 46.0);
        y += 58.0;
    } else {
        _searchBar.hidden = YES;
        _actionRow.hidden = YES;
        y += 4.0;
    }

    if (fabs(_tableHeader.frame.size.height - y) > 0.5 || fabs(_tableHeader.frame.size.width - width) > 0.5) {
        _tableHeader.frame = CGRectMake(0, 0, width, y);
        _table.tableHeaderView = _tableHeader;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    CGFloat top = MAX(self.safeAreaInsets.top, [self convertRect:self.window.bounds fromView:self.window].origin.y + self.window.safeAreaInsets.top);
    BOOL root = (_section < 0);
    CGFloat barH = 48.0;

    _navBackdrop.frame = CGRectMake(0, 0, width, top + barH + 16.0);
    _navFade.frame = _navBackdrop.bounds;
    _toolbar.frame = CGRectMake(0, top, width, barH);

    _backGlass.hidden = root;
    _backGlass.center = CGPointMake(16.0 + 20.0, barH * 0.5);

    // Rebuild Spotify trailing action icons (only Profile avatar on root, matching Apple Music's clean 2-control top bar)
    if (_icons.count == 0 && self.actions.count > 0) {
        for (UIView *action in self.actions) {
            NSString *key = action.accessibilityIdentifier.lowercaseString;
            if ([key containsString:@"search"] || [key containsString:@"recents"] || [key containsString:@"plus"]) continue;
            UIVisualEffectView *icon = [[UIVisualEffectView alloc] initWithEffect:SGRReduceTransparency() ? nil : SGGlassEffect()];
            icon.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
            if (SGRReduceTransparency()) icon.backgroundColor = SGRSolidGlassFill();
            icon.tag = (NSInteger)action.hash;
            icon.bounds = CGRectMake(0, 0, 38, 38);
            SGShapeGlass(icon, 19, YES);
            UIImageView *glyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"person.fill"
                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium]]];
            glyph.tintColor = UIColor.whiteColor;
            glyph.contentMode = UIViewContentModeCenter;
            glyph.frame = icon.bounds;
            [icon.contentView addSubview:glyph];
            icon.isAccessibilityElement = YES;
            icon.accessibilityLabel = action.accessibilityLabel;
            icon.accessibilityTraits = UIAccessibilityTraitButton;
            [_icons addObject:icon];
            [_toolbar addSubview:icon];
            break; // Single profile circle next to the [Sort | Edit] glass capsule
        }
    }

    CGFloat cursorRight = width - 16.0;
    if (_editingCategories && root) {
        _doneBtn.hidden = NO;
        _doneBtn.frame = CGRectMake(cursorRight - 38.0, (barH - 38.0) * 0.5, 38.0, 38.0);
        _doneBtn.layer.cornerRadius = 19.0;
        _toolsCapsule.hidden = YES;
        for (UIView *icon in _icons) icon.hidden = YES;
    } else {
        _doneBtn.hidden = YES;
        for (NSInteger i = (NSInteger)_icons.count - 1; i >= 0; i--) {
            UIView *icon = _icons[i];
            icon.hidden = !root;
            if (root) {
                icon.center = CGPointMake(cursorRight - 19.0, barH * 0.5);
                cursorRight -= 46.0;
            }
        }
        _toolsCapsule.hidden = NO;
        CGFloat capsuleW = root ? 78.0 : 38.0;
        _toolsCapsule.frame = CGRectMake(cursorRight - capsuleW, (barH - 38.0) * 0.5, capsuleW, 38.0);
        SGShapeGlass(_toolsCapsule, 19.0, !root);
        if (root) {
            _sortBtn.frame = CGRectMake(0, 0, 39.0, 38.0);
            _editBtn.hidden = NO;
            _editBtn.frame = CGRectMake(39.0, 0, 39.0, 38.0);
        } else {
            _sortBtn.frame = CGRectMake(0, 0, 38.0, 38.0);
            _editBtn.hidden = YES;
        }
        cursorRight -= capsuleW + 8.0;
    }

    _inlineTitle.frame = CGRectMake(68.0, 0, MAX(80.0, width - 136.0), barH);
    _spinner.center = CGPointMake(cursorRight - 14.0, barH * 0.5);

    if (!_moving) {
        _table.frame = CGRectMake(0, 0, width, height);
        UIEdgeInsets targetInset = UIEdgeInsetsMake(top + barH, 0, 168.0, 0);
        if (!UIEdgeInsetsEqualToEdgeInsets(_table.contentInset, targetInset)) {
            BOOL atTop = (_table.contentOffset.y <= -_table.contentInset.top + 4.0);
            _table.contentInset = targetInset;
            if (atTop) _table.contentOffset = CGPointMake(0, -targetInset.top);
        }
        [self layoutHeaderForCurrentSection];
        [self scrollViewDidScroll:_table];
    }
}

- (void)scrollViewDidScroll:(UIScrollView *)scroll {
    if (_moving) return;
    CGFloat scrolled = scroll.contentOffset.y + scroll.contentInset.top;
    BOOL root = (_section < 0);
    if (root && !_editingCategories) {
        // Match Apple Music Library: scrolling down smoothly dismisses the large title
        // AND top-right glass buttons so nothing overlaps the artwork grid.
        CGFloat t = MIN(1.0, MAX(0.0, (scrolled - 8.0) / 38.0));
        CGFloat smooth = t * t * (3.0 - 2.0 * t);
        CGFloat vis = 1.0 - smooth;
        _largeTitle.alpha = vis;
        _inlineTitle.alpha = 0.0;
        _toolsCapsule.alpha = vis;
        _toolsCapsule.transform = CGAffineTransformMakeTranslation(0, -14.0 * smooth);
        for (UIView *icon in _icons) {
            icon.alpha = vis;
            icon.transform = CGAffineTransformMakeTranslation(0, -14.0 * smooth);
        }
        _toolbar.userInteractionEnabled = (vis > 0.25);
        _navBackdrop.alpha = MIN(0.85, MAX(0.0, scrolled / 44.0));
    } else {
        // Inside subsections (Playlists / Artists / Albums): Back + centered inline title + single Sort button
        CGFloat t = MIN(1.0, MAX(0.0, (scrolled - 22.0) / 28.0));
        CGFloat smooth = t * t * (3.0 - 2.0 * t);
        _inlineTitle.alpha = _editingCategories ? 0.0 : smooth;
        _largeTitle.alpha = _editingCategories ? 1.0 : (1.0 - MIN(1.0, MAX(0.0, (scrolled - 14.0) / 26.0)));
        _toolsCapsule.alpha = 1.0;
        _toolsCapsule.transform = CGAffineTransformIdentity;
        for (UIView *icon in _icons) {
            icon.alpha = 1.0;
            icon.transform = CGAffineTransformIdentity;
        }
        _toolbar.userInteractionEnabled = YES;
        _navBackdrop.alpha = MIN(1.0, MAX(0.0, scrolled / 36.0));
    }
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    _query = searchText ?: @"";
    [self updateRows];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)updateRows {
    NSArray<SGMusicEntry *> *base = _items ?: @[];
    if (_section >= 0) {
        base = [base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SGMusicEntry *item, NSDictionary *b) {
            return item.kind == self->_section;
        }]];
    }
    if (_query.length && _section >= 0) {
        NSString *q = _query.lowercaseString;
        base = [base filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SGMusicEntry *item, NSDictionary *b) {
            return [item.title.lowercaseString containsString:q] || [item.artist.lowercaseString containsString:q];
        }]];
    }
    if (_sortMode == SGMusicSortTitle) {
        base = [base sortedArrayUsingComparator:^NSComparisonResult(SGMusicEntry *a, SGMusicEntry *b) {
            return [a.title localizedCaseInsensitiveCompare:b.title];
        }];
    } else if (_sortMode == SGMusicSortArtist) {
        base = [base sortedArrayUsingComparator:^NSComparisonResult(SGMusicEntry *a, SGMusicEntry *b) {
            NSComparisonResult r = [a.artist localizedCaseInsensitiveCompare:b.artist];
            return r != NSOrderedSame ? r : [a.title localizedCaseInsensitiveCompare:b.title];
        }];
    }
    if (_section < 0) {
        _shown = [base subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)24, base.count))];
    } else {
        _shown = base;
    }
    [_table reloadData];
}

- (void)finishReading {
    if (!_reading) return;
    _reading = NO;
    [self.source setContentOffset:_origin animated:NO];
    [_spinner stopAnimating];
    [_table.refreshControl endRefreshing];
    [self updateRows];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        [self finishReading];
        _generation++;
        self.hidden = NO;
    } else if (self.source && !_items.count) {
        [self refresh];
    }
}

- (void)readPage:(NSUInteger)generation remaining:(NSInteger)count {
    if (!_reading || generation != _generation) return;
    UICollectionView *list = self.source;
    if (!list.window || !self.window) { [self finishReading]; return; }
    [list layoutIfNeeded];
    NSUInteger prevCount = _items.count;
    for (NSIndexPath *path in [list.indexPathsForVisibleItems sortedArrayUsingSelector:@selector(compare:)]) {
        if ([_seen containsObject:path]) continue;
        SGMusicEntry *entry = entryAt(list, path, _items.count);
        if (entry) {
            [_items addObject:entry];
            [_seen addObject:path];
        }
    }
    CGFloat end = list.contentSize.height - list.bounds.size.height + list.adjustedContentInset.bottom;
    CGFloat offset = list.contentOffset.y;
    if (offset >= end - 0.5 || count <= 0 || list.bounds.size.height < 100) {
        [self finishReading];
        return;
    }
    if (_section < 0 && _items.count >= 24) {
        _partial = YES;
        [self finishReading];
        return;
    }
    if (_items.count > prevCount && (!_shown.count || _items.count <= 24)) [self updateRows];
    [list setContentOffset:CGPointMake(0, MIN(end, offset + list.bounds.size.height * 0.72)) animated:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 28 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [self readPage:generation remaining:count - 1];
    });
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha < 0.01) return nil;
    if (_section < 0 && !_moving && !_editingCategories) {
        for (UIView *icon in _icons) {
            if (icon.hidden || icon.alpha < 0.2) continue;
            if (!CGRectContainsPoint(CGRectInset(icon.frame, -5, -5), [self convertPoint:point toView:_toolbar])) continue;
            for (UIView *action in self.actions) {
                if ((NSInteger)action.hash != icon.tag) continue;
                UIView *hit = [action hitTest:CGPointMake(CGRectGetMidX(action.bounds), CGRectGetMidY(action.bounds)) withEvent:event];
                if (hit) return hit;
            }
        }
    }
    return [super hitTest:point withEvent:event];
}

- (void)loadIfEmpty { if (!_items.count && !_reading) [self refresh]; }

- (void)refresh {
    if (_reading || !self.source.window) return;
    if (!self.source.numberOfSections || !self.source.indexPathsForVisibleItems.count) {
        [_table.refreshControl endRefreshing];
        return;
    }
    _origin = self.source.contentOffset;
    _partial = NO;
    _reading = YES;
    NSMutableArray<SGMusicEntry *> *fresh = [NSMutableArray array];
    _items = fresh;
    _seen = [NSMutableSet set];
    if (_section >= 0) [_spinner startAnimating];
    [self.source setContentOffset:CGPointMake(0, -self.source.adjustedContentInset.top) animated:NO];
    NSUInteger generation = ++_generation;
    dispatch_async(dispatch_get_main_queue(), ^{ [self readPage:generation remaining:320]; });
}

- (void)playFirst {
    if (_shown.count) [self selectMusicEntry:0];
}

- (void)shuffleSection {
    if (!_shown.count) return;
    NSInteger pick = (NSInteger)arc4random_uniform((uint32_t)_shown.count);
    [self selectMusicEntry:pick];
}

- (void)show:(NSInteger)section {
    if (_moving || section == _section) return;
    if (_editingCategories) {
        _editingCategories = NO;
        [_table setEditing:NO animated:NO];
    }
    if (_section < 0) _rootOffset = _table.contentOffset.y;
    BOOL back = (section < 0);
    UIView *oldSnap = SGRReduceMotion() ? nil : [self snapshotViewAfterScreenUpdates:NO];
    _section = section;
    _query = @"";
    _searchBar.text = @"";
    [_searchBar resignFirstResponder];
    BOOL needsFullList = !back && _partial;
    [self updateRows];
    [self layoutHeaderForCurrentSection];
    [_table layoutIfNeeded];
    _table.contentOffset = CGPointMake(0, back ? _rootOffset : -_table.contentInset.top);
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (needsFullList) [self refresh];
    if (!oldSnap) return;

    _moving = YES;
    CGFloat width = self.bounds.size.width;
    UIView *scrim = [[UIView alloc] initWithFrame:self.bounds];
    scrim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.42];
    scrim.userInteractionEnabled = NO;

    if (!back) {
        // Authentic iOS push: old slides left -30% & dims; new enters from +100% with left edge shadow
        [self insertSubview:oldSnap belowSubview:_table];
        [self insertSubview:scrim aboveSubview:oldSnap];
        scrim.alpha = 0;
        _table.transform = CGAffineTransformMakeTranslation(width, 0);
        _toolbar.transform = CGAffineTransformMakeTranslation(width * 0.35, 0);
        _toolbar.alpha = 0;
        _table.layer.shadowColor = UIColor.blackColor.CGColor;
        _table.layer.shadowOpacity = 0.45;
        _table.layer.shadowRadius = 18;
        _table.layer.shadowOffset = CGSizeMake(-6, 0);
        [UIView animateWithDuration:0.44 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:0
                            options:UIViewAnimationOptionBeginFromCurrentState animations:^{
            oldSnap.transform = CGAffineTransformMakeTranslation(-width * 0.28, 0);
            scrim.alpha = 1.0;
            self->_table.transform = CGAffineTransformIdentity;
            self->_toolbar.transform = CGAffineTransformIdentity;
            self->_toolbar.alpha = 1.0;
        } completion:^(__unused BOOL done) {
            [oldSnap removeFromSuperview];
            [scrim removeFromSuperview];
            self->_table.layer.shadowOpacity = 0;
            self->_moving = NO;
            [self scrollViewDidScroll:self->_table];
            UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, self->_largeTitle);
        }];
    } else {
        // Authentic iOS pop: old slides right +100% with shadow; root enters from -28% & brightens
        oldSnap.layer.shadowColor = UIColor.blackColor.CGColor;
        oldSnap.layer.shadowOpacity = 0.45;
        oldSnap.layer.shadowRadius = 18;
        oldSnap.layer.shadowOffset = CGSizeMake(-6, 0);
        [self addSubview:scrim];
        [self addSubview:oldSnap];
        scrim.alpha = 1.0;
        _table.transform = CGAffineTransformMakeTranslation(-width * 0.28, 0);
        _toolbar.transform = CGAffineTransformMakeTranslation(-width * 0.28, 0);
        [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:0
                            options:UIViewAnimationOptionBeginFromCurrentState animations:^{
            oldSnap.transform = CGAffineTransformMakeTranslation(width, 0);
            scrim.alpha = 0.0;
            self->_table.transform = CGAffineTransformIdentity;
            self->_toolbar.transform = CGAffineTransformIdentity;
        } completion:^(__unused BOOL done) {
            [oldSnap removeFromSuperview];
            [scrim removeFromSuperview];
            self->_moving = NO;
            [self scrollViewDidScroll:self->_table];
            UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, self->_largeTitle);
        }];
    }
}

- (void)back { [self show:-1]; }

#pragma mark - Table Data Source & Delegate

- (NSInteger)rootCategoryCount {
    return (NSInteger)[self visibleCategories].count;
}

- (BOOL)usesGridInCurrentSection {
    return (_section < 0 && !_editingCategories) || (_section == 2); // Root Recently Added & Albums use 2-col grid
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (_section < 0) {
        NSInteger cats = [self rootCategoryCount];
        if (_editingCategories) return cats;
        // categories + "Recently Added" header + 2-column grid rows + "Open Spotify library" row
        return cats + 1 + ((NSInteger)_shown.count + 1) / 2 + 1;
    }
    if (_section == 2) {
        return ((NSInteger)_shown.count + 1) / 2 + 1;
    }
    return (NSInteger)_shown.count + 1;
}

- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    CGFloat gridRowH = floor((table.bounds.size.width - 32.0 - 14.0) / 2.0) + 56.0;
    if (_section < 0) {
        NSInteger cats = [self rootCategoryCount];
        if (path.row < cats) return 46.0;
        if (path.row == cats) return 48.0; // "Recently Added" section header
        NSInteger gridRows = ((NSInteger)_shown.count + 1) / 2;
        if (path.row < cats + 1 + gridRows) return gridRowH;
        return 52.0;
    }
    if (_section == 2) {
        NSInteger gridRows = ((NSInteger)_shown.count + 1) / 2;
        return path.row < gridRows ? gridRowH : 52.0;
    }
    if (path.row == (NSInteger)_shown.count) return 52.0;
    return _section == 1 ? 56.0 : 68.0;
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return _section < 0 && _editingCategories && path.row < [self rootCategoryCount];
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return _section < 0 && _editingCategories && path.row < [self rootCategoryCount];
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path {
    return NO;
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)src toIndexPath:(NSIndexPath *)dst {
    if (src.row >= (NSInteger)_sectionOrder.count || dst.row >= (NSInteger)_sectionOrder.count) return;
    NSNumber *item = _sectionOrder[src.row];
    [_sectionOrder removeObjectAtIndex:src.row];
    [_sectionOrder insertObject:item atIndex:dst.row];
    [self saveCategoryPrefs];
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    if (_section < 0) {
        NSInteger cats = [self rootCategoryCount];
        if (path.row < cats) {
            NSInteger catIdx = [self visibleCategories][path.row].integerValue;
            UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"cat"] ?:
                [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"cat"];
            cell.backgroundColor = UIColor.blackColor;
            cell.separatorInset = UIEdgeInsetsMake(0, 52, 0, 16);
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.accessoryType = _editingCategories ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;

            UIListContentConfiguration *c = [UIListContentConfiguration valueCellConfiguration];
            c.text = SGModText(_allNames[catIdx]);
            c.textProperties.color = UIColor.whiteColor;
            c.textProperties.font = [UIFont systemFontOfSize:18.5 weight:UIFontWeightRegular];
            c.imageProperties.reservedLayoutSize = CGSizeMake(24, 24);
            c.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(0, 16, 0, 12);
            if (_editingCategories) {
                BOOL on = ![_hiddenSections containsObject:@(catIdx)];
                c.image = [UIImage systemImageNamed:on ? @"checkmark.circle.fill" : @"circle"
                    withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightRegular]];
                c.imageProperties.tintColor = on ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.35];
            } else {
                c.image = [UIImage systemImageNamed:_allSymbols[catIdx]
                    withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18.5 weight:UIImageSymbolWeightRegular]];
                c.imageProperties.tintColor = [UIColor colorWithWhite:1 alpha:0.94];
            }
            cell.contentConfiguration = c;
            return cell;
        }
        if (path.row == cats) {
            UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"heading"] ?:
                [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"heading"];
            cell.backgroundColor = UIColor.blackColor;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.separatorInset = UIEdgeInsetsMake(0, table.bounds.size.width, 0, 0);
            UIListContentConfiguration *c = [UIListContentConfiguration cellConfiguration];
            c.text = SGModText(@"Recently Added");
            c.textProperties.color = UIColor.whiteColor;
            c.textProperties.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBold];
            c.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(10, 16, 2, 16);
            cell.contentConfiguration = c;
            return cell;
        }
        NSInteger gridRow = path.row - (cats + 1);
        if (gridRow * 2 < (NSInteger)_shown.count) {
            SGMusicShelfCell *pair = [table dequeueReusableCellWithIdentifier:@"shelf"] ?:
                [[SGMusicShelfCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"shelf"];
            [pair render:_shown first:gridRow * 2 target:self];
            return pair;
        }
    } else if (_section == 2 && path.row * 2 < (NSInteger)_shown.count) {
        SGMusicShelfCell *pair = [table dequeueReusableCellWithIdentifier:@"shelf"] ?:
            [[SGMusicShelfCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"shelf"];
        [pair render:_shown first:path.row * 2 target:self];
        return pair;
    }

    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"music"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"music"];
    cell.backgroundColor = UIColor.blackColor;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    c.textProperties.color = UIColor.whiteColor;
    c.textProperties.numberOfLines = 1;
    c.secondaryTextProperties.numberOfLines = 1;
    c.secondaryTextProperties.color = [UIColor colorWithWhite:1 alpha:0.56];
    c.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(0, 16, 0, 12);

    if (_section >= 0 && _section != 2 && path.row < (NSInteger)_shown.count) {
        SGMusicEntry *entry = _shown[path.row];
        BOOL isArtist = (_section == 1);
        CGFloat side = isArtist ? 46.0 : 58.0;
        cell.separatorInset = UIEdgeInsetsMake(0, 16.0 + side + 14.0, 0, 16.0);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        c.text = entry.title;
        c.secondaryText = isArtist ? nil : (entry.artist ?: entry.detail);
        c.textProperties.font = [UIFont systemFontOfSize:17 weight:isArtist ? UIFontWeightRegular : UIFontWeightMedium];
        c.image = entry.image ?: [UIImage systemImageNamed:@"music.note"];
        c.imageProperties.maximumSize = CGSizeMake(side, side);
        c.imageProperties.reservedLayoutSize = CGSizeMake(side, side);
        c.imageProperties.cornerRadius = isArtist ? side * 0.5 : 8.0;
        c.imageProperties.tintColor = entry.image ? nil : [UIColor colorWithWhite:1 alpha:0.4];
    } else {
        cell.separatorInset = UIEdgeInsetsMake(0, table.bounds.size.width, 0, 0);
        c.text = SGModText(@"Open Spotify library");
        c.textProperties.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        c.textProperties.color = [UIColor colorWithWhite:1 alpha:0.48];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)original {
    [self finishReading];
    self.stockHeader.alpha = 1;
    self.stockHeader.userInteractionEnabled = YES;
    self.hidden = YES;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (_section < 0) {
        NSInteger cats = [self rootCategoryCount];
        if (path.row < cats) {
            NSInteger catIdx = [self visibleCategories][path.row].integerValue;
            if (_editingCategories) {
                if ([_hiddenSections containsObject:@(catIdx)]) [_hiddenSections removeObject:@(catIdx)];
                else if (_hiddenSections.count < 4) [_hiddenSections addObject:@(catIdx)];
                [self saveCategoryPrefs];
                [table reloadRowsAtIndexPaths:@[path] withRowAnimation:UITableViewRowAnimationNone];
                return;
            }
            if (catIdx < 3) [self show:catIdx];
            else if (catIdx == 3) SGOpenSpotifyURI([NSURL URLWithString:@"spotify:collection:tracks"]);
            else if (catIdx == 4) SLOpenDownloads();
            return;
        }
        if (path.row == cats) return;
        NSInteger gridRow = path.row - (cats + 1);
        if (gridRow * 2 < (NSInteger)_shown.count) return;
        [self original];
        return;
    }
    if (_section == 2) {
        if (path.row * 2 < (NSInteger)_shown.count) return;
        [self original];
        return;
    }
    if (path.row >= (NSInteger)_shown.count) { [self original]; return; }
    [self selectMusicEntry:path.row];
}

- (void)openMusicTile:(UIControl *)button {
    if (!(_section < 0 || _section == 2)) return;
    NSInteger idx = button.tag;
    if (idx < 0 || idx >= (NSInteger)_shown.count || _moving) return;
    UIWindow *win = self.window;
    SGMusicEntry *entry = _shown[idx];
    if (win && !SGRReduceMotion() && [button isKindOfClass:SGMusicTileButton.class]) {
        // Apple Music iOS 26 Hero Zoom Transition: expand a rounded card smoothly from the tapped tile
        SGMusicTileButton *tile = (SGMusicTileButton *)button;
        CGRect startCard = [tile convertRect:tile.bounds toView:win];
        CGRect startArt = [tile.cover convertRect:tile.cover.bounds toView:win];
        CGRect full = win.bounds;
        CGFloat heroSide = MIN(244.0, round(full.size.width * 0.62));
        CGFloat heroTop = win.safeAreaInsets.top + 56.0;
        CGRect endArt = CGRectMake(round((full.size.width - heroSide) * 0.5), heroTop, heroSide, heroSide);

        UIView *dim = [[UIView alloc] initWithFrame:full];
        dim.backgroundColor = UIColor.blackColor;
        dim.alpha = 0;
        dim.userInteractionEnabled = NO;
        [win addSubview:dim];

        UIView *card = [[UIView alloc] initWithFrame:startCard];
        card.backgroundColor = [UIColor colorWithWhite:0.06 alpha:1.0];
        card.clipsToBounds = YES;
        card.layer.cornerCurve = kCACornerCurveContinuous;
        card.layer.cornerRadius = 12.0;
        card.userInteractionEnabled = NO;
        [win addSubview:card];

        UIImageView *art = [[UIImageView alloc] initWithImage:entry.image ?: tile.cover.image];
        art.contentMode = UIViewContentModeScaleAspectFill;
        art.clipsToBounds = YES;
        art.layer.cornerCurve = kCACornerCurveContinuous;
        art.layer.cornerRadius = tile.circular ? startArt.size.width * 0.5 : 10.0;
        art.frame = CGRectOffset(startArt, -startCard.origin.x, -startCard.origin.y);
        [card addSubview:art];

        UILabel *tLbl = [[UILabel alloc] initWithFrame:CGRectMake(24, CGRectGetMaxY(endArt) + 18, full.size.width - 48, 26)];
        tLbl.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBold];
        tLbl.textColor = UIColor.whiteColor;
        tLbl.textAlignment = NSTextAlignmentCenter;
        tLbl.text = entry.title;
        tLbl.alpha = 0;
        [card addSubview:tLbl];

        UILabel *aLbl = [[UILabel alloc] initWithFrame:CGRectMake(24, CGRectGetMaxY(endArt) + 46, full.size.width - 48, 22)];
        aLbl.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
        aLbl.textColor = [UIColor colorWithWhite:1 alpha:0.65];
        aLbl.textAlignment = NSTextAlignmentCenter;
        aLbl.text = entry.artist ?: entry.detail;
        aLbl.alpha = 0;
        [card addSubview:aLbl];

        [self selectMusicEntry:idx];

        [UIView animateWithDuration:0.40 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            dim.alpha = 0.52;
            card.frame = full;
            card.layer.cornerRadius = 48.0;
            art.frame = endArt;
            art.layer.cornerRadius = tile.circular ? heroSide * 0.5 : 12.0;
            tLbl.alpha = 1.0;
            aLbl.alpha = 1.0;
            self.transform = CGAffineTransformMakeScale(0.94, 0.94);
        } completion:^(__unused BOOL done) {
            self.transform = CGAffineTransformIdentity;
            [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                card.alpha = 0.0;
                dim.alpha = 0.0;
            } completion:^(__unused BOOL finished) {
                [card removeFromSuperview];
                [dim removeFromSuperview];
            }];
        }];
        return;
    }
    [self selectMusicEntry:idx];
}

- (void)selectMusicEntry:(NSInteger)i {
    if (i < 0 || i >= (NSInteger)_shown.count || _moving) return;
    SGMusicEntry *entry = _shown[i];
    UICollectionView *list = self.source;
    if (_reading) {
        _generation++;
        [self finishReading];
    }
    NSIndexPath *index = entry.index;
    if (index.section >= list.numberOfSections || index.item >= [list numberOfItemsInSection:index.section]) {
        [self refresh];
        return;
    }
    [list scrollToItemAtIndexPath:index atScrollPosition:UICollectionViewScrollPositionCenteredVertically animated:NO];
    [list layoutIfNeeded];
    SGMusicEntry *current = entryAt(list, index, 0);
    if (![current.title isEqual:entry.title]) {
        [self refresh];
        return;
    }
    id<UICollectionViewDelegate> delegate = list.delegate;
    if ([delegate respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)])
        [delegate collectionView:list didSelectItemAtIndexPath:index];
    else if (![[list cellForItemAtIndexPath:index] accessibilityActivate]) [self original];
}

@end

void SGMusicWatchLibrary(UIView *page, UIView *header, UILabel *title, NSArray<UIView *> *actions) {
    if (!SGMusicLibrary()) {
        if (!SGMusicTheme()) return;
        __weak UIView *weakHeader = header;
        SGMusicWatchScroll(page, header, ^(UIScrollView *list) {
            CGFloat t = MIN(1, MAX(0, (list.contentOffset.y + list.adjustedContentInset.top) / 55));
            weakHeader.alpha = 1 - t * t * (3 - 2 * t);
        });
        return;
    }
    static char key;
    SGMusicLibraryHeader *library = objc_getAssociatedObject(page, &key);
    if (!library) {
        library = [[SGMusicLibraryHeader alloc] initWithFrame:page.bounds];
        objc_setAssociatedObject(page, &key, library, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [page addSubview:library];
    }
    library.stockHeader = header;
    library.heading = SGModText(@"Library");
    if (![library.actions isEqualToArray:actions]) {
        library.actions = actions;
        [library setNeedsLayout];
    }
    if (!CGRectEqualToRect(library.frame, page.bounds)) library.frame = page.bounds;
    if (library.hidden || !page.window) return;
    if (page.subviews.lastObject != library && (page.subviews.lastObject == header ||
        [header isDescendantOfView:page.subviews.lastObject] || page.subviews.lastObject == library.source))
        [page bringSubviewToFront:library];
    if (!library.source || ![library.source isDescendantOfView:page]) {
        library.source = primaryList(page, header);
        if (library.source) [library refresh];
        else { [library removeFromSuperview]; objc_setAssociatedObject(page, &key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    } else if (library.source.indexPathsForVisibleItems.count) {
        [library loadIfEmpty];
    }
}
