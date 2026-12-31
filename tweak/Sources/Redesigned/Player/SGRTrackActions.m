#import <objc/runtime.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Settings/SGModLanguage.h"
#import "Player.h"

static __weak UIView *sg_banSlot;
static __weak UIControl *sg_banControl;

static BOOL looksLikeSaveRole(NSString *role) {
    for (NSString *w in @[@"add", @"save", @"heart", @"like", @"library", @"добав", @"сохран", @"нрав", @"медиатек"]) {
        if ([role containsString:w]) return YES;
    }
    return NO;
}

static BOOL looksLikeBanRole(NSString *role) {
    for (NSString *w in @[@"ban", @"hide", @"dislike", @"negative", @"minus", @"скрыт", @"убрат", @"не показ"]) {
        if ([role containsString:w]) return YES;
    }
    return NO;
}

static UIControl *controlInSlot(UIView *slot) {
    if (!slot) return nil;
    __block UIControl *button = [slot isKindOfClass:UIControl.class] ? (UIControl *)slot : nil;
    if (!button) SGForEachView(slot, ^(UIView *v) {
        if (!button && [v isKindOfClass:UIControl.class] && !v.hidden) button = (UIControl *)v;
    });
    return button;
}

static BOOL slotIsInteractive(UIView *slot, UIControl *button) {
    if (button || slot.gestureRecognizers.count) return YES;
    __block BOOL tappable = NO;
    SGForEachView(slot, ^(UIView *v) {
        if (v.gestureRecognizers.count || (v.accessibilityTraits & UIAccessibilityTraitButton)) tappable = YES;
    });
    return tappable;
}

// Spotify owns the trailing add/save control (and optional ban/hide × button on unsaved tracks).
// Always pick the save control for ☆/★, and return any secondary × control so we can hide it
// from the title row and expose its action inside the ⋯ menu.
static UIView *saveSlot(UIView *title, UIControl **control, UIView **banSlotOut, UIControl **banControlOut) {
    if (banSlotOut) *banSlotOut = nil;
    if (banControlOut) *banControlOut = nil;
    UIStackView *row = (UIStackView *)title.superview;
    if (![row isKindOfClass:UIStackView.class]) return nil;
    NSMutableArray<UIView *> *trailing = [NSMutableArray array];
    for (UIView *v in row.arrangedSubviews) {
        if (v == title || v.hidden || v.alpha < 0.01 || CGRectGetWidth(v.bounds) < 20 ||
            CGRectGetWidth(v.bounds) > 74 || v.center.x <= title.center.x) continue;
        [trailing addObject:v];
    }
    if (!trailing.count || trailing.count > 2) return nil;
    [trailing sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return [@(a.center.x) compare:@(b.center.x)];
    }];

    UIView *candidate = nil;
    UIView *banSlot = nil;
    if (trailing.count == 1) {
        candidate = trailing[0];
    } else {
        // Two trailing controls (e.g. [×] and [+]): identify save vs ban by role, defaulting to rightmost = save.
        UIView *left = trailing[0], *right = trailing[1];
        UIControl *lc = controlInSlot(left), *rc = controlInSlot(right);
        NSString *lRole = [NSString stringWithFormat:@"%@ %@ %@ %@",
            lc.accessibilityIdentifier ?: @"", left.accessibilityIdentifier ?: @"",
            lc.accessibilityLabel ?: @"", left.accessibilityLabel ?: @""].lowercaseString;
        NSString *rRole = [NSString stringWithFormat:@"%@ %@ %@ %@",
            rc.accessibilityIdentifier ?: @"", right.accessibilityIdentifier ?: @"",
            rc.accessibilityLabel ?: @"", right.accessibilityLabel ?: @""].lowercaseString;
        if ((looksLikeSaveRole(lRole) && !looksLikeSaveRole(rRole)) || looksLikeBanRole(rRole)) {
            candidate = left;
            banSlot = right;
        } else {
            candidate = right;
            banSlot = left;
        }
    }

    UIControl *button = controlInSlot(candidate);
    NSString *role = (button.accessibilityIdentifier ?: candidate.accessibilityIdentifier).lowercaseString;
    if ([role containsString:@"share"] || [role containsString:@"context"] || [role containsString:@"queue"]) return nil;
    if (!slotIsInteractive(candidate, button)) return nil;

    *control = button;
    if (banSlot) {
        UIControl *banBtn = controlInSlot(banSlot);
        if (banSlotOut) *banSlotOut = banSlot;
        if (banControlOut) *banControlOut = banBtn;
    }
    return candidate;
}

