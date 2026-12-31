#import "SGPlaylistBatch.h"
#import "SLSoulseek.h"
#import "SGLosslessStore.h"
#import "SLDownloadsPage.h"
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModLanguage.h"
#import <objc/runtime.h>

// Read Spotify's own playlist cells in display order. A recycled cell only
// represents its current index path. Never play or change the current track.
@interface SGPlaylistBatch : NSObject
@property(nonatomic,weak) UIView *page;
@property(nonatomic,weak) UICollectionView *list;
@property(nonatomic,weak) UIViewController *presenter;
@property(nonatomic,strong) UIAlertController *status;
@property(nonatomic,strong) NSMutableArray<NSDictionary *> *tracks;
@property(nonatomic,strong) NSMutableSet *seen;
@property(nonatomic,strong) NSOperation *operation;
@property(nonatomic) CGPoint original;
@property(nonatomic) NSInteger index, saved, skipped, failed, passes, bottom;
@property(nonatomic) BOOL scanning, inBackground;
@property(nonatomic) UIBackgroundTaskIdentifier bgTask;
@end

static SGPlaylistBatch *active;
static char binding;
static NSString *labelIn(UIView *root) {
    __block NSString *text = [root isKindOfClass:UILabel.class] ? ((UILabel *)root).text : nil;
    if (root && !text.length) SGForEachView(root, ^(UIView *v) {
        if (!text.length && [v isKindOfClass:UILabel.class]) text = ((UILabel *)v).text;
    });
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

@implementation SGPlaylistBatch
- (void)restore {
    if (self.scanning && self.list && [self.list isDescendantOfView:self.page])
        [self.list setContentOffset:self.original animated:NO];
    self.scanning = NO;
}
- (void)endBgTask {
    if (self.bgTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:self.bgTask];
        self.bgTask = UIBackgroundTaskInvalid;
    }
}
- (void)cancel {
    [self restore];
    [self endBgTask];
    [self.operation cancel];
    self.operation = nil;
    self.status = nil;
    self.inBackground = NO;
    if (active == self) active = nil;
}
- (void)finish:(NSString *)message {
    if (active != self) return;
    [self restore];
    [self endBgTask];
    UIViewController *owner = self.presenter ?: SGTopController();
    void (^showSummary)(void) = ^{
        if (!owner || !owner.view.window || owner.presentedViewController) return;
        UIAlertController *end = [UIAlertController alertControllerWithTitle:@"Lossless" message:message preferredStyle:UIAlertControllerStyleAlert];
        [end addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [end addAction:[UIAlertAction actionWithTitle:SGModText(@"Downloads") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a){ SLOpenDownloads(); }]];
        [owner presentViewController:end animated:YES completion:nil];
    };
    if (self.status && self.status.presentingViewController) {
        [self.status dismissViewControllerAnimated:YES completion:showSummary];
    } else {
        showSummary();
    }
    [self cancel];
}
- (void)next {
    if (active != self) return;
    if (!self.inBackground && self.status && !self.status.view.window && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        [self cancel];
        return;
    }
    while (self.index < (NSInteger)self.tracks.count) {
        NSDictionary *track = self.tracks[self.index++];
        NSString *title = track[@"title"];
        NSString *artist = track[@"artist"] ?: @"";
        BOOL alreadySaved = NO;
        if (SGLosslessStoreHas(@"", title)) {
            NSString *dir = SGLosslessStoreDirectory();
            for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
                if ([name hasPrefix:@"."]) continue;
                NSDictionary *info = SGLosslessStoreInfo(name);
                NSString *savedTitle = info[@"title"] ?: name.stringByDeletingPathExtension;
                NSString *savedArtist = info[@"artist"] ?: @"";
                if ([savedTitle localizedCaseInsensitiveCompare:title] == NSOrderedSame &&
                    (!savedArtist.length || !artist.length ||
                     [savedArtist localizedCaseInsensitiveContainsString:artist] ||
                     [artist localizedCaseInsensitiveContainsString:savedArtist])) {
                    alreadySaved = YES;
                    break;
                }
            }
        }
        if (alreadySaved) { self.skipped++; continue; }
        self.status.message = [NSString stringWithFormat:@"%ld / %lu\n%@", (long)self.index,(unsigned long)self.tracks.count,title];
        __weak SGPlaylistBatch *weak = self;
        self.operation = SLDownloadLossless(title, track[@"artist"], 0, nil, ^(NSURL *url, NSString *error) {
            SGPlaylistBatch *batch = weak;
            if (!batch || batch != active) return;
            batch.operation = nil;
            if (url) {
                SGLosslessStoreSetInfo(url.lastPathComponent,track);
                batch.saved++;
            } else if ([error localizedCaseInsensitiveContainsString:@"account"] || [error localizedCaseInsensitiveContainsString:@"password"]) {
                [batch finish:error]; return;
            } else batch.failed++;
            dispatch_async(dispatch_get_main_queue(), ^{ [batch next]; });
        });
        return;
    }
    [self finish:[NSString stringWithFormat:SGModText(@"Saved %ld · skipped %ld · failed %ld"),(long)self.saved,(long)self.skipped,(long)self.failed]];
}
- (void)collect {
    if (active != self) return;
    UICollectionView *cv = self.list;
    if (!cv.window || (!self.inBackground && self.status && !self.status.view.window) || !self.page.window || ![cv isDescendantOfView:self.page]) {
        [self cancel]; return;
    }
    [cv layoutIfNeeded];
    for (NSIndexPath *index in [cv.indexPathsForVisibleItems sortedArrayUsingSelector:@selector(compare:)]) {
        UIView *cell = [cv cellForItemAtIndexPath:index];
        __block UIView *main = nil, *by = nil, *row = nil;
        if (!cell) continue;
        SGForEachView(cell, ^(UIView *v) {
            NSString *key = v.accessibilityIdentifier;
            if ([key isEqual:@"Track.Row.Content.Subtitle"]) by = v;
            if ([key isEqual:@"Track.Row.Content.Title"]) main = v;
            if ([key isEqual:@"Encore.ListRow"]) row = v;
        });
        if (!by || !row) continue;
        NSString *title = labelIn(main);
        if (!title.length) {
            __block NSString *first = nil;
            SGForEachView(row, ^(UIView *v) {
                if (first.length || ![v isKindOfClass:UILabel.class] || [v isDescendantOfView:by]) return;
                NSString *candidate = labelIn(v);
                if (candidate.length && ![candidate isEqual:@"E"] && ![candidate isEqual:@"…"]) first = candidate;
            });
            title = first;
        }
        NSString *artist = labelIn(by);
        NSString *key = [NSString stringWithFormat:@"%@\n%@",title.lowercaseString,artist.lowercaseString];
        if (!title.length || !artist.length || [self.seen containsObject:key]) continue;
        [self.seen addObject:key];
        [self.tracks addObject:@{@"title":title,@"artist":artist}];
    }
    self.status.message = [NSString stringWithFormat:@"%@ · %lu",SGModText(@"Reading playlist"),(unsigned long)self.tracks.count];
    CGFloat end = cv.contentSize.height + cv.adjustedContentInset.bottom - cv.bounds.size.height;
    CGFloat y = cv.contentOffset.y;
    if (y >= end - 1) self.bottom++; else self.bottom = 0;
    if (self.bottom >= 3 || ++self.passes > 2000) {
        [self restore];
        if (!self.tracks.count || self.passes > 2000) {
            [self finish:SGModText(@"Could not read the playlist")]; return;
        }
        [self next]; return;
    }
    if (!self.bottom) [cv setContentOffset:CGPointMake(cv.contentOffset.x, MIN(end,y+MAX(48,cv.bounds.size.height*.58))) animated:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,self.bottom ? 350*NSEC_PER_MSEC : 65*NSEC_PER_MSEC),dispatch_get_main_queue(),^{ [self collect]; });
}
- (void)hold:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan || active || !self.page.window) return;
    __block UICollectionView *best = nil;
    SGForEachView(self.page, ^(UIView *v) {
        if (![v isKindOfClass:UICollectionView.class] || v.hidden || !v.window) return;
        UICollectionView *cv = (UICollectionView *)v;
        if (cv.bounds.size.height > best.bounds.size.height && cv.bounds.size.width >= self.page.bounds.size.width*.75) best = cv;
    });
    UIViewController *owner = SGTopController();
    if (!owner || !best) return;
    self.presenter = owner;
    self.list = best;
    UIAlertController *ask = [UIAlertController alertControllerWithTitle:SGModText(@"Download all in Lossless")
        message:SGModText(@"Read this playlist and download authorized tracks from Soulseek? Track names and artists will be sent to peers.")
        preferredStyle:UIAlertControllerStyleAlert];
    [ask addAction:[UIAlertAction actionWithTitle:SGModText(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [ask addAction:[UIAlertAction actionWithTitle:SGModText(@"Download") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        if (active || !self.list.window) return;
        active = self;
        self.index = self.passes = self.bottom = self.saved = self.failed = self.skipped = 0;
        self.tracks = [NSMutableArray array];
        self.seen = [NSMutableSet set];
        self.original = self.list.contentOffset;
        self.scanning = YES;
        self.inBackground = NO;
        self.bgTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"qiwi.lossless.batch" expirationHandler:^{
            [self endBgTask];
        }];
        self.status = [UIAlertController alertControllerWithTitle:@"Lossless" message:SGModText(@"Reading playlist") preferredStyle:UIAlertControllerStyleAlert];
        __weak SGPlaylistBatch *weak = self;
        [self.status addAction:[UIAlertAction actionWithTitle:SGModText(@"Background") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a1){
            weak.inBackground = YES;
            weak.status = nil;
        }]];
        [self.status addAction:[UIAlertAction actionWithTitle:SGModText(@"Cancel") style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction *a2){ [weak cancel]; }]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
            if (active != self || !owner.view.window || owner.presentedViewController) { [self cancel]; return; }
            [owner presentViewController:self.status animated:YES completion:^{
                [self.list setContentOffset:CGPointMake(self.original.x,-self.list.adjustedContentInset.top) animated:NO];
                [self collect];
            }];
        });
    }]];
    [owner presentViewController:ask animated:YES completion:nil];
}
@end

void SGBindPlaylistDownload(UIView *button,UIView *page) {
    if (!button) return;
    SGPlaylistBatch *batch = objc_getAssociatedObject(button,&binding);
    if (!page) {
        if (batch && batch != active) {
            for (UIGestureRecognizer *gr in [button.gestureRecognizers copy]) {
                if ([gr isKindOfClass:UILongPressGestureRecognizer.class]) [button removeGestureRecognizer:gr];
            }
            batch.page = nil;
            objc_setAssociatedObject(button,&binding,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    if (!batch) {
        batch = [SGPlaylistBatch new];
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:batch action:@selector(hold:)];
        hold.minimumPressDuration = .5;
        [button addGestureRecognizer:hold];
        objc_setAssociatedObject(button,&binding,batch,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (batch != active || !active) batch.page = page;
}
