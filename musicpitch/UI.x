// MusicPitchUI 0.4.0 —— 只注入 Apple Music 进程的界面（不含任何音频代码）
//
// 与音频处理彻底分离：本 dylib 链接 UIKit/QuartzCore，只允许加载进 Music；
// 音频变调在另一个纯 C 的 MusicPitchDaemon.dylib 里，只加载进 audiomxd /
// mediaserverd，不链接 UIKit/Foundation，避免把 UIKit 带进系统音频守护进程
// 导致音频服务卡死、整机黑屏（0.3.0 的故障原因）。
//
// UI：悬浮毛玻璃音符按钮（可拖动、位置记忆、非 0 时显示半音角标）+ 圆角面板
//     （大号读数、-12..+12 半音滑杆、−1/还原/+1 按钮、触感反馈）。
// 写入 notifyd 的 com.hkx.musicpitch.pitch.v4，由守护进程读取并实时变调。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <notify.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

static NSString *const kMPNotifyName = @"com.hkx.musicpitch.pitch.v4";
static const int kMPMinSemitones = -12;
static const int kMPMaxSemitones = 12;

static int MPClampSemitones(int s) {
    if (s < kMPMinSemitones) s = kMPMinSemitones;
    if (s > kMPMaxSemitones) s = kMPMaxSemitones;
    return s;
}

// ---------------- logging (仅 Music 沙盒内) ----------------
static void MPLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[MusicPitch] %@", msg);

    static NSString *logPath = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *dir = dirs.firstObject ?: NSTemporaryDirectory();
        logPath = [dir stringByAppendingPathComponent:@"MusicPitch.log"];
    });
    if (!logPath) return;
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:logPath]) {
            [fm createFileAtPath:logPath contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (fh) {
            [fh seekToEndOfFile];
            NSData *d = [[msg stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            [fh writeData:d];
            [fh closeFile];
        }
    } @catch (NSException *e) {
        (void)e;
    }
}

static int gMPUIToken = 0;

static int MPReadSemitones(void) {
    uint64_t state = 0;
    if (gMPUIToken == 0) {
        notify_register_check(kMPNotifyName.UTF8String, &gMPUIToken);
    }
    if (gMPUIToken) {
        notify_get_state(gMPUIToken, &state);
    }
    return MPClampSemitones((int)(int64_t)state);
}

static void MPWriteSemitones(int semis) {
    semis = MPClampSemitones(semis);
    if (gMPUIToken == 0) {
        notify_register_check(kMPNotifyName.UTF8String, &gMPUIToken);
    }
    if (gMPUIToken) {
        notify_set_state(gMPUIToken, (uint64_t)(int64_t)semis);
    }
    notify_post(kMPNotifyName.UTF8String);
}

static NSString *MPNoteNameForShift(int semis) {
    static NSString *names[12] = { @"C", @"C♯", @"D", @"D♯", @"E", @"F", @"F♯", @"G", @"G♯", @"A", @"A♯", @"B" };
    int idx = ((semis % 12) + 12) % 12;
    return names[idx];
}

static UIColor *MPAccentColor(void) {
    return [UIColor colorWithRed:250.0 / 255.0 green:45.0 / 255.0 blue:72.0 / 255.0 alpha:1.0];
}

@protocol MPOverlayLayoutDelegate <NSObject>
- (void)overlayDidLayout:(UIView *)root;
@end

// 透明穿透容器：空白区域不拦截触摸，只有按钮/面板响应
@interface MPOverlayRootView : UIView
@property (nonatomic, weak) id<MPOverlayLayoutDelegate> layoutDelegate;
@end
@implementation MPOverlayRootView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self.layoutDelegate overlayDidLayout:self];
}
@end

static UIWindow *MPFindHostWindow(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return nil;
    UIWindow *fallback = nil;
    for (UIScene *s in app.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (s.activationState != UISceneActivationStateForegroundActive) {
            if (!fallback && ws.windows.count > 0) fallback = ws.windows.firstObject;
            continue;
        }
        for (UIWindow *win in ws.windows) {
            if (win.isKeyWindow && !win.hidden) return win;
        }
        for (UIWindow *win in ws.windows) {
            if (!win.hidden && win.alpha > 0.01) return win;
        }
        if (ws.windows.count > 0) return ws.windows.firstObject;
    }
    return fallback;
}

