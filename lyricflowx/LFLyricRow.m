#import "LFLyricRow.h"

static inline CGFloat LFRound(CGFloat v) { return floor(v + 0.5); }

// CAFilter 实例很贵。之前的写法是每个非当前行每帧新建一个，
// 50 行 × 每秒 10 次 = 每秒 500 个，SpringBoard 直接被拖到掉帧、甚至被系统杀掉。
// 现在每行自己缓存一个，半径变了才重建。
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
    CGFloat _inset;
    CGFloat _vpad;

    NSInteger _appliedMode;
    LFPalette *_palette;
    NSInteger _lastDistance;
    BOOL _hasDistance;
    /// 这一行现在是不是按「当前行」上色（白色高光 + 显示翻译 + 扫光）。
    /// 和「距离 0」分开记：用户手动翻歌词时，屏幕中心那一行虽然距离是 0（景深最清楚），
    /// 但它并不是正在唱的那句，不能跟着换成高光样式 —— 否则快速滑动时每换一个中心行，
    /// 颜色和翻译就闪一下，整块歌词像在乱抖。
    BOOL _paletteActive;

    id _blurFilter;
    CGFloat _appliedRadius;
    CGFloat _appliedScale;

    BOOL _karaokeActive;
    CGFloat _karaokeProgress;
    /// 文字实际占的宽度，以及在标签框内的左边距。
    /// 遮罩要「只盖住字」——居中排版时标签是整行宽、文字两边有空白，
    /// 遮罩若按框宽从左缘长起，前一大段时间里字还没被碰到，看起来就是扫光延迟、对不上节奏。
    CGFloat _sweepTextW;
    CGFloat _sweepTextX;
    /// 每个字形簇在标签里的左边缘 x（相对文字起点），最后一项是整行文字的右边缘。
    /// 1.4.1 就是这么干的：它用 NSLayoutManager + wordRanges 缓存逐字位置，
    /// 再用 CAShapeLayer 当遮罩。我们这里只借它的位置表，遮罩仍旧用一个矩形 ——
    /// 关键差别是「边缘落在字与字之间」，而不是「字数百分比 × 整行宽度」。
    NSArray<NSNumber *> *_glyphEdges;
    BOOL _collapsed;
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

        // 单行 + 自动缩字号：这样每行高度恒等，滚动永远不会跳位，
        // 长句会自动缩小而不是折行把排版撑乱。
        _baseLabel = [UILabel new];
        _baseLabel.numberOfLines = 1;
        _baseLabel.adjustsFontSizeToFitWidth = YES;
        _baseLabel.minimumScaleFactor = 0.5;   // 长句再让一点，别把字裁掉
        _baseLabel.lineBreakMode = NSLineBreakByClipping;
        _baseLabel.backgroundColor = [UIColor clearColor];
        [_scaleContainer addSubview:_baseLabel];

        _sweepLabel = [UILabel new];
        _sweepLabel.numberOfLines = 1;
        _sweepLabel.adjustsFontSizeToFitWidth = YES;
        _sweepLabel.minimumScaleFactor = 0.5;
        _sweepLabel.lineBreakMode = NSLineBreakByClipping;
        _sweepLabel.backgroundColor = [UIColor clearColor];
        [_scaleContainer addSubview:_sweepLabel];

        _sweepMask = [CALayer layer];
        _sweepMask.backgroundColor = [UIColor whiteColor].CGColor;
        _sweepLabel.layer.mask = _sweepMask;

        _translationLabel = [UILabel new];
        _translationLabel.numberOfLines = 1;
        _translationLabel.adjustsFontSizeToFitWidth = YES;
        _translationLabel.minimumScaleFactor = 0.7;
        _translationLabel.lineBreakMode = NSLineBreakByClipping;
        _translationLabel.backgroundColor = [UIColor clearColor];
        [_scaleContainer addSubview:_translationLabel];

        _baseText = line.text ?: @"";
        _transText = line.translation;
    }
    return self;
}

#pragma mark - 字体

// 三种排版 = 三种不同的「气质」，字号刻意控制在让 13 个汉字能排成一行
- (CGFloat)baseFontSizeForMode:(NSInteger)mode {
    switch (mode) {
        case 2:  return 21.5;   // 左对齐卡拉OK + 双语：稍小一点，双语更协调
        case 3:  return 22.5;   // ColorFlow
        default: return 22.5;   // 居中景深
    }
}

