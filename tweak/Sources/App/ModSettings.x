#import "Shared/Lossless/SLDownloadsPage.h"
#import "Shared/Lossless/SLSoulseekAccountPage.h"
#import "Shared/Lossless/SGLossless.h"
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModPage.h"
#import "Settings/SGModLanguage.h"
#import "Settings/SGGlowSwitch.h"
#import "Native/Home/Home.h"
#import "Shared/AdBlock/AdBlock.h"
#import "Shared/Player/PlayerSettings.h"
#import "Redesigned/Album/Album.h"
#import "Redesigned/Artist/Artist.h"
#import "Redesigned/Lyrics/Sing.h"
#import "Shared/Sing/SGSingModel.h"
#import "Shared/Flags/Flags.h"
#import "Shared/AudioEffects/AudioEffectsPage.h"
#import "Shared/LiveActivity/LiveActivity.h"
#import "Shared/HeadGestures/HeadGestures.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Downloads/Downloads.h"
#import "Shared/ListeningStats/ListeningStats.h"
#import "App/About/About.h"
#import "Redesigned/Kit/SGMusicLook.h"
#import "Pages.h"
#import "SGDrawerMotion.h"
#import "Shared/AutoMix/AutoMix.h"

static const CGFloat kRowHeight = 56;
static char kRowKey, kInsetKey;

static SGModRow *pageRow(NSString *title, NSString *symbol, UIViewController *(^page)(void)) {
    return SGWithSymbol(SGPageRow(title, page), symbol);
}

static const CFTimeInterval kSheenDuration = 3.2;

static CAGradientLayer *newWhiteSheenLayer(void) {
    CAGradientLayer *gradient = [CAGradientLayer layer];
    gradient.colors = @[
        (id)[UIColor colorWithWhite:0.74 alpha:1.0].CGColor,
        (id)[UIColor colorWithWhite:1.00 alpha:1.0].CGColor,
        (id)[UIColor colorWithWhite:0.74 alpha:1.0].CGColor,
    ];
    gradient.locations = @[@(-0.45), @(-0.22), @(0.0)];
    gradient.startPoint = CGPointMake(0.0, 0.35);
    gradient.endPoint = CGPointMake(1.0, 0.65);
    return gradient;
}

static void startWhiteSheen(CAGradientLayer *gradient) {
    [gradient removeAnimationForKey:@"qiwiSheen"];
    if (UIAccessibilityIsReduceMotionEnabled()) {
        gradient.locations = @[@0.0, @0.5, @1.0];
        return;
    }
    CABasicAnimation *sweep = [CABasicAnimation animationWithKeyPath:@"locations"];
    sweep.fromValue = @[@(-0.45), @(-0.22), @(0.0)];
    sweep.toValue = @[@(1.0), @(1.22), @(1.45)];
    sweep.duration = kSheenDuration;
    sweep.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    sweep.repeatCount = HUGE_VALF;
    sweep.removedOnCompletion = NO;
    [gradient addAnimation:sweep forKey:@"qiwiSheen"];
}

@interface SGTaurusSettingsPage : SGModPage
- (instancetype)initWithSections:(NSArray<SGModSection *> *)sections;
@end

@implementation SGTaurusSettingsPage {
    UIView *_masthead;
    UIVisualEffectView *_card;
    CAGradientLayer *_orbA;
    CAGradientLayer *_orbB;
    CAGradientLayer *_cardRim;
    UIView *_emblemShadow;
    UIVisualEffectView *_emblem;
    UIImageView *_emblemIcon;
    UIView *_titleWrap;
    CAGradientLayer *_titleSheen;
    UILabel *_mastheadTitle;
    UIView *_versionPill;
    UILabel *_versionLabel;
    UIView *_compactWrap;
    CAGradientLayer *_compactSheen;
    UILabel *_compactTitle;
    BOOL _compactTitleVisible;
    BOOL _entered;
}

- (instancetype)initWithSections:(NSArray<SGModSection *> *)sections {
    return [super initWithTitle:@"Qiwi" intro:nil sections:sections footer:nil];
}