BOOL SGRPlayerHasBanAction(void) {
    UIView *slot = sg_banSlot;
    return slot != nil && slot.window != nil && (sg_banControl != nil || slotIsInteractive(slot, nil));
}

void SGRPlayerTriggerBanAction(void) {
    UIControl *btn = sg_banControl;
    UIView *slot = sg_banSlot;
    if (btn) {
        if (!SGRFire(btn)) [btn accessibilityActivate];
        return;
    }
    if (slot) SGRActivate(slot);
}

static BOOL isSaved(UIView *slot, UIControl *button) {
    if (button.selected || ((slot.accessibilityTraits | button.accessibilityTraits) & UIAccessibilityTraitSelected)) return YES;
    NSString *state = [NSString stringWithFormat:@"%@ %@ %@ %@", slot.accessibilityLabel ?: @"",
                       button.accessibilityLabel ?: @"", button.accessibilityValue ?: @"", slot.accessibilityValue ?: @""].lowercaseString;
    if ([state containsString:@"not saved"] || [state containsString:@"не добавлен"]) return NO;
    if ([button isKindOfClass:UIButton.class]) {
        UIButton *b = (UIButton *)button;
        if (b.currentImage && b.currentImage == [b imageForState:UIControlStateSelected] &&
            b.currentImage != [b imageForState:UIControlStateNormal]) return YES;
    }
    for (NSString *word in @[@"remove", @"unlike", @"saved", @"in your library", @"added to", @"edit playlist", @"убрать",
                             @"удалить", @"добавлен", @"сохранён", @"в вашей медиатеке"])
        if ([state containsString:word]) return YES;
    return NO;
}

@interface SGRTrackActions : UIView
- (void)refresh;
- (CGFloat)placeWithTitle:(UIView *)title expanded:(BOOL)expanded;
@end

@implementation SGRTrackActions {
    __weak UIView *_slot;
    __weak UIControl *_saveControl;
    __weak UIView *_banSlot;
    __weak UIControl *_banControl;
    UIView *_menu, *_viewport, *_lit;
    UIControl *_preview;
    UIImageView *_star, *_chevron;
    UILabel *_dim, *_bright;
    CALayer *_empty;
    __weak UIView *_nativeRow;
    CALayer *_rowClip;
    CGAffineTransform _original, _placed;
    NSTimer *_timer;
    NSString *_track;
    NSArray<SGKaraokeLine *> *_lines;
    SGKaraokeLine *_line;
    NSArray<NSNumber *> *_ends;
    BOOL _expanded, _timed, _space, _saved;
    CGFloat _textWidth;
    CFTimeInterval _nextRequest;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _empty = [CALayer layer];
    _empty.backgroundColor = UIColor.clearColor.CGColor;
    _rowClip = [CALayer layer];
    _rowClip.backgroundColor = UIColor.blackColor.CGColor;
    _star = [UIImageView new];
    _star.contentMode = UIViewContentModeCenter;
    _star.tintColor = UIColor.whiteColor;
    [self addSubview:_star];
    _menu = [UIView new];
    [self addSubview:_menu];
    _preview = [UIControl new];
    _preview.hidden = YES;
    _preview.isAccessibilityElement = YES;
    _preview.accessibilityTraits = UIAccessibilityTraitButton;
    [_preview addTarget:self action:@selector(openLyrics) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_preview];
    _viewport = [UIView new];
    _viewport.userInteractionEnabled = NO;
    _viewport.clipsToBounds = YES;
    [_preview addSubview:_viewport];
    _dim = [UILabel new];
    _bright = [UILabel new];
    for (UILabel *label in @[_dim, _bright]) {
        label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        label.textColor = UIColor.whiteColor;
        label.lineBreakMode = NSLineBreakByClipping;
    }
    _dim.alpha = 0.48;
    [_viewport addSubview:_dim];
    _lit = [UIView new];
    _lit.clipsToBounds = YES;
    [_lit addSubview:_bright];
    [_viewport addSubview:_lit];
    _chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold]]];
    _chevron.tintColor = [UIColor.whiteColor colorWithAlphaComponent:0.72];
    _chevron.contentMode = UIViewContentModeCenter;
    [_preview addSubview:_chevron];
    return self;
}

