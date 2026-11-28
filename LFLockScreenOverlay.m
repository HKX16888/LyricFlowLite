#import "LFLockScreenOverlay.h"
#import "LFPreferences.h"

static const NSInteger kRowCount = 5;   // 显示 5 行歌词（当前行居中）

@interface LFLockScreenOverlay () <UIGestureRecognizerDelegate>

@property (nonatomic, strong) LFLyricTrack *track;
@property (nonatomic, strong) NSMutableArray<UILabel *> *rowLabels;  // 5 行歌词
@property (nonatomic, strong) UILabel *transLabel;                   // 当前行翻译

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

        [self buildRows];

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
    for (UILabel *l in self.rowLabels) {
        if (CGRectContainsPoint(l.frame, point)) return self;
    }
    if (CGRectContainsPoint(self.transLabel.frame, point)) return self;
    return nil;
}

- (void)buildRows {
    _rowLabels = [NSMutableArray arrayWithCapacity:kRowCount];
    for (int i = 0; i < kRowCount; i++) {
        UILabel *l = [UILabel new];
        l.textColor = [UIColor whiteColor];
        l.textAlignment = NSTextAlignmentCenter;
        l.numberOfLines = 0;
        l.lineBreakMode = NSLineBreakByWordWrapping;
        l.layer.shadowColor = [UIColor blackColor].CGColor;
        l.layer.shadowOffset = CGSizeMake(0, 0.5);
        l.layer.shadowRadius = 2;
        l.layer.shadowOpacity = 0.5;
        [self addSubview:l];
        [_rowLabels addObject:l];
    }

    _transLabel = [UILabel new];
    _transLabel.textColor = [UIColor whiteColor];
    _transLabel.textAlignment = NSTextAlignmentCenter;
    _transLabel.numberOfLines = 1;
    _transLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _transLabel.layer.shadowColor = [UIColor blackColor].CGColor;
    _transLabel.layer.shadowOffset = CGSizeMake(0, 0.5);
    _transLabel.layer.shadowRadius = 2;
    _transLabel.layer.shadowOpacity = 0.5;
    [self addSubview:_transLabel];
}

#pragma mark - 景深参数

- (CGFloat)fontSizeForDepth:(NSInteger)depth {
    CGFloat base = [LFPreferences shared].fontSize;
    switch (depth) {
        case 0: return base;
        case 1: return base * 0.72;
        case 2: return base * 0.56;
        default: return base * 0.5;
    }
}

- (CGFloat)alphaForDepth:(NSInteger)depth {
    switch (depth) {
        case 0: return 1.0;
        case 1: return 0.42;
        case 2: return 0.18;
        default: return 0.12;
    }
}

#pragma mark - 数据

- (void)setLyricTrack:(LFLyricTrack *)track {
    _track = track;
    _currentIndex = NSNotFound;
    _lastTime = 0;
    if (track && track.lines.count) {
        _currentIndex = 0;
        [self refreshRowsAnimated:NO];
        [self fadeIn];
    } else {
        [self clear];
    }
}

- (void)clear {
    _track = nil;
    self.alpha = 0;
    for (UILabel *l in self.rowLabels) l.text = nil;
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
        [self refreshRowsAnimated:YES];
    }
    [self updateKaraokeAtTime:time];
}

/// 填充 5 行文字 + 翻译，可选动画滚动
- (void)refreshRowsAnimated:(BOOL)animated {
    NSArray<LFLyricLine *> *lines = self.track.lines;
    if (!lines.count) return;
    NSInteger i = _currentIndex;

    void (^apply)(void) = ^{
        for (int r = 0; r < kRowCount; r++) {
            NSInteger lineIdx = i + (r - 2);   // 位置 r 对应歌词行：r=2 是当前行
            UILabel *l = self.rowLabels[r];
            if (lineIdx >= 0 && lineIdx < lines.count) {
                l.text = lines[lineIdx].text;
            } else {
                l.text = nil;
            }
        }
        if ([LFPreferences shared].showTranslation) {
            self.transLabel.text = lines[i].translation;
        } else {
            self.transLabel.text = nil;
        }
        [self layoutRows];
    };

    if (animated) {
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseOut
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)updateKaraokeAtTime:(NSTimeInterval)time {
    NSArray<LFLyricLine *> *lines = self.track.lines;
    if (_currentIndex < 0 || _currentIndex >= lines.count) return;
    LFLyricLine *line = lines[_currentIndex];
    UILabel *current = self.rowLabels[2];   // 当前行在中间
    if (!line.words.count || ![LFPreferences shared].karaokeEnabled) {
        current.attributedText = nil;
        current.text = line.text;
        return;
    }
    NSTimeInterval rowTime = time - line.time;
    NSInteger sungCount = 0;
    for (LFLyricWord *w in line.words) {
        if (w.time <= rowTime) sungCount++;
    }
    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:line.text];
    UIColor *done = [UIColor colorWithWhite:1.0 alpha:1.0];
    UIColor *todo = [UIColor colorWithWhite:1.0 alpha:0.35];
    [as addAttribute:NSForegroundColorAttributeName value:done range:NSMakeRange(0, MIN(sungCount, line.text.length))];
    [as addAttribute:NSForegroundColorAttributeName value:todo range:NSMakeRange(MIN(sungCount, line.text.length), MAX(0, (NSInteger)line.text.length - sungCount))];
    current.attributedText = as;
}

#pragma mark - 长按偏移（带开关）

- (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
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

- (void)layoutRows {
    CGFloat w = self.bounds.size.width;
    CGFloat base = [LFPreferences shared].fontSize;
    CGFloat rowH = base * 1.45;
    CGFloat centerY = self.bounds.size.height / 2;

    for (int r = 0; r < kRowCount; r++) {
        NSInteger depth = r > 2 ? (r - 2) : (2 - r);   // r=2 是当前行（深度 0）
        UILabel *l = self.rowLabels[r];
        l.font = [UIFont systemFontOfSize:[self fontSizeForDepth:depth]
                                   weight:(depth == 0 ? UIFontWeightSemibold : UIFontWeightRegular)];
        l.alpha = [self alphaForDepth:depth];
        CGFloat y = centerY + (r - 2) * rowH - rowH / 2;
        l.frame = CGRectMake(16, y, w - 32, rowH);
    }

    // 翻译紧贴当前行下方
    CGFloat transY = centerY + rowH * 0.5;
    self.transLabel.frame = CGRectMake(16, transY, w - 32, base * 0.7);
    self.transLabel.font = [UIFont systemFontOfSize:base * 0.56 weight:UIFontWeightRegular];
    self.transLabel.alpha = 0.65;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutRows];
}

@end