static CAGradientLayer *makeAmbientOrb(UIColor *color) {
    CAGradientLayer *orb = [CAGradientLayer layer];
    orb.type = kCAGradientLayerRadial;
    orb.colors = @[
        (id)[color colorWithAlphaComponent:0.42].CGColor,
        (id)[color colorWithAlphaComponent:0.14].CGColor,
        (id)[color colorWithAlphaComponent:0.0].CGColor,
    ];
    orb.locations = @[@0.0, @0.48, @1.0];
    orb.startPoint = CGPointMake(0.5, 0.5);
    orb.endPoint = CGPointMake(1.0, 1.0);
    return orb;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _masthead = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 198)];
    _masthead.backgroundColor = SGPageBackground();
    _masthead.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    // Designer motion hero card (pure typography, floating emblem, breathing ambient aura)
    _card = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _card.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    SGShapeGlass(_card, 28, NO);
    _card.contentView.clipsToBounds = YES;
    _card.contentView.layer.cornerRadius = 28;
    _card.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    _card.layer.borderWidth = 0.5;
    _card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    [_masthead addSubview:_card];

    BOOL musicBlue = SGFlag(SGMusicThemeKey, NO);
    UIColor *primaryAura = musicBlue
        ? [UIColor colorWithRed:0.06 green:0.52 blue:1.0 alpha:1.0]
        : [UIColor colorWithRed:0.20 green:0.78 blue:0.42 alpha:1.0];
    UIColor *secondaryAura = musicBlue
        ? [UIColor colorWithRed:0.38 green:0.36 blue:1.0 alpha:1.0]
        : [UIColor colorWithRed:0.12 green:0.65 blue:0.95 alpha:1.0];

    _orbA = makeAmbientOrb(primaryAura);
    _orbB = makeAmbientOrb(secondaryAura);
    [_card.contentView.layer addSublayer:_orbA];
    [_card.contentView.layer addSublayer:_orbB];

    // Subtle specular top light wash
    _cardRim = [CAGradientLayer layer];
    _cardRim.colors = @[
        (id)[UIColor colorWithWhite:1 alpha:0.12].CGColor,
        (id)[UIColor colorWithWhite:1 alpha:0.0].CGColor,
    ];
    _cardRim.startPoint = CGPointMake(0.5, 0.0);
    _cardRim.endPoint = CGPointMake(0.5, 0.65);
    [_card.contentView.layer addSublayer:_cardRim];

    // Floating emblem squircle with soft glow shadow
    _emblemShadow = [UIView new];
    _emblemShadow.backgroundColor = UIColor.clearColor;
    _emblemShadow.layer.shadowColor = primaryAura.CGColor;
    _emblemShadow.layer.shadowOpacity = 0.42;
    _emblemShadow.layer.shadowRadius = 18;
    _emblemShadow.layer.shadowOffset = CGSizeMake(0, 6);
    [_card.contentView addSubview:_emblemShadow];

    _emblem = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _emblem.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    SGShapeGlass(_emblem, 18, NO);
    _emblem.contentView.clipsToBounds = YES;
    _emblem.contentView.layer.cornerRadius = 18;
    _emblem.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    _emblem.layer.borderWidth = 0.5;
    _emblem.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
    _emblemIcon = [UIImageView new];
    [_emblem.contentView addSubview:_emblemIcon];
    [_emblemShadow addSubview:_emblem];
    [self refreshEmblemIcon];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshEmblemIcon)
                                               name:SGCustomAppIconDidChangeNotification object:nil];

    // Centered metallic-sheen wordmark
    _mastheadTitle = [UILabel new];
    _mastheadTitle.text = @"Qiwi";
    _mastheadTitle.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBold];
    _mastheadTitle.textColor = UIColor.whiteColor;
    [_mastheadTitle sizeToFit];
    _titleWrap = [[UIView alloc] initWithFrame:(CGRect){CGPointZero, _mastheadTitle.bounds.size}];
    _titleSheen = newWhiteSheenLayer();
    _titleSheen.frame = _titleWrap.bounds;
    [_titleWrap.layer addSublayer:_titleSheen];
    _titleWrap.maskView = _mastheadTitle;
    [_card.contentView addSubview:_titleWrap];

    // Minimal frosted version capsule
    _versionPill = [UIView new];
    _versionPill.backgroundColor = [UIColor colorWithWhite:1 alpha:0.11];
    _versionPill.layer.cornerRadius = 10.5;
    _versionPill.layer.cornerCurve = kCACornerCurveContinuous;
    _versionPill.layer.borderWidth = 0.5;
    _versionPill.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    _versionLabel = [UILabel new];
    _versionLabel.text = [NSString stringWithFormat:@"v%s", SG_VERSION];
    _versionLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
    _versionLabel.textColor = [UIColor colorWithWhite:1 alpha:0.86];
    _versionLabel.textAlignment = NSTextAlignmentCenter;
    [_versionPill addSubview:_versionLabel];
    [_card.contentView addSubview:_versionPill];

    self.tableView.tableHeaderView = _masthead;

    // Compact nav bar title with matching white sheen
    _compactTitle = [UILabel new];
    _compactTitle.text = @"Qiwi";
    _compactTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _compactTitle.textColor = UIColor.whiteColor;
    [_compactTitle sizeToFit];
    _compactWrap = [[UIView alloc] initWithFrame:(CGRect){CGPointZero, _compactTitle.bounds.size}];
    _compactSheen = newWhiteSheenLayer();
    _compactSheen.frame = _compactWrap.bounds;
    [_compactWrap.layer addSublayer:_compactSheen];
    _compactWrap.maskView = _compactTitle;
    _compactWrap.alpha = 0;
    _compactWrap.isAccessibilityElement = YES;
    _compactWrap.accessibilityLabel = @"Qiwi";
    _compactWrap.accessibilityElementsHidden = YES;
    self.navigationItem.titleView = _compactWrap;
}

- (void)refreshEmblemIcon {
    UIImage *custom = SGCustomAppIconImage();
    if (custom) {
        _emblemIcon.image = custom;
        _emblemIcon.contentMode = UIViewContentModeScaleAspectFill;
        _emblemIcon.tintColor = nil;
    } else {
        _emblemIcon.image = [UIImage systemImageNamed:@"waveform"
            withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:25 weight:UIImageSymbolWeightSemibold]];
        _emblemIcon.tintColor = UIColor.whiteColor;
        _emblemIcon.contentMode = UIViewContentModeCenter;
    }
}