// The original title, artist, and star still receive their own touches.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

- (void)openLyrics {
    if (!_expanded && [_track isEqualToString:SGKaraokePlayingTrack()] && SGRPlayerLyricsAvailable())
        SGRPlayerToggleLyrics();
}

- (void)restoreSlot {
    if (_nativeRow.layer.mask == _rowClip) _nativeRow.layer.mask = nil;
    _nativeRow = nil;
    if (_slot.layer.mask == _empty) _slot.layer.mask = nil;
    if (_slot && CGAffineTransformEqualToTransform(_slot.transform, _placed)) _slot.transform = _original;
    if (_banSlot) {
        if (_banSlot.layer.mask == _empty) _banSlot.layer.mask = nil;
        _banSlot.userInteractionEnabled = YES;
        if (sg_banSlot == _banSlot) { sg_banSlot = nil; sg_banControl = nil; }
    }
    _slot = nil;
    _saveControl = nil;
    _banSlot = nil;
    _banControl = nil;
    _star.hidden = YES;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [_timer invalidate];
    _timer = nil;
    if (!self.window) {
        SGRPlayerMenuDetach(_menu);
        _line = nil;
        [self restoreSlot];
        _preview.hidden = YES;
        return;
    }
    __weak SGRTrackActions *weak = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.10 repeats:YES block:^(__unused NSTimer *timer) {
        [weak refresh];
    }];
    [self.superview setNeedsLayout];
}

- (void)dealloc {
    [_timer invalidate];
}

- (void)showLine:(SGKaraokeLine *)line {
    _line = line;
    NSString *text = SGKaraokeLineText(line);
    if (!text.length) { _preview.hidden = YES; return; }
    _preview.accessibilityLabel = text;
    _preview.accessibilityHint = SGModText(@"Open lyrics");
    _dim.text = _bright.text = text;
    _textWidth = ceil(_dim.intrinsicContentSize.width);
    _dim.frame = _bright.frame = CGRectMake(0, 0, _textWidth, 19);
    // Measure once per change of line. Use the provider's actual token
    // boundaries, including joined syllables, rather than equal time slices.
    NSMutableArray *ends = [NSMutableArray array];
    NSUInteger offset = 0;
    for (SGKaraokeWord *word in line.words) {
        NSRange r = [text rangeOfString:word.text ?: @"" options:0 range:NSMakeRange(offset, text.length - offset)];
        if (r.location == NSNotFound) { [ends removeAllObjects]; break; }
        offset = NSMaxRange(r);
        CGFloat width = [[text substringToIndex:offset] sizeWithAttributes:@{NSFontAttributeName:_dim.font}].width;
        [ends addObject:@(width)];
    }
    _ends = ends;
    _preview.hidden = NO;
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        CATransition *fade = [CATransition animation];
        fade.type = kCATransitionFade;
        fade.duration = 0.16;
        [_viewport.layer addAnimation:fade forKey:@"line"];
    }
}

- (CGFloat)widthAt:(NSInteger)ms {
    CGFloat from = 0;
    if (_ends.count > 1 && _line.timing == SGKaraokeTimingWords) {
        NSUInteger i = 0;
        for (SGKaraokeWord *word in _line.words) {
            if (ms < word.start) return from;
            CGFloat to = _ends[i++].doubleValue;
            if (ms < word.end)
                return from + (to - from) * (ms - word.start) / MAX(1, word.end - word.start);
            from = to;
        }
        return _textWidth;
    }
    return _textWidth * MIN(1.0, MAX(0.0, (double)(ms - _line.start) / MAX(1, _line.end - _line.start)));
}

