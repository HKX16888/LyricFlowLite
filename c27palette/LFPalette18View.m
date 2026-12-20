// LFPalette18View.m —— iOS 18 风格摄影风格调色盘界面（全部自绘）
// 依赖：UIKit / QuartzCore；渐变图从引擎的 C27Resources 读取（失败时用内置渐变兜底）。

#import "LFPalette18View.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

#pragma mark - 工具

static inline CGFloat LFClamp(CGFloat v, CGFloat lo, CGFloat hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static UIImage *LFGradientForCast(NSString *cast) {
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    if (!cache) cache = [NSMutableDictionary dictionary];
    if (cast.length == 0) return nil;
    UIImage *img = cache[cast];
    if (img) return img;
    Class rc = objc_getClass("C27Resources");
    if (rc && [rc respondsToSelector:sel_registerName("gradientImageForStyleCast:")]) {
        id r = ((id (*)(id, SEL, id))objc_msgSend)((id)rc,
                                                   sel_registerName("gradientImageForStyleCast:"),
                                                   cast);
        if ([r isKindOfClass:[UIImage class]]) {
            cache[cast] = (UIImage *)r;
            return (UIImage *)r;
        }
    }
    return nil;
}

static UIColor *LFAccentFallback(NSString *cast) {
    static NSDictionary<NSString *, NSNumber *> *rgb = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rgb = @{
            @"Standard": @0xB8BDC6, @"BrightPop": @0xE28A5F, @"WarmAuthentic": @0xD7A36E,
            @"Earthy": @0xB28A5C, @"CloudCover": @0xA7B2C4, @"DreamyHues": @0xC39AC4,
            @"Colorful": @0xDE775C, @"Cool": @0x739CD0, @"BlushWarm": @0xE2A2AB,
            @"GoldWarm": @0xD8A85C, @"TanWarm": @0xD79C65, @"Neutral": @0xC2BCB3,
            @"StarkBW": @0x8D8D8F, @"LongGray": @0x707074, @"UrbanCool": @0x7D8FA8,
            @"NoFilter": @0xCCC7BF
        };
    });
    NSNumber *n = cast ? rgb[cast] : nil;
    unsigned int v = n ? n.unsignedIntValue : 0xB8BDC6u;
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                           green:((v >> 8) & 0xFF) / 255.0
                            blue:(v & 0xFF) / 255.0
                           alpha:1.0];
}

static UIColor *LFSampleAccent(UIImage *img) {
    if (!img) return nil;
    CGImageRef cg = img.CGImage;
    if (!cg) return nil;
    size_t iw = CGImageGetWidth(cg), ih = CGImageGetHeight(cg);
    if (iw < 4 || ih < 4) return nil;
    size_t cw = iw / 5, ch = ih / 5;
    if (cw < 1) cw = 1;
    if (ch < 1) ch = 1;
    CGRect crop = CGRectMake((CGFloat)(iw - cw), (CGFloat)(ih - ch), (CGFloat)cw, (CGFloat)ch);
    CGImageRef sub = CGImageCreateWithImageInRect(cg, crop);
    if (!sub) return nil;
    unsigned char px[4] = {0, 0, 0, 0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, 1, 1, 8, 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
        CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), sub);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    CGImageRelease(sub);
    return [UIColor colorWithRed:px[0] / 255.0 green:px[1] / 255.0 blue:px[2] / 255.0 alpha:1.0];
}

// iOS 18 读数格式：0 -> "00"，正数不带加号（"54"），负数带减号（"-48"）
static NSString *LFNumberString(long v) {
    if (v == 0) return @"00";
    if (v > 0) return [NSString stringWithFormat:@"%ld", v];
    return [NSString stringWithFormat:@"-%ld", -v];
}

// 右上角黄色点阵小方框（iOS 18 摄影风格入口图标）
static UIImage *LFPaletteDoneIcon(CGFloat size) {
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = 0.0;
    UIGraphicsImageRenderer *ren =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size) format:fmt];
    return [ren imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
        CGContextRef c = rctx.CGContext;
        UIColor *yel = [UIColor colorWithRed:1.0 green:0.80 blue:0.0 alpha:1.0];
        CGRect rr = CGRectInset(CGRectMake(0, 0, size, size), 2.0, 2.0);
        UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:rr cornerRadius:size * 0.25];
        bp.lineWidth = 1.8;
        [yel setStroke];
        [bp stroke];

        CGFloat inset = size * 0.27;
        CGFloat span = size - inset * 2.0;
        CGFloat d = MAX(1.7, size * 0.08);
        [yel setFill];
        for (int row = 0; row < 3; row++) {
            for (int col = 0; col < 3; col++) {
                if (row == 1 && col == 1) continue;
                CGFloat cx = inset + span * (CGFloat)col / 2.0;
                CGFloat cy = inset + span * (CGFloat)row / 2.0;
                CGContextFillEllipseInRect(c, CGRectMake(cx - d * 0.5, cy - d * 0.5, d, d));
            }
        }
        CGFloat cd = d * 1.7;
        CGContextFillEllipseInRect(c, CGRectMake(size * 0.5 - cd * 0.5,
                                                 size * 0.5 - cd * 0.5, cd, cd));
    }];
}

#pragma mark - 风格条目

@implementation LFPalette18StyleItem
@end

#pragma mark - 分页圆点（风格页码指示，最多显示 6 个，围绕当前项滚动窗口）

@interface LFPaletteDotsView : UIView
@property (nonatomic, assign) NSInteger count;
@property (nonatomic, assign) NSInteger index;
@end