- (void)startHeroMotion {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    [_orbA removeAnimationForKey:@"driftA"];
    [_orbB removeAnimationForKey:@"driftB"];
    [_emblemShadow.layer removeAnimationForKey:@"floatEmblem"];

    CABasicAnimation *driftA = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    driftA.fromValue = @(-26);
    driftA.toValue = @(34);
    driftA.duration = 6.2;
    driftA.autoreverses = YES;
    driftA.repeatCount = HUGE_VALF;
    driftA.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    driftA.removedOnCompletion = NO;
    [_orbA addAnimation:driftA forKey:@"driftA"];

    CABasicAnimation *driftB = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    driftB.fromValue = @(24);
    driftB.toValue = @(-32);
    driftB.duration = 7.4;
    driftB.autoreverses = YES;
    driftB.repeatCount = HUGE_VALF;
    driftB.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    driftB.removedOnCompletion = NO;
    [_orbB addAnimation:driftB forKey:@"driftB"];

    CABasicAnimation *flt = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
    flt.fromValue = @(-2.2);
    flt.toValue = @(2.2);
    flt.duration = 2.8;
    flt.autoreverses = YES;
    flt.repeatCount = HUGE_VALF;
    flt.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    flt.removedOnCompletion = NO;
    [_emblemShadow.layer addAnimation:flt forKey:@"floatEmblem"];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshEmblemIcon];
    startWhiteSheen(_titleSheen);
    startWhiteSheen(_compactSheen);
    [self startHeroMotion];
    if (!_entered && !UIAccessibilityIsReduceMotionEnabled()) {
        _entered = YES;
        _card.alpha = 0;
        _card.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.94, 0.94),
                                                  CGAffineTransformMakeTranslation(0, 12));
        [UIView animateWithDuration:0.52 delay:0.02 usingSpringWithDamping:0.80 initialSpringVelocity:0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self->_card.alpha = 1;
            self->_card.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [_titleSheen removeAnimationForKey:@"qiwiSheen"];
    [_compactSheen removeAnimationForKey:@"qiwiSheen"];
    [_orbA removeAnimationForKey:@"driftA"];
    [_orbB removeAnimationForKey:@"driftB"];
    [_emblemShadow.layer removeAnimationForKey:@"floatEmblem"];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = self.tableView.bounds.size.width;
    if (width > 0) {
        CGFloat headerHeight = 198;
        BOOL sizeChanged = _masthead.bounds.size.width != width || _masthead.bounds.size.height != headerHeight;
        _masthead.frame = CGRectMake(0, 0, width, headerHeight);
        if (sizeChanged || self.tableView.tableHeaderView != _masthead) self.tableView.tableHeaderView = _masthead;
        _masthead.backgroundColor = SGPageBackground();

        CGRect cardFrame = CGRectMake(16, 10, MAX(0, width - 32), headerHeight - 20);
        if (CGAffineTransformIsIdentity(_card.transform)) _card.frame = cardFrame;
        CGFloat cw = cardFrame.size.width, ch = cardFrame.size.height;
        _cardRim.frame = CGRectMake(0, 0, cw, ch);
        _orbA.frame = CGRectMake(cw * 0.08 - 110, -85, 260, 240);
        _orbB.frame = CGRectMake(cw * 0.62 - 90, ch - 140, 240, 220);

        CGFloat emblemSide = 62;
        _emblemShadow.frame = CGRectMake(round((cw - emblemSide) * 0.5), 22, emblemSide, emblemSide);
        _emblem.frame = _emblemShadow.bounds;
        _emblemIcon.frame = _emblem.contentView.bounds;

        CGSize titleSize = _mastheadTitle.bounds.size;
        _titleWrap.frame = CGRectMake(round((cw - titleSize.width) * 0.5), CGRectGetMaxY(_emblemShadow.frame) + 12,
                                      titleSize.width, titleSize.height);
        _mastheadTitle.frame = _titleWrap.bounds;
        _titleSheen.frame = _titleWrap.bounds;

        CGSize pillSize = [_versionLabel sizeThatFits:CGSizeMake(120, 21)];
        CGFloat pillW = ceil(pillSize.width) + 18, pillH = 21;
        _versionPill.frame = CGRectMake(round((cw - pillW) * 0.5), CGRectGetMaxY(_titleWrap.frame) + 6, pillW, pillH);
        _versionLabel.frame = _versionPill.bounds;
    }
    [self updateCompactTitleForScrollView:self.tableView];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    [self updateCompactTitleForScrollView:scrollView];
    if (!UIAccessibilityIsReduceMotionEnabled() && _entered) {
        CGFloat scrolled = scrollView.contentOffset.y + scrollView.adjustedContentInset.top;
        CGFloat p = MAX(0, MIN(1, scrolled / 130.0));
        CGFloat scale = 1.0 - 0.05 * p;
        _card.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(scale, scale),
                                                  CGAffineTransformMakeTranslation(0, scrolled * 0.14));
        _card.alpha = 1.0 - 0.55 * p;
    }
}

- (void)updateCompactTitleForScrollView:(UIScrollView *)scrollView {
    CGFloat scrolled = scrollView.contentOffset.y + scrollView.adjustedContentInset.top;
    BOOL show = scrolled >= CGRectGetHeight(_masthead.bounds) - 42;
    if (show == _compactTitleVisible) return;
    _compactTitleVisible = show;
    if (show) {
        _compactWrap.accessibilityElementsHidden = NO;
        [UIView animateWithDuration:0.20 animations:^{ self->_compactWrap.alpha = 1; }];
    } else {
        _compactWrap.accessibilityElementsHidden = YES;
        [UIView animateWithDuration:0.18 animations:^{ self->_compactWrap.alpha = 0; }];
    }
}

