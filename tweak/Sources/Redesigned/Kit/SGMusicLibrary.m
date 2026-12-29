#import "Redesigned/Kit/SGRKit.h"
#import "SGMusicLook.h"
#import "Core/SGCore.h"
#import "Shared/Navigation/Links.h"
#import "Shared/Lossless/SLDownloadsPage.h"
#import "Settings/SGModLanguage.h"
#import <objc/runtime.h>

// Observe only the primary list. Nested shelves scroll independently.
// Attached to the list itself so deallocation always removes KVO while the list is still valid.
@interface SGMusicScrollObserver : NSObject
@property(nonatomic,assign) UIScrollView *list;
@property(nonatomic,copy) void (^update)(UIScrollView *);
- (void)detach;
@end
@implementation SGMusicScrollObserver
- (void)detach {
    UIScrollView *list = _list;
    _list = nil;
    if (list) [list removeObserver:self forKeyPath:@"contentOffset" context:(__bridge void *)self];
}
- (void)dealloc {
    [self detach];
}
- (void)observeValueForKeyPath:(NSString *)key ofObject:(id)obj change:(NSDictionary *)change context:(void *)context {
    if (context == (__bridge void *)self) {
        if (self.update) self.update(obj);
    } else [super observeValueForKeyPath:key ofObject:obj change:change context:context];
}
@end