@implementation LFPaletteDotsView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
    }
    return self;
}

- (void)setCount:(NSInteger)count {
    if (_count == count) return;
    _count = count;
    [self setNeedsDisplay];
}

- (void)setIndex:(NSInteger)index {
    if (_index == index) return;
    _index = index;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    NSInteger n = self.count;
    if (n <= 0) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    const NSInteger maxDots = 6;
    NSInteger shown = n < maxDots ? n : maxDots;
    NSInteger start = 0;
    if (n > maxDots) {
        start = self.index - (maxDots / 2 - 1);
        if (start < 0) start = 0;
        if (start > n - maxDots) start = n - maxDots;
    }
    CGFloat w = self.bounds.size.width;
    CGFloat cy = self.bounds.size.height * 0.5;
    CGFloat step = 12.0;
    CGFloat x0 = (w - (CGFloat)(shown - 1) * step) * 0.5;
    for (NSInteger i = 0; i < shown; i++) {
        NSInteger realIdx = start + i;
        BOOL active = (realIdx == self.index);
        CGFloat r = active ? 3.3 : 2.0;
        CGFloat cx = x0 + (CGFloat)i * step;
        [[UIColor colorWithWhite:1.0 alpha:(active ? 0.96 : 0.46)] setFill];
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - r, cy - r, r * 2.0, r * 2.0));
    }
}

@end

#pragma mark - 二维点阵调色板

@interface LFPalettePadView : UIView
@property (nonatomic, assign) CGFloat tone;    // -1..1，上为正
@property (nonatomic, assign) CGFloat color;   // -1..1，右为正
@property (nonatomic, strong, nullable) UIImage *gradientImage;
@property (nonatomic, strong, nullable) UIColor *accentColor;
@property (nonatomic, copy, nullable) void (^onChange)(CGFloat tone, CGFloat color, BOOL commit);
- (void)setTone:(CGFloat)tone color:(CGFloat)color;
@end

@implementation LFPalettePadView {
    UIView *_thumb;
    CGFloat _inset;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _inset = 14.0;
        self.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1.0];
        self.layer.cornerRadius = 24.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.masksToBounds = YES;
        self.multipleTouchEnabled = NO;
        self.opaque = YES;

        _thumb = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 23, 23)];
        _thumb.backgroundColor = [UIColor whiteColor];
        _thumb.layer.cornerRadius = 11.5;
        _thumb.layer.shadowColor = [UIColor blackColor].CGColor;
        _thumb.layer.shadowOpacity = 0.30;
        _thumb.layer.shadowRadius = 5.0;
        _thumb.layer.shadowOffset = CGSizeMake(0, 1.5);
        _thumb.userInteractionEnabled = NO;
        [self addSubview:_thumb];
    }
    return self;
}

- (void)setGradientImage:(UIImage *)img {
    _gradientImage = img;
    [self setNeedsDisplay];
}

- (void)setAccentColor:(UIColor *)c {
    _accentColor = c;
    [self setNeedsDisplay];
}

- (void)setTone:(CGFloat)tone color:(CGFloat)color {
    _tone = LFClamp(tone, -1.0, 1.0);
    _color = LFClamp(color, -1.0, 1.0);
    [self layoutThumb];
    [self setNeedsDisplay];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutThumb];
    [self setNeedsDisplay];
}

- (void)layoutThumb {
    CGRect b = self.bounds;
    if (b.size.width < 10.0) return;
    CGFloat span = b.size.width - _inset * 2.0;
    CGFloat x = _inset + (_color + 1.0) * 0.5 * span;
    CGFloat y = _inset + (1.0 - _tone) * 0.5 * span;
    _thumb.center = CGPointMake(x, y);
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGRect b = self.bounds;

    if (self.gradientImage) {
        [self.gradientImage drawInRect:b];
    } else {
        UIColor *accent = self.accentColor ?: [UIColor colorWithWhite:0.72 alpha:1.0];
        CGFloat r = 0, g = 0, bl = 0, a = 1;
        [accent getRed:&r green:&g blue:&bl alpha:&a];
        CGFloat comps[8] = {0.93, 0.93, 0.95, 1.0, r, g, bl, 1.0};
        CGFloat locs[2] = {0.0, 1.0};
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gr = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
        if (gr) {
            CGContextDrawLinearGradient(ctx, gr, CGPointMake(0, 0),
                                        CGPointMake(b.size.width, b.size.height), 0);
            CGGradientRelease(gr);
        }
        CGColorSpaceRelease(cs);
    }

    // 9×9 点阵
    const NSInteger n = 9;
    CGFloat spanX = b.size.width - _inset * 2.0;
    CGFloat spanY = b.size.height - _inset * 2.0;
    [[UIColor colorWithWhite:1.0 alpha:0.80] setFill];
    for (NSInteger r = 0; r < n; r++) {
        for (NSInteger c = 0; c < n; c++) {
            CGFloat x = _inset + spanX * (CGFloat)c / (CGFloat)(n - 1);
            CGFloat y = _inset + spanY * (CGFloat)r / (CGFloat)(n - 1);
            CGContextFillEllipseInRect(ctx, CGRectMake(x - 1.55, y - 1.55, 3.1, 3.1));
        }
    }
}

