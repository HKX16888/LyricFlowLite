#import "LFLyricRow.h"

static inline CGFloat LFRound(CGFloat v) { return floor(v + 0.5); }

static id LFMakeBlurFilter(CGFloat radius) {
    Class filterClass = NSClassFromString(@"CAFilter");
    if (!filterClass) return nil;
    SEL sel = NSSelectorFromString(@"filterWithName:");
    if (![filterClass respondsToSelector:sel]) return nil;
    IMP imp = [filterClass methodForSelector:sel];
    id (*fn)(id, SEL, NSString *) = (void *)imp;
    id filter = fn(filterClass, sel, @"gaussianBlur");
    if (!filter) return nil;
    @try {
        [filter setValue:@(radius) forKey:@"inputRadius"];
    } @catch (__unused NSException *e) {
        return nil;
    }
    return filter;
}


@implementation LFLyricRow {
    UIView *_scaleContainer;
    UILabel *_baseLabel;
    UILabel *_sweepLabel;
    UILabel *_translationLabel;
    CALayer *_sweepMask;

    UIFont *_mainFont;
    UIFont *_transFont;
    NSString *_baseText;
    NSString *_transText;

    CGFloat _textWidth;
    CGFloat _mainHeight;
    CGFloat _transHeight;
    CGFloat _spacing;
    CGFloat _inset;

    NSInteger _appliedMode;
    LFPalette *_palette;
    NSInteger _lastDistance;
    BOOL _hasDistance;

    BOOL _karaokeActive;
    CGFloat _karaokeProgress;
}

- (instancetype)initWithLine:(LFLyricLine *)line rowIndex:(NSInteger)rowIndex {
    if ((self = [super initWithFrame:CGRectZero])) {
        _line = line;
        _rowIndex = rowIndex;
        _lastDistance = NSNotFound;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;

        _scaleContainer = [UIView new];
        _scaleContainer.backgroundColor = [UIColor clearColor];
        _scaleContainer.layer.anchorPoint = CGPointMake(0.5, 0.5);
        [self addSubview:_scaleContainer];

        _baseLabel = [UILabel new];
        _baseLabel.numberOfLines = 0;
        _baseLabel.lineBreakMode = NSLineBreakByWordWrapping;
        _baseLabel.backgroundColor = [UIColor clearColor];
        [_scaleContainer addSubview:_baseLabel];

        _sweepLabel = [UILabel new];
        _sweepLabel.numberOfLines = 0;
        _sweepLabel.lineBreakMode = NSLineBreakByWordWrapping;
        _sweepLabel.backgroundColor = [UIColor clearColor];
        [_scaleContainer addSubview:_sweepLabel];

        _sweepMask = [CALayer layer];
        _sweepMask.backgroundColor = [UIColor whiteColor].CGColor;
        _sweepLabel.layer.mask = _sweepMask;

        _translationLabel = [UILabel new];
        _translationLabel.numberOfLines = 1;
        _translationLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _translationLabel.backgroundColor = [UIColor clearColor];
        [_scaleContainer addSubview:_translationLabel];

        _baseText = line.text ?: @"";
        _transText = line.translation;
    }
    return self;
}

#pragma mark - 字体

- (CGFloat)mainFontSizeForMode:(NSInteger)mode prefs:(LFPreferences *)prefs {
    CGFloat base;
    switch (mode) {
        case 2:  base = 24.0; break;
        case 3:  base = 20.5; break;
        default: base = 24.5; break;
    }
    return LFRound(base * prefs.lyricFontScale);
}

- (CGFloat)translationFontSizeForPrefs:(LFPreferences *)prefs {
    return LFRound(14.0 * prefs.lyricFontScale);
}

#pragma mark - 排版