- (CGFloat)translationFontSizeForMode:(NSInteger)mode prefs:(LFPreferences *)prefs {
    CGFloat base = (mode == 2) ? 14.0 : 14.5;
    return LFRound(base * prefs.lyricFontScale);
}

- (CGFloat)verticalPaddingForMode:(NSInteger)mode {
    switch (mode) {
        case 2:  return 10.0;
        case 3:  return 11.0;
        default: return 12.0;
    }
}

- (CGFloat)horizontalInsetForMode:(NSInteger)mode {
    switch (mode) {
        case 2:  return 34.0;   // 左对齐要留出呼吸感
        default: return 30.0;
    }
}

#pragma mark - 排版

- (CGFloat)layoutForWidth:(CGFloat)width
                     mode:(NSInteger)mode
                    prefs:(LFPreferences *)prefs
                  palette:(LFPalette *)palette {
    _appliedMode = mode;
    _inset = [self horizontalInsetForMode:mode];
    // 行高 = vpad*2 + 字高，所以相邻两行之间的空隙正是 vpad*2。
    // 用户调「行距」时把增量摊成上下各一半，加出来的就是两行之间那点空隙。
    CGFloat baseVpad = [self verticalPaddingForMode:mode];
    _vpad = MAX(2.0, baseVpad + prefs.lyricLineSpacing * 0.5);
    _textWidth = MAX(80.0, width - _inset * 2);

    CGFloat fs = LFRound([self baseFontSizeForMode:mode] * prefs.lyricFontScale);
    // 字体族与字重都来自设置。翻译行比正文细一档：正文 600（半粗）时翻译是 400（常规），
    // 正文调到 300 时翻译就停在 300 —— 再往下减会变纤细到发虚。
    _mainFont = [LFPreferences lyricFontOfSize:fs weight:prefs.lyricFontWeight];
    _transFont = [LFPreferences lyricFontOfSize:[self translationFontSizeForMode:mode prefs:prefs]
                                        weight:MAX(300.0, (CGFloat)prefs.lyricFontWeight - 200.0)];

    NSTextAlignment align = [self alignmentForMode:mode];
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.alignment = align;
    ps.lineBreakMode = NSLineBreakByClipping;

    NSDictionary *mainAttrs = @{ NSFontAttributeName: _mainFont,
                                 NSParagraphStyleAttributeName: ps };
    _baseLabel.attributedText = [[NSAttributedString alloc] initWithString:_baseText attributes:mainAttrs];
    _sweepLabel.attributedText = [[NSAttributedString alloc] initWithString:_baseText attributes:mainAttrs];

    // 高度只取一行字高，不随文字长短变化
    _mainHeight = ceil(_mainFont.lineHeight);

    BOOL showTrans = prefs.showTranslation;
    _transHeight = showTrans ? ceil(_transFont.lineHeight) : 0;

    CGFloat rowH = _vpad * 2 + _mainHeight + (showTrans ? 4 + _transHeight : 0);
    _rowHeight = rowH;

    // ⚠️ 关键修复：容器身上带着 scale 变换时去设 frame，UIKit 会按变换做反向换算，
    // 把容器撑成 width/scale 宽、整体向左偏（越小越偏）—— 于是"居中"的歌词
    // 越往下滚越往左飘，左对齐时第一两个字直接被推出可视区。
    // 所以先归零变换、按干净坐标摆好，再把缩放加回去。
    _scaleContainer.transform = CGAffineTransformIdentity;
    self.frame = CGRectMake(self.frame.origin.x, self.frame.origin.y, width, rowH);
    _scaleContainer.frame = CGRectMake(0, 0, width, rowH);

    _baseLabel.frame = CGRectMake(_inset, _vpad, _textWidth, _mainHeight);
    _sweepLabel.frame = _baseLabel.frame;

    // 量出每个字在标签里的确切位置：扫光的边缘按这张表走，
    // 中英混排、带标点的句子才不会和正在唱的字错开。
    [self rebuildGlyphEdgesWithAlignment:align];
    _translationLabel.frame = CGRectMake(_inset, _vpad + _mainHeight + 4, _textWidth, _transHeight);
    _translationLabel.font = _transFont;
    _translationLabel.text = _transText;

    CGFloat keep = (_appliedScale > 0.01) ? _appliedScale : 1.0;
    _scaleContainer.transform = CGAffineTransformMakeScale(keep, keep);

    [self applyPalette:palette mode:mode prefs:prefs];
    [self updateSweepMaskFrame];
    return rowH;
}