- (void)applyPoint:(CGPoint)p commit:(BOOL)commit {
    CGRect b = self.bounds;
    CGFloat span = MAX(b.size.width - _inset * 2.0, 1.0);
    CGFloat color = (p.x - _inset) / span * 2.0 - 1.0;
    CGFloat tone = 1.0 - (p.y - _inset) / span * 2.0;
    color = LFClamp(color, -1.0, 1.0);
    tone = LFClamp(tone, -1.0, 1.0);
    if (fabs(color) < 0.055) color = 0.0;
    if (fabs(tone) < 0.055) tone = 0.0;
    [self setTone:tone color:color];
    if (self.onChange) self.onChange(tone, color, commit);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [self applyPoint:[[touches anyObject] locationInView:self] commit:NO];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesMoved:touches withEvent:event];
    [self applyPoint:[[touches anyObject] locationInView:self] commit:NO];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    [self applyPoint:[[touches anyObject] locationInView:self] commit:YES];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    [self applyPoint:[[touches anyObject] locationInView:self] commit:YES];
}

@end

#pragma mark - 调色盘强度滑杆

@interface LFPaletteSlider : UIControl
@property (nonatomic, assign) CGFloat value; // 0..1
@property (nonatomic, strong, nullable) UIColor *accentColor;
@property (nonatomic, copy, nullable) void (^onChange)(CGFloat value, BOOL commit);
@end

@implementation LFPaletteSlider

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _value = 1.0;
        self.backgroundColor = [UIColor clearColor];
        self.multipleTouchEnabled = NO;
        self.opaque = NO;
    }
    return self;
}

- (void)setValue:(CGFloat)value {
    _value = LFClamp(value, 0.0, 1.0);
    [self setNeedsDisplay];
}

- (void)setAccentColor:(UIColor *)c {
    _accentColor = c;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGRect b = self.bounds;
    CGFloat trackH = 24.0;
    CGRect track = CGRectMake(0, (b.size.height - trackH) * 0.5, b.size.width, trackH);
    UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:track
                                                      cornerRadius:trackH * 0.5];
    CGContextSaveGState(ctx);
    [bp addClip];
    UIColor *left = [UIColor colorWithWhite:0.87 alpha:1.0];
    UIColor *right = self.accentColor ?: [UIColor colorWithWhite:0.72 alpha:1.0];
    CGFloat lr = 0.87, lg = 0.87, lb = 0.89, la = 1;
    CGFloat rr = 0.72, rg = 0.72, rb = 0.74, ra = 1;
    [left getRed:&lr green:&lg blue:&lb alpha:&la];
    [right getRed:&rr green:&rg blue:&rb alpha:&ra];
    CGFloat comps[8] = {lr, lg, lb, 1.0, rr, rg, rb, 1.0};
    CGFloat locs[2] = {0.0, 1.0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGGradientRef gr = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
    if (gr) {
        CGContextDrawLinearGradient(ctx, gr, CGPointMake(CGRectGetMinX(track), 0),
                                    CGPointMake(CGRectGetMaxX(track), 0), 0);
        CGGradientRelease(gr);
    }
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);

    CGFloat knobR = 10.0;
    CGFloat kx = CGRectGetMinX(track) + knobR + self.value * (track.size.width - knobR * 2.0);
    CGFloat ky = CGRectGetMidY(track);
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1), 4.0,
                                [[UIColor colorWithWhite:0 alpha:0.35] CGColor]);
    [[UIColor whiteColor] setFill];
    CGContextFillEllipseInRect(ctx, CGRectMake(kx - knobR, ky - knobR, knobR * 2, knobR * 2));
    CGContextRestoreGState(ctx);
}

- (void)applyPoint:(CGPoint)p commit:(BOOL)commit {
    CGRect b = self.bounds;
    CGFloat knobR = 10.0;
    CGFloat span = MAX(b.size.width - knobR * 2.0, 1.0);
    CGFloat v = (p.x - knobR) / span;
    [self setValue:v];
    if (self.onChange) self.onChange(self.value, commit);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self applyPoint:[[touches anyObject] locationInView:self] commit:NO];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self applyPoint:[[touches anyObject] locationInView:self] commit:NO];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self applyPoint:[[touches anyObject] locationInView:self] commit:YES];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self applyPoint:[[touches anyObject] locationInView:self] commit:YES];
}

@end

#pragma mark - 主界面

@interface LFPalette18View () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) NSArray<LFPalette18StyleItem *> *styles;
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, copy) NSString *castName;
@property (nonatomic, assign) CGFloat tone;
@property (nonatomic, assign) CGFloat color;
@property (nonatomic, assign) CGFloat intensity;

@property (nonatomic, strong) CAShapeLayer *holeLayer;
@property (nonatomic, strong) UIView *gridView;
@property (nonatomic, strong) UIView *topPill;
@property (nonatomic, strong) NSArray<UILabel *> *readoutLabels;
@property (nonatomic, strong) UIButton *resetButton;
@property (nonatomic, strong) UIButton *doneButton;
@property (nonatomic, strong) UILabel *baseTag;
@property (nonatomic, strong) UILabel *styleTag;
@property (nonatomic, strong) LFPaletteDotsView *dotsView;
@property (nonatomic, strong) UIButton *backButton;
@property (nonatomic, strong) LFPalettePadView *pad;
@property (nonatomic, strong) LFPaletteSlider *slider;
@property (nonatomic, strong) UIButton *shutterButton;
@property (nonatomic, assign) CGRect viewportRect;
@end

@implementation LFPalette18View

- (LFPalette18StyleItem *)currentStyle {
    if (self.index >= 0 && self.index < (NSInteger)self.styles.count) {
        return self.styles[self.index];
    }
    return nil;
}