@end

static UIViewController *miscSettingsPage(void) {
    SGModRow *hideSigning = SGHideRow(@"Hide the lock screen alert", @"Hide the notice that this build cannot be opened from the lock screen", SGKeyHideSigningWarning);
    SGModSection *banners = SGSection(nil, @[
        SGWithSymbol(hideSigning, @"lock.slash"),
    ]);
    return [[SGModPage alloc] initWithTitle:@"Misc" intro:SGRestartNote sections:@[banners] footer:nil];
}

static UIViewController *modSettingsPage(void) {
    // Opening the page is the only thing that asks; the cache keeps it to once every six hours.
    SGCheckForUpdate();
    NSMutableArray<SGModSection *> *sections = [NSMutableArray array];
    SGModRow *signing = SGSigningWarningRow();
    if (signing) signing.visible = ^BOOL { return !SGFlag(SGKeyHideSigningWarning, NO); };
    NSMutableArray<SGModRow *> *topRows = [NSMutableArray array];
    SGModRow *update = SGActionRow(@"Qiwi update available", @"Tap to view the latest release", ^{
        NSString *url = SGUpdateNewestRelease().url;
        if (url.length) SGOpenURL(url);
    });
    update.symbol = @"arrow.down.circle.fill";
    update.color = SGGreen();
    update.visible = ^BOOL { return SGUpdateVersion() != nil; };
    update.refreshOn = SGUpdateCheckedNotification;
    SGModRow *language = SGChoiceRow(@"Language / Язык", nil, SGModLanguageKey,
                                     @[@"System", @"English", @"Русский"], 0);
    language.symbol = @"globe";
    [topRows addObject:language];
    [topRows addObject:update];
    if (signing) [topRows addObject:signing];
    [sections addObject:SGSection(nil, topRows)];
    SGModRow *mod = pageRow(@"Mod", @"info.circle", ^UIViewController *{ return SGAboutPage(); });
    mod.value = ^NSString *{ return @(SG_VERSION); };
    // The audio effects work on the sound, so both looks have them, with what they are doing beside the chevron.
    SGModRow *audioEffects = pageRow(@"Audio effects", @"slider.vertical.3", ^UIViewController *{ return SGDSPSettingsPage(); });
    audioEffects.value = ^NSString *{ return SGDSPSummary(); };
    SGModRow *downloads = pageRow(@"Downloads", @"arrow.down.circle", ^UIViewController *{ return SGDownloadsSettingsPage(); });
    downloads.value = ^NSString *{ return SGDownloadsRowSummary(); };
    downloads.refreshOn = SGDownloadsDidChangeNotification;
    SGModRow *autoMix = pageRow(@"AutoMix", @"waveform.path", ^UIViewController *{ return SGAutoMixSettingsPage(); });
    autoMix.value = ^NSString *{ return SGFlag(SGKeyAutoMix, NO) ? SGAutoMixStatus() : @"Off"; };
    autoMix.refreshOn = SGAutoMixStatusDidChangeNotification;
    NSMutableArray<SGModRow *> *parts = [NSMutableArray arrayWithArray:@[
        pageRow(@"Appearance", @"paintpalette", ^UIViewController *{ return SGAppearanceSettingsPage(); }),
        pageRow(@"Navbar", @"dock.rectangle", ^UIViewController *{ return SGNavbarPage(); }),
        pageRow(@"Player", @"play.circle", ^UIViewController *{ return SGPlayerSettingsPage(); }),
        pageRow(@"Lyrics", @"quote.bubble", ^UIViewController *{ return SGLyricsSettingsPage(); }),
        downloads,
        pageRow(@"Lossless · Soulseek", @"waveform", ^UIViewController *{
            return [[SGModPage alloc] initWithTitle:@"Lossless · Soulseek" intro:nil sections:@[
                SGSection(nil, @[
                    SGPageRow(@"Soulseek account", ^UIViewController *{ return [SLSoulseekAccountPage new]; }),
                    SGPageRow(@"Lossless downloads", ^UIViewController *{ return [SLDownloadsPage new]; }),
                    SGSwitchRow(@"Prefer downloaded Lossless", @"Use the matching local file in any playlist", SGPreferDownloaded),
                    SGOptionRow(@"Lossless files", @"Restart Spotify to enable playback and track downloads", SGKeyLossless)
                ])
            ] footer:@"Hold the download button on a playlist to download its tracks in Lossless."];
        }),
        pageRow(@"Lock Screen", @"lock.iphone", ^UIViewController *{ return SGLockScreenSettingsPage(); }),
        audioEffects,
        autoMix,
        pageRow(@"Vibrations", @"iphone.radiowaves.left.and.right", ^UIViewController *{ return SGVibrationsSettingsPage(); }),
    ]];
    if (@available(iOS 17.0, *)) {
        SGModRow *liveActivity = pageRow(@"Live Activity", @"platter.filled.top.iphone", ^UIViewController *{ return SGLiveActivitySettingsPage(); });
        liveActivity.value = ^NSString *{ return SGLiveActivitySummary(); };
        [parts addObject:liveActivity];
    }
    [parts addObjectsFromArray:@[
        pageRow(@"AirPods gestures", @"airpods.pro", ^UIViewController *{ return SGHeadGesturesSettingsPage(); }),
        pageRow(@"Listening stats", @"chart.bar", ^UIViewController *{ return SGListeningStatsPage(); }),
    ]];
    if (SGRedesignedUIStored()) {
        [parts addObject:pageRow(@"Albums", @"square.stack", ^UIViewController *{ return SGRAlbumSettingsPage(); })];
        [parts addObject:pageRow(@"Artists", @"person.2", ^UIViewController *{ return SGRArtistSettingsPage(); })];
    }
    else [parts addObject:pageRow(@"Home & Library", @"house", ^UIViewController *{ return SGHomeSettingsPage(); })];
    [parts addObject:pageRow(@"Misc", @"ellipsis.circle", ^UIViewController *{ return miscSettingsPage(); })];
    // Sing's microphone is the redesigned player's, so Karaoke is the redesign's; its row follows a download.
    if (SGRedesignedUIStored()) {
        SGModRow *karaoke = pageRow(@"Karaoke", @"music.mic", ^UIViewController *{ return SGRKaraokeSettingsPage(); });
        karaoke.value = ^NSString *{ return SGRKaraokeSummary(); };
        karaoke.refreshOn = SGSingModelDidChangeNotification;
        [sections addObject:SGSection(nil, @[karaoke])];
    }
    [sections addObjectsFromArray:@[
        SGSection(nil, parts),
        SGSection(nil, @[
            pageRow(@"Premium, ads & privacy", @"crown", ^UIViewController *{ return SGAdsSettingsPage(); }),
            pageRow(@"Labs", @"testtube.2", ^UIViewController *{ return SGLabsPage(); }),
        ]),
        SGSection(nil, @[
            pageRow(@"All flags", @"flag", ^UIViewController *{ return SGAllFlagsPage(); }),
            mod,
        ]),
    ]];
    return [[SGTaurusSettingsPage alloc] initWithSections:sections];
}