- (void)refresh {
    if (!SGRUseArtistLyricPreview() && !_preview.hidden) {
        _preview.hidden = YES;
        _line = nil;
    }
    if (!self.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    for (UIView *v = self; v; v = v.superview) {
        if (v.hidden || v.alpha <= 0.01) return;
    }
    if (_slot) {
        // The native save animation can rebuild its layers independently of layout.
        if (!_slot.layer.mask) _slot.layer.mask = _empty;
        if (_banSlot && !_banSlot.layer.mask) _banSlot.layer.mask = _empty;
        if (_nativeRow && !_nativeRow.layer.mask) _nativeRow.layer.mask = _rowClip;
        BOOL saved = isSaved(_slot, _saveControl);
        if (!_star.image || saved != _saved) {
            BOOL animatePop = (_star.image != nil && saved != _saved && !UIAccessibilityIsReduceMotionEnabled());
            _saved = saved;
            _star.tintColor = [UIColor colorWithWhite:1 alpha:0.90];
            _star.image = [UIImage systemImageNamed:saved ? @"star.fill" : @"star"
                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightMedium]];
            if (animatePop) {
                _star.transform = CGAffineTransformMakeScale(0.76, 0.76);
                [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.60 initialSpringVelocity:0
                                    options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                                 animations:^{ self->_star.transform = CGAffineTransformIdentity; } completion:nil];
            }
        }
    }
    if (_expanded || !_space || !SGRUseArtistLyricPreview() || SGLyricsStandAsideForEevee()) {
        _preview.hidden = YES;
        _line = nil;
        return;
    }
    NSString *track = SGKaraokePlayingTrack();
    if (![_track isEqualToString:track]) {
        _track = [track copy];
        _preview.hidden = YES;
        _line = nil;
        _lines = nil;
        _timed = NO;
        _nextRequest = 0;
    }
    if (!track.length) return;
    NSArray<SGKaraokeLine *> *lines = SGKaraokeLinesForTrack(track);
    if (!lines) {
        _preview.hidden = YES;
        _line = nil;
        CFTimeInterval now = CACurrentMediaTime();
        if (now >= _nextRequest) {
            _nextRequest = now + 1;
            SGKaraokeRequestLyrics(track);
        }
        return;
    }
    if (lines != _lines) {
        _lines = lines;
        _timed = SGKaraokeLinesTiming(lines) != SGKaraokeTimingNone;
    }
    NSInteger ms = SGKaraokePositionMs();
    if (ms >= 0) ms += SGKaraokeDelayMs();
    NSInteger i = (_timed && ms >= 0) ? SGKaraokeLeadLine(lines, ms) : -1;
    SGKaraokeLine *line = (i >= 0 && i < (NSInteger)lines.count) ? lines[(NSUInteger)i] : nil;
    if (!line || ms >= SGKaraokeSungEnd(line) + 650) {
        _preview.hidden = YES;
        _line = nil;
        return;
    }
    BOOL changed = line != _line;
    if (changed) [self showLine:line];
    if (_preview.hidden) return;
    CGFloat width = MIN(_textWidth, MAX(0, _preview.bounds.size.width - 18));
    _viewport.frame = CGRectMake(0, _preview.bounds.size.height - 19, width, 19);
    _chevron.frame = CGRectMake(width + 2, _viewport.frame.origin.y, 16, 19);
    CGFloat lit = [self widthAt:ms];
    CGFloat offset = MIN(_textWidth - width, MAX(0, lit - width * 0.72));
    void (^paint)(void) = ^{
        self->_lit.frame = CGRectMake(0, 0, lit, 19);
        self->_viewport.bounds = CGRectMake(offset, 0, width, 19);
    };
    if (changed || UIAccessibilityIsReduceMotionEnabled() || fabs(lit - _lit.bounds.size.width) > 95) paint();
    else if (fabs(lit - _lit.bounds.size.width) > 0.01 || fabs(offset - _viewport.bounds.origin.x) > 0.01)
        [UIView animateWithDuration:0.1 delay:0 options:UIViewAnimationOptionCurveLinear |
            UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:paint completion:nil];
}