static UICollectionView *primaryList(UIView *page,UIView *header) {
    __block UICollectionView *best = nil;
    SGForEachView(page, ^(UIView *v){
        if (![v isKindOfClass:UICollectionView.class] || v.hidden || [v isDescendantOfView:header] ||
            v.bounds.size.width < page.bounds.size.width*.7) return;
        if (v.bounds.size.height > MAX(150,best.bounds.size.height)) best = (UICollectionView *)v;
    });
    return best;
}
void SGMusicWatchScroll(UIView *page,UIView *header,void (^update)(UIScrollView *)) {
    static char listKey, pageKey;
    UICollectionView *list = primaryList(page, header);
    if (!list) return;
    UIScrollView *prev = objc_getAssociatedObject(page, &pageKey);
    if (prev && prev != list) {
        SGMusicScrollObserver *old = objc_getAssociatedObject(prev, &listKey);
        [old detach];
        objc_setAssociatedObject(prev, &listKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    SGMusicScrollObserver *observer = objc_getAssociatedObject(list, &listKey);
    if (!observer) {
        observer = [SGMusicScrollObserver new];
        observer.list = list;
        observer.update = update;
        objc_setAssociatedObject(list, &listKey, observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [list addObserver:observer forKeyPath:@"contentOffset" options:0 context:(__bridge void *)observer];
    }
    objc_setAssociatedObject(page, &pageKey, list, OBJC_ASSOCIATION_ASSIGN);
    observer.update = update;
    update(list);
}

@interface SGMusicEntry : NSObject
@property(nonatomic,copy) NSString *title, *detail;
@property(nonatomic,strong) UIImage *image;
@property(nonatomic,strong) NSIndexPath *index;
@property(nonatomic) NSInteger kind;
@end
@implementation SGMusicEntry
@end

// Read the rendered library instead of assuming a particular private model
// version. Keep its selection delegate as the authority for opening an item.
static SGMusicEntry *entryAt(UICollectionView *list, NSIndexPath *index) {
    UIView *cell = [list cellForItemAtIndexPath:index];
    if (!cell) return nil;
    NSMutableArray *labels = [NSMutableArray array];
    __block UIView *art = nil;
    __block UIImage *image = nil;
    SGForEachView(cell, ^(UIView *v) {
        if (v.hidden) return;
        if ([v.accessibilityIdentifier isEqual:@"Artwork.Row.Library"] ||
            [v.accessibilityIdentifier isEqual:@"Components.UI.CardLibrary.Artwork"]) art = v;
        if ([v isKindOfClass:UIImageView.class] && v.bounds.size.width >= 40 && !image)
            image = ((UIImageView *)v).image;
        if ([v isKindOfClass:UILabel.class] && ((UILabel *)v).text.length)
            [labels addObject:((UILabel *)v).text];
    });
    if ((!art && !image) || !labels.count) return nil;
    SGMusicEntry *entry = [SGMusicEntry new];
    entry.index = index;
    entry.title = labels.firstObject;
    [labels removeObjectAtIndex:0];
    entry.detail = [labels componentsJoinedByString:@" · "];
    entry.image = image;
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@"·•"];
    NSString *type = [[entry.detail.lowercaseString componentsSeparatedByCharactersInSet:seps].firstObject
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    entry.kind = -1;
    NSArray *terms = @[@[@"playlist",@"плейлист"],@[@"artist",@"исполнитель",@"артист"],
                       @[@"album",@"альбом",@"ep",@"single",@"сингл"]];
    for (NSInteger i=0;i<3 && entry.kind<0;i++) {
        for (NSString *term in terms[i]) {
            if ([type isEqualToString:term] || (term.length > 2 && [type containsString:term])) {
                entry.kind = i;
                break;
            }
        }
    }
    return entry;
}

// Reusable artwork pair. Keep the two buttons independent so an odd
// last entry never leaves a tappable placeholder.
@interface SGMusicShelfCell : UITableViewCell
- (void)render:(NSArray<SGMusicEntry *> *)items first:(NSInteger)first target:(id)target;
@end

@implementation SGMusicShelfCell {
    UIButton *_tiles[2];
    UIImageView *_covers[2];
    UILabel *_titles[2], *_artists[2];
}
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
    if (!(self=[super initWithStyle:style reuseIdentifier:identifier])) return nil;
    self.backgroundColor = UIColor.blackColor;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.separatorInset = UIEdgeInsetsMake(0,2000,0,0);
    for (NSInteger i=0;i<2;i++) {
        UIButton *tile = [UIButton buttonWithType:UIButtonTypeCustom];
        _tiles[i] = tile;
        [self.contentView addSubview:tile];
        UIImageView *cover = [UIImageView new];
        cover.layer.cornerRadius = 9;
        cover.layer.cornerCurve = kCACornerCurveContinuous;
        cover.clipsToBounds = YES;
        cover.backgroundColor = [UIColor colorWithWhite:.12 alpha:1];
        cover.tintColor = UIColor.secondaryLabelColor;
        cover.layer.borderWidth = .5;
        cover.layer.borderColor = [UIColor colorWithWhite:1 alpha:.12].CGColor;
        [tile addSubview:cover];
        _covers[i] = cover;
        _titles[i] = [UILabel new];
        _artists[i] = [UILabel new];
        for (UILabel *label in @[_titles[i],_artists[i]]) {
            label.font = [UIFont systemFontOfSize:15 weight:label == _titles[i] ? UIFontWeightMedium : UIFontWeightRegular];
            label.textColor = label == _titles[i] ? UIColor.whiteColor : UIColor.secondaryLabelColor;
            [tile addSubview:label];
        }
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat side = floor((self.contentView.bounds.size.width-54)/2);
    if (side < 40) return;
    for (NSInteger i=0;i<2;i++) {
        _tiles[i].frame = CGRectMake(20+i*(side+14),0,side,side+44);
        _covers[i].frame = CGRectMake(0,0,side,side);
        _covers[i].layer.cornerRadius = _covers[i].tag ? side/2 : 10;
        _titles[i].frame = CGRectMake(0,side+5,side,18);
        _artists[i].frame = CGRectMake(0,side+23,side,18);
    }
}
- (void)render:(NSArray<SGMusicEntry *> *)items first:(NSInteger)first target:(id)target {
    for (NSInteger i=0;i<2;i++) {
        NSInteger index = first+i;
        UIButton *button = _tiles[i];
        [button removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
        button.hidden = index >= (NSInteger)items.count;
        if (button.hidden) { _covers[i].image = nil; continue; }
        SGMusicEntry *entry = items[index];
        _titles[i].text = entry.title;
        NSArray *details = [entry.detail componentsSeparatedByString:@" · "];
        _artists[i].text = details.count > 1 ? details.lastObject : entry.detail;
        _covers[i].image = entry.image ?: [UIImage systemImageNamed:@"music.note"];
        _covers[i].tag = entry.kind==1 ? 1 : 0;
        [self setNeedsLayout];
        _covers[i].contentMode = entry.image ? UIViewContentModeScaleAspectFill : UIViewContentModeCenter;
        button.accessibilityLabel = [NSString stringWithFormat:@"%@, %@",entry.title,entry.detail];
        button.tag = index;
        [button addTarget:target action:NSSelectorFromString(@"openMusicTile:") forControlEvents:UIControlEventTouchUpInside];
    }
}
@end

@interface SGMusicLibraryHeader : UIView <UITableViewDelegate,UITableViewDataSource>
@property(nonatomic,weak) UICollectionView *source;
@property(nonatomic,weak) UIView *stockHeader;
@property(nonatomic,copy) NSArray<UIView *> *actions;
@property(nonatomic,copy) NSString *heading;
- (void)refresh;
- (void)loadIfEmpty;
@end

@implementation SGMusicLibraryHeader {
    UITableView *_table;
    NSMutableArray<SGMusicEntry *> *_items;
    NSArray<SGMusicEntry *> *_shown;
    NSArray *_names, *_symbols;
    NSInteger _section;
    CGFloat _rootOffset;
    BOOL _reading, _moving, _partial;
    CGPoint _origin;
    NSUInteger _generation;
    NSMutableSet *_seen;
    UIActivityIndicatorView *_spinner;
    UIView *_toolbar;
    NSMutableArray<UIView *> *_icons;
    UILabel *_headingLabel;
    UIButton *_back;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self=[super initWithFrame:frame])) return nil;
    _names = @[@"Playlists",@"Artists",@"Albums",@"Liked Songs",@"Downloads"];
    _symbols = @[@"music.note.list",@"music.mic",@"square.stack",@"music.note",@"arrow.down.circle"];
    self.backgroundColor = UIColor.blackColor;
    self.clipsToBounds = YES;
    _section = -1;
    _table = [[UITableView alloc] initWithFrame:self.bounds style:UITableViewStylePlain];
    _table.backgroundColor = UIColor.blackColor;
    _table.estimatedRowHeight = 0;
    _table.showsVerticalScrollIndicator = NO;
    _table.separatorColor = [UIColor colorWithWhite:1 alpha:.16];
    _table.separatorInset = UIEdgeInsetsMake(0,60,0,20);
    _table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _table.delegate = self;
    _table.dataSource = self;
    _table.alwaysBounceVertical = YES;
    _table.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _table.refreshControl = [UIRefreshControl new];
    [_table.refreshControl addTarget:self action:@selector(refresh) forControlEvents:UIControlEventValueChanged];
    [self addSubview:_table];
    _icons = [NSMutableArray array];
    _toolbar = [UIView new];
    _headingLabel = [UILabel new];
    _headingLabel.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBold];
    _headingLabel.adjustsFontSizeToFitWidth = YES;
    _headingLabel.minimumScaleFactor = .6;
    _headingLabel.textColor = UIColor.whiteColor;
    [_toolbar addSubview:_headingLabel];
    _back = [UIButton buttonWithType:UIButtonTypeSystem];
    _back.tintColor = UIColor.whiteColor;
    [_back setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    _back.accessibilityLabel = SGModText(@"Back");
    [_back addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
    [_toolbar addSubview:_back];
    [self addSubview:_toolbar];
    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = UIColor.whiteColor;
    [self addSubview:_spinner];
    UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(back)];
    swipe.direction = UISwipeGestureRecognizerDirectionRight;
    [self addGestureRecognizer:swipe];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width;
    CGFloat top = MAX(self.safeAreaInsets.top, [self convertRect:self.window.bounds fromView:self.window].origin.y + self.window.safeAreaInsets.top);
    BOOL root = _section < 0;
    _toolbar.frame = CGRectMake(0,top,width,60);
    _back.hidden = root;
    _back.frame = CGRectMake(10,8,44,44);
    CGFloat right = width-18;
    if (_icons.count != self.actions.count || (_icons.count && _icons.firstObject.tag != (NSInteger)self.actions.firstObject.hash)) {
        for (UIView *icon in _icons) [icon removeFromSuperview];
        [_icons removeAllObjects];
        for (UIView *action in self.actions) {
            NSString *key = action.accessibilityIdentifier.lowercaseString;
            NSString *symbol = [key containsString:@"search"] ? @"magnifyingglass" :
                               [key containsString:@"plus"] ? @"plus" :
                               [key containsString:@"recents"] ? @"clock" : @"person.fill";
            UIVisualEffectView *icon = [[UIVisualEffectView alloc] initWithEffect:SGRReduceTransparency() ? nil : SGGlassEffect()];
            icon.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
            if (SGRReduceTransparency()) icon.backgroundColor = SGRSolidGlassFill();
            icon.tag = (NSInteger)action.hash;
            icon.bounds = CGRectMake(0,0,40,40);
            SGShapeGlass(icon,20,YES);
            UIImageView *glyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol
                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium]]];
            glyph.tintColor = UIColor.whiteColor;
            glyph.contentMode = UIViewContentModeCenter;
            glyph.frame = icon.bounds;
            [icon.contentView addSubview:glyph];
            icon.isAccessibilityElement = YES;
            icon.accessibilityLabel = action.accessibilityLabel;
            icon.accessibilityTraits = UIAccessibilityTraitButton;
            [_icons addObject:icon];
            [_toolbar addSubview:icon];
        }
    }
    for (NSInteger i=0;i<(NSInteger)_icons.count;i++) {
        UIView *icon = _icons[i];
        icon.hidden = !root;
        icon.center = CGPointMake(width-40-48*(_icons.count-i-1),30);
        if (root) right = MIN(right,CGRectGetMinX(icon.frame)-8);
    }
    CGFloat left = root ? 20 : 56;
    _headingLabel.frame = CGRectMake(left,4,MAX(90,right-left),50);
    _headingLabel.text = root ? self.heading : SGModText(_names[_section]);
    _spinner.center = CGPointMake(width-35,top+30);
    CGFloat extraHeight = root ? 55 : 0;
    _table.bounds = (CGRect){_table.bounds.origin,CGSizeMake(width,MAX(0,self.bounds.size.height-top-60+extraHeight))};
    _table.center = CGPointMake(width/2,top+60+_table.bounds.size.height/2);
    if (_table.contentInset.bottom != 158) _table.contentInset = UIEdgeInsetsMake(0,0,158,0);
    [self scrollViewDidScroll:_table];
}
- (void)scrollViewDidScroll:(UIScrollView *)scroll {
    CGFloat t = MIN(1,MAX(0,scroll.contentOffset.y / 54));
    CGFloat a = 1-t*t*(3-2*t);
    if (_section>=0) { a = 1; t = 0; }
    _headingLabel.alpha = a;
    for (UIView *icon in _icons) icon.alpha = a;

    _toolbar.userInteractionEnabled = _section >= 0;
    _headingLabel.transform = CGAffineTransformMakeTranslation(0,-10*t);
    CGFloat top = CGRectGetMinY(_toolbar.frame)+60-55*MAX(0,t*2-1);
    // Uncover more of the list without changing its scroll coordinate system.
    _table.transform = CGAffineTransformMakeTranslation(0,top-CGRectGetMinY(_toolbar.frame)-60);
}
- (void)updateRows {
    if (_section < 0) _shown = [_items subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)16, _items.count))];
    else _shown = [_items filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SGMusicEntry *item, NSDictionary *bindings){
        return item.kind == self->_section;
    }]];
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
    if (!self.window) { [self finishReading]; _generation++; self.hidden = NO; }
    else if (self.source) [self refresh];
}
- (void)readPage:(NSUInteger)generation remaining:(NSInteger)count {
    if (!_reading || generation != _generation) return;
    UICollectionView *list = self.source;
    if (!list.window || !self.window) { [self finishReading]; return; }
    [list layoutIfNeeded];
    for (NSIndexPath *path in [list.indexPathsForVisibleItems sortedArrayUsingSelector:@selector(compare:)]) {
        if ([_seen containsObject:path]) continue;
        SGMusicEntry *entry = entryAt(list,path);
        if (entry) { [_items addObject:entry]; [_seen addObject:path]; }
    }
    CGFloat end = list.contentSize.height-list.bounds.size.height+list.adjustedContentInset.bottom;
    CGFloat offset = list.contentOffset.y;
    if (offset >= end-.5 || count<=0 || list.bounds.size.height<100) { [self finishReading]; return; }
    if (_section<0 && _items.count>=16) {
        _partial = YES;
        [self finishReading];
        return;
    }
    if (_items.count && !_shown.count) [self updateRows];
    [list setContentOffset:CGPointMake(0,MIN(end,offset+list.bounds.size.height*.65)) animated:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,35*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        [self readPage:generation remaining:count-1];
    });
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha<.01) return nil;
    if (_section<0 && !_moving && _icons.count==self.actions.count) {
        for (NSInteger i=0;i<(NSInteger)_icons.count;i++) {
            UIView *icon = _icons[i];
            if (icon.alpha<.2 || !CGRectContainsPoint(CGRectInset(icon.frame,-5,-5),[self convertPoint:point toView:_toolbar])) continue;
            UIView *action = self.actions[i];
            UIView *hit = [action hitTest:CGPointMake(CGRectGetMidX(action.bounds),CGRectGetMidY(action.bounds)) withEvent:event];
            if (hit) return hit;
        }
    }
    return [super hitTest:point withEvent:event];
}
- (void)loadIfEmpty { if (!_items && !_reading) [self refresh]; }
- (void)refresh {
    if (_reading || !self.source.window) return;
    if (!self.source.numberOfSections || !self.source.indexPathsForVisibleItems.count) {
        [_table.refreshControl endRefreshing];
        return;
    }
    _origin = self.source.contentOffset;
    _partial = NO;
    _reading = YES;
    _items = [NSMutableArray array];
    _seen = [NSMutableSet set];
    if (_section >= 0) [_spinner startAnimating];
    [self.source setContentOffset:CGPointMake(0,-self.source.adjustedContentInset.top) animated:NO];
    NSUInteger generation = ++_generation;
    dispatch_async(dispatch_get_main_queue(),^{ [self readPage:generation remaining:300]; });
}
- (void)show:(NSInteger)section {
    if (_moving || section == _section) return;
    if (_section < 0) _rootOffset = MAX(0,_table.contentOffset.y);
    BOOL back = section < 0;
    UIView *old = UIAccessibilityIsReduceMotionEnabled() ? nil : [self snapshotViewAfterScreenUpdates:NO];
    _section = section;
    BOOL needsFullList = !back && _partial;
    [self updateRows];
    [_table layoutIfNeeded];
    _table.contentOffset = CGPointMake(0,back ? _rootOffset : 0);
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (needsFullList) [self refresh];
    if (!old) return;
    _moving = YES;
    [self addSubview:old];
    CGFloat shift = self.bounds.size.width*(back ? -1 : 1);
    _table.alpha = _toolbar.alpha = 0;
    _table.transform = CGAffineTransformMakeTranslation(shift*.3,_table.transform.ty);
    [UIView animateWithDuration:.35 delay:0 usingSpringWithDamping:1 initialSpringVelocity:0
        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
            old.transform = CGAffineTransformMakeTranslation(-shift*.35,0);
            old.alpha = 0;
            self->_toolbar.alpha = self->_table.alpha = 1;
            [self scrollViewDidScroll:self->_table];
        } completion:^(__unused BOOL done){
            [old removeFromSuperview];
            self->_moving = NO;
            UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification,self->_headingLabel);
        }];
}
- (void)back { [self show:-1]; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return _section<0 ? 7+(_shown.count+1)/2 : _shown.count+1;
}
- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    if (_section<0 && path.row<=5) return path.row==5 ? 63 : 50;
    if (_section<0) return path.row == 6+(NSInteger)(_shown.count+1)/2 ? 54 : floor((table.bounds.size.width-54)/2)+59;
    return path.row==(NSInteger)_shown.count ? 54 : 72;
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    if (_section<0 && path.row>=6 && (path.row-6)*2 < (NSInteger)_shown.count) {
        SGMusicShelfCell *pair = [table dequeueReusableCellWithIdentifier:@"shelf"] ?:
            [[SGMusicShelfCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"shelf"];
        [pair render:_shown first:(path.row-6)*2 target:self];
        return pair;
    }
    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"music"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"music"];
    cell.backgroundColor = UIColor.blackColor;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.separatorInset = UIEdgeInsetsMake(0, _section < 0 && path.row >= 5 ? table.bounds.size.width : 60, 0, 20);
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    c.textProperties.color = UIColor.whiteColor;
    c.textProperties.font = [UIFont systemFontOfSize:19 weight:UIFontWeightRegular];
    c.textProperties.numberOfLines = 1;
    c.secondaryTextProperties.numberOfLines = 1;
    c.secondaryTextProperties.color = [UIColor colorWithWhite:1 alpha:.58];
    c.imageProperties.tintColor = [UIColor colorWithWhite:1 alpha:.94];
    c.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(0,20,0,12);
    NSInteger i = path.row-(_section<0 ? 6 : 0);
    if (i == -1) {
        c.text = SGModText(@"Recents");
        c.textProperties.font = [UIFont systemFontOfSize:23 weight:UIFontWeightBold];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (i<0) {
        c.text = SGModText(_names[path.row]);
        c.image = [UIImage systemImageNamed:_symbols[path.row] withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:20]];
        c.imageProperties.reservedLayoutSize = CGSizeMake(27,27);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (_section>=0 && i < (NSInteger)_shown.count) {
        SGMusicEntry *entry = _shown[i];
        c.text = entry.title;
        c.secondaryText = entry.detail;
        c.textProperties.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
        c.image = entry.image ?: [UIImage systemImageNamed:@"music.note"];
        c.imageProperties.maximumSize = CGSizeMake(58,58);
        c.imageProperties.reservedLayoutSize = CGSizeMake(58,58);
        c.imageProperties.cornerRadius = entry.kind==1 ? 29 : 9;
        c.imageProperties.tintColor = nil;
    } else {
        c.text = SGModText(@"Open Spotify library");
        c.textProperties.font = [UIFont systemFontOfSize:16];
        c.textProperties.color = UIColor.secondaryLabelColor;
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
    NSInteger i = path.row-(_section<0 ? 6 : 0);
    if (i<0) {
        if (path.row<3) [self show:path.row];
        else if (path.row==3) SGOpenSpotifyURI([NSURL URLWithString:@"spotify:collection:tracks"]);
        else if (path.row==4) SLOpenDownloads();
        return;
    }
    if (_section<0 && i*2<(NSInteger)_shown.count) return;
    if (_section<0 || i >= (NSInteger)_shown.count) { [self original]; return; }
    [self selectMusicEntry:i];
}
- (void)openMusicTile:(UIButton *)button {
    if (_section<0) [self selectMusicEntry:button.tag];
}
- (void)selectMusicEntry:(NSInteger)i {
    if (i<0 || i >= (NSInteger)_shown.count || _moving) return;
    SGMusicEntry *entry = _shown[i];
    UICollectionView *list = self.source;
    if (_reading) {
        _generation++;
        [self finishReading];
        _items = nil;
    }
    NSIndexPath *index = entry.index;
    if (index.section >= list.numberOfSections || index.item >= [list numberOfItemsInSection:index.section]) {
        [self refresh]; return;
    }
    [list scrollToItemAtIndexPath:index atScrollPosition:UICollectionViewScrollPositionCenteredVertically animated:NO];
    [list layoutIfNeeded];
    SGMusicEntry *current = entryAt(list,index);
    if (![current.title isEqual:entry.title] || ![current.detail isEqual:entry.detail]) {
        [self refresh]; return;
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
        SGMusicWatchScroll(page,header,^(UIScrollView *list){
            CGFloat t = MIN(1,MAX(0,(list.contentOffset.y+list.adjustedContentInset.top)/55));
            weakHeader.alpha = 1-t*t*(3-2*t);
        });
        return;
    }
    static char key;
    SGMusicLibraryHeader *library = objc_getAssociatedObject(page,&key);
    if (!library) {
        library = [[SGMusicLibraryHeader alloc] initWithFrame:page.bounds];
        objc_setAssociatedObject(page,&key,library,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [page addSubview:library];
    }
    library.stockHeader = header;
    library.heading = SGModText(@"Library");
    if (![library.actions isEqualToArray:actions]) {
        library.actions = actions;
        [library setNeedsLayout];
    }
    if (!CGRectEqualToRect(library.frame,page.bounds)) library.frame = page.bounds;
    if (library.hidden || !page.window) return;
    if (page.subviews.lastObject != library && (page.subviews.lastObject == header ||
        [header isDescendantOfView:page.subviews.lastObject] || page.subviews.lastObject == library.source))
        [page bringSubviewToFront:library];
    if (!library.source || ![library.source isDescendantOfView:page]) {
        library.source = primaryList(page,header);
        if (library.source) [library refresh];
        else { [library removeFromSuperview]; objc_setAssociatedObject(page,&key,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    } else if (library.source.indexPathsForVisibleItems.count) {
        [library loadIfEmpty];
    }
}