static NSString *const kMPPosXKey = @"com.hkx.musicpitch.entry.x";
static NSString *const kMPPosYKey = @"com.hkx.musicpitch.entry.y";

@interface MPPitchController : NSObject <MPOverlayLayoutDelegate>
@property (nonatomic, weak) UIWindow *hostWindow;
@property (nonatomic, strong) MPOverlayRootView *overlayRoot;
@property (nonatomic, strong) UIView *entryView;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UIVisualEffectView *panel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UIButton *minusButton;
@property (nonatomic, strong) UIButton *plusButton;
@property (nonatomic, strong) UIButton *resetButton;
@property (nonatomic, strong) UISelectionFeedbackGenerator *selectionFeedback;
@property (nonatomic, assign) int semitones;
@property (nonatomic, assign) CGFloat panelWidth;
@property (nonatomic, assign) CGFloat panelHeight;
- (UIButton *)makePillButtonWithTitle:(NSString *)title action:(SEL)action;
- (CGPoint)clampedEntryCenter:(CGPoint)c inBounds:(CGRect)b insets:(UIEdgeInsets)ins;
- (BOOL)attachToHostWindow;
- (void)overlayDidLayout:(UIView *)root;
- (void)applySemitones:(int)semis haptic:(BOOL)haptic;
- (void)refreshUI;
- (void)showPanel;
- (void)hidePanel;
@end

@implementation MPPitchController

- (instancetype)init {
    self = [super init];
    if (self) {
        _semitones = MPReadSemitones();
        _selectionFeedback = [[UISelectionFeedbackGenerator alloc] init];
        [_selectionFeedback prepare];
        _panelWidth = 340.0;
        _panelHeight = 272.0;
    }
    return self;
}