- (instancetype)initWithFrame:(CGRect)frame
                       styles:(NSArray<LFPalette18StyleItem *> *)styles
                  currentCast:(NSString *)castName
                          tone:(float)tone
                         color:(float)color
                     intensity:(float)intensity {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    _styles = styles ?: @[];
    self.backgroundColor = [UIColor clearColor];
    self.clipsToBounds = YES;
    self.multipleTouchEnabled = NO;

    // 黑色底板 + 圆角取景窗镂空
    _holeLayer = [CAShapeLayer layer];
    _holeLayer.fillColor = [UIColor blackColor].CGColor;
    _holeLayer.fillRule = kCAFillRuleEvenOdd;
    [self.layer addSublayer:_holeLayer];

    // 取景窗九宫格细线（位于黑色遮罩之上、标签之下）
    _gridView = [[UIView alloc] initWithFrame:CGRectZero];
    _gridView.backgroundColor = [UIColor clearColor];
    _gridView.userInteractionEnabled = NO;
    _gridView.layer.cornerRadius = 24.0;
    _gridView.layer.cornerCurve = kCACornerCurveContinuous;
    _gridView.layer.masksToBounds = YES;
    CAShapeLayer *gridLayer = [CAShapeLayer layer];
    gridLayer.fillColor = [UIColor clearColor].CGColor;
    gridLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
    gridLayer.lineWidth = 0.5;
    [_gridView.layer addSublayer:gridLayer];
    [self addSubview:_gridView];

    // 顶部读数胶囊
    _topPill = [[UIView alloc] initWithFrame:CGRectZero];
    _topPill.backgroundColor = [UIColor colorWithRed:0.11 green:0.11 blue:0.12 alpha:0.94];
    _topPill.layer.cornerRadius = 19.0;
    _topPill.layer.cornerCurve = kCACornerCurveContinuous;
    _topPill.layer.borderWidth = 0.5;
    _topPill.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.10] CGColor];
    [self addSubview:_topPill];

    NSMutableArray *labels = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
        l.textAlignment = NSTextAlignmentCenter;
        l.numberOfLines = 1;
        l.lineBreakMode = NSLineBreakByClipping;
        [_topPill addSubview:l];
        [labels addObject:l];
    }
    _readoutLabels = labels;

    _resetButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _resetButton.frame = CGRectZero;
    UIImage *resetImg = [UIImage systemImageNamed:@"arrow.counterclockwise"];
    if (resetImg) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightSemibold];
        UIImage *tinted = [resetImg imageByApplyingSymbolConfiguration:cfg];
        if (tinted) {
            [_resetButton setImage:tinted forState:UIControlStateNormal];
            _resetButton.tintColor = [UIColor colorWithWhite:0.92 alpha:1.0];
        }
    }
    if (!_resetButton.currentImage) {
        [_resetButton setTitle:@"↺" forState:UIControlStateNormal];
        [_resetButton setTitleColor:[UIColor colorWithWhite:0.92 alpha:1.0] forState:UIControlStateNormal];
        _resetButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    }
    _resetButton.accessibilityLabel = @"重置";
    [_resetButton addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
    [_topPill addSubview:_resetButton];

    // 右上角黄色点阵小方框（点它退出调色盘）
    _doneButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _doneButton.backgroundColor = [UIColor clearColor];
    UIImage *doneImg = LFPaletteDoneIcon(28.0);
    if (doneImg) [_doneButton setImage:doneImg forState:UIControlStateNormal];
    _doneButton.accessibilityLabel = @"完成";
    [_doneButton addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_doneButton];

    // 取景窗内标签
    _baseTag = [self makeTagLabelWithText:@"底色"];
    [self addSubview:_baseTag];
    _styleTag = [self makeTagLabelWithText:@"标准"];
    [self addSubview:_styleTag];

    // 分页圆点
    _dotsView = [[LFPaletteDotsView alloc] initWithFrame:CGRectZero];
    [self addSubview:_dotsView];

    // 返回
    _backButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _backButton.backgroundColor = [UIColor colorWithWhite:0.17 alpha:0.95];
    _backButton.layer.cornerRadius = 24.0;
    _backButton.layer.borderWidth = 0.5;
    _backButton.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.10] CGColor];
    UIImage *backImg = [UIImage systemImageNamed:@"chevron.left"];
    if (backImg) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightSemibold];
        UIImage *tinted = [backImg imageByApplyingSymbolConfiguration:cfg];
        if (tinted) {
            [_backButton setImage:tinted forState:UIControlStateNormal];
            _backButton.tintColor = [UIColor whiteColor];
        }
    }
    if (!_backButton.currentImage) {
        [_backButton setTitle:@"‹" forState:UIControlStateNormal];
        [_backButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        _backButton.titleLabel.font = [UIFont systemFontOfSize:28 weight:UIFontWeightMedium];
    }
    _backButton.accessibilityLabel = @"返回";
    [_backButton addTarget:self action:@selector(backTapped) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_backButton];

    // 调色板
    _pad = [[LFPalettePadView alloc] initWithFrame:CGRectZero];
    __weak LFPalette18View *weakSelf = self;
    _pad.onChange = ^(CGFloat tone, CGFloat color, BOOL commit) {
        LFPalette18View *ss = weakSelf;
        if (!ss) return;
        ss.tone = tone;
        ss.color = color;
        [ss updateReadouts];
        [ss notifyCommit:commit];
    };
    [self addSubview:_pad];

    // 调色盘强度滑杆（仅非标准风格显示）
    _slider = [[LFPaletteSlider alloc] initWithFrame:CGRectZero];
    _slider.onChange = ^(CGFloat value, BOOL commit) {
        LFPalette18View *ss = weakSelf;
        if (!ss) return;
        ss.intensity = value;
        [ss updateReadouts];
        [ss notifyCommit:commit];
    };
    [self addSubview:_slider];

    // 快门（外观自绘，点击转发到原生快门）
    _shutterButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _shutterButton.backgroundColor = [UIColor clearColor];
    _shutterButton.accessibilityLabel = @"拍照";
    [_shutterButton addTarget:self action:@selector(shutterTapped) forControlEvents:UIControlEventTouchUpInside];
    UIView *ring = [[UIView alloc] initWithFrame:CGRectZero];
    ring.tag = 101;
    ring.userInteractionEnabled = NO;
    ring.backgroundColor = [UIColor clearColor];
    ring.layer.borderColor = [UIColor whiteColor].CGColor;
    ring.layer.borderWidth = 4.0;
    ring.layer.cornerRadius = 32.0;
    [_shutterButton addSubview:ring];
    UIView *inner = [[UIView alloc] initWithFrame:CGRectZero];
    inner.tag = 102;
    inner.userInteractionEnabled = NO;
    inner.backgroundColor = [UIColor whiteColor];
    inner.layer.cornerRadius = 26.0;
    [_shutterButton addSubview:inner];
    [self addSubview:_shutterButton];

    // 初始风格索引
    NSInteger found = 0;
    for (NSInteger i = 0; i < (NSInteger)_styles.count; i++) {
        if (castName.length &&
            [_styles[i].castName caseInsensitiveCompare:castName] == NSOrderedSame) {
            found = i;
            break;
        }
    }
    _index = found;
    LFPalette18StyleItem *item = _styles.count ? _styles[found] : nil;
    _castName = item ? item.castName : (castName ?: @"Standard");
    _tone = LFClamp(tone, -1.0, 1.0);
    _color = LFClamp(color, -1.0, 1.0);
    _intensity = LFClamp(intensity, 0.0, 1.0);
    if (item == nil) {
        LFPalette18StyleItem *fallback = [[LFPalette18StyleItem alloc] init];
        fallback.castName = _castName;
        fallback.displayName = [_castName isEqualToString:@"Standard"] ? @"标准" : _castName;
        fallback.defaultIntensity = 1.0f;
        _styles = @[fallback];
        _index = 0;
        item = fallback;
    }

    self.dotsView.count = (NSInteger)self.styles.count;
    self.dotsView.index = self.index;
    [self.pad setTone:_tone color:_color];
    self.slider.value = _intensity;
    self.styleTag.text = item.displayName;
    [self reloadStyleVisuals];
    [self updateReadouts];

    // 取景窗左右滑动切换风格
    UISwipeGestureRecognizer *swL =
        [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipe:)];
    swL.direction = UISwipeGestureRecognizerDirectionLeft;
    swL.delegate = self;
    swL.cancelsTouchesInView = NO;
    [self addGestureRecognizer:swL];
    UISwipeGestureRecognizer *swR =
        [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipe:)];
    swR.direction = UISwipeGestureRecognizerDirectionRight;
    swR.delegate = self;
    swR.cancelsTouchesInView = NO;
    [self addGestureRecognizer:swR];

    return self;
}

