#import "LFLockScreenOverlay.h"
#import "LFPreferences.h"

@interface LFLockScreenOverlay () <UIGestureRecognizerDelegate>

@property (nonatomic, strong) LFLyricTrack *track;
@property (nonatomic, strong) UILabel *prevLabel;
@property (nonatomic, strong) UILabel *currentLabel;
@property (nonatomic, strong) UILabel *nextLabel;
@property (nonatomic, strong) UILabel *transLabel;

// 偏移 HUD
@property (nonatomic, strong) UIVisualEffectView *hudCapsule;
@property (nonatomic, strong) UILabel *hudLabel;

// 长按调整状态
@property (nonatomic) BOOL adjusting;
@property (nonatomic) CGFloat adjustStartY;
@property (nonatomic) NSTimeInterval adjustStartOffset;

// 当前行与行内进度
@property (nonatomic) NSInteger currentIndex;
@property (nonatomic) NSTimeInterval lastTime;

@end

@implementation LFLockScreenOverlay

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = YES;
        self.backgroundColor = [UIColor clearColor];
        self.alpha = 0;
        self.currentIndex = NSNotFound;

        [self buildLabels];

        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                                             initWithTarget:self action:@selector(handleLongPress:)];
        lp.minimumPressDuration = 0.4;
        lp.delegate = self;
        [self addGestureRecognizer:lp];
    }
    return self;
}

/// 触摸穿透：只有歌词文字区域响应（长按偏移），其余区域穿透给下层原生播放器
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (CGRectContainsPoint(self.currentLabel.frame, point) ||
        CGRectContainsPoint(self.prevLabel.frame, point) ||
        CGRectContainsPoint(self.nextLabel.frame, point) ||
        CGRectContainsPoint(self.transLabel.frame, point)) {
        return self;
    }
    return nil;
}

- (void)buildLabels {
    // 歌词文字统一加一层细阴影，保证在锁屏壁纸上可读
    void (^style)(UILabel *, CGFloat, UIFontWeight) = ^(UILabel *l, CGFloat size, UIFontWeight w) {
        l.font = [UIFont systemFontOfSize:size weight:w];
        l.textColor = [UIColor whiteColor];
        l.textAlignment = NSTextAlignmentCenter;
        l.numberOfLines = 0;
        l.lineBreakMode = NSLineBreakByWordWrapping;
        l.layer.shadowColor = [UIColor blackColor].CGColor;
        l.layer.shadowOffset = CGSizeMake(0, 0.5);
        l.layer.shadowRadius = 2;
        l.layer.shadowOpacity = 0.5;
        [self addSubview:l];
    };

    CGFloat base = [LFPreferences shared].fontSize;

    _prevLabel = [UILabel new];
    style(_prevLabel, base * 0.78, UIFontWeightRegular);
    _prevLabel.alpha = 0.45;

    _currentLabel = [UILabel new];
    style(_currentLabel, base, UIFontWeightSemibold);

    _nextLabel = [UILabel new];
    style(_nextLabel, base * 0.78, UIFontWeightRegular);
    _nextLabel.alpha = 0.45;

    _transLabel = [UILabel new];
    style(_transLabel, base * 0.6, UIFontWeightRegular);
    _transLabel.alpha = 0.7;
}

#pragma mark - 数据

- (void)setLyricTrack:(LFLyricTrack *)track {
    _track = track;
    _currentIndex = NSNotFound;
    _lastTime = 0;
    if (track && track.lines.count) {
        _currentIndex = 0;
        [self refreshLabels];
        [self fadeIn];
    } else {
        [self clear];
    }
}

- (void)clear {
    _track = nil;
    self.alpha = 0;
    self.prevLabel.text = nil;
    self.currentLabel.text = nil;
    self.nextLabel.text = nil;
    self.transLabel.text = nil;
}

- (void)hide {
    self.alpha = 0;
}

- (void)show {
    if (_track && _track.lines.count) {
        [self fadeIn];
    }
}

- (void)setPlaying:(BOOL)playing {
    // 暂停时当前行高亮轻微变暗，避免闪烁
}

#pragma mark - 播放进度更新

- (void)updateAtTime:(NSTimeInterval)time {
    if (!self.track || !self.track.lines.count) return;
    _lastTime = time;
    NSInteger idx = [self.track indexForTime:time];
    if (idx != _currentIndex) {
        _currentIndex = idx;
        [self refreshLabels];
    }
    [self updateKaraokeAtTime:time];
}

- (void)refreshLabels {
    NSArray<LFLyricLine *> *lines = self.track.lines;
    NSInteger i = _currentIndex;
    _prevLabel.text = i > 0 ? lines[i - 1].text : nil;
    _nextLabel.text = i + 1 < lines.count ? lines[i + 1].text : nil;
    _currentLabel.text = lines[i].text;
    if ([LFPreferences shared].showTranslation) {
        _transLabel.text = lines[i].translation;
    } else {
        _transLabel.text = nil;
    }
}