- (CGFloat)layoutForWidth:(CGFloat)width
                     mode:(NSInteger)mode
                    prefs:(LFPreferences *)prefs
                  palette:(LFPalette *)palette {
    _appliedMode = mode;
    _inset = (mode == 2) ? 24.0 : 26.0;
    _spacing = (mode == 3) ? 7.0 : 10.0;
    _textWidth = MAX(40.0, width - _inset * 2);

    // 1.4.1 每行用同一套字体（靠缩放/透明度做层次），这样行高恒定，滚动不会跳
    _mainFont = [UIFont systemFontOfSize:[self mainFontSizeForMode:mode prefs:prefs]
                                  weight:UIFontWeightSemibold];
    _transFont = [UIFont systemFontOfSize:[self translationFontSizeForPrefs:prefs]
                                   weight:UIFontWeightRegular];

    NSTextAlignment align = [self alignmentForMode:mode];
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.alignment = align;
    ps.lineBreakMode = NSLineBreakByWordWrapping;
    ps.lineSpacing = 0;

    NSDictionary *mainAttrs = @{ NSFontAttributeName: _mainFont,
                                 NSParagraphStyleAttributeName: ps };
    _baseLabel.attributedText = [[NSAttributedString alloc] initWithString:_baseText attributes:mainAttrs];
    _sweepLabel.attributedText = [[NSAttributedString alloc] initWithString:_baseText attributes:mainAttrs];

    CGRect mainRect = [_baseText boundingRectWithSize:CGSizeMake(_textWidth, CGFLOAT_MAX)
                                              options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                           attributes:mainAttrs
                                              context:nil];
    _mainHeight = ceil(mainRect.size.height);
    if (_mainHeight < 1) _mainHeight = ceil(_mainFont.lineHeight);

    _transHeight = 0;
    BOOL hasTrans = prefs.showTranslation && _transText.length > 0;
    if (hasTrans) {
        NSDictionary *tAttrs = @{ NSFontAttributeName: _transFont,
                                  NSParagraphStyleAttributeName: ps };
        CGRect tr = [_transText boundingRectWithSize:CGSizeMake(_textWidth, CGFLOAT_MAX)
                                             options:NSStringDrawingUsesLineFragmentOrigin
                                          attributes:tAttrs
                                             context:nil];
        _transHeight = ceil(tr.size.height);
    }

    CGFloat rowH = _spacing * 2 + _mainHeight + (hasTrans ? 4 + _transHeight : 0);
    _rowHeight = rowH;
    self.frame = CGRectMake(self.frame.origin.x, self.frame.origin.y, width, rowH);
    _scaleContainer.frame = CGRectMake(0, 0, width, rowH);

    _baseLabel.frame = CGRectMake(_inset, _spacing, _textWidth, _mainHeight);
    _sweepLabel.frame = _baseLabel.frame;
    _translationLabel.frame = CGRectMake(_inset, _spacing + _mainHeight + 4, _textWidth, _transHeight);
    _translationLabel.hidden = !hasTrans;

    [self applyPalette:palette mode:mode prefs:prefs];
    [self updateSweepMaskFrame];
    return rowH;
}

- (NSTextAlignment)alignmentForMode:(NSInteger)mode {
    if (mode == 2) {
        if ([_line respondsToSelector:NSSelectorFromString(@"isDuetRight")]) {
            // 1.4.1 的对唱模式：对唱歌词右对齐（以括号/角色前缀判断）
        }
        BOOL duet = [self isDuetRightLine];
        if (duet && [LFPreferences shared].duetRightAlign) return NSTextAlignmentRight;
        return NSTextAlignmentLeft;
    }
    return NSTextAlignmentCenter;
}

- (BOOL)isDuetRightLine {
    // 简易对唱判定：行首带 "(" "（" 或含 "：" 的双人对唱写法
    NSString *t = _baseText;
    if (!t.length) return NO;
    unichar c = [t characterAtIndex:0];
    return (c == '(' || c == 0xFF08);
}

#pragma mark - 配色