#pragma mark 构建

- (UILabel *)makeTagLabelWithText:(NSString *)text {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
    l.text = text;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    l.textColor = [UIColor whiteColor];
    l.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.58];
    l.textAlignment = NSTextAlignmentCenter;
    l.layer.cornerRadius = 13.0;
    l.layer.masksToBounds = YES;
    l.userInteractionEnabled = NO;
    return l;
}

- (void)reloadStyleVisuals {
    UIImage *grad = LFGradientForCast(self.castName);
    UIColor *accent = LFSampleAccent(grad) ?: LFAccentFallback(self.castName);
    self.pad.gradientImage = grad;
    self.pad.accentColor = accent;
    self.slider.accentColor = accent;
}

- (void)updateReadouts {
    long tv = lround(self.tone * 100.0);
    long cv = lround(self.color * 100.0);
    long iv = lround(self.intensity * 100.0);
    if (tv < -100) tv = -100;
    if (tv > 100) tv = 100;
    if (cv < -100) cv = -100;
    if (cv > 100) cv = 100;
    if (iv < 0) iv = 0;
    if (iv > 100) iv = 100;

    self.readoutLabels[0].attributedText =
        [self readoutWithTitle:@"色调" value:LFNumberString(tv)];
    self.readoutLabels[1].attributedText =
        [self readoutWithTitle:@"颜色" value:LFNumberString(cv)];
    self.readoutLabels[2].attributedText =
        [self readoutWithTitle:@"调色盘" value:[NSString stringWithFormat:@"%ld", iv]];

    BOOL isStandard = [self.castName isEqualToString:@"Standard"];
    // 强度滑杆仅非标准风格显示（iOS 18 标准风格没有强度调节）
    self.slider.hidden = isStandard;
    BOOL showIntensity = !(isStandard && tv == 0 && cv == 0 && iv == 100);
    self.readoutLabels[2].hidden = !showIntensity;
    [self setNeedsLayout];
}