#pragma mark - row in the settings list

@interface SGModSettingsRow : UIControl
@end

static UIColor *planBadgeColor(void);

@implementation SGModSettingsRow {
    UIView *_settingsPill;
    UIImageView *_icon;
    UILabel *_title;
    UIImageView *_chevron;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _icon = SGSymbolView(@"slider.horizontal.3", 20, UIImageSymbolWeightRegular, 24);
    _title = [UILabel new];
    _title.text = @"Qiwi settings";
    _title.textColor = UIColor.whiteColor;
    _chevron = SGSymbolView(@"chevron.right", 11, UIImageSymbolWeightSemibold, 12);
    for (UIView *v in @[_icon, _title, _chevron]) [self addSubview:v];
    [self addTarget:self action:@selector(open) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width, height = self.bounds.size.height;
    if (!_settingsPill) {
        _settingsPill = [UIView new];
        _settingsPill.userInteractionEnabled = NO;
        _settingsPill.layer.cornerCurve = kCACornerCurveContinuous;
        _settingsPill.layer.borderWidth = 0.5;
        _settingsPill.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
        _settingsPill.backgroundColor = [UIColor colorWithWhite:1 alpha:0.07];
        [self insertSubview:_settingsPill atIndex:0];
        _title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        _title.adjustsFontSizeToFitWidth = YES;
        _title.minimumScaleFactor = 0.85;
        _chevron.tintColor = [UIColor colorWithWhite:1 alpha:0.55];
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
        self.accessibilityLabel = _title.text;
    }
    _settingsPill.frame = CGRectInset(self.bounds, 12, 6);
    _settingsPill.layer.cornerRadius = _settingsPill.bounds.size.height / 2;
    _icon.tintColor = SGFlag(SGMusicThemeKey, NO)
        ? [UIColor colorWithRed:0.039 green:0.518 blue:1.0 alpha:1.0]
        : planBadgeColor();
    _icon.frame = CGRectMake(26, (height - 24) / 2, 24, 24);
    _title.frame = CGRectMake(61, 0, MAX(0, width - 113), height);
    _chevron.frame = CGRectMake(width - 39, (height - 12) / 2, 12, 12);
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0 : (highlighted ? 0.08 : 0.19)
                          delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_settingsPill.backgroundColor = [UIColor colorWithWhite:1 alpha:(highlighted ? 0.17 : 0.07)];
    } completion:nil];
}

static UINavigationController *navigationIn(UIViewController *page) {
    if ([page isKindOfClass:UINavigationController.class]) return (UINavigationController *)page;
    for (UIViewController *child in page.childViewControllers) {
        UINavigationController *found = navigationIn(child);
        if (found) return found;
    }
    return nil;
}

- (void)open {
    UIViewController *owner = nil;
    for (UIResponder *r = self; r && !owner; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) owner = (UIViewController *)r;
    }
    SGShowPage(owner, modSettingsPage());
}

@end

// The tab bar's controller holds no stack itself; the selected tab's sits among its parent's children.
void SGOpenModSettings(UIView *source) {
    UIViewController *owner = nil;
    for (UIResponder *r = source; r && !owner; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) owner = (UIViewController *)r;
    }
    UINavigationController *nav = nil;
    for (UIViewController *page = owner; page && !nav; page = page.parentViewController) nav = navigationIn(page);
    SGShowPage(nav.topViewController ?: SGTopController(), modSettingsPage());
}

