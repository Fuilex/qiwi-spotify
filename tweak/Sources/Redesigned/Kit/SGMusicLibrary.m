#import "SGMusicLook.h"
#import "Core/SGCore.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Shared/Navigation/Links.h"
#import "Shared/Lossless/SLDownloadsPage.h"
#import "Settings/SGModLanguage.h"

static void *progressContext = &progressContext;
static const CGFloat sectionHeight = 5*49+50;
@interface SGMusicLibraryHeader : UIView
@property(nonatomic,weak) UIScrollView *scroll;
@property(nonatomic,weak) UILabel *title;
@property(nonatomic,weak) UIView *face;
@property(nonatomic) CGFloat topBefore;
@property(nonatomic) BOOL inserted;
@end

@implementation SGMusicLibraryHeader {
    NSMutableArray<UIButton *> *_buttons;
    UILabel *_collection;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self=[super initWithFrame:frame])) return nil;
    _buttons = [NSMutableArray array];
    NSArray *names = @[@"Playlists",@"Artists",@"Albums",@"Liked Songs",@"Downloads"];
    NSArray *symbols = @[@"music.note.list",@"music.mic",@"square.stack",@"music.note",@"arrow.down.circle"];
    for (NSInteger i=0;i<5;i++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag = i;
        btn.tintColor = UIColor.whiteColor;
        btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
        UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
        config.baseForegroundColor = UIColor.whiteColor;
        config.contentInsets = NSDirectionalEdgeInsetsMake(0,0,0,20);
        config.attributedTitle = [[NSAttributedString alloc] initWithString:SGModText(names[i])
            attributes:@{NSFontAttributeName:[UIFont systemFontOfSize:20 weight:UIFontWeightRegular]}];
        config.image = [UIImage systemImageNamed:symbols[i] withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:20]];
        config.imagePadding = 15;
        btn.configuration = config;
        UIImageView *arrow = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold]]];
        arrow.tintColor = [UIColor colorWithWhite:1 alpha:.42];
        arrow.tag = 71;
        [btn addSubview:arrow];
        UIView *line = [UIView new];
        line.tag = 72;
        line.backgroundColor = [UIColor colorWithWhite:1 alpha:.16];
        line.userInteractionEnabled = NO;
        [btn addSubview:line];
        [btn addTarget:self action:@selector(open:) forControlEvents:UIControlEventTouchUpInside];
        [_buttons addObject:btn];
        [self addSubview:btn];
    }
    _collection = [UILabel new];
    _collection.text = SGModText(@"Your Library");
    _collection.textColor = UIColor.whiteColor;
    _collection.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    [self addSubview:_collection];
    return self;
}
- (void)open:(UIButton *)button {
    if (button.tag==4) { SLOpenDownloads(); return; }
    NSString *uri = @[@"spotify:playlists",@"spotify:collection:artists",@"spotify:collection:albums",@"spotify:collection:tracks"][button.tag];
    SGOpenSpotifyURI([NSURL URLWithString:uri]);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width - 40;
    for (UIButton *btn in _buttons) {
        btn.bounds = CGRectMake(0,0,width,49);
        btn.center = CGPointMake(20+width/2,btn.tag*49+24.5);
        [btn viewWithTag:71].center = CGPointMake(width-8,24);
        [btn viewWithTag:72].frame = CGRectMake(0,48.5,width,.5);
    }
    _collection.frame = CGRectMake(20,250,width,45);
}
- (void)progress {
    UIScrollView *list = self.scroll;
    CGFloat distance = list.contentOffset.y+list.adjustedContentInset.top;
    CGFloat t = MIN(1,MAX(0,distance/56));
    CGFloat a = 1-t*t*(3-2*t);
    self.title.alpha = a;
    self.title.transform = CGAffineTransformMakeTranslation(0, -t*9);
    if (self.face && self.face.window) {
        self.face.alpha = SGFlag(SGRKeyNavbarProfilePhoto,YES) ? a : 0;
        SGMusicAvatar(self.face);
    }
    if (SGMusicLibrary() && !UIAccessibilityIsReduceMotionEnabled()) {
        for (UIButton *btn in _buttons) {
            CGFloat fraction = MAX(0,MIN(1,(distance-btn.tag*49)/48));
            btn.alpha = 1-fraction*fraction;
            btn.transform = CGAffineTransformMakeTranslation(0,-fraction*5);
        }
    }
}
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == progressContext) { [self progress]; return; }
    [super observeValueForKeyPath:path ofObject:object change:change context:context];
}
- (void)dealloc {
    [_scroll removeObserver:self forKeyPath:@"contentOffset" context:progressContext];
}
@end

void SGMusicWatchLibrary(UIView *page,UIView *header,UILabel *title,UIView *face) {
    if (!SGMusicLibrary() && !SGMusicTheme()) return;
    static char watchKey;
    SGMusicLibraryHeader *watch = objc_getAssociatedObject(page,&watchKey);
    UIScrollView *list = watch.scroll;
    if (!list || ![list isDescendantOfView:page]) {
        __block UIScrollView *best = nil;
        SGForEachView(page, ^(UIView *v){
            if (![v isKindOfClass:UICollectionView.class] || [v isDescendantOfView:header] ||
                v.hidden || v.bounds.size.width < page.bounds.size.width*.75) return;
            if (v.bounds.size.height > MAX(150,best.bounds.size.height)) best = (UIScrollView *)v;
        });
        if (!best) return;
        [watch removeFromSuperview];
        list = best;
        watch = [[SGMusicLibraryHeader alloc] initWithFrame:CGRectZero];
        watch.scroll = list;
        objc_setAssociatedObject(page,&watchKey,watch,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [list addObserver:watch forKeyPath:@"contentOffset" options:0 context:progressContext];
        if (SGMusicLibrary()) [list addSubview:watch];
    }
    watch.title = title;
    watch.face = face;
    if (SGMusicLibrary()) {
        UIEdgeInsets insets = list.contentInset;
        if (!watch.inserted || fabs(insets.top-watch.topBefore)<.5) {
            BOOL atTop = list.contentOffset.y + list.adjustedContentInset.top < 2;
            watch.inserted = YES;
            watch.topBefore = insets.top;
            insets.top += sectionHeight;
            list.contentInset = insets;
            if (atTop && !list.dragging) list.contentOffset = CGPointMake(list.contentOffset.x,-list.adjustedContentInset.top);
        }
        watch.frame = CGRectMake(0,-sectionHeight,list.bounds.size.width,sectionHeight);
    }
    [watch progress];
}