- (NSAttributedString *)readoutWithTitle:(NSString *)title value:(NSString *)value {
    NSMutableAttributedString *s =
        [[NSMutableAttributedString alloc] initWithString:[title stringByAppendingString:@" "]
                                               attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:0.62 alpha:1.0]
        }];
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:value
                                                             attributes:@{
        NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: [UIColor whiteColor]
    }]];
    return s;
}

#pragma mark 交互

- (void)notifyCommit:(BOOL)commit {
    if ([self.delegate respondsToSelector:@selector(palette18:didChangeCast:tone:color:intensity:commit:)]) {
        [self.delegate palette18:self
                   didChangeCast:self.castName
                            tone:(float)self.tone
                           color:(float)self.color
                       intensity:(float)self.intensity
                          commit:commit];
    }
}

- (void)selectStyleAtIndex:(NSInteger)idx commit:(BOOL)commit {
    NSInteger n = (NSInteger)self.styles.count;
    if (n <= 0) return;
    idx = ((idx % n) + n) % n;
    self.index = idx;
    LFPalette18StyleItem *it = self.styles[idx];
    self.castName = it.castName;
    self.tone = LFClamp(it.defaultTone, -1.0, 1.0);
    self.color = LFClamp(it.defaultColor, -1.0, 1.0);
    float defInt = it.defaultIntensity;
    self.intensity = LFClamp(defInt > 0.01f ? defInt : 1.0f, 0.0, 1.0);

    // 切换风格动画：旧取景窗遮罩路径（用于平滑过渡到新取景窗）
    CGPathRef oldMask = self.holeLayer.path ? CGPathCreateCopy(self.holeLayer.path) : NULL;

    [self.pad setTone:self.tone color:self.color];
    self.slider.value = self.intensity;
    self.dotsView.index = self.index;

    [UIView transitionWithView:self.styleTag
                      duration:0.22
                       options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                    animations:^{
        self.styleTag.text = it.displayName;
    } completion:nil];

    [UIView transitionWithView:self.pad
                      duration:0.30
                       options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                    animations:^{
        [self reloadStyleVisuals];
    } completion:nil];

    [self updateReadouts];
    [self setNeedsLayout];
    [UIView animateWithDuration:0.30
                          delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        [self layoutIfNeeded];
    } completion:nil];
    [self layoutIfNeeded];

    // 取景窗形状改变时（例如标准↔非标准 强度滑杆出现/隐藏）平滑动画
    CGPathRef newMask = self.holeLayer.path;
    if (oldMask && newMask && !CGPathEqualToPath(oldMask, newMask)) {
        CABasicAnimation *pa = [CABasicAnimation animationWithKeyPath:@"path"];
        pa.fromValue = (__bridge id)oldMask;
        pa.toValue = (__bridge id)newMask;
        pa.duration = 0.30;
        pa.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.holeLayer addAnimation:pa forKey:@"lf.viewport"];
    }
    if (oldMask) CFRelease(oldMask);

    [self notifyCommit:commit];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t {
    (void)g;
    CGRect hit = CGRectInset(self.viewportRect, -14.0, -14.0);
    if (CGRectIsEmpty(hit)) return NO;
    return CGRectContainsPoint(hit, [t locationInView:self]);
}

- (void)handleSwipe:(UISwipeGestureRecognizer *)g {
    CGPoint p = [g locationInView:self];
    CGRect hit = CGRectInset(self.viewportRect, -14.0, -14.0);
    if (!CGRectContainsPoint(hit, p)) return;
    if (g.direction == UISwipeGestureRecognizerDirectionLeft) {
        [self selectStyleAtIndex:self.index + 1 commit:YES];
    } else if (g.direction == UISwipeGestureRecognizerDirectionRight) {
        [self selectStyleAtIndex:self.index - 1 commit:YES];
    }
}

- (void)resetTapped {
    self.tone = 0.0;
    self.color = 0.0;
    self.intensity = 1.0;
    [self.pad setTone:0.0 color:0.0];
    self.slider.value = 1.0;
    [self updateReadouts];
    [self notifyCommit:YES];
}

- (void)closeTapped {
    if ([self.delegate respondsToSelector:@selector(palette18DidRequestClose:)]) {
        [self.delegate palette18DidRequestClose:self];
    }
}

- (void)backTapped {
    [self closeTapped];
}

- (void)shutterTapped {
    if ([self.delegate respondsToSelector:@selector(palette18DidRequestCapture:)]) {
        [self.delegate palette18DidRequestCapture:self];
    }
}

#pragma mark 打开/关闭动画

- (UIBezierPath *)maskPathWithWindow:(CGRect)win radius:(CGFloat)radius {
    UIBezierPath *full = [UIBezierPath bezierPathWithRect:self.bounds];
    [full appendPath:[UIBezierPath bezierPathWithRoundedRect:win cornerRadius:radius]];
    full.usesEvenOddFillRule = YES;
    return full;
}

- (NSArray<UIView *> *)animatedChromeViews {
    NSMutableArray<UIView *> *list = [NSMutableArray array];
    if (self.gridView) [list addObject:self.gridView];
    if (self.topPill) [list addObject:self.topPill];
    if (self.doneButton) [list addObject:self.doneButton];
    if (self.baseTag) [list addObject:self.baseTag];
    if (self.styleTag) [list addObject:self.styleTag];
    if (self.dotsView) [list addObject:self.dotsView];
    if (self.backButton) [list addObject:self.backButton];
    if (self.pad) [list addObject:self.pad];
    if (self.slider && !self.slider.hidden) [list addObject:self.slider];
    if (self.shutterButton) [list addObject:self.shutterButton];
    return list;
}