static void placeRow(UICollectionView *list, SGModSettingsRow *row) {
    SGAdoptFonts(list, row);
    CGFloat bottom = list.contentSize.height;
    row.hidden = bottom <= 0;
    row.frame = CGRectMake(0, bottom, list.bounds.size.width, kRowHeight);

    UIEdgeInsets inset = list.contentInset;
    NSValue *applied = objc_getAssociatedObject(list, &kInsetKey);
    // A navigation bar adjustment to the top inset must not grow the footer.
    if (applied && fabs(inset.bottom - applied.UIEdgeInsetsValue.bottom) < 0.5) return;
    inset.bottom += kRowHeight;
    objc_setAssociatedObject(list, &kInsetKey, [NSValue valueWithUIEdgeInsets:inset], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    list.contentInset = inset;
}

static UIViewController *settingsListIn(UIViewController *page, Class kind) {
    if ([page isKindOfClass:kind]) return page;
    for (UIViewController *child in page.childViewControllers) {
        UIViewController *found = settingsListIn(child, kind);
        if (found) return found;
    }
    return nil;
}

static BOOL isSettingsRoot(UIViewController *list) {
    for (UIViewController *page in list.navigationController.viewControllers) {
        UIViewController *found = settingsListIn(page, list.class);
        if (found) return found == list;
    }
    return YES;
}

static UICollectionView *settingsCollectionIn(UIView *view, NSUInteger depth) {
    if ([view isKindOfClass:UICollectionView.class]) return (UICollectionView *)view;
    if (!depth || view.hidden) return nil;
    UICollectionView *best = nil;
    for (UIView *child in view.subviews) {
        UICollectionView *list = settingsCollectionIn(child, depth - 1);
        if (list && (!best || list.bounds.size.height > best.bounds.size.height)) best = list;
    }
    return best;
}

%hook _TtC21Settings_PlatformImpl26SettingsListViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIViewController *page = (UIViewController *)self;
    UICollectionView *list = settingsCollectionIn(page.view, 4);
    if (!list) return;
    SGModSettingsRow *row = objc_getAssociatedObject(list, &kRowKey);
    if (!isSettingsRoot(page)) {
        if (!row) return;
        [row removeFromSuperview];
        objc_setAssociatedObject(list, &kRowKey, nil, OBJC_ASSOCIATION_ASSIGN);
        NSValue *applied = objc_getAssociatedObject(list, &kInsetKey);
        UIEdgeInsets inset = list.contentInset;
        if (applied && fabs(inset.bottom - applied.UIEdgeInsetsValue.bottom) < 0.5) {
            inset.bottom -= kRowHeight;
            list.contentInset = inset;
        }
        objc_setAssociatedObject(list, &kInsetKey, nil, OBJC_ASSOCIATION_ASSIGN);
        return;
    }
    if (!row) {
        row = [[SGModSettingsRow alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(list, &kRowKey, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [list addSubview:row];
    }
    placeRow(list, row);
}
%end

static UIColor *planBadgeColor(void) {
    if (SGFlag(SGMusicThemeKey, NO)) return UIColor.whiteColor;
    if (!SGRedesignedUI()) return UIColor.whiteColor;
    NSInteger rgb = SGInt(@"spotifyglass.redesign.accent", -1);
    if (rgb < 0 || rgb > 0xFFFFFF) return UIColor.whiteColor;
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:1];
}

static __weak UIView *sg_drawerRoot;
static char kPlanBadgeLabelKey;
static char kPlanPlateKey;
static __weak UILabel *sg_planLabel;
static char kPendingPlanBadgeKey;
static BOOL sg_stylingBadge;

static NSString *sidebarBadgeText(void) {
    NSString *text = [NSUserDefaults.standardUserDefaults stringForKey:SGKeySidebarBadgeText];
    return text.length ? text : @"Qiwi";
}

static BOOL isSidebarBadgeText(NSString *text) {
    if (!text.length || text.length > 32) return NO;
    return [text isEqualToString:@"Spotify Free"] || [text isEqualToString:@"Taurine"]
        || [text isEqualToString:@"Taurus"] || [text isEqualToString:@"Qiwi"]
        || [text isEqualToString:sidebarBadgeText()];
}

static BOOL isDrawerBadgeLabel(UILabel *label) {
    for (UIView *view = label; view; view = view.superview) {
        if (view == sg_drawerRoot) return YES;
        NSString *name = NSStringFromClass(view.class);
        if ([name containsString:@"SideDrawer"]) return YES;
    }
    return NO;
}

static BOOL isPlanBadgeLabel(UILabel *label) {
    return objc_getAssociatedObject(label, &kPlanBadgeLabelKey) != nil
        || isSidebarBadgeText(label.text ?: label.attributedText.string);
}

static UIColor *planBadgeTextColorFor(UIColor *color) {
    CGFloat red = 0, green = 0, blue = 0, alpha = 0;
    [color getRed:&red green:&green blue:&blue alpha:&alpha];
    return (0.2126 * red + 0.7152 * green + 0.0722 * blue) > 0.55 ? UIColor.blackColor : UIColor.whiteColor;
}

static NSAttributedString *rewrittenBadgeAttributedString(NSAttributedString *source, NSString *text, UIColor *textColor) {
    if (!source.length) return nil;
    NSMutableAttributedString *patched = [source mutableCopy];
    [patched replaceCharactersInRange:NSMakeRange(0, patched.length) withString:text];
    [patched removeAttribute:NSBackgroundColorAttributeName range:NSMakeRange(0, patched.length)];
    if (textColor) {
        [patched addAttribute:NSForegroundColorAttributeName value:textColor range:NSMakeRange(0, patched.length)];
    }
    return patched;
}

// Spotify may repaint the padded wrapper after it sets the label text.
// Give the entire badge a single backing layer, below its live text.
static void detachPlanPlate(UILabel *label) {
    CALayer *plate = objc_getAssociatedObject(label, &kPlanPlateKey);
    [plate removeFromSuperlayer];
    if (sg_planLabel == label) sg_planLabel = nil;
}

static void layoutPlanPlate(UILabel *label, UIColor *color) {
    if (!label.superview || CGRectIsEmpty(label.bounds)) return;
    UIView *host = label.superview;
    UIView *branch = label;
    // Find the narrow container, never the full-width plan row.
    for (UIView *v = label.superview; v && v != sg_drawerRoot; v = v.superview) {
        if (CGRectIsEmpty(v.bounds)) continue;
        if (v.bounds.size.width > label.bounds.size.width + 54 ||
            v.bounds.size.height > label.bounds.size.height + 24) break;
        host = v;
    }
    while (branch && branch.superview != host) branch = branch.superview;
    if (!branch || branch.layer.superlayer != host.layer || CGRectIsEmpty(host.bounds)) return;
    CGRect box = host.bounds;
    if (box.size.width > label.bounds.size.width + 54 ||
        box.size.height > label.bounds.size.height + 24) {
        box = CGRectInset([label convertRect:label.bounds toView:host], -10, -4);
    }
    CALayer *plate = objc_getAssociatedObject(label, &kPlanPlateKey);
    if (!plate) {
        plate = [CALayer layer];
        plate.cornerCurve = kCACornerCurveContinuous;
        objc_setAssociatedObject(label, &kPlanPlateKey, plate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (plate.superlayer != host.layer) {
        [plate removeFromSuperlayer];
        [host.layer insertSublayer:plate below:branch.layer];
    }
    plate.frame = box;
    plate.cornerRadius = MIN(8, box.size.height / 2);
    plate.backgroundColor = color.CGColor;
    if (CGRectEqualToRect(box, host.bounds)) {
        // A nested native wrapper can otherwise paint gray over the plate.
        for (UIView *v = label.superview; v; v = v.superview) {
            [v.layer removeAnimationForKey:@"backgroundColor"];
            if (v.backgroundColor && ![v.backgroundColor isEqual:UIColor.clearColor])
                v.backgroundColor = UIColor.clearColor;
            if (v == host) break;
        }
    }
    [CATransaction commit];
}

static void stylePlanBadgeLabel(UILabel *label) {
    if (!label || sg_stylingBadge) return;
    sg_stylingBadge = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        UIColor *color = planBadgeColor();
        UIColor *textColor = planBadgeTextColorFor(color);
        NSString *text = sidebarBadgeText();
        BOOL needsTextUpdate = objc_getAssociatedObject(label, &kPlanBadgeLabelKey) == nil
            || ![objc_getAssociatedObject(label, &kPlanBadgeLabelKey) isEqual:color];
        if (label.attributedText.length) {
            if (needsTextUpdate || ![label.attributedText.string isEqualToString:text]) {
                label.attributedText = rewrittenBadgeAttributedString(label.attributedText, text, textColor);
            }
        } else {
            if (![label.text isEqualToString:text]) label.text = text;
            if (![label.textColor isEqual:textColor]) label.textColor = textColor;
        }
        sg_planLabel = label;
        if (![label.backgroundColor isEqual:UIColor.clearColor]) label.backgroundColor = UIColor.clearColor;
        objc_setAssociatedObject(label, &kPendingPlanBadgeKey, nil, OBJC_ASSOCIATION_ASSIGN);
        objc_setAssociatedObject(label, &kPlanBadgeLabelKey, color, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        layoutPlanPlate(label, color);
    }];
    [CATransaction commit];
    sg_stylingBadge = NO;
}

static void updatePlanBadge(UIView *root) {
    SGForEachView(root, ^(UIView *view) {
        if (![view isKindOfClass:UILabel.class]) return;
        UILabel *label = (UILabel *)view;
        if (!isPlanBadgeLabel(label)) return;
        stylePlanBadgeLabel(label);
    });
}

%hook UILabel
- (void)setBackgroundColor:(UIColor *)color {
    UIColor *fixed = objc_getAssociatedObject(self, &kPlanBadgeLabelKey);
    if (fixed && !sg_stylingBadge && isDrawerBadgeLabel(self)) {
        %orig(UIColor.clearColor);
        return;
    }
    %orig;
}
- (void)setText:(NSString *)text {
    if (!sg_stylingBadge && text.length && objc_getAssociatedObject(self, &kPlanBadgeLabelKey) &&
        !isSidebarBadgeText(text)) {
        detachPlanPlate(self);
        objc_setAssociatedObject(self, &kPlanBadgeLabelKey, nil, OBJC_ASSOCIATION_ASSIGN);
    }
    if (!sg_stylingBadge && isSidebarBadgeText(text)) {
        if (objc_getAssociatedObject(self, &kPlanBadgeLabelKey) != nil || isDrawerBadgeLabel(self)) {
            %orig(sidebarBadgeText());
            stylePlanBadgeLabel(self);
            return;
        }
        if ([text isEqualToString:@"Spotify Free"]) {
            objc_setAssociatedObject(self, &kPendingPlanBadgeKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    %orig;
}
- (void)setAttributedText:(NSAttributedString *)attributedText {
    NSString *text = attributedText.string;
    if (!sg_stylingBadge && text.length && objc_getAssociatedObject(self, &kPlanBadgeLabelKey) &&
        !isSidebarBadgeText(text)) {
        detachPlanPlate(self);
        objc_setAssociatedObject(self, &kPlanBadgeLabelKey, nil, OBJC_ASSOCIATION_ASSIGN);
    }
    if (!sg_stylingBadge && isSidebarBadgeText(text)) {
        if (objc_getAssociatedObject(self, &kPlanBadgeLabelKey) != nil || isDrawerBadgeLabel(self)) {
            UIColor *textColor = planBadgeTextColorFor(planBadgeColor());
            %orig(rewrittenBadgeAttributedString(attributedText, sidebarBadgeText(), textColor) ?: attributedText);
            stylePlanBadgeLabel(self);
            return;
        }
        if ([text isEqualToString:@"Spotify Free"]) {
            objc_setAssociatedObject(self, &kPendingPlanBadgeKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    %orig;
}
- (void)didMoveToSuperview {
    %orig;
    if (sg_stylingBadge) return;
    if (!objc_getAssociatedObject(self, &kPendingPlanBadgeKey) && !objc_getAssociatedObject(self, &kPlanBadgeLabelKey)) return;
    if (isDrawerBadgeLabel(self)) stylePlanBadgeLabel(self);
    else detachPlanPlate(self);
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (sg_stylingBadge || !newWindow) return;
    if (!objc_getAssociatedObject(self, &kPendingPlanBadgeKey) && !objc_getAssociatedObject(self, &kPlanBadgeLabelKey)) return;
    if (isDrawerBadgeLabel(self)) stylePlanBadgeLabel(self);
}
%end

static __weak UIView *sg_disappearingDrawer;

static void attachDrawerList(UICollectionView *list) {
    UIView *root = sg_drawerRoot;
    if (!root || ![list isDescendantOfView:root]) return;
    if (root == sg_disappearingDrawer) return;
    SGDrawerAttach(root, list);
    UILabel *label = sg_planLabel;
    if (label && [label isDescendantOfView:list])
        layoutPlanPlate(label, objc_getAssociatedObject(label, &kPlanBadgeLabelKey) ?: planBadgeColor());
    else if (!label) updatePlanBadge(list);
}

// Spotify owns the drawer's rows and top inset. Qiwi Settings lives in Settings only.
%hook _TtC23SideDrawer_ListPageImpl18ListViewController
- (void)viewDidLoad {
    %orig;
    sg_drawerRoot = ((UIViewController *)self).view;
    updatePlanBadge(sg_drawerRoot);
}
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    sg_drawerRoot = ((UIViewController *)self).view;
    updatePlanBadge(sg_drawerRoot);
    sg_disappearingDrawer = nil;
    SGDrawerAttach(sg_drawerRoot, nil);
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    UIView *root = ((UIViewController *)self).view;
    if (sg_disappearingDrawer == root) sg_disappearingDrawer = nil;
    SGDrawerDidShow(root);
}
- (void)viewWillDisappear:(BOOL)animated {
    sg_disappearingDrawer = ((UIViewController *)self).view;
    SGDrawerWillHide((UIViewController *)self);
    %orig;
}
- (void)viewDidDisappear:(BOOL)animated {
    SGDrawerDidHide(((UIViewController *)self).viewIfLoaded);
    %orig;
}
- (void)viewDidLayoutSubviews {
    %orig;
    sg_drawerRoot = ((UIViewController *)self).view;
    updatePlanBadge(sg_drawerRoot);
    if (sg_drawerRoot == sg_disappearingDrawer) return;
    // Finish enumerating before installing or reordering the background.
    __block UICollectionView *list = nil;
    SGForEachView(sg_drawerRoot, ^(UIView *view) {
        if (!list && [view isKindOfClass:UICollectionView.class] &&
            [NSStringFromClass(view.class) containsString:@"SideDrawerListCollectionView"]) list = (UICollectionView *)view;
    });
    SGDrawerAttach(sg_drawerRoot, list);
}
%end

// The lists lay out after their controllers and again whenever their content changes.
%hook UICollectionView
- (void)didMoveToWindow {
    %orig;
    if (![NSStringFromClass(self.class) containsString:@"SideDrawerListCollectionView"]) return;
    if (self.window) attachDrawerList(self);
    else if (self == sg_drawerRoot || !sg_drawerRoot.window) SGDrawerDidHide(sg_drawerRoot);
}
- (void)layoutSubviews {
    %orig;
    SGModSettingsRow *row = objc_getAssociatedObject(self, &kRowKey);
    BOOL drawerList = [NSStringFromClass(self.class) containsString:@"SideDrawerListCollectionView"];
    if (drawerList) attachDrawerList(self);
    if (row && row.superview != self) [self addSubview:row];
    if (row) placeRow(self, row);
}
%end

%ctor {
    %init;
    [NSNotificationCenter.defaultCenter addObserverForName:SGSidebarBadgeTextDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) {
        if (sg_drawerRoot) updatePlanBadge(sg_drawerRoot);
    }];
    SGRequireClasses(@[@"_TtC21Settings_PlatformImpl26SettingsListViewController", @"_TtC23SideDrawer_ListPageImpl18ListViewController"]);
    SGRegisterPages();
    SGCheckSigningOnce();
}