#pragma mark - 逐字位置（扫光用）

/// 用 TextKit 量出每个字形簇在标签里的横向位置，缓存成一张表。
/// 只在排版时算一次（10Hz 的扫光只查表，不重复排版）。
- (void)rebuildGlyphEdgesWithAlignment:(NSTextAlignment)align {
    _glyphEdges = nil;
    _sweepTextW = _textWidth;
    _sweepTextX = 0.0;

    NSAttributedString *as = _baseLabel.attributedText;
    if (!_baseText.length || as.length == 0) return;

    NSTextStorage *ts = [[NSTextStorage alloc] initWithAttributedString:as];
    NSLayoutManager *lm = [NSLayoutManager new];
    [ts addLayoutManager:lm];

    NSTextContainer *tc = [[NSTextContainer alloc] initWithSize:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];
    tc.lineFragmentPadding = 0.0;      // UILabel 左右没有额外的文字内边距
    tc.maximumNumberOfLines = 1;
    tc.lineBreakMode = NSLineBreakByClipping;
    [lm addTextContainer:tc];
    [lm ensureLayoutForTextContainer:tc];

    CGFloat layoutW = [lm usedRectForTextContainer:tc].size.width;
    if (!isfinite(layoutW) || layoutW <= 1.0) return;

    // 标签开了 adjustsFontSizeToFitWidth：超宽时 UILabel 会整行等比缩字。
    // 不跟着缩的话，边缘会越走越靠前，长句后半段就对不上了。
    CGFloat scale = (layoutW > _textWidth && _textWidth > 1.0) ? (_textWidth / layoutW) : 1.0;

    NSMutableArray<NSNumber *> *edges = [NSMutableArray array];
    NSUInteger i = 0, len = _baseText.length;
    while (i < len) {
        NSRange cr = [_baseText rangeOfComposedCharacterSequenceAtIndex:i];
        NSRange gr = [lm glyphRangeForCharacterRange:cr actualCharacterRange:NULL];
        CGFloat x = 0.0;
        if (gr.length > 0) {
            CGRect r = [lm boundingRectForGlyphRange:gr inTextContainer:tc];
            if (isfinite(r.origin.x)) x = r.origin.x;
        }
        [edges addObject:@(MAX(0.0, x * scale))];
        i = NSMaxRange(cr);
    }
    // 最后补一个「整行右边缘」，保证进度 100% 时最后一个字也被完整点亮
    [edges addObject:@(MIN(layoutW * scale, _textWidth))];

    CGFloat tw = MIN(layoutW * scale, _textWidth);
    if (!isfinite(tw) || tw < 1.0) return;

    _glyphEdges = edges;
    _sweepTextW = tw;

    CGFloat tx = 0.0;
    if (align == NSTextAlignmentCenter) {
        tx = (_textWidth - tw) / 2.0;
    } else if (align == NSTextAlignmentRight) {
        tx = _textWidth - tw;
    }
    _sweepTextX = MAX(0.0, tx);
}

/// 把「唱到第几个字」（0~1）换算成遮罩右缘的 x。
/// 段内线性插值 —— 一个字的时长里边缘也在走，看着是连续推进；
/// 但每个字的边界一定落在真实字距上，不会跑到半个字中间去。
- (CGFloat)sweepEdgeXForProgress:(CGFloat)progress {
    if (!isfinite(progress)) progress = 0.0;
    progress = MIN(MAX(progress, 0.0), 1.0);

    NSUInteger n = _glyphEdges.count;
    if (n < 2) return _sweepTextW * progress;
    if (progress <= 0.0) return 0.0;
    if (progress >= 1.0) return _sweepTextW;

    CGFloat units = (CGFloat)(n - 1);       // 字（字形簇）的个数
    CGFloat pos = progress * units;
    NSUInteger i = (NSUInteger)floor(pos);
    if (i >= n - 1) return _sweepTextW;

    CGFloat frac = pos - (CGFloat)i;
    CGFloat a = _glyphEdges[i].doubleValue;
    CGFloat b = _glyphEdges[i + 1].doubleValue;
    CGFloat x = a + (b - a) * frac;
    if (!isfinite(x)) return 0.0;
    return MIN(MAX(x, 0.0), _sweepTextW);
}