- (CGFloat)placeWithTitle:(UIView *)title expanded:(BOOL)expanded {
    UIView *host = self.superview;
    CGFloat width = CGRectGetWidth(host.bounds), height = CGRectGetHeight(host.bounds);
    _expanded = expanded;
    if (!self.window || width < 250 || height < 38 || ![title isDescendantOfView:host]) {
        [self restoreSlot];
        _preview.hidden = YES;
        _space = NO;
        if (self.window) SGRPlayerMenuAnchor(nil);
        return CGFLOAT_MAX;
    }
    CGRect labels = SGFrameIn(title, host);
    CGFloat left = CGRectGetMinX(labels);
    CGFloat right = MIN(width - MAX(10, round(width * 0.08) - 6), CGRectGetMaxX(SGFrameIn(title.superview, host)));
    CGFloat mid = MIN(height - 20, MAX(20, CGRectGetMidY(labels)));
    CGFloat limit = right;
    UIControl *control = nil;
    UIView *banSlot = nil;
    UIControl *banControl = nil;
    UIView *slot = saveSlot(title, &control, &banSlot, &banControl);
    if (_slot != slot || _banSlot != banSlot) [self restoreSlot];
    if (slot && (!slot.layer.mask || slot.layer.mask == _empty) && right - left >= 170) {
        if (!_slot) {
            _slot = slot;
            _original = slot.transform;
            _star.image = nil;
        }
        _saveControl = control;
        _banSlot = banSlot;
        _banControl = banControl;
        sg_banSlot = banSlot;
        sg_banControl = banControl;
        if (banSlot) {
            if (banSlot.layer.mask != _empty) banSlot.layer.mask = _empty;
            banSlot.userInteractionEnabled = NO;
        }
        _menu.frame = CGRectMake(right - 44, mid - 22, 44, 44);
        SGRPlayerMenuAnchor(_menu);
        CGFloat x = right - (_menu.hidden ? 22 : 69);
        UIView *hit = control ?: slot;
        CGRect rect = SGFrameIn(hit, host);
        _placed = slot.transform;
        _placed.tx += x - CGRectGetMidX(rect);
        _placed.ty += mid - CGRectGetMidY(rect);
        if (!CGAffineTransformEqualToTransform(slot.transform, _placed)) slot.transform = _placed;
        if (slot.layer.mask != _empty) slot.layer.mask = _empty;
        // Limit the Spotify stack to the metadata. The star and menu are
        // siblings of the stack and stay interactive through the native slot.
        UIView *row = title.superview;
        if (_nativeRow != row && _nativeRow.layer.mask == _rowClip) _nativeRow.layer.mask = nil;
        if (row != host && ![self isDescendantOfView:row] && (!row.layer.mask || row.layer.mask == _rowClip)) {
            _nativeRow = row;
            CGFloat edge = [row convertPoint:CGPointMake(x-22,mid) fromView:host].x;
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            _rowClip.frame = CGRectMake(-64,-60,MAX(0,edge+64),row.bounds.size.height+120);
            row.layer.mask = _rowClip;
            [CATransaction commit];
        }
        _star.frame = CGRectMake(x - 21, mid - 21, 42, 42);
        _star.hidden = NO;
        _star.alpha = slot.alpha;
        limit = x - 24;
    } else {
        [self restoreSlot];
        SGRPlayerMenuAnchor(nil);
    }
    CGFloat lineTop = height - 19;
    if (SGRUseArtistLyricPreview() && !_expanded && host.window) {
        CGFloat desired = CGRectGetMaxY(labels) + 2;
        CGFloat bottom = [host convertPoint:CGPointMake(0,desired+19) toView:host.window].y;
        if (bottom < host.window.bounds.size.height*.66-6 && (desired+19 <= height || !host.clipsToBounds))
            lineTop = desired;
    }
    _space = lineTop >= CGRectGetMaxY(labels) && width - left >= 130;
    CGFloat lineRight = mid + 21 <= height - 19 ? right : MIN(right, limit);
    _preview.frame = CGRectMake(left, lineTop, MAX(0, lineRight - left), 19);
    [self refresh];
    return limit;
}
@end

CGFloat SGRLayoutTrackActions(UIView *host, UIView *title, BOOL expanded) {
    static char key;
    SGRTrackActions *actions = objc_getAssociatedObject(host, &key);
    if (!actions) {
        actions = [[SGRTrackActions alloc] initWithFrame:host.bounds];
        actions.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(host, &key, actions, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [host addSubview:actions];
    }
    if (host.subviews.lastObject != actions) [host bringSubviewToFront:actions];
    return [actions placeWithTitle:title expanded:expanded];
}