- (UIButton *)makePillButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.75;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.35] forState:UIControlStateDisabled];
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    b.layer.cornerRadius = 21.0;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (BOOL)buildUI {
    UIWindow *w = MPFindHostWindow();
    if (!w) return NO;
    self.hostWindow = w;

    MPOverlayRootView *root = [[MPOverlayRootView alloc] initWithFrame:w.bounds];
    root.backgroundColor = UIColor.clearColor;
    root.userInteractionEnabled = YES;
    root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    root.layoutDelegate = self;
    self.overlayRoot = root;

    CGRect bounds = w.bounds;

    // ---------------- 悬浮入口按钮 ----------------
    CGFloat entrySize = 48.0;
    UIView *entry = [[UIView alloc] initWithFrame:CGRectMake(bounds.size.width - 14.0 - entrySize,
                                                             bounds.size.height * 0.44,
                                                             entrySize, entrySize)];
    entry.backgroundColor = UIColor.clearColor;
    entry.userInteractionEnabled = YES;

    UIVisualEffectView *entryBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    entryBlur.frame = entry.bounds;
    entryBlur.userInteractionEnabled = NO;
    entryBlur.layer.cornerRadius = entrySize * 0.5;
    entryBlur.layer.cornerCurve = kCACornerCurveContinuous;
    entryBlur.layer.masksToBounds = YES;
    entryBlur.layer.borderWidth = 0.8;
    entryBlur.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    [entry addSubview:entryBlur];

    UIImageView *icon = [[UIImageView alloc] initWithFrame:entry.bounds];
    icon.contentMode = UIViewContentModeCenter;
    UIImageSymbolConfiguration *iconCfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
    UIImage *noteImg = [UIImage systemImageNamed:@"music.note" withConfiguration:iconCfg];
    icon.image = [noteImg imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    icon.tintColor = UIColor.whiteColor;
    icon.userInteractionEnabled = NO;
    [entry addSubview:icon];

    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(entrySize - 24.0, -5.0, 32.0, 19.0)];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightBold];
    badge.textColor = UIColor.whiteColor;
    badge.backgroundColor = MPAccentColor();
    badge.layer.cornerRadius = 9.5;
    badge.layer.masksToBounds = YES;
    badge.hidden = YES;
    badge.userInteractionEnabled = NO;
    [entry addSubview:badge];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(entryTapped)];
    [entry addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(entryPanned:)];
    [entry addGestureRecognizer:pan];

    // 位置记忆
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kMPPosXKey] && [ud objectForKey:kMPPosYKey]) {
        entry.center = CGPointMake([ud doubleForKey:kMPPosXKey], [ud doubleForKey:kMPPosYKey]);
    }
    entry.center = [self clampedEntryCenter:entry.center inBounds:bounds insets:w.safeAreaInsets];

    self.entryView = entry;
    self.badgeLabel = badge;
    [root addSubview:entry];

    // ---------------- 调音面板 ----------------
    UIBlurEffect *effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *panel = [[UIVisualEffectView alloc] initWithEffect:effect];
    panel.layer.cornerRadius = 28.0;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.masksToBounds = YES;
    panel.layer.borderWidth = 0.8;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    panel.hidden = YES;
    panel.alpha = 0.0;
    self.panel = panel;
    [root addSubview:panel];

    UIView *content = panel.contentView;
    CGFloat pw = self.panelWidth;
    CGFloat ph = self.panelHeight;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(22, 16, pw - 100, 24)];
    title.text = @"音调";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = UIColor.whiteColor;
    [content addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(pw - 22 - 30, 13, 30, 30);
    UIImage *xImg = [UIImage systemImageNamed:@"xmark"
                                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold]];
    [close setImage:[xImg imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithWhite:1.0 alpha:0.72];
    close.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.11];
    close.layer.cornerRadius = 15.0;
    [close addTarget:self action:@selector(hidePanelTapped) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:close];

    UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(22, 46, pw - 44, 44)];
    value.font = [UIFont systemFontOfSize:36 weight:UIFontWeightHeavy];
    value.textColor = UIColor.whiteColor;
    value.adjustsFontSizeToFitWidth = YES;
    value.minimumScaleFactor = 0.6;
    self.valueLabel = value;
    [content addSubview:value];

    UILabel *detail = [[UILabel alloc] initWithFrame:CGRectMake(22, 92, pw - 44, 18)];
    detail.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    detail.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    self.detailLabel = detail;
    [content addSubview:detail];

    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(22, 124, pw - 44, 32)];
    slider.minimumValue = (float)kMPMinSemitones;
    slider.maximumValue = (float)kMPMaxSemitones;
    slider.continuous = YES;
    slider.minimumTrackTintColor = MPAccentColor();
    slider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    slider.accessibilityLabel = @"音调半音";
    self.slider = slider;
    [content addSubview:slider];

    CGFloat usable = pw - 44.0;
    UILabel *minLab = [[UILabel alloc] initWithFrame:CGRectMake(22, 160, 100, 14)];
    minLab.text = @"−12 降八度";
    minLab.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    minLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:minLab];

    UILabel *midLab = [[UILabel alloc] initWithFrame:CGRectMake(22 + (usable - 60.0) * 0.5, 160, 60, 14)];
    midLab.text = @"0 原调";
    midLab.textAlignment = NSTextAlignmentCenter;
    midLab.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    midLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:midLab];

    UILabel *maxLab = [[UILabel alloc] initWithFrame:CGRectMake(pw - 22 - 100, 160, 100, 14)];
    maxLab.text = @"+12 升八度";
    maxLab.textAlignment = NSTextAlignmentRight;
    maxLab.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    maxLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    [content addSubview:maxLab];

    CGFloat by = 194.0;
    CGFloat gap = 8.0;
    CGFloat bw = (usable - gap * 2.0) / 3.0;
    UIButton *minus = [self makePillButtonWithTitle:@"−1 半音" action:@selector(minusTapped)];
    minus.frame = CGRectMake(22, by, bw, 42);
    self.minusButton = minus;
    [content addSubview:minus];

    UIButton *reset = [self makePillButtonWithTitle:@"还原" action:@selector(resetTapped)];
    reset.frame = CGRectMake(22 + bw + gap, by, bw, 42);
    self.resetButton = reset;
    [content addSubview:reset];

    UIButton *plus = [self makePillButtonWithTitle:@"+1 半音" action:@selector(plusTapped)];
    plus.frame = CGRectMake(22 + (bw + gap) * 2.0, by, bw, 42);
    self.plusButton = plus;
    [content addSubview:plus];

    panel.frame = CGRectMake((bounds.size.width - pw) * 0.5,
                             (bounds.size.height - ph) * 0.5 - bounds.size.height * 0.06,
                             pw, ph);

    [self refreshUI];
    MPLog(@"UI ready window=%@ bounds=%.0fx%.0f initial=%d",
          NSStringFromClass([w class]), bounds.size.width, bounds.size.height, self.semitones);
    return YES;
}