- (void)applyPalette:(LFPalette *)palette mode:(NSInteger)mode prefs:(LFPreferences *)prefs {
    if (!palette) palette = _palette ?: [LFPalette defaultPalette];
    _palette = palette;

    BOOL active = (_lastDistance == 0);
    BOOL karaoke = active && prefs.karaokeWordSweep && _line.words.count > 1 && _baseText.length > 0;

    // 当前行亮色；非当前行 dim
    if (active && !karaoke) {
        _baseLabel.textColor = palette.activeColor;
    } else {
        _baseLabel.textColor = palette.inactiveColor;
    }
    _sweepLabel.textColor = palette.activeColor;
    _sweepLabel.hidden = !karaoke;
    _translationLabel.textColor = palette.translationColor;
    _translationLabel.font = _transFont;
    _translationLabel.alpha = active ? 0.92 : 0.55;

    // 文字描边阴影，保证浅色壁纸上也看得清
    for (UILabel *l in @[_baseLabel, _sweepLabel, _translationLabel]) {
        l.layer.shadowColor = palette.glowColor.CGColor;
        l.layer.shadowOffset = CGSizeMake(0, 0.5);
        l.layer.shadowRadius = 3.0;
        l.layer.shadowOpacity = 0.85;
        l.layer.masksToBounds = NO;
    }

    [self updateSweepMaskFrame];
}

#pragma mark - 距离衰减（1.4.1 原表）

- (void)distanceValues:(NSInteger)distance
                  mode:(NSInteger)mode
                 scale:(CGFloat *)outScale
                 alpha:(CGFloat *)outAlpha
                 blur:(CGFloat *)outBlur {
    NSInteger d = distance;
    if (d > 3) d = 3;
    CGFloat scale = 1.0, alpha = 1.0, blur = 0.0;
    if (mode == 2) {
        switch (d) {
            case 0: scale = 1.02; alpha = 1.00; break;
            case 1: scale = 0.96; alpha = 0.66; break;
            case 2: scale = 0.94; alpha = 0.46; break;
            default: scale = 0.92; alpha = 0.28; break;
        }
    } else if (mode == 3) {
        switch (d) {
            case 0: scale = 1.04; alpha = 1.00; blur = 0.0; break;
            case 1: scale = 0.94; alpha = 0.66; blur = 1.6; break;
            case 2: scale = 0.90; alpha = 0.44; blur = 2.8; break;
            default: scale = 0.88; alpha = 0.24; blur = 2.8; break;
        }
    } else {
        switch (d) {
            case 0: scale = 1.00; alpha = 1.00; blur = 0.0; break;
            case 1: scale = 0.90; alpha = 0.62; blur = 1.6; break;
            case 2: scale = 0.85; alpha = 0.40; blur = 2.8; break;
            default: scale = 0.82; alpha = 0.24; blur = 4.0; break;
        }
    }
    if (outScale) *outScale = scale;
    if (outAlpha) *outAlpha = alpha;
    if (outBlur) *outBlur = blur;
}

- (void)updateDistance:(NSInteger)distance
                  mode:(NSInteger)mode
                 prefs:(LFPreferences *)prefs
              animated:(BOOL)animated {
    NSInteger d = labs((long)distance);
    BOOL activeChanged = (_lastDistance != 0 && d == 0) || (_lastDistance == 0 && d != 0);
    _lastDistance = d;
    _hasDistance = YES;

    CGFloat scale, alpha, blur;
    [self distanceValues:d mode:mode scale:&scale alpha:&alpha blur:&blur];
    if (!prefs.depthBlurEnabled) blur = 0;

    // 激活行换了 → 只换配色（行高不变，避免滚动跳位）
    if (activeChanged) {
        [self applyPalette:_palette mode:mode prefs:prefs];
    }

    CGAffineTransform tr = CGAffineTransformMakeScale(scale, scale);
    void (^apply)(void) = ^{
        self->_scaleContainer.transform = tr;
        self->_scaleContainer.alpha = alpha;
    };
    if (animated) {
        [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseOut
                         animations:apply completion:nil];
    } else {
        apply();
    }

    [self applyBlurRadius:blur];
}