- (NSTextAlignment)alignmentForMode:(NSInteger)mode {
    if (mode == 2) {
        BOOL duet = [self isDuetRightLine];
        if (duet && [LFPreferences shared].duetRightAlign) return NSTextAlignmentRight;
        return NSTextAlignmentLeft;
    }
    return NSTextAlignmentCenter;
}

- (BOOL)isDuetRightLine {
    // 对唱行：行首是 "(" / "（" ，或含 "：" 的双人写法
    NSString *t = _baseText;
    if (!t.length) return NO;
    unichar c = [t characterAtIndex:0];
    if (c == '(' || c == 0xFF08) return YES;
    return [t containsString:@"："] || [t containsString:@":"];
}

#pragma mark - 配色

- (void)applyPalette:(LFPalette *)palette mode:(NSInteger)mode prefs:(LFPreferences *)prefs {
    // 颜色默认一律纯白。
    // 之前是从封面上「最鲜艳的那个像素」取色（LFPalette），换一首歌就换一个色 ——
    // 红灯罩就是红的、树叶就是绿的，看起来完全像随机。想要跟着封面走再去设置里打开。
    if (![prefs followArtworkColor]) {
        palette = [LFPalette defaultPalette];
    } else if (!palette) {
        palette = _palette ?: [LFPalette defaultPalette];
    }
    _palette = palette;

    BOOL active = _paletteActive;
    BOOL karaoke = active && prefs.karaokeWordSweep && _line.words.count > 1 && _baseText.length > 0;

    if (active && !karaoke) {
        _baseLabel.textColor = palette.activeColor;
    } else {
        _baseLabel.textColor = palette.inactiveColor;
    }
    _sweepLabel.textColor = palette.activeColor;
    _sweepLabel.hidden = !karaoke;

    // 翻译只在当前行显示，其余行留空占位 —— 画面干净，行高还不变
    _translationLabel.textColor = palette.translationColor;
    _translationLabel.alpha = 0.82;
    _translationLabel.hidden = !(active && prefs.showTranslation && _transText.length > 0);

    // —— 发光 ——
    // 1.4.1 的当前行是「亮起来」的：字的外面一圈同色柔光，像发光字；
    // 我们之前所有行只打了一圈黑色投影（那是为了压住浅色壁纸），所以白字就是实心白，
    // 放在深色背景上显得又平又硬。现在分三种情况：
    //   · 当前行（无扫光）：自身颜色的柔光，radius 8
    //   · 当前行（卡拉OK）：由扫光层负责发光；底层暗字只留一点点黑边保证可读
    //   · 其它行：还是原来的淡黑投影
    UIColor *softGlow = [palette.activeColor colorWithAlphaComponent:0.90];
    UIColor *darkShadow = palette.glowColor;

    _baseLabel.layer.masksToBounds = NO;
    _sweepLabel.layer.masksToBounds = NO;
    _translationLabel.layer.masksToBounds = NO;

    if (karaoke) {
        // 底层也带一点同样的光：整句因此有一圈连续的光晕，
        // 扫光层被自己的遮罩在边界上切一刀时，不会露出一条「断掉」的黑缝，
        // 只是唱到的地方更亮一点。
        _baseLabel.layer.shadowColor = softGlow.CGColor;
        _baseLabel.layer.shadowOffset = CGSizeZero;
        _baseLabel.layer.shadowRadius = 8.0;
        _baseLabel.layer.shadowOpacity = 0.55;

        _sweepLabel.layer.shadowColor = softGlow.CGColor;
        _sweepLabel.layer.shadowOffset = CGSizeZero;
        _sweepLabel.layer.shadowRadius = 8.0;
        _sweepLabel.layer.shadowOpacity = 0.95;
    } else if (active) {
        _baseLabel.layer.shadowColor = softGlow.CGColor;
        _baseLabel.layer.shadowOffset = CGSizeZero;
        _baseLabel.layer.shadowRadius = 8.0;
        _baseLabel.layer.shadowOpacity = 0.95;

        _sweepLabel.layer.shadowOpacity = 0.0;
    } else {
        _baseLabel.layer.shadowColor = darkShadow.CGColor;
        _baseLabel.layer.shadowOffset = CGSizeMake(0, 0.5);
        _baseLabel.layer.shadowRadius = 3.5;
        _baseLabel.layer.shadowOpacity = 0.85;

        _sweepLabel.layer.shadowOpacity = 0.0;
    }

    _translationLabel.layer.shadowColor = darkShadow.CGColor;
    _translationLabel.layer.shadowOffset = CGSizeMake(0, 0.5);
    _translationLabel.layer.shadowRadius = 3.0;
    _translationLabel.layer.shadowOpacity = 0.8;

    [self updateSweepMaskFrame];
}