- (void)animateIn {
    [self layoutIfNeeded];
    CGRect vp = self.viewportRect;
    if (CGRectIsEmpty(vp)) return;
    [self.holeLayer removeAllAnimations];

    UIBezierPath *finalPath = [self maskPathWithWindow:vp radius:24.0];
    UIBezierPath *startPath = [self maskPathWithWindow:CGRectInset(self.bounds, -48.0, -48.0)
                                                radius:24.0];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.holeLayer.path = finalPath.CGPath;
    [CATransaction commit];

    CABasicAnimation *holeAnim = [CABasicAnimation animationWithKeyPath:@"path"];
    holeAnim.fromValue = (__bridge id)startPath.CGPath;
    holeAnim.toValue = (__bridge id)finalPath.CGPath;
    holeAnim.duration = 0.40;
    holeAnim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.holeLayer addAnimation:holeAnim forKey:@"lf.open"];

    NSArray<UIView *> *views = [self animatedChromeViews];
    for (UIView *v in views) {
        v.alpha = 0.0;
        CGFloat dy = (v == self.pad) ? 26.0 : 14.0;
        v.transform = CGAffineTransformMakeTranslation(0.0, dy);
    }
    [UIView animateWithDuration:0.46
                          delay:0.08
         usingSpringWithDamping:0.86
          initialSpringVelocity:0.4
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        for (UIView *v in views) {
            v.alpha = 1.0;
            v.transform = CGAffineTransformIdentity;
        }
    } completion:nil];
}

- (void)animateOutWithCompletion:(void (^)(void))completion {
    [self layoutIfNeeded];
    [self.holeLayer removeAllAnimations];
    CGRect vp = self.viewportRect;
    UIBezierPath *curPath = [self maskPathWithWindow:vp radius:24.0];
    UIBezierPath *endPath = [self maskPathWithWindow:CGRectInset(self.bounds, -48.0, -48.0)
                                              radius:24.0];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.holeLayer.path = endPath.CGPath;
    [CATransaction commit];

    CABasicAnimation *holeAnim = [CABasicAnimation animationWithKeyPath:@"path"];
    holeAnim.fromValue = (__bridge id)curPath.CGPath;
    holeAnim.toValue = (__bridge id)endPath.CGPath;
    holeAnim.duration = 0.30;
    holeAnim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.holeLayer addAnimation:holeAnim forKey:@"lf.close"];

    NSArray<UIView *> *views = [self animatedChromeViews];
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        for (UIView *v in views) {
            v.alpha = 0.0;
            v.transform = CGAffineTransformMakeTranslation(0.0, 14.0);
        }
    } completion:^(BOOL finished) {
        (void)finished;
        if (!completion) return;
        // 等黑幕收拢动画（0.30s）走完再移除视图，避免一闪露出被隐藏的原生控件
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            completion();
        });
    }];
}

