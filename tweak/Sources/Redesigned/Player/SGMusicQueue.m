#import "Player.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/AutoMix/AutoMix.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModLanguage.h"

// The queue follows Spotify's own upcoming tracks. Never derive a skip
// from a stale row index after a shuffle, skip or remote track change.
@interface SGMusicQueue : UIView <UITableViewDataSource,UITableViewDelegate,SGPlayerStateObserver>
@end

@implementation SGMusicQueue {
    UIImageView *_art;
    UITableView *_table;
    UILabel *_empty;
    NSArray<SPTPlayerTrack *> *_tracks;
    NSMutableArray<UIButton *> *_buttons;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _art = [UIImageView new];
    _art.clipsToBounds = YES;
    _art.layer.cornerRadius = 9;
    _art.layer.cornerCurve = kCACornerCurveContinuous;
    _art.contentMode = UIViewContentModeScaleAspectFill;
    [self addSubview:_art];
    _buttons = [NSMutableArray array];
    NSArray *labels = @[@"Shuffle",@"Repeat",@"Open Spotify queue",@"AutoMix"];
    for (NSString *symbol in @[@"shuffle",@"repeat",@"list.bullet.rectangle",@"point.3.connected.trianglepath.dotted"]) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag = _buttons.count;
        btn.accessibilityLabel = SGModText(labels[_buttons.count]);
        UIImage *image = [UIImage systemImageNamed:symbol] ?: [UIImage systemImageNamed:@"waveform"];
        [btn setImage:image forState:UIControlStateNormal];
        [btn addTarget:self action:@selector(choose:) forControlEvents:UIControlEventTouchUpInside];
        [_buttons addObject:btn];
        [self addSubview:btn];
    }
    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.rowHeight = 55;
    _table.backgroundColor = UIColor.clearColor;
    _table.separatorColor = [UIColor colorWithWhite:1 alpha:.12];
    _table.delegate = self;
    _table.dataSource = self;
    _table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self addSubview:_table];
    _empty = [UILabel new];
    _empty.textColor = [UIColor colorWithWhite:1 alpha:.62];
    _empty.textAlignment = NSTextAlignmentCenter;
    _empty.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    _empty.numberOfLines = 2;
    _empty.text = SGModText(@"There’s no music in the queue.");
    _table.backgroundView = _empty;
    SGAddPlayerStateObserver(self);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshState) name:SGAutoMixStatusDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshState) name:SGRNowPlayingArtworkDidChangeNotification object:nil];
    return self;
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)refreshState {
    if (self.window) [self playerStateDidChange:SGPlayerState()];
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (point.y < 79) return nil;
    return [super hitTest:point withEvent:event];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width, inset = round(.08*width), step = (width-2*inset+12)/4;
    _art.frame = CGRectMake(inset,0,70,70);
    for (UIButton *btn in _buttons) {
        btn.frame = CGRectMake(inset+step*btn.tag,85,step-12,37);
        btn.layer.cornerRadius = 18.5;
    }
    _table.frame = CGRectMake(inset-14,135,width-2*inset+28,MAX(0,self.bounds.size.height-135));
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self playerStateDidChange:SGPlayerState()];
}
- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!self.window) return;
    _art.image = SGRNowPlayingArtwork(NULL,NULL);
    NSMutableArray *tracks = [NSMutableArray array];
    for (id track in state.future)
        if ([track respondsToSelector:@selector(trackTitle)] && [track respondsToSelector:@selector(artistName)]) [tracks addObject:track];
    _tracks = tracks;
    _empty.hidden = tracks.count > 0;
    [_table reloadData];
    id<SPTPlayer> player = SGKaraokePlayer();
    _buttons[0].enabled = [player respondsToSelector:@selector(setShufflingContext:)];
    _buttons[1].enabled = [player respondsToSelector:@selector(setRepeatingTrack:)] && [player respondsToSelector:@selector(setRepeatingContext:)];
    [_buttons[1] setImage:[UIImage systemImageNamed:state.options.repeatingTrack ? @"repeat.1" : @"repeat"] forState:UIControlStateNormal];
    for (UIButton *btn in _buttons) {
        BOOL on = btn.tag == 0 ? state.options.shufflingContext : btn.tag == 1 ?
            state.options.repeatingContext || state.options.repeatingTrack : btn.tag == 3 && SGAutoMixEnabled();
        btn.backgroundColor = [UIColor colorWithWhite:1 alpha:on ? .88 : .115];
        btn.tintColor = on ? UIColor.blackColor : UIColor.whiteColor;
        btn.accessibilityTraits = UIAccessibilityTraitButton | (on ? UIAccessibilityTraitSelected : 0);
    }
}
- (void)choose:(UIButton *)button {
    id<SPTPlayer> player = SGKaraokePlayer();
    SPTPlayerOptions *options = player.state.options;
    if (button.tag == 0) [player setShufflingContext:!options.shufflingContext];
    if (button.tag == 1) {
        if (options.repeatingTrack) { [player setRepeatingTrack:NO]; [player setRepeatingContext:NO]; }
        else if (options.repeatingContext) [player setRepeatingTrack:YES];
        else [player setRepeatingContext:YES];
    }
    if (button.tag == 2) { SGMusicOpenNativeQueue(); return; }
    if (button.tag == 3) {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:SGAutoMixSettingsPage()];
        [SGTopController() presentViewController:nav animated:YES completion:nil];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,250*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        [self playerStateDidChange:SGPlayerState()];
    });
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return _tracks.count; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"song"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"song"];
    SPTPlayerTrack *track = _tracks[path.row];
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.text = track.trackTitle;
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    cell.textLabel.textColor = UIColor.whiteColor;
    cell.detailTextLabel.text = track.artistName;
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:1 alpha:.62];
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row >= (NSInteger)_tracks.count) return;
    id<SPTPlayer> player = SGKaraokePlayer();
    SPTPlayerTrack *track = _tracks[path.row];
    if (![player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) return;
    for (SPTPlayerTrack *item in player.state.future) {
        if (item == track || ([item respondsToSelector:@selector(URI)] && [SGURIString(item.URI) isEqual:SGURIString(track.URI)])) {
            [player skipToNextTrackWithOptions:nil track:item];
            break;
        }
    }
}
@end

UIView *SGMusicMakeQueue(void) { return [[SGMusicQueue alloc] initWithFrame:CGRectZero]; }