#pragma mark - 距离衰减

- (void)distanceValues:(NSInteger)distance
                  mode:(NSInteger)mode
                 scale:(CGFloat *)outScale
                 alpha:(CGFloat *)outAlpha
                 blur:(CGFloat *)outBlur {
    NSInteger d = distance;
    if (d > 3) d = 3;
    CGFloat scale = 1.0, alpha = 1.0, blur = 0.0;

    switch (mode) {
        case 2:   // 左对齐：靠透明度拉开层次，不做模糊
            switch (d) {
                case 0: scale = 1.00; alpha = 1.00; break;
                case 1: scale = 0.95; alpha = 0.58; break;
                case 2: scale = 0.91; alpha = 0.34; break;
                default: scale = 0.88; alpha = 0.18; break;
            }
            break;
        case 3:   // ColorFlow：当前行略放大，远处模糊
            switch (d) {
                case 0: scale = 1.02; alpha = 1.00; blur = 0.0; break;
                case 1: scale = 0.93; alpha = 0.55; blur = 1.1; break;
                case 2: scale = 0.87; alpha = 0.32; blur = 2.2; break;
                default: scale = 0.83; alpha = 0.16; blur = 3.0; break;
            }
            break;
        default:  // 居中景深：最经典的「一行清楚、上下化开」
            switch (d) {
                case 0: scale = 1.00; alpha = 1.00; blur = 0.0; break;
                case 1: scale = 0.90; alpha = 0.52; blur = 1.2; break;
                case 2: scale = 0.84; alpha = 0.30; blur = 2.4; break;
                default: scale = 0.80; alpha = 0.15; blur = 3.4; break;
            }
            break;
    }
    if (outScale) *outScale = scale;
    if (outAlpha) *outAlpha = alpha;
    if (outBlur) *outBlur = blur;
}

- (void)updateDistance:(NSInteger)distance
                  mode:(NSInteger)mode
                 prefs:(LFPreferences *)prefs
              animated:(BOOL)animated {
    [self updateDistance:distance mode:mode prefs:prefs animated:animated highlight:YES];
}

- (void)updateDistance:(NSInteger)distance
                  mode:(NSInteger)mode
                 prefs:(LFPreferences *)prefs
              animated:(BOOL)animated
             highlight:(BOOL)highlight {
    NSInteger d = labs((long)distance);
    BOOL wantActive = (d == 0) && highlight;
    // 值没变、高光状态也没变就完全不动，避免每帧重设
    if (_hasDistance && _lastDistance == d && _paletteActive == wantActive) return;
    _lastDistance = d;
    _hasDistance = YES;

    CGFloat scale, alpha, blur;
    [self distanceValues:d mode:mode scale:&scale alpha:&alpha blur:&blur];
    if (!prefs.depthBlurEnabled) blur = 0;

    if (wantActive != _paletteActive) {
        _paletteActive = wantActive;
        [self applyPalette:_palette mode:mode prefs:prefs];
    }

    CGAffineTransform tr = CGAffineTransformMakeScale(scale, scale);
    _appliedScale = scale;
    void (^apply)(void) = ^{
        self->_scaleContainer.transform = tr;
        self->_scaleContainer.alpha = alpha;
    };
    if (animated) {
        [UIView animateWithDuration:0.28 delay:0 options:UIViewAnimationOptionCurveEaseOut
                         animations:apply completion:nil];
    } else {
        apply();
    }

    [self applyBlurRadius:blur];
}