#pragma mark 布局

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect b = self.bounds;
    CGFloat W = b.size.width;
    CGFloat H = b.size.height;
    if (W < 10.0 || H < 10.0) return;

    CGFloat safeTop = self.safeAreaInsets.top;
    if (safeTop < 20.0) safeTop = 20.0;
    CGFloat safeBottom = self.safeAreaInsets.bottom;
    if (safeBottom < 8.0) safeBottom = 8.0;

    // ---- 顶部读数胶囊 ----
    NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
    CGFloat pillContentW = 14.0;
    for (NSInteger i = 0; i < 3; i++) {
        UILabel *l = self.readoutLabels[i];
        CGFloat w = 0.0;
        if (!l.hidden && l.attributedText.length) {
            CGSize sz = [l sizeThatFits:CGSizeMake(1000.0, 22.0)];
            w = ceil(sz.width) + 2.0;
        }
        [widths addObject:@(w)];
        if (w > 0.0) pillContentW += w + 8.0;
    }
    pillContentW += 26.0 + 8.0 + 6.0;
    CGFloat pillW = MIN(pillContentW, W - 124.0);
    CGFloat pillH = 38.0;
    CGFloat pillX = (W - pillW) * 0.5;
    CGFloat pillY = safeTop + 2.0;
    self.topPill.frame = CGRectMake(pillX, pillY, pillW, pillH);

    CGFloat cursor = 14.0;
    for (NSInteger i = 0; i < 3; i++) {
        UILabel *l = self.readoutLabels[i];
        CGFloat w = [widths[i] doubleValue];
        if (w > 0.0) {
            l.frame = CGRectMake(cursor, 0.0, w, pillH);
            cursor += w + 8.0;
        } else {
            l.frame = CGRectZero;
        }
    }
    CGFloat resetS = 26.0;
    self.resetButton.frame = CGRectMake(pillW - 8.0 - resetS, (pillH - resetS) * 0.5, resetS, resetS);

    // ---- 右上角黄色点阵按钮 ----
    CGFloat doneHit = 44.0;
    self.doneButton.frame = CGRectMake(W - 12.0 - doneHit,
                                       pillY + (pillH - doneHit) * 0.5,
                                       doneHit, doneHit);

    // ---- 底部：调色板 / 滑杆 / 返回 / 快门 ----
    BOOL showSlider = !self.slider.hidden;
    CGFloat P = MIN(114.0, W * 0.30);
    CGFloat sliderH = 26.0;
    CGFloat sliderGap = 12.0;
    CGFloat bottomGap = safeBottom + 10.0;
    CGFloat sliderY = H - bottomGap - sliderH;
    CGFloat padBottom = showSlider ? (sliderY - sliderGap) : (H - bottomGap);
    CGFloat padY = padBottom - P;
    CGFloat padX = (W - P) * 0.5;
    self.pad.frame = CGRectMake(padX, padY, P, P);
    self.pad.layer.cornerRadius = 24.0;

    CGFloat sliderW = MIN(W - 110.0, P + 42.0);
    self.slider.frame = CGRectMake((W - sliderW) * 0.5, sliderY, sliderW, sliderH);

    CGFloat backS = 48.0;
    CGFloat shutterS = 64.0;
    CGFloat cy = padY + P * 0.5;
    CGFloat edge = 24.0;
    self.backButton.frame = CGRectMake(edge, cy - backS * 0.5, backS, backS);
    self.backButton.layer.cornerRadius = backS * 0.5;

    self.shutterButton.frame = CGRectMake(W - edge - shutterS, cy - shutterS * 0.5,
                                          shutterS, shutterS);
    UIView *ring = [self.shutterButton viewWithTag:101];
    UIView *inner = [self.shutterButton viewWithTag:102];
    ring.frame = self.shutterButton.bounds;
    ring.layer.cornerRadius = shutterS * 0.5;
    CGFloat innerS = shutterS - 12.0;
    inner.frame = CGRectMake((shutterS - innerS) * 0.5, (shutterS - innerS) * 0.5, innerS, innerS);
    inner.layer.cornerRadius = innerS * 0.5;

    // ---- 取景窗（3:4，等比适配） ----
    CGFloat vpTop = pillY + pillH + 10.0;
    CGFloat vpBottom = padY - 18.0;
    CGFloat availH = vpBottom - vpTop;
    CGFloat availW = W - 32.0;
    CGFloat vpH = availH;
    CGFloat vpW = vpH * 0.75;
    if (vpW > availW) {
        vpW = availW;
        vpH = vpW / 0.75;
    }
    if (vpH < 10.0 || vpW < 10.0) {
        self.viewportRect = CGRectZero;
    } else {
        CGFloat vpX = (W - vpW) * 0.5;
        CGFloat vpY = vpTop + (availH - vpH) * 0.5;
        self.viewportRect = CGRectMake(vpX, vpY, vpW, vpH);
    }
    CGRect vp = self.viewportRect;

    // 黑色遮罩 + 取景窗镂空
    UIBezierPath *full = [UIBezierPath bezierPathWithRect:b];
    if (!CGRectIsEmpty(vp)) {
        UIBezierPath *window = [UIBezierPath bezierPathWithRoundedRect:vp cornerRadius:24.0];
        [full appendPath:window];
    }
    full.usesEvenOddFillRule = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.holeLayer.frame = b;
    self.holeLayer.path = full.CGPath;
    [CATransaction commit];

    // 九宫格
    self.gridView.frame = vp;
    self.gridView.hidden = CGRectIsEmpty(vp);
    CAShapeLayer *gl = (CAShapeLayer *)[self.gridView.layer.sublayers firstObject];
    if (gl && [gl isKindOfClass:[CAShapeLayer class]] && !CGRectIsEmpty(vp)) {
        CGFloat gw = vp.size.width;
        CGFloat gh = vp.size.height;
        UIBezierPath *gp = [UIBezierPath bezierPath];
        [gp moveToPoint:CGPointMake(gw / 3.0, 0.0)];
        [gp addLineToPoint:CGPointMake(gw / 3.0, gh)];
        [gp moveToPoint:CGPointMake(gw * 2.0 / 3.0, 0.0)];
        [gp addLineToPoint:CGPointMake(gw * 2.0 / 3.0, gh)];
        [gp moveToPoint:CGPointMake(0.0, gh / 3.0)];
        [gp addLineToPoint:CGPointMake(gw, gh / 3.0)];
        [gp moveToPoint:CGPointMake(0.0, gh * 2.0 / 3.0)];
        [gp addLineToPoint:CGPointMake(gw, gh * 2.0 / 3.0)];
        gl.frame = self.gridView.bounds;
        gl.path = gp.CGPath;
    }

    if (CGRectIsEmpty(vp)) {
        self.baseTag.frame = CGRectZero;
        self.styleTag.frame = CGRectZero;
        self.dotsView.frame = CGRectZero;
        return;
    }

    // 取景窗内标签：顶部「底色」、底部风格名 + 分页圆点
    CGSize baseSz = [self.baseTag sizeThatFits:CGSizeMake(240.0, 26.0)];
    CGFloat baseW = ceil(baseSz.width) + 24.0;
    self.baseTag.frame = CGRectMake(vp.origin.x + (vp.size.width - baseW) * 0.5,
                                    vp.origin.y + 12.0, baseW, 26.0);

    CGFloat dotsH = 10.0;
    CGFloat dotsW = 120.0;
    CGFloat dotsY = vp.origin.y + vp.size.height - 12.0 - dotsH;
    self.dotsView.frame = CGRectMake(vp.origin.x + (vp.size.width - dotsW) * 0.5,
                                     dotsY, dotsW, dotsH);

    CGSize styleSz = [self.styleTag sizeThatFits:CGSizeMake(260.0, 26.0)];
    CGFloat styleW = ceil(styleSz.width) + 24.0;
    self.styleTag.frame = CGRectMake(vp.origin.x + (vp.size.width - styleW) * 0.5,
                                     dotsY - 6.0 - 26.0, styleW, 26.0);
}

@end
