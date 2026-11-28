#import "LFLyricListView.h"
#import "LFLyricRow.h"
#import "LFPreferences.h"

static NSString *LFStyleName(NSInteger mode) {
    switch (mode) {
        case 1:  return @"经典居中";
        case 2:  return @"对唱左对齐";
        case 3:  return @"紧凑居中";
        default: return @"经典居中";
    }
}

@interface LFLyricListView () <UIScrollViewDelegate, UIGestureRecognizerDelegate>

@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) NSMutableArray<LFLyricRow *> *rows;
@property (nonatomic, strong) CAGradientLayer *fadeMask;

@property (nonatomic, strong, nullable) LFLyricTrack *track;
@property (nonatomic) NSInteger activeIndex;
@property (nonatomic) BOOL userScrolling;
@property (nonatomic) BOOL resumeScheduled;

@property (nonatomic, strong) UIVisualEffectView *hud;
@property (nonatomic, strong) UILabel *hudLabel;
@property (nonatomic, strong) NSTimer *hudTimer;

@property (nonatomic, strong) UIVisualEffectView *toast;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, strong) NSTimer *toastTimer;

@property (nonatomic) CGFloat adjustStartY;
@property (nonatomic) NSTimeInterval adjustStartOffset;
@property (nonatomic) BOOL adjusting;

@end

@implementation LFLyricListView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        self.alpha = 0;
        _activeIndex = NSNotFound;
        _rows = [NSMutableArray array];

        _scroll = [[UIScrollView alloc] initWithFrame:self.bounds];
        _scroll.backgroundColor = [UIColor clearColor];
        _scroll.showsVerticalScrollIndicator = NO;
        _scroll.showsHorizontalScrollIndicator = NO;
        _scroll.alwaysBounceVertical = YES;
        _scroll.delegate = self;
        _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        [self addSubview:_scroll];

        _fadeMask = [CAGradientLayer layer];
        _fadeMask.colors = @[(id)[UIColor clearColor].CGColor,
                             (id)[UIColor blackColor].CGColor,
                             (id)[UIColor blackColor].CGColor,
                             (id)[UIColor clearColor].CGColor];
        _fadeMask.locations = @[@0.0, @0.12, @0.86, @1.0];
        _scroll.layer.mask = _fadeMask;

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                             action:@selector(handleTap:)];
        tap.delegate = self;
        [_scroll addGestureRecognizer:tap];

        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                                             initWithTarget:self action:@selector(handleLongPress:)];
        lp.minimumPressDuration = 0.45;
        lp.allowableMovement = 24;
        lp.delegate = self;
        [_scroll addGestureRecognizer:lp];

        for (NSNumber *dir in @[@(UISwipeGestureRecognizerDirectionLeft),
                                @(UISwipeGestureRecognizerDirectionRight)]) {
            UISwipeGestureRecognizer *sw = [[UISwipeGestureRecognizer alloc]
                                             initWithTarget:self action:@selector(handleStyleSwipe:)];
            sw.direction = (UISwipeGestureRecognizerDirection)dir.integerValue;
            sw.numberOfTouchesRequired = 2;   // 双指，避免和上下滚动冲突
            sw.delegate = self;
            [_scroll addGestureRecognizer:sw];
        }
    }
    return self;
}

#pragma mark - 布局

- (void)layoutSubviews {
    [super layoutSubviews];
    _scroll.frame = self.bounds;
    _fadeMask.frame = _scroll.bounds;

    CGFloat half = self.bounds.size.height / 2.0;
    _scroll.contentInset = UIEdgeInsetsMake(half, 0, half, 0);

    if (_rows.count && fabs(_scroll.bounds.size.width - [self lastLayoutWidth]) > 0.5) {
        [self layoutRows];
        [self scrollToActiveAnimated:NO force:YES];
    }
    [self layoutHUD];
}

- (CGFloat)lastLayoutWidth {
    return _rows.firstObject ? _rows.firstObject.bounds.size.width : 0;
}

- (NSInteger)mode {
    return [LFPreferences shared].displayMode;
}

- (void)layoutRows {
    CGFloat width = self.bounds.size.width;
    if (width < 1) return;
    CGFloat y = 0;
    for (LFLyricRow *row in _rows) {
        CGFloat h = [row layoutForWidth:width mode:[self mode]
                                  prefs:[LFPreferences shared] palette:self.palette];
        row.frame = CGRectMake(0, y, width, h);
        y += h;
    }
    _scroll.contentSize = CGSizeMake(width, y);
}

- (void)rebuildRows {
    for (LFLyricRow *r in _rows) [r removeFromSuperview];
    [_rows removeAllObjects];

    NSArray<LFLyricLine *> *lines = _track.lines;
    for (NSInteger i = 0; i < (NSInteger)lines.count; i++) {
        LFLyricRow *row = [[LFLyricRow alloc] initWithLine:lines[i] rowIndex:i];
        [_scroll addSubview:row];
        [_rows addObject:row];
    }
    [self layoutRows];
}

#pragma mark - 数据