- (void)applyBlurRadius:(CGFloat)radius {
    if (radius <= 0.05) {
        if (_blurFilter) {
            @try { _scaleContainer.layer.filters = nil; } @catch (__unused NSException *e) {}
            _blurFilter = nil;
            _appliedRadius = 0;
        }
        return;
    }
    if (_blurFilter && fabs(_appliedRadius - radius) < 0.05) return;

    id filter = LFMakeBlurFilter(radius);
    if (!filter) return;
    @try {
        _scaleContainer.layer.filters = @[filter];
        _blurFilter = filter;
        _appliedRadius = radius;
    } @catch (__unused NSException *e) {}
}

#pragma mark - 卡拉OK

- (CGFloat)progressForTime:(NSTimeInterval)rowTime {
    NSArray<LFLyricWord *> *words = _line.words;
    NSUInteger total = _baseText.length;
    if (!words.count || total == 0) return 0;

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
        if (_sweepLabel.hidden == NO) _sweepLabel.hidden = YES;
        if (active) _baseLabel.textColor = (_palette ?: [LFPalette defaultPalette]).activeColor;
        return;
    }
    if (_sweepLabel.hidden) _sweepLabel.hidden = NO;
    [self updateSweepMaskFrameAnimated:YES];
}

- (void)updateSweepMaskFrame {
    [self updateSweepMaskFrameAnimated:NO];
}

/// 扫光进度是 0.1 秒推一次的，直接设 frame 会一格一格跳（尤其在长句上很明显）。
/// 这里给遮罩宽度加一段线性补间，10Hz 的输入也能看成连续推进。
- (void)updateSweepMaskFrameAnimated:(BOOL)animated {
    if (_sweepLabel.hidden) {
        _sweepMask.frame = CGRectZero;
        return;
    }
    CGFloat progress = _karaokeActive ? _karaokeProgress : 1.0;
    if (!isfinite(progress)) progress = 0;
    progress = MIN(MAX(progress, 0.0), 1.0);

    CGRect b = _sweepLabel.bounds;
    if (b.size.width < 1 || b.size.height < 1) {
        _sweepMask.frame = CGRectZero;
        return;
    }
    // 只盖住文字本身：居中排版时标签是整行宽、文字两边有空白，
    // 遮罩若按框宽从左缘长起，前一大段时间里字还没被碰到 —— 看起来就是扫光延迟半拍。
    CGFloat tx = MIN(MAX(_sweepTextX, 0.0), b.size.width);
    // 边缘位置按「逐字位置表」算，不再用「百分比 × 整行宽」去猜
    CGFloat edge = [self sweepEdgeXForProgress:progress];
    if (!isfinite(edge) || edge < 0.0) edge = 0.0;
    if (edge > b.size.width - tx) edge = MAX(0.0, b.size.width - tx);

    [CATransaction begin];
    if (animated) {
        [CATransaction setDisableActions:NO];
        [CATransaction setAnimationDuration:0.13];
        [CATransaction setAnimationTimingFunction:
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear]];
    } else {
        [CATransaction setDisableActions:YES];
    }
    _sweepMask.frame = CGRectMake(tx, 0, edge, b.size.height);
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

- (void)invalidateDistanceCache {
    _hasDistance = NO;
    _lastDistance = NSNotFound;
}

- (void)setCollapsed:(BOOL)collapsed {
    if (_collapsed == collapsed) return;
    _collapsed = collapsed;
    if (collapsed) {
        _scaleContainer.alpha = 0;
        [self applyBlurRadius:0];    // 真的把 CAFilter 放掉，不是只设 0
        _lastDistance = 999;
        _hasDistance = YES;
        _paletteActive = NO;         // 收起来就不再是高光态，回来时重新判断
    } else {
        _hasDistance = NO;
        _lastDistance = NSNotFound;
    }
}

@end