- (CGPoint)clampedEntryCenter:(CGPoint)c inBounds:(CGRect)b insets:(UIEdgeInsets)ins {
    CGFloat r = 24.0;
    CGFloat minX = ins.left + r + 8.0;
    CGFloat maxX = b.size.width - ins.right - r - 8.0;
    CGFloat minY = ins.top + r + 8.0;
    CGFloat maxY = b.size.height - ins.bottom - r - 12.0;
    if (maxX < minX) maxX = minX;
    if (maxY < minY) maxY = minY;
    c.x = MAX(minX, MIN(maxX, c.x));
    c.y = MAX(minY, MIN(maxY, c.y));
    return c;
}

- (BOOL)attachToHostWindow {
    if (!self.overlayRoot) return NO;
    UIWindow *w = MPFindHostWindow();
    if (!w) return NO;
    self.hostWindow = w;
    if (self.overlayRoot.superview == w) {
        [w bringSubviewToFront:self.overlayRoot];
        return YES;
    }
    [self.overlayRoot removeFromSuperview];
    self.overlayRoot.frame = w.bounds;
    [w addSubview:self.overlayRoot];
    [self overlayDidLayout:self.overlayRoot];
    return YES;
}

- (void)windowDidBecomeKey:(NSNotification *)note {
    UIWindow *key = nil;
    if ([note.object isKindOfClass:[UIWindow class]]) key = (UIWindow *)note.object;
    if (!key) key = MPFindHostWindow();
    if (!key) return;
    if (self.overlayRoot.superview != key) {
        [self attachToHostWindow];
    }
}

- (void)overlayDidLayout:(UIView *)root {
    CGFloat bw = root.bounds.size.width;
    CGFloat bh = root.bounds.size.height;
    if (bw <= 0 || bh <= 0) return;
    UIEdgeInsets ins = self.hostWindow ? self.hostWindow.safeAreaInsets : UIEdgeInsetsZero;
    CGPoint ec = [self clampedEntryCenter:self.entryView.center inBounds:root.bounds insets:ins];
    if (self.entryView.center.x != ec.x || self.entryView.center.y != ec.y) {
        self.entryView.center = ec;
    }
    CGFloat pw = MIN(self.panelWidth, bw - 32.0);
    CGFloat ph = self.panelHeight;
    self.panel.frame = CGRectMake((bw - pw) * 0.5, (bh - ph) * 0.5 - bh * 0.06, pw, ph);
}

- (void)applySemitones:(int)semis haptic:(BOOL)haptic {
    semis = MPClampSemitones(semis);
    if (semis == self.semitones) {
        [self refreshUI];
        return;
    }
    self.semitones = semis;
    MPWriteSemitones(semis);
    if (haptic) {
        [self.selectionFeedback selectionChanged];
        [self.selectionFeedback prepare];
    }
    [self refreshUI];
    MPLog(@"UI set semitones=%+d", semis);
}

- (void)refreshUI {
    int s = self.semitones;
    if (lroundf(self.slider.value) != (long)s) {
        self.slider.value = (float)s;
    }
    if (s == 0) {
        self.valueLabel.text = @"原调";
        self.detailLabel.text = @"未改变音高 · 与原曲一致";
        self.badgeLabel.hidden = YES;
        self.resetButton.enabled = NO;
        self.resetButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
        self.resetButton.alpha = 0.45;
    } else {
        self.valueLabel.text = [NSString stringWithFormat:@"%+d 半音", s];
        NSString *dir = s > 0 ? @"升调" : @"降调";
        self.detailLabel.text = [NSString stringWithFormat:@"%@ %d 个半音 · 音高 C → %@（不变速）",
                                 dir, abs(s), MPNoteNameForShift(s)];
        self.badgeLabel.text = [NSString stringWithFormat:@"%+d", s];
        self.badgeLabel.hidden = NO;
        self.resetButton.enabled = YES;
        self.resetButton.backgroundColor = MPAccentColor();
        self.resetButton.alpha = 1.0;
    }
    self.minusButton.enabled = (s > kMPMinSemitones);
    self.plusButton.enabled = (s < kMPMaxSemitones);
    self.minusButton.alpha = self.minusButton.enabled ? 1.0 : 0.38;
    self.plusButton.alpha = self.plusButton.enabled ? 1.0 : 0.38;
}