- (void)setLyricTrack:(LFLyricTrack *)track {
    _track = track;
    _activeIndex = NSNotFound;
    _userScrolling = NO;
    if (!track.lines.count) {
        [self clear];
        return;
    }
    [self rebuildRows];
    [self show];
}

- (void)clear {
    _track = nil;
    _activeIndex = NSNotFound;
    for (LFLyricRow *r in _rows) [r removeFromSuperview];
    [_rows removeAllObjects];
    [UIView animateWithDuration:0.2 animations:^{ self.alpha = 0; }];
}

- (void)hide {
    [UIView animateWithDuration:0.2 animations:^{ self.alpha = 0; }];
}

- (void)show {
    if (!_rows.count) return;
    if (self.alpha < 0.98) {
        [UIView animateWithDuration:0.25 animations:^{ self.alpha = 1; }];
    }
}

- (void)setPlaying:(BOOL)playing {
    // 暂停时保持当前帧，不做额外处理（1.4.1 也只有卡拉OK 停止推进）
}

- (void)refreshStyle {
    if (!_rows.count) return;
    [self layoutRows];
    [self applyActiveIndexAnimated:NO];
    [self scrollToActiveAnimated:NO force:YES];
}

#pragma mark - 播放进度

- (void)updateAtTime:(NSTimeInterval)time {
    if (!_track.lines.count) return;

    NSInteger idx = [_track indexForTime:time];
    if (idx == NSNotFound) idx = 0;
    if (idx < 0) idx = 0;
    if (idx >= (NSInteger)_rows.count) idx = (NSInteger)_rows.count - 1;

    if (idx != _activeIndex) {
        _activeIndex = idx;
        [self applyActiveIndexAnimated:YES];
        if (!_userScrolling) [self scrollToActiveAnimated:YES force:NO];
    }

    // 只驱动当前行的逐字扫光，其余行静止，省开销
    LFLyricLine *line = _track.lines[idx];
    LFLyricRow *row = _rows[idx];
    [row updateKaraokeAtTime:(time - line.time)
                      active:YES
                        mode:[self mode]
                       prefs:[LFPreferences shared]];
}

- (void)applyActiveIndexAnimated:(BOOL)animated {
    NSInteger active = _activeIndex;
    if (active == NSNotFound) active = 0;
    for (NSInteger i = 0; i < (NSInteger)_rows.count; i++) {
        NSInteger d = i - active;
        BOOL near = labs((long)d) <= 2;
        [_rows[i] updateDistance:d mode:[self mode] prefs:[LFPreferences shared]
                        animated:(animated && near)];
    }
}

#pragma mark - 滚动

- (CGFloat)offsetForRow:(NSInteger)idx {
    if (idx < 0 || idx >= (NSInteger)_rows.count) return 0;
    LFLyricRow *row = _rows[idx];
    CGFloat y = row.frame.origin.y + row.bounds.size.height / 2.0 - self.bounds.size.height / 2.0;
    CGFloat minY = -_scroll.contentInset.top;
    CGFloat maxY = _scroll.contentSize.height + _scroll.contentInset.bottom - self.bounds.size.height;
    if (maxY < minY) maxY = minY;
    if (y < minY) y = minY;
    if (y > maxY) y = maxY;
    return y;
}

- (void)scrollToActiveAnimated:(BOOL)animated force:(BOOL)force {
    if (_activeIndex == NSNotFound || _activeIndex >= (NSInteger)_rows.count) return;
    if (_userScrolling && !force) return;
    CGPoint target = CGPointMake(0, [self offsetForRow:_activeIndex]);
    if (animated) {
        [UIView animateWithDuration:0.42 delay:0 options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
                             self->_scroll.contentOffset = target;
                         } completion:nil];
    } else {
        _scroll.contentOffset = target;
    }
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    _userScrolling = YES;
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self scheduleResume];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self scheduleResume];
}

- (void)scheduleResume {
    if (_resumeScheduled) return;
    _resumeScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) s = weakSelf;
        if (!s) return;
        s->_resumeScheduled = NO;
        s->_userScrolling = NO;
        [s scrollToActiveAnimated:YES force:YES];
    });
}

#pragma mark - 触摸：点行跳转 / 长按偏移 / 双指切样式

- (LFLyricRow *)rowAtPoint:(CGPoint)point {
    CGPoint p = [_scroll convertPoint:point fromView:self];
    for (LFLyricRow *row in _rows) {
        if (CGRectContainsPoint(row.frame, p)) return row;
    }
    return nil;
}

- (void)handleTap:(UITapGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateEnded) return;
    if (![LFPreferences shared].tapLineToSeek) return;
    LFLyricRow *row = [self rowAtPoint:[gr locationInView:self]];
    if (!row) return;
    if (row.rowIndex == _activeIndex) return;
    [self.delegate lyricListView:self didSelectLineAtTime:row.line.time];
    UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [g impactOccurred];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    if (![LFPreferences shared].longPressOffsetEnabled) return;

    switch (gr.state) {
        case UIGestureRecognizerStateBegan: {
            _adjusting = YES;
            _adjustStartY = [gr locationInView:self].y;
            _adjustStartOffset = self.currentOffset;
            [self showHUD];
            UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            [g impactOccurred];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (!_adjusting) break;
            CGFloat dy = [gr locationInView:self].y - _adjustStartY;
            NSTimeInterval next = _adjustStartOffset + dy / 200.0;
            self.currentOffset = next;
            [self updateHUDText];
            [self.delegate lyricListView:self didChangeOffsetTo:next];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            if (!_adjusting) break;
            _adjusting = NO;
            [self hideHUDAfterDelay];
            break;
        }
        default: break;
    }
}