- (void)applyBlurRadius:(CGFloat)radius {
    static BOOL filtersUnavailable = NO;
    if (filtersUnavailable) return;

    if (radius <= 0.05) {
        @try {
            _scaleContainer.layer.filters = nil;
            _scaleContainer.layer.shouldRasterize = NO;
        } @catch (__unused NSException *e) {}
        return;
    }
    id filter = LFMakeBlurFilter(radius);
    if (!filter) { filtersUnavailable = YES; return; }
    @try {
        _scaleContainer.layer.filters = @[filter];
        _scaleContainer.layer.shouldRasterize = YES;
        _scaleContainer.layer.rasterizationScale = [UIScreen mainScreen].scale;
    } @catch (__unused NSException *e) {
        filtersUnavailable = YES;
    }
}

#pragma mark - 卡拉OK

- (CGFloat)progressForTime:(NSTimeInterval)rowTime {
    NSArray<LFLyricWord *> *words = _line.words;
    NSUInteger total = _baseText.length;
    if (!words.count || total == 0) return 0;

    // 用逐字时间把「字符数」映射成进度，字间用线性插值，视觉上是连续扫光
    NSUInteger cumulative = 0;
    CGFloat progress = 0;
    for (NSUInteger i = 0; i < words.count; i++) {
        LFLyricWord *w = words[i];
        NSUInteger len = MAX((NSUInteger)1, w.text.length);
        CGFloat frac = 0;
        if (i + 1 < words.count) {
            NSTimeInterval start = w.time;
            NSTimeInterval end = words[i + 1].time;
            if (rowTime >= end) frac = 1.0;
            else if (rowTime <= start) frac = 0.0;
            else if (end > start) frac = (rowTime - start) / (end - start);
        } else {
            NSTimeInterval start = w.time;
            NSTimeInterval end = start + MAX(w.duration, 0.3);
            if (rowTime >= end) frac = 1.0;
            else if (rowTime <= start) frac = 0.0;
            else frac = (rowTime - start) / MAX(end - start, 0.001);
        }
        progress = (CGFloat)(cumulative + len * frac) / (CGFloat)total;
        cumulative += len;
        if (frac < 1.0) break;
    }
    if (cumulative >= total) progress = 1.0;
    return MIN(MAX(progress, 0.0), 1.0);
}

- (void)updateKaraokeProgress:(CGFloat)progress
                       active:(BOOL)active
                         mode:(NSInteger)mode
                        prefs:(LFPreferences *)prefs {
    BOOL karaoke = active && prefs.karaokeWordSweep && _line.words.count > 1;
    _karaokeActive = karaoke;
    _karaokeProgress = progress;

    if (!karaoke) {
        if (_sweepLabel.hidden == NO) {
            _sweepLabel.hidden = YES;
        }
        if (active) _baseLabel.textColor = (_palette ?: [LFPalette defaultPalette]).activeColor;
        return;
    }
    if (_sweepLabel.hidden) _sweepLabel.hidden = NO;
    [self updateSweepMaskFrame];
}

- (void)updateSweepMaskFrame {
    if (_sweepLabel.hidden) {
        _sweepMask.frame = CGRectZero;
        return;
    }
    CGFloat progress = _karaokeActive ? _karaokeProgress : 1.0;
    CGRect b = _sweepLabel.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _sweepMask.frame = CGRectMake(0, 0, b.size.width * progress, b.size.height);
    [CATransaction commit];
}

- (void)updateKaraokeAtTime:(NSTimeInterval)rowTime
                     active:(BOOL)active
                       mode:(NSInteger)mode
                      prefs:(LFPreferences *)prefs {
    CGFloat p = [self progressForTime:rowTime];
    [self updateKaraokeProgress:p active:active mode:mode prefs:prefs];
}

- (BOOL)isActiveStyle {
    return _lastDistance == 0;
}

@end