- (void)showPanel {
    [self.overlayRoot bringSubviewToFront:self.panel];
    [self.overlayRoot bringSubviewToFront:self.entryView];
    self.panel.hidden = NO;
    self.panel.alpha = 0.0;
    self.panel.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.5
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.panel.alpha = 1.0;
        self.panel.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)hidePanel {
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.panel.alpha = 0.0;
        self.panel.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(BOOL finished) {
        if (self.panel.alpha < 0.05) {
            self.panel.hidden = YES;
            self.panel.transform = CGAffineTransformIdentity;
        }
    }];
}

- (void)entryTapped {
    if (self.panel.hidden) {
        [self showPanel];
    } else {
        [self hidePanel];
    }
}

- (void)hidePanelTapped {
    [self hidePanel];
}

- (void)entryPanned:(UIPanGestureRecognizer *)pan {
    UIView *v = self.entryView;
    UIView *parent = v.superview;
    if (!parent) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        [parent bringSubviewToFront:v];
        if (!self.panel.hidden) [parent bringSubviewToFront:self.panel];
    }
    CGPoint t = [pan translationInView:parent];
    CGPoint c = v.center;
    c.x += t.x;
    c.y += t.y;
    UIEdgeInsets ins = self.hostWindow ? self.hostWindow.safeAreaInsets : UIEdgeInsetsZero;
    v.center = [self clampedEntryCenter:c inBounds:parent.bounds insets:ins];
    [pan setTranslation:CGPointZero inView:parent];
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:v.center.x forKey:kMPPosXKey];
        [ud setDouble:v.center.y forKey:kMPPosYKey];
        [ud synchronize];
        [self.selectionFeedback selectionChanged];
        [self.selectionFeedback prepare];
    }
}

- (void)resetTapped {
    [self applySemitones:0 haptic:YES];
}

- (void)minusTapped {
    [self applySemitones:self.semitones - 1 haptic:YES];
}

- (void)plusTapped {
    [self applySemitones:self.semitones + 1 haptic:YES];
}

- (void)sliderChanged:(UISlider *)slider {
    int s = (int)lroundf(slider.value);
    [self applySemitones:s haptic:YES];
    if ((int)lroundf(slider.value) != s) slider.value = (float)s;
}

@end

static MPPitchController *gMPController = nil;

static BOOL MPStartMusicUI(void) {
    if (gMPController) return YES;
    @try {
        MPPitchController *c = [[MPPitchController alloc] init];
        if ([c buildUI]) {
            gMPController = c;
            [c attachToHostWindow];
            [[NSNotificationCenter defaultCenter] addObserver:c
                                                 selector:@selector(windowDidBecomeKey:)
                                                     name:UIWindowDidBecomeKeyNotification
                                                   object:nil];
            return YES;
        }
    } @catch (NSException *e) {
        MPLog(@"UI exception: %@ - %@", e.name, e.reason);
    }
    gMPController = nil;
    return NO;
}

static void MPTryStartMusicUI(int attempt) {
    if (gMPController) return;
    if (MPStartMusicUI()) {
        MPLog(@"UI attached at attempt %d", attempt);
        return;
    }
    if (attempt < 30) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MPTryStartMusicUI(attempt + 1);
        });
    } else {
        MPLog(@"UI gave up: no host window after %d attempts", attempt);
    }
}

// ============================================================================

// ============================================================================
//                                   entry
// ============================================================================

%ctor {
    @autoreleasepool {
        NSString *proc = NSProcessInfo.processInfo.processName;
        if (![proc isEqualToString:@"Music"]) return;
        MPLog(@"loaded into Music (UI only, no audio code)");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MPTryStartMusicUI(0);
        });
    }
}