- (void)handleStyleSwipe:(UISwipeGestureRecognizer *)gr {
    NSInteger mode = [self mode];
    if (gr.direction == UISwipeGestureRecognizerDirectionRight) {
        mode = (mode >= 3) ? 1 : mode + 1;
    } else {
        mode = (mode <= 1) ? 3 : mode - 1;
    }
    [self.delegate lyricListView:self didChangeStyleTo:mode];
    [self showToast:[NSString stringWithFormat:@"样式 %ld · %@", (long)mode, LFStyleName(mode)]];
    [self refreshStyle];
    UISelectionFeedbackGenerator *g = [UISelectionFeedbackGenerator new];
    [g selectionChanged];
}

- (void)setCurrentOffset:(NSTimeInterval)currentOffset {
    _currentOffset = currentOffset;
    if (_adjusting) [self updateHUDText];
}

#pragma mark - HUD / Toast

- (UIVisualEffectView *)capsuleWithLabel:(UILabel * __strong *)outLabel {
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:blur];
    v.layer.cornerRadius = 16;
    v.clipsToBounds = YES;
    UILabel *l = [UILabel new];
    l.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightSemibold];
    l.textColor = [UIColor whiteColor];
    l.textAlignment = NSTextAlignmentCenter;
    [v.contentView addSubview:l];
    if (outLabel) *outLabel = l;
    return v;
}

- (void)layoutHUD {
    CGFloat w = 168, h = 32;
    _hud.frame = CGRectMake((self.bounds.size.width - w) / 2, 0, w, h);
    _hudLabel.frame = _hud.contentView.bounds;
    _toast.frame = CGRectMake((self.bounds.size.width - 190) / 2, 0, 190, 32);
    _toastLabel.frame = _toast.contentView.bounds;
}

- (void)showHUD {
    if (!_hud) {
        _hud = [self capsuleWithLabel:&_hudLabel];
        [self addSubview:_hud];
    }
    [self layoutHUD];
    [self updateHUDText];
    [_hudTimer invalidate];
    _hudTimer = nil;
    _hud.alpha = 0;
    [UIView animateWithDuration:0.18 animations:^{ self->_hud.alpha = 1; }];
}

- (void)updateHUDText {
    _hudLabel.text = [NSString stringWithFormat:@"偏移 %+.1fs", self.currentOffset];
}

- (void)hideHUDAfterDelay {
    [_hudTimer invalidate];
    _hudTimer = [NSTimer scheduledTimerWithTimeInterval:1.2 repeats:NO block:^(NSTimer *t) {
        [UIView animateWithDuration:0.25 animations:^{ self->_hud.alpha = 0; }];
    }];
}

- (void)showToast:(NSString *)text {
    if (!_toast) {
        _toast = [self capsuleWithLabel:&_toastLabel];
        _toastLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        [self addSubview:_toast];
    }
    [self layoutHUD];
    _toastLabel.text = text;
    [_toastTimer invalidate];
    _toast.alpha = 0;
    [UIView animateWithDuration:0.18 animations:^{ self->_toast.alpha = 1; }];
    typeof(self) strongSelf = self;
    _toastTimer = [NSTimer scheduledTimerWithTimeInterval:1.4 repeats:NO block:^(NSTimer *t) {
        typeof(strongSelf) s = strongSelf;
        if (!s) return;
        [UIView animateWithDuration:0.25 animations:^{ s->_toast.alpha = 0; }];
    }];
}

#pragma mark - 触摸穿透

/// 只有「当前行上下两行」的范围内接收触摸，其余位置全部穿透给锁屏。
/// 这样上滑解锁、下拉通知中心、左右切页都不会被这一层挡住。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.05) return nil;
    if (_activeIndex != NSNotFound && _activeIndex < (NSInteger)_rows.count) {
        LFLyricRow *row = _rows[_activeIndex];
        CGFloat centerY = row.frame.origin.y + row.bounds.size.height / 2.0 - _scroll.contentOffset.y;
        CGFloat band = MAX(64.0, row.bounds.size.height * 2.0);
        if (fabs(point.y - centerY) <= band) {
            return [super hitTest:point withEvent:event];
        }
    }
    return nil;
}

#pragma mark - 手势代理

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return NO;
}

/// 注意：这里**不能**去改 _scroll.panGestureRecognizer.delegate。
/// 那个 delegate 是 UIScrollView 内部自己持有的，换掉会破坏它的手势状态机，
/// 轻则滚不动，重则整个 SpringBoard 崩掉。
/// 防误触靠的是 overlay 本身只有屏幕中段 36% 高（见 attachOverlayIfNeeded），
/// 根本碰不到底部上滑解锁区，所以不需要在这里拦任何手势。

@end