- (void)updateKaraokeAtTime:(NSTimeInterval)time {
    NSArray<LFLyricLine *> *lines = self.track.lines;
    if (_currentIndex < 0 || _currentIndex >= lines.count) return;
    LFLyricLine *line = lines[_currentIndex];
    if (!line.words.count || ![LFPreferences shared].karaokeEnabled) {
        _currentLabel.attributedText = nil;
        _currentLabel.text = line.text;
        return;
    }
    NSTimeInterval rowTime = time - line.time;
    // 计算已唱到的字数
    NSInteger sungCount = 0;
    for (LFLyricWord *w in line.words) {
        if (w.time <= rowTime) sungCount++;
    }
    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:line.text];
    UIColor *done = [UIColor colorWithWhite:1.0 alpha:1.0];
    UIColor *todo = [UIColor colorWithWhite:1.0 alpha:0.35];
    [as addAttribute:NSForegroundColorAttributeName value:done range:NSMakeRange(0, MIN(sungCount, line.text.length))];
    [as addAttribute:NSForegroundColorAttributeName value:todo range:NSMakeRange(MIN(sungCount, line.text.length), MAX(0, (NSInteger)line.text.length - sungCount))];
    _currentLabel.attributedText = as;
}

#pragma mark - 长按偏移（带开关）

- (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    // 开关：关闭时完全不响应长按偏移
    if (![LFPreferences shared].longPressOffsetEnabled) return;

    switch (gr.state) {
        case UIGestureRecognizerStateBegan: {
            _adjusting = YES;
            _adjustStartY = [gr locationInView:self].y;
            _adjustStartOffset = _currentOffset;
            [self showHud];
            UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            [g impactOccurred];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (!_adjusting) break;
            CGFloat dy = [gr locationInView:self].y - _adjustStartY;
            // 200pt 对应 1 秒偏移
            NSTimeInterval newOffset = _adjustStartOffset + dy / 200.0;
            _currentOffset = newOffset;
            [self updateHudText];
            [self.delegate overlay:self didChangeOffsetTo:newOffset];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            _adjusting = NO;
            [self hideHud];
            break;
        }
        default: break;
    }
}

- (void)setCurrentOffset:(NSTimeInterval)currentOffset {
    _currentOffset = currentOffset;
    if (_adjusting) [self updateHudText];
}

#pragma mark - 偏移 HUD

- (void)showHud {
    if (!_hudCapsule) {
        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
        _hudCapsule = [[UIVisualEffectView alloc] initWithEffect:blur];
        _hudCapsule.layer.cornerRadius = 18;
        _hudCapsule.clipsToBounds = YES;
        _hudLabel = [UILabel new];
        _hudLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightSemibold];
        _hudLabel.textColor = [UIColor whiteColor];
        _hudLabel.textAlignment = NSTextAlignmentCenter;
        [_hudCapsule.contentView addSubview:_hudLabel];
        [self addSubview:_hudCapsule];
    }
    [self updateHudText];
    _hudCapsule.frame = CGRectMake((self.bounds.size.width - 160) / 2, 0, 160, 36);
    _hudLabel.frame = _hudCapsule.contentView.bounds;
    _hudCapsule.alpha = 0;
    [UIView animateWithDuration:0.2 animations:^{ _hudCapsule.alpha = 1; }];
}

- (void)updateHudText {
    _hudLabel.text = [NSString stringWithFormat:@"偏移 %+.1fs", _currentOffset];
}

- (void)hideHud {
    [UIView animateWithDuration:0.2 animations:^{
        self->_hudCapsule.alpha = 0;
    }];
}

#pragma mark - 显示动画

- (void)fadeIn {
    if (self.alpha > 0.9) return;
    [UIView animateWithDuration:0.25 animations:^{ self.alpha = 1; }];
}

#pragma mark - 布局

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat base = [LFPreferences shared].fontSize;
    // 三段歌词垂直分布
    CGFloat y = 0;
    _prevLabel.frame = CGRectMake(16, y, w - 32, base * 1.2);
    y += base * 1.3;
    _currentLabel.frame = CGRectMake(16, y, w - 32, base * 1.4);
    y += base * 1.5;
    if ([LFPreferences shared].showTranslation) {
        _transLabel.frame = CGRectMake(16, y, w - 32, base * 0.9);
        y += base * 1.0;
    } else {
        _transLabel.frame = CGRectZero;
    }
    _nextLabel.frame = CGRectMake(16, y, w - 32, base * 1.2);
}

@end
