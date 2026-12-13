#import "LFLyricListView.h"
#import "LFLyricRow.h"
#import "LFPreferences.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>

/// 相机 App 是不是正在跑。锁屏长按相机打开的是独立的 Camera 进程，
/// 所以「进程在跑」是很硬的证据。它只用来给遮挡判断做二次确认，
/// 绝不单独触发隐藏 —— 相机退到后台但进程还没回收时不会误伤歌词。
///
/// 这里用 dlsym 取 libproc 的两个函数，不在链接期依赖它们：
/// 一方面 Theos 的 iOS SDK 里没有 libproc.h（写 <libproc.h> 会整段被编译掉，
/// 3.6.9 就是这么失效的），另一方面万一某个系统版本没导出这两个符号，
/// 拿不到就返回 NO，绝不能让 dylib 加载失败。
static BOOL LFCameraAppIsRunning(void) {
    typedef int (*LFListFn)(void *, int);
    typedef int (*LFNameFn)(int, void *, unsigned int);
    static LFListFn listFn = NULL;
    static LFNameFn nameFn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/libproc.dylib", RTLD_LAZY);
        if (!h) h = RTLD_DEFAULT;
        listFn = (LFListFn)dlsym(h, "proc_listallpids");
        nameFn = (LFNameFn)dlsym(h, "proc_name");
    });

    // 1 秒缓存：这个函数挂在 0.5 秒一次的心跳里，没必要每次都遍历进程表。
    static BOOL cached = NO;
    static CFTimeInterval cachedAt = 0;
    CFTimeInterval now = CACurrentMediaTime();
    if (cachedAt > 0 && (now - cachedAt) < 1.0) return cached;

    BOOL found = NO;
    do {
        if (!listFn || !nameFn) break;
        int cap = listFn(NULL, 0);
        if (cap <= 0) break;
        cap += 32;
        pid_t *pids = (pid_t *)calloc((size_t)cap, sizeof(pid_t));
        if (!pids) break;
        int n = listFn(pids, cap * (int)sizeof(pid_t));
        for (int i = 0; i < n && !found; i++) {
            char name[64] = {0};
            if (nameFn(pids[i], name, sizeof(name)) <= 0) continue;
            if (strcmp(name, "Camera") == 0) found = YES;
        }
        free(pids);
    } while (0);

    cached = found;
    cachedAt = now;
    return found;
}

#pragma mark - 锁屏「呈现状态」探测（1.4.1 的真正判据）

/// 从 1.4.1 的二进制里反出来的三件套：
///     NSClassFromString(@"SBCoverSheetPresentationManager")
///     → sharedInstanceIfExists
///     → isPresented
/// 为什么非它不可：锁屏长按相机（控制中心里的相机同理）时，SpringBoard **不会**
/// dismiss cover sheet 的 ViewController —— 所以 viewWillDisappear 不响、时钟和
/// 播放器卡片也还「活着」（hidden/alpha 都正常），我们这边所有基于
/// 「VC 没了 / 卡片没了 / 类名像相机」的判据全都抓不到这一下。
/// 真正变化的是「呈现状态」：cover sheet 从 presented 翻成 not presented。
/// 1.4.1 就是靠这一个布尔值活着，所以它没有这个 bug。
static id LFCoverSheetPresentationManager(void) {
    static id mgr = nil;
    static BOOL looked = NO;
    if (looked) return mgr;
    looked = YES;

    Class cls = NSClassFromString(@"SBCoverSheetPresentationManager");
    if (!cls) return nil;
    SEL ifExists = sel_registerName("sharedInstanceIfExists");
    SEL shared = sel_registerName("sharedInstance");
    if ([cls respondsToSelector:ifExists]) {
        mgr = ((id (*)(id, SEL))objc_msgSend)(cls, ifExists);
    } else if ([cls respondsToSelector:shared]) {
        mgr = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
    }
    return mgr;
}

/// cover sheet 此刻是不是「正在呈现」。available 回传这个判据能不能用。
static BOOL LFQueryCoverSheetPresented(BOOL *available) {
    if (available) *available = NO;
    id mgr = LFCoverSheetPresentationManager();
    if (!mgr) return NO;

    SEL isPresented = sel_registerName("isPresented");
    if ([mgr respondsToSelector:isPresented]) {
        BOOL v = ((BOOL (*)(id, SEL))objc_msgSend)(mgr, isPresented);
        if (available) *available = YES;
        return v;
    }
    // 兜底：个别版本把它只暴露成 KVC 可读的属性
    @try {
        id v = [mgr valueForKey:@"presented"];
        if ([v isKindOfClass:[NSNumber class]]) {
            if (available) *available = YES;
            return [v boolValue];
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

/// 前台 App 是谁。锁屏正常时是 SpringBoard；长按相机开了相机，就是 com.apple.camera。
/// 只在「明确等于相机」时才当证据用 —— 拿不到、或者返回别的值，一律不动，绝不误伤歌词。
static NSString *LFFrontmostBundleID(void) {
    static Class wsCls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ wsCls = NSClassFromString(@"LSApplicationWorkspace"); });
    if (!wsCls) return nil;

    SEL def = sel_registerName("defaultWorkspace");
    if (![wsCls respondsToSelector:def]) return nil;
    id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, def);
    if (!ws) return nil;

    SEL fm = sel_registerName("frontmostApplication");
    if (![ws respondsToSelector:fm]) return nil;
    id app = ((id (*)(id, SEL))objc_msgSend)(ws, fm);
    if (!app) return nil;

    SEL bid = sel_registerName("bundleIdentifier");
    if (![app respondsToSelector:bid]) return nil;
    id v = ((id (*)(id, SEL))objc_msgSend)(app, bid);
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

/// 这一层（或它的祖先，走到 stopAt 为止）有没有实打实的底色？
/// 用来把「相机那种真的挡住画面的层」和「锁屏上常驻的透明容器」分开。
static BOOL LFHasOpaqueBacking(UIView *view, UIView *stopAt) {
    UIView *cur = view;
    NSInteger guard = 0;
    while (cur && cur != stopAt && guard++ < 40) {
        if (cur.opaque) return YES;
        if (cur.backgroundColor && CGColorGetAlpha(cur.backgroundColor.CGColor) > 0.5) return YES;
        CGColorRef bg = cur.layer.backgroundColor;
        if (bg && CGColorGetAlpha(bg) > 0.5) return YES;
        cur = cur.superview;
    }
    return NO;
}

/// 把视图树写进黑匣子日志（设置里「查看上次崩溃现场」能直接看到）。
/// 只在「Camera 进程在跑，但我们没能判定出遮挡」时调用，5 秒最多一次 ——
/// 这样万一判据还是不灵，下一次就有真实的类名和层级可依，不用再靠猜。
static void LFDumpViewToFile(FILE *fp, UIView *v, int depth) {
    if (!v || depth > 3) return;
    char pad[40];
    memset(pad, ' ', sizeof(pad));
    int n = depth * 2;
    if (n > 30) n = 30;
    pad[n] = '\0';
    CGRect r = v.frame;
    fprintf(fp, "%s%s  %.0f,%.0f %.0fx%.0f  hidden=%d alpha=%.2f\n",
            pad, NSStringFromClass([v class]).UTF8String,
            r.origin.x, r.origin.y, r.size.width, r.size.height,
            v.hidden ? 1 : 0, v.alpha);
    NSInteger i = 0;
    for (UIView *sub in v.subviews) {
        if (i++ >= 24) { fprintf(fp, "%s  ...\n", pad); break; }
        LFDumpViewToFile(fp, sub, depth + 1);
    }
}

static void LFDumpHostOnce(UIView *host) {
    static CFTimeInterval last = 0;
    CFTimeInterval now = CACurrentMediaTime();
    if (last > 0 && now - last < 5.0) return;
    last = now;
    FILE *fp = fopen("/var/mobile/Library/Preferences/.lfx_trace.log", "a");
    if (!fp) return;
    fprintf(fp, "---- camera up but not detected ----\n");
    LFDumpViewToFile(fp, host, 0);
    fclose(fp);
}

static NSString *LFStyleName(NSInteger mode) {
    switch (mode) {
        case 1:  return @"居中景深模糊";
        case 2:  return @"左对齐卡拉OK + 双语";
        case 3:  return @"ColorFlow 封面自适应";
        default: return @"居中景深模糊";
    }
}

/// 一首歌最多铺这么多行。正常歌曲 60~150 行，500 行已经是极端长歌词/合并版；
/// 真遇到几千行（某些 LRC 把副歌重复几百遍），铺满视图会直接把 SpringBoard 拖死。
static const NSInteger kLFMaxRows = 500;

#pragma mark - 弱代理

/// CADisplayLink / NSTimer 都会强引用 target。直接拿 self 当 target 的话，
/// 「self → link → self」就成了环，dealloc 永远不来，整个歌词层永久泄漏并继续 60fps 跑。
/// 这个代理只弱持有真实 target，交给它去转发。
@interface LFWeakProxy : NSObject
@property (nonatomic, weak) id target;
+ (instancetype)proxyWithTarget:(id)target;
@end

@implementation LFWeakProxy
+ (instancetype)proxyWithTarget:(id)target {
    LFWeakProxy *p = [LFWeakProxy new];
    p.target = target;
    return p;
}
- (BOOL)respondsToSelector:(SEL)aSelector {
    return [self.target respondsToSelector:aSelector];
}
- (id)forwardingTargetForSelector:(SEL)aSelector {
    return self.target;
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    return [self.target methodSignatureForSelector:sel];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    if ([self.target respondsToSelector:invocation.selector]) {
        [invocation invokeWithTarget:self.target];
    }
}
@end

@interface LFLyricListView () <UIScrollViewDelegate, UIGestureRecognizerDelegate>

/// 不滚动的容器：渐变遮罩挂在它身上。
/// 之前遮罩挂在 _scroll.layer 上，而 UIScrollView 的 bounds.origin 就是 contentOffset，
/// 遮罩只在 layoutSubviews 里设过一次，歌詞一往上滚遮罩就跟着"留"在原地并漂出屏幕，
/// 整层歌词被 mask 裁成透明 —— 画面没了、视图还在，所以还能点着跳转。
@property (nonatomic, strong) UIView *viewport;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) NSMutableArray<LFLyricRow *> *rows;
@property (nonatomic, strong) CAGradientLayer *fadeMask;
@property (nonatomic) BOOL wantVisible;
@property (nonatomic) NSTimeInterval lastReassert;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, strong) LFWeakProxy *linkProxy;
@property (nonatomic, strong) UIPanGestureRecognizer *hpan;

@property (nonatomic, strong, nullable) LFLyricTrack *track;
/// 当前已铺好的歌词指纹（行数 + 首末行时间）。
/// 锁屏这一圈里 MediaRemote 会反复推同一首歌的信息，每次回调都可能重新取一次词；
/// 如果每来一次就拆掉几百个 view 重铺一遍，主线程会被无限重建拖死 —— 那正是「注销」的典型成因。
@property (nonatomic, copy) NSString *trackSignature;
@property (nonatomic) NSInteger activeIndex;
@property (nonatomic) NSInteger lastAppliedIndex;
/// 上一次做景深排版时用的「中心行」。用户翻歌词时用来判断要不要重排。
@property (nonatomic) NSInteger styledAnchor;
@property (nonatomic) BOOL userScrolling;
/// 自动量出来的「锁屏播放器卡片上边缘」（window 坐标 y，0 = 没量到）。
/// 详见 refreshPlayerTopY。
@property (nonatomic) CGFloat playerTopY;
/// 播放器卡片这一帧是否真的还看得见（见 refreshPlayerTopY / LFEffectivelyVisible）。
@property (nonatomic) BOOL playerCardVisible;
/// 曾经量到过播放器卡片。从没量到过的机型不走「量不到就藏」这条规则，免得把功能整块关死。
@property (nonatomic) BOOL everSawPlayerCard;
/// 连续多少次量不到卡片（0.5s 一次）。
@property (nonatomic) NSInteger cardMissTicks;
/// 上一次量到的播放器卡片（weak）。判断「内容有没有被别的东西盖住」要用它当锚点。
@property (nonatomic, weak) UIView *playerCardView;

/// 锁屏主页面（CSMainPageView）。danny 2.0.3 就是靠它横向滑走的距离来判断
/// 「相机页 / 负一屏」—— 比按类名找相机视图可靠得多。
@property (nonatomic, weak) UIView *mainPageView;

- (CGFloat)lockScreenPageShift;
- (UIView *)lockScreenMainPageView;
- (UIView *)touchBlocker;
- (UIView *)commonAncestorWith:(UIView *)other;
- (BOOL)raiseAboveBlocker:(UIView *)blocker;
- (void)hideForCover;

/// 呈现状态探测（见 probeLockScreenAway）。
/// 校准只做一次（每次 SpringBoard 启动）：校准那次必须读到「正在呈现」，
/// 读不到就说明这个系统版本的语义不一样，这条判据直接弃用，不硬套。
@property (nonatomic) BOOL probeCalibrated;
@property (nonatomic) BOOL probeUsable;
@property (nonatomic) NSInteger probeAwayTicks;
@property (nonatomic) BOOL probeAwayNow;
@property (nonatomic) CFTimeInterval lastProbeAt;
@property (nonatomic) BOOL resumeScheduled;
@property (nonatomic, strong) NSTimer *resumeTimer;

@property (nonatomic, strong) UIVisualEffectView *hud;
@property (nonatomic, strong) UILabel *hudLabel;
@property (nonatomic, strong) NSTimer *hudTimer;

@property (nonatomic, strong) UIVisualEffectView *toast;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, strong) NSTimer *toastTimer;

@property (nonatomic) CGFloat adjustStartY;
@property (nonatomic) NSTimeInterval adjustStartOffset;
@property (nonatomic) BOOL adjusting;

/// 把「整体不透明度」偏好应用到歌词滚动层上
- (void)applyGlobalOpacity;

@end

@implementation LFLyricListView {
    BOOL _hpanDecided;
    BOOL _hpanHorizontal;
    BOOL _hpanFired;
}

/// 自定义了 setter（要顺带清掉探测状态），把 ivar 显式绑上，避免合成规则带来的差异
@synthesize lockScreenPresented = _lockScreenPresented;

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        self.alpha = 0;
        _activeIndex = NSNotFound;
        _styledAnchor = NSNotFound;
        _rows = [NSMutableArray array];
        _lockScreenPresented = YES;

        _scroll = [[UIScrollView alloc] initWithFrame:self.bounds];
        _scroll.backgroundColor = [UIColor clearColor];
        _scroll.showsVerticalScrollIndicator = NO;
        _scroll.showsHorizontalScrollIndicator = NO;
        _scroll.alwaysBounceVertical = YES;
        _scroll.alwaysBounceHorizontal = NO;
        _scroll.directionalLockEnabled = YES;   // 起手是纵向就锁纵向，别横着带歪
        _scroll.delegate = self;
        _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;

        _viewport = [[UIView alloc] initWithFrame:self.bounds];
        _viewport.backgroundColor = [UIColor clearColor];
        _viewport.clipsToBounds = NO;
        [_viewport addSubview:_scroll];
        [self addSubview:_viewport];

        [_scroll.panGestureRecognizer addTarget:self action:@selector(panHint:)];

        _fadeMask = [CAGradientLayer layer];
        _fadeMask.colors = @[(id)[UIColor clearColor].CGColor,
                             (id)[UIColor blackColor].CGColor,
                             (id)[UIColor blackColor].CGColor,
                             (id)[UIColor clearColor].CGColor];
        _fadeMask.locations = @[@0.0, @0.14, @0.84, @1.0];
        // 挂在不会滚动的 viewport 上，遮罩永远对齐可视区，不随内容偏移
        _viewport.layer.mask = _fadeMask;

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

        // 单指左右滑切排版。
        // 注意：不能用 UISwipeGestureRecognizer —— 它是离散手势，
        // 会被 UIScrollView 的 pan 先一步吃掉，永远不触发。
        // 改成自己判方向的 pan，并允许和纵向滚动同时识别。
        _hpan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                        action:@selector(handleHorizontalPan:)];
        _hpan.maximumNumberOfTouches = 1;
        _hpan.cancelsTouchesInView = NO;
        _hpan.delegate = self;
        [_scroll addGestureRecognizer:_hpan];

        // 滚动插值：60fps 把 contentOffset 平滑推向当前行，
        // 比 UIView 动画稳得多，也不会和手指拖动打架。
        // 注意 target 必须是弱代理：CADisplayLink 会强引用 target，
        // 直接传 self 就形成「self → link → self」的环，dealloc 永远不会被调用，
        // 整个歌词层（几十个 label + 滤镜 + 一个 60fps 定时器）就永久泄漏在 SpringBoard 里。
        _linkProxy = [LFWeakProxy proxyWithTarget:self];
        _link = [CADisplayLink displayLinkWithTarget:_linkProxy selector:@selector(onFrame)];
        _link.paused = YES;
        [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)dealloc {
    [_link invalidate];
    [_resumeTimer invalidate];
}

#pragma mark - 布局

- (void)layoutSubviews {
    [super layoutSubviews];
    _viewport.frame = self.bounds;
    _scroll.frame = _viewport.bounds;
    _fadeMask.frame = _viewport.bounds;

    CGFloat half = self.bounds.size.height / 2.0;
    _scroll.contentInset = UIEdgeInsetsMake(half, 0, half, 0);

    if (_rows.count && fabs(_scroll.bounds.size.width - [self lastLayoutWidth]) > 0.5) {
        [self layoutRows];
        [self snapToActive];
    }
    [self layoutHUD];
    [self applyGlobalOpacity];
}

/// 歌词整体不透明度：乘在每一行自己的 alpha 之上。
/// UIView 的 alpha 是累积的，所以景深衰减（远处更淡）、当前行高亮都原样保留，
/// 只是整块再淡一层 —— 「半透明歌词、让壁纸透出来」调的就是这个。
///
/// 不能直接改 self.alpha：那是 show / hide 的开关（0 ↔ 1），同时也是 hitTest
/// 判断「这一层还在不在」的依据，拿它当透明度会顺带把手势和触摸一起关掉。
- (void)applyGlobalOpacity {
    CGFloat a = [LFPreferences shared].lyricOpacity;
    if (!isfinite(a) || a < 0.01) a = 1.0;
    if (fabs(_scroll.alpha - a) < 0.001) return;
    _scroll.alpha = a;
}

- (CGFloat)lastLayoutWidth {
    return _rows.firstObject ? _rows.firstObject.bounds.size.width : 0;
}

- (NSInteger)mode {
    return [LFPreferences shared].displayMode;
}

- (void)layoutRows {
    CGFloat width = self.bounds.size.width;
    // isfinite 而不是 <1：NaN 和任何数比较都是 false，会一路漏下去变成
    // contentSize = NaN → UIScrollView 内部算出 NaN 的 offset → CALayerInvalidGeometry 崩溃
    if (!isfinite(width) || width < 1) return;
    CGFloat y = 0;
    for (LFLyricRow *row in _rows) {
        CGFloat h = [row layoutForWidth:width mode:[self mode]
                                  prefs:[LFPreferences shared] palette:self.palette];
        if (!isfinite(h) || h < 0) h = 0;
        row.frame = CGRectMake(0, y, width, h);
        y += h;
    }
    if (!isfinite(y)) { y = 0; }
    _scroll.contentSize = CGSizeMake(width, y);

    CGPoint o = _scroll.contentOffset;
    if (!isfinite(o.x) || !isfinite(o.y)) {
        _scroll.contentOffset = CGPointZero;
    } else if (o.x != 0) {
        _scroll.contentOffset = CGPointMake(0, o.y);
    }
}

- (void)rebuildRows {
    for (LFLyricRow *r in _rows) [r removeFromSuperview];
    [_rows removeAllObjects];

    NSArray<LFLyricLine *> *lines = _track.lines;
    NSInteger n = (NSInteger)lines.count;
    if (n > kLFMaxRows) n = kLFMaxRows;      // 安全阀：绝不铺出几千行
    for (NSInteger i = 0; i < n; i++) {
        LFLyricRow *row = [[LFLyricRow alloc] initWithLine:lines[i] rowIndex:i];
        [_scroll addSubview:row];
        [_rows addObject:row];
    }
    [self layoutRows];
}

#pragma mark - 数据

- (NSString *)signatureForTrack:(LFLyricTrack *)t {
    if (!t.lines.count) return @"";
    LFLyricLine *f = t.lines.firstObject;
    LFLyricLine *l = t.lines.lastObject;
    return [NSString stringWithFormat:@"%lu|%.2f|%.2f|%lu",
            (unsigned long)t.lines.count, f.time, l.time, (unsigned long)l.text.length];
}

- (void)setLyricTrack:(LFLyricTrack *)track {
    @try {
        NSString *sig = [self signatureForTrack:track];
        // 同一份歌词重复送进来：只把可见性推回去，绝不动已经铺好的行
        if (sig.length && _rows.count && [sig isEqualToString:_trackSignature]) {
            _track = track;
            if (!_wantVisible) [self show];
            return;
        }
        _track = track;
        _trackSignature = sig;
        _activeIndex = NSNotFound;
        _userScrolling = NO;
        if (!track.lines.count) {
            [self clear];
            return;
        }
        [self rebuildRows];
        [self show];
    } @catch (NSException *e) {
        // 任何异常都在这里终止，绝不让它冒到 SpringBoard 顶层（那等于直接注销）
        NSLog(@"[LyricFlowX] 歌词渲染异常: %@", e);
        [self clear];
    }
}

- (void)clear {
    _track = nil;
    _trackSignature = nil;
    _activeIndex = NSNotFound;
    _lastAppliedIndex = NSNotFound;
    _wantVisible = NO;
    for (LFLyricRow *r in _rows) [r removeFromSuperview];
    [_rows removeAllObjects];
    _link.paused = YES;
    [UIView animateWithDuration:0.2 animations:^{ self.alpha = 0; }];
}

- (void)hide {
    _wantVisible = NO;
    _link.paused = YES;
    [UIView animateWithDuration:0.2 animations:^{ self.alpha = 0; }];
}

/// 锁屏出现/消失时把探测的连续计数清掉（基线只在 SpringBoard 启动后校准一次）。
- (void)setLockScreenPresented:(BOOL)presented {
    if (_lockScreenPresented == presented) return;
    _lockScreenPresented = presented;
    _probeAwayTicks = 0;
    _probeAwayNow = NO;
    _lastProbeAt = 0;
}

- (void)show {
    if (!_rows.count) return;
    // 锁屏被相机顶掉了就别点亮 —— 这条同时挡住切歌、取词回来的路径，
    // 不然那些路径会绕过 0.5 秒一次的心跳，歌词在相机画面上闪一下。
    if (!_lockScreenPresented) return;
    if ([self lockScreenPageShift] > 0.10) return;   // 主页面横滑走了 = 相机页/负一屏
    if ([self probeLockScreenAway]) return;
    // 锁屏内容被藏起来了（相机 / 别的全屏界面盖着）就别点亮。
    // 切歌、取词这些路径都会走到 show，只靠 0.5 秒一次的 reassert 拦，
    // 中间会闪一下歌词浮在相机上。
    if (_everSawPlayerCard) {
        [self refreshPlayerTopY];
        if (!_playerCardVisible || [self lockScreenContentOccluded]) return;
    }
    _wantVisible = YES;
    if (self.hidden) self.hidden = NO;
    if (self.alpha < 0.98) {
        [UIView animateWithDuration:0.25 animations:^{ self.alpha = 1; }];
    }

    if (_activeIndex != NSNotFound && _activeIndex < (NSInteger)_rows.count) {
        // 不可见期间 updateAtTime 只记索引不刷样式（省 CPU），所以这里必须无动画重刷一遍，
        // 否则刚重建的行会以默认 alpha=1 全部亮着。
        _lastAppliedIndex = NSNotFound;
        [self applyActiveIndexAnimated:NO];

        // 画面位置和当前行差得多（解锁后回锁屏、系统重建层级）：
        // 直接对齐，不要从旧 contentOffset 慢慢插值过去。
        // 慢慢滚的观感就是「歌词还停在上次那个进度，然后才一点点追上来」。
        // 用户正在手动拨歌词（_userScrolling）时不动，别抢他的手势。
        if (!_userScrolling) {
            CGFloat target = [self offsetForRow:_activeIndex];
            if (fabs(_scroll.contentOffset.y - target) > self.bounds.size.height * 0.6) {
                [self snapToActive];
            }
        }
    }
    _link.paused = NO;
    [self applyGlobalOpacity];
}

/// 锁屏下拉出来的搜索界面是不是正摆在上面。
/// 只看「可见、有尺寸、类名带 Search」的兄弟视图 —— 判断失败最多是歌词压在搜索页上（不好看但不影响使用），
/// 反过来（误判成有搜索而不抬层级）才会让歌词重新摸不着，所以宁可宽松一点。
+ (BOOL)hostShowsSearch:(UIView *)host {
    for (UIView *v in host.subviews) {
        if (v.hidden || v.alpha < 0.05 || !v.userInteractionEnabled) continue;
        if (v.bounds.size.width < 1 || v.bounds.size.height < 1) continue;
        NSString *cls = NSStringFromClass([v class]);
        if ([cls rangeOfString:@"Search" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

/// 这个视图是不是「铺满整屏」——锁屏相机、搜索页、通知中心都是这种。
/// 只看窗口坐标里的实际尺寸：小胶囊、按钮、卡片都不算。
static BOOL LFCoversScreenRect(UIView *v, UIWindow *win) {
    if (!v || win == nil || !v.window) return NO;
    if (v.hidden || v.alpha < 0.02) return NO;
    CGSize screen = win.bounds.size;
    if (screen.width < 1 || screen.height < 1) return NO;
    CGRect r = [v convertRect:v.bounds toView:win];
    if (!isfinite(r.size.width) || !isfinite(r.size.height)) return NO;
    return (r.size.width >= screen.width * 0.9 && r.size.height >= screen.height * 0.85);
}

/// 这个视图自己（或它的一级子视图）有没有实底？
/// 只看它这一层，不往上找祖先 —— 窗户肯定是不透明的，往上找永远为真。
static BOOL LFSelfIsBacked(UIView *v) {
    if (!v) return NO;
    if (v.opaque) return YES;
    CGColorRef bg = v.layer.backgroundColor;
    if (bg && CGColorGetAlpha(bg) > 0.5) return YES;
    if (v.backgroundColor && CGColorGetAlpha(v.backgroundColor.CGColor) > 0.5) return YES;
    for (UIView *s in v.subviews) {
        if (s.hidden || s.alpha < 0.05) continue;
        if (s.opaque) return YES;
        CGColorRef sb = s.layer.backgroundColor;
        if (sb && CGColorGetAlpha(sb) > 0.5) return YES;
        if (s.backgroundColor && CGColorGetAlpha(s.backgroundColor.CGColor) > 0.5) return YES;
    }
    return NO;
}

/// 子树里有没有跨进程远程视图 / 场景宿主（锁屏相机的取景框就是这种东西）。
static BOOL LFHasRemoteContent(UIView *v, int depth) {
    if (!v || depth > 3) return NO;
    NSString *lower = [NSStringFromClass([v class]) lowercaseString];
    if ([lower rangeOfString:@"remote"].location != NSNotFound) return YES;
    if ([lower rangeOfString:@"hosting"].location != NSNotFound) return YES;
    for (UIView *s in v.subviews) {
        if (LFHasRemoteContent(s, depth + 1)) return YES;
    }
    return NO;
}

/// 这一层算不算「盖住歌词的东西」：铺满全屏，而且不是那种透明容器。
/// 必须排除透明容器，不然系统重建播放器那套视图时我们会被塞到它后面
/// —— 歌词整块看不见，比压在相机上严重得多。
- (BOOL)isCoveringView:(UIView *)v {
    if (!LFCoversScreenRect(v, self.window)) return NO;
    // 播放器卡片（含它的外层容器）不算遮挡物 —— MediaRemoteUI 那套类名里
    // 很容易带 Remote，认错就会把歌词塞到播放器后面，整块看不见。
    if (_playerCardView && (v == _playerCardView || [_playerCardView isDescendantOfView:v])) return NO;
    if (LFSelfIsBacked(v)) return YES;
    if (LFHasRemoteContent(v, 0)) return YES;
    if (_probeAwayNow) return YES;
    return NO;
}

/// 我上面压着全屏层吗？
/// 返回 0 = 没有；1 = 同一个父视图里（可以直接把自己挪到它下面）；
///      2 = 更上层（跨分支，动不了层级，只能先藏起来）。
/// 相机是从 cover sheet 这一层插进来的 —— 「歌词浮在取景框上」的根源就是我们
/// 每 0.5 秒把自己抬到最上层，正好抬到它上面；1.4.1 从不抬（整个二进制里
/// 连一次 bringSubviewToFront 都没有）。
- (NSInteger)coverLevelAboveSelf {
    UIWindow *win = self.window;
    if (!win) return 0;

    UIView *cur = self;
    NSInteger depth = 0;
    while (cur && cur.superview && depth++ < 8) {
        UIView *parent = cur.superview;
        NSArray<UIView *> *subs = parent.subviews;
        NSUInteger idx = [subs indexOfObjectIdenticalTo:cur];
        if (idx == NSNotFound) break;

        for (NSUInteger i = idx + 1; i < subs.count; i++) {
            if (![self isCoveringView:subs[i]]) continue;
            if (cur == self) return 1;
            // 跨分支的更要小心：锁屏自己那一套容器里也可能有铺满全屏的子视图，
            // 认错就会把歌词整块藏掉。跨层只认「远程视图 / 场景宿主」这种铁证。
            if (LFHasRemoteContent(subs[i], 0) || _probeAwayNow) return 2;
        }
        if ([parent isKindOfClass:[UIWindow class]]) break;
        cur = parent;
    }
    return 0;
}

/// 紧挨在我下面的那一层如果是「远程取景框」这种全屏东西，就把它当相机。
/// 有些系统版本不是把相机后插进来，而是早就建好、需要时显示出来 ——
/// 那种情况下相机一直压在我们**下面**，我们反而要主动钻到它下面去，
/// 不然一直待在最上层就永远盖着它。
- (UIView *)remoteCoverJustBelowSelf:(UIView *)host {
    UIWindow *win = self.window;
    if (!host || !win) return nil;
    NSArray<UIView *> *subs = host.subviews;
    NSUInteger si = [subs indexOfObjectIdenticalTo:self];
    if (si == NSNotFound || si == 0) return nil;
    for (NSInteger i = (NSInteger)si - 1; i >= 0; i--) {
        UIView *v = subs[(NSUInteger)i];
        if (v.hidden || v.alpha < 0.02) continue;
        if (!LFCoversScreenRect(v, win)) return nil;   // 最近的一层都不是全屏，就不是相机
        if (_playerCardView && (v == _playerCardView || [_playerCardView isDescendantOfView:v])) return nil;
        if (LFHasRemoteContent(v, 0) || _probeAwayNow) return v;
        return nil;
    }
    return nil;
}

/// 同层里第一个盖住屏幕的兄弟（用来 insertSubview:belowSubview:）。
- (UIView *)fullScreenBlockerAboveSelf:(UIView *)host {
    UIWindow *win = self.window;
    if (!host || !win) return nil;
    NSArray<UIView *> *subs = host.subviews;
    NSUInteger idx = [subs indexOfObjectIdenticalTo:self];
    if (idx == NSNotFound) return nil;
    for (NSUInteger i = idx + 1; i < subs.count; i++) {
        if ([self isCoveringView:subs[i]]) return subs[i];
    }
    return nil;
}

/// 宿主里是不是叠着一个相机取景框（锁屏长按相机、控制中心里的相机快捷方式）。
/// 相机在部分系统版本里是作为锁屏的子视图压上来的 —— 那种情况下锁屏并没有
/// 「消失」，只是被盖住了，光看 window 判断不出来，得按画面找。
/// 相机视图可能挂在宿主里（同一层），也可能直接挂在窗口上，所以两边都扫一遍，
/// 只往下走 4 层、只认「差不多铺满屏幕」的那一层，别被小胶囊/按钮骗到。
/// 类名像不像相机（本地视图 / 远程取景壳子都可能出现）。
static BOOL LFClassLooksCamera(NSString *cls) {
    if (!cls.length) return NO;
    static NSArray<NSString *> *keys = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"camera", @"viewfinder", @"avcapture", @"campreview", @"cameracontroller"];
    });
    NSString *lower = [cls lowercaseString];
    for (NSString *k in keys) {
        if ([lower rangeOfString:k].location != NSNotFound) return YES;
    }
    if ([cls hasPrefix:@"CAM"] || [cls hasPrefix:@"AVC"]) return YES;
    return NO;
}

- (BOOL)hostShowsCamera {
    UIWindow *win = self.window;
    UIView *host = self.superview;
    if (!win && !host) return NO;

    CGSize screen = (win ?: host).bounds.size;
    if (screen.width < 1 || screen.height < 1) return NO;

    NSMutableArray<UIView *> *queue = [NSMutableArray array];
    if (host) [queue addObject:host];
    if (host.superview) [queue addObject:host.superview];   // 相机可能是宿主的兄弟层
    if (win && win != host) [queue addObject:win];

    // 也可能是另一个窗口（锁屏相机有时是独立窗口）
    UIWindowScene *scene = win.windowScene;
    if (scene) {
        for (UIWindow *w in scene.windows) {
            if (w == win || w.hidden || w.alpha < 0.02) continue;
            [queue addObject:w];
        }
    }

    NSInteger guard = 0;
    while (queue.count && guard++ < 1500) {
        UIView *v = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (v == self) continue;                       // 别把自己扫进去

        BOOL fullScreen;
        if ([v isKindOfClass:[UIWindow class]] || !v.superview) {
            fullScreen = YES;
        } else {
            CGRect r = [v convertRect:v.bounds toView:win ?: host];
            fullScreen = (r.size.width >= screen.width * 0.92 &&
                          r.size.height >= screen.height * 0.75);
        }

        if (fullScreen && LFClassLooksCamera(NSStringFromClass([v class]))) return YES;

        for (UIView *sub in v.subviews) {
            if (queue.count > 1400) break;
            [queue addObject:sub];
        }
    }
    return NO;
}

#pragma mark - 呈现状态探测

/// 锁屏此刻是不是被「别的全屏界面」顶掉了（锁屏长按相机、控制中心相机就是这种）。
/// 两个信号，任一成立即算：
///   ① cover sheet 的呈现状态变了（1.4.1 的判据，见 LFQueryCoverSheetPresented）；
///   ② 前台 App 明确就是 com.apple.camera。
/// 必须连续两次（约 1 秒）才认，避开解锁动画、相机启动那一瞬间的抖动。
- (BOOL)probeLockScreenAway {
    CFTimeInterval now = CACurrentMediaTime();
    if (_lastProbeAt > 0 && (now - _lastProbeAt) < 0.4) return _probeAwayNow;
    _lastProbeAt = now;

    BOOL away = NO;

    NSString *front = LFFrontmostBundleID();
    BOOL cameraFront = (front.length && [front isEqualToString:@"com.apple.camera"]);

    BOOL available = NO;
    BOOL presented = LFQueryCoverSheetPresented(&available);
    if (available) {
        if (!_probeCalibrated) {
            // 只在「确定不是相机」的时候校准：第一次读到的 true 才说明
            // 这个属性就是「锁屏正在呈现」，之后它变 false 才代表锁屏被顶掉。
            if (!cameraFront) {
                _probeCalibrated = YES;
                _probeUsable = presented;
            }
        } else if (_probeUsable && !presented) {
            away = YES;
        }
    }

    if (cameraFront) {
        // 相机明确在前台：这条是白名单，不存在误判，立刻收起来，不用等两次。
        _probeAwayTicks = 2;
        _probeAwayNow = YES;
        return YES;
    }
    if (!away) {
        _probeAwayTicks = 0;
        _probeAwayNow = NO;
        return NO;
    }
    _probeAwayTicks++;
    if (_probeAwayTicks < 2) return NO;      // 还差一次，先不动，避免闪一下
    _probeAwayNow = YES;
    return YES;
}

/// 每 0.5 秒被管理器调用一次：把「我应该是可见的」这件事反复推回去。
- (void)reassertVisibility {
    // 第一道闸：锁屏 VC 自己报了「不在屏上」（解锁、进全屏应用）。
    if (!_lockScreenPresented) {
        if (_wantVisible) [self hide];
        return;
    }

    // 第一道半闸：呈现状态翻了 —— 相机顶掉了锁屏，但 VC 还在、卡片也还在。
    // 这是 1.4.1 唯一依赖的判据，也是我们之前一直缺的那一条（见文件开头的注释）。
    if ([self probeLockScreenAway]) {
        if (_wantVisible) [self hide];
        return;
    }

    // 先量一次播放器：既给触摸边界用（见 touchLimitRatio），也用来判断锁屏内容还在不在。
    [self refreshPlayerTopY];

    // 第二道闸：锁屏内容被系统藏起来了 —— 长按相机进相机就是这种情形。
    // 锁屏 VC 并不会 disappear（window 还在、子视图也还在），但装着时钟/播放器的
    // 那一层被整个藏起来，相机画面从下面透上来；我们的歌词挂在它上一层，于是还亮着。
    // 连续两次（约 1 秒）都量不到才动手，避开正常切换时的瞬时抖动；
    // 从没量到过卡片的机型不拿这条当依据，免得把功能整块关死。
    if (_playerCardVisible) {
        _cardMissTicks = 0;
    } else if (_everSawPlayerCard) {
        _cardMissTicks++;
    } else {
        _cardMissTicks = 0;
    }

    if ([self hostShowsCamera] || _cardMissTicks >= 2 || [self lockScreenContentOccluded]) {
        if (_wantVisible) [self hide];
        return;
    }

    // 走到这里说明「相机在跑，但我们没判定出遮挡」——正是还要修的那种情形。
    // 把真实的视图树记一笔，下次直接对着类名改。
    if (_wantVisible && LFCameraAppIsRunning()) {
        LFDumpHostOnce(self.superview);
    }

    if (!_rows.count) return;
    if (!self.window) return;      // 已经不在任何窗口里（比如已解锁），别硬拉

    // ① 相机 / 负一屏：锁屏主页面已经横着滑走了。
    //    danny 2.0.3 从来不抢层级，靠的就是这一条 —— CSMainPageView 一横移，
    //    整块歌词淡掉；相机页退出、主页回来，再淡回来。所以他的歌词永远不会浮在
    //    取景框上，也不会和相机抢层级。对我们来说这比「找相机类名」稳得多：
    //    相机不管以什么形式出现，页面总得先滑过去。
    if ([self lockScreenPageShift] > 0.10) {
        if (_wantVisible) [self hideForCover];
        return;
    }

    _wantVisible = YES;            // 锁屏在，就该看得见

    if (self.hidden) self.hidden = NO;
    if (self.alpha < 0.9) self.alpha = 1;
    if (_viewport.hidden) _viewport.hidden = NO;
    if (_scroll.hidden) _scroll.hidden = NO;

    [self applyGlobalOpacity];

    if (_fadeMask.frame.size.height < 1) _fadeMask.frame = _viewport.bounds;
    if (!_viewport.layer.mask) _viewport.layer.mask = _fadeMask;

    // 触摸相关的开关被别人改掉时按回来（搜索/通知中心回来之后出现过整块摸不着）
    self.userInteractionEnabled = YES;
    _viewport.userInteractionEnabled = YES;
    _scroll.userInteractionEnabled = YES;
    _scroll.scrollEnabled = YES;

    // ② 层级：只在「确实被压住」时才动，而且永远不为相机动（上面已经拦住了）。
    //
    //    danny 2.0.3 的完整做法是：注册时 insert 一次，之后完全不碰层级；
    //    他的 hitTest 在非交互状态下返回 nil（"NEVER swallow touches"），
    //    所以透明遮罩从不吃触摸。我们保留同样的原则，只补一件事 ——
    //    下拉搜索/通知中心收起后，系统会在我们上面留一层仍吃触摸的透明空壳，
    //    这时用真实的 hitTest 探测出来，再把歌词抬到它上面（治「看得见点不动」）。
    UIView *host = self.superview;
    if (host) {
        UIView *below = [self remoteCoverJustBelowSelf:host];
        if (below) {
            // 相机预建在我们下面：钻下去，让它自然盖住歌词
            [host insertSubview:self belowSubview:below];
        } else {
            UIView *blocker = [self touchBlocker];
            BOOL isPlayer = (_playerCardView &&
                             (blocker == _playerCardView ||
                              [blocker isDescendantOfView:_playerCardView]));
            if (blocker && !isPlayer) {
                [self raiseAboveBlocker:blocker];
            }
        }
    }

    // 行被别的代码设成透明/隐藏时，强制按当前距离重刷一遍
    NSInteger active = _activeIndex;
    if (active != NSNotFound && active < (NSInteger)_rows.count) {
        for (LFLyricRow *row in _rows) [row invalidateDistanceCache];
        [self applyActiveIndexAnimated:NO];
    }

    // 相机退出 / 锁屏重新回到屏上：hide 时把 _wantVisible 置了 NO，这里自动接回来，
    // 不用等下一次切歌或重建视图。
    if (!_wantVisible) [self show];

    if (_link.paused && self.window) _link.paused = NO;
}

- (void)setPlaying:(BOOL)playing {
    // 暂停时歌词停在当前帧，不额外处理
}

- (BOOL)hasLyrics {
    return _rows.count > 0;
}

/// 只保留「字」：去空白、标点、零宽字符，英文转小写。
/// 播放器上报的标题常带「 - 歌手」后缀、书名号、省略号，直接 equal 永远不中；
/// 双方都压成纯文字再比，命中率就上来了。
static NSString *LFSquashLineText(NSString *s) {
    if (!s.length) return @"";
    NSMutableString *m = [NSMutableString stringWithCapacity:s.length];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= 0xD800 && c <= 0xDFFF) continue;
        if (c >= 'A' && c <= 'Z') c = (unichar)(c - 'A' + 'a');
        BOOL keep = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
                    (c >= 0x4E00 && c <= 0x9FFF) ||
                    (c >= 0x3400 && c <= 0x4DBF) ||
                    (c >= 0x3040 && c <= 0x30FF);
        if (keep) [m appendFormat:@"%C", c];
    }
    return m;
}

- (NSTimeInterval)timeForLineMatchingText:(NSString *)text
                                 nearTime:(NSTimeInterval)nearTime
                                    found:(BOOL *)found {
    if (found) *found = NO;
    NSArray<LFLyricLine *> *lines = _track.lines;
    if (!text.length || !lines.count) return 0;
    NSString *q = LFSquashLineText(text);
    if (q.length < 2) return 0;

    // ① 先找完全一致的（同一句可能重复出现，取离当前最近的那次）
    NSInteger best = NSNotFound; NSTimeInterval bestGap = 0;
    for (NSInteger i = 0; i < (NSInteger)lines.count; i++) {
        NSString *lt = LFSquashLineText(lines[i].text);
        if (!lt.length || ![lt isEqualToString:q]) continue;
        NSTimeInterval gap = fabs(lines[i].time - nearTime);
        if (best == NSNotFound || gap < bestGap) { best = i; bestGap = gap; }
    }
    if (best != NSNotFound) {
        if (found) *found = YES;
        return lines[best].time;
    }

    // ② 再找包含关系：标题里塞了「歌手 - 」「【副歌】」之类的前后缀时兜底。
    //    要求被包含的那一段至少 4 个字，否则「啊」这类短句会到处误中。
    NSInteger loose = NSNotFound; NSTimeInterval looseGap = 0;
    for (NSInteger i = 0; i < (NSInteger)lines.count; i++) {
        NSString *lt = LFSquashLineText(lines[i].text);
        if (lt.length < 2) continue;
        BOOL hit = ([lt rangeOfString:q].location != NSNotFound && q.length >= 4) ||
                   ([q rangeOfString:lt].location != NSNotFound && lt.length >= 4);
        if (!hit) continue;
        NSTimeInterval gap = fabs(lines[i].time - nearTime);
        if (loose == NSNotFound || gap < looseGap) { loose = i; looseGap = gap; }
    }
    if (loose != NSNotFound) {
        if (found) *found = YES;
        return lines[loose].time;
    }
    return 0;
}

- (void)refreshStyle {
    if (!_rows.count) return;
    [self layoutRows];
    [self applyActiveIndexAnimated:NO];
    [self snapToActive];
}

#pragma mark - 播放进度

- (void)updateAtTime:(NSTimeInterval)time {
    if (!_track.lines.count || !_rows.count) return;

    NSInteger idx = [_track indexForTime:time];
    if (idx == NSNotFound || idx < 0) idx = 0;
    // 行数可能因为安全阀被截断，两个数组都要挡一下，绝不能越界取 line
    NSInteger maxIdx = MIN((NSInteger)_rows.count, (NSInteger)_track.lines.count) - 1;
    if (maxIdx < 0) return;
    if (idx > maxIdx) idx = maxIdx;
    if (idx >= (NSInteger)_rows.count) idx = (NSInteger)_rows.count - 1;

    // 每帧都刷一次距离（行内部有 diff，值没变就不动），
    // 这样即使播放器上报的时间跳变，也不会出现"一堆行都亮着"的错乱。
    _activeIndex = idx;

    // 不在锁屏上（解锁后在桌面 / 锁屏还没出现）时只记索引，不刷样式。
    // 每 0.1 秒给几十行算衰减、按需挂高斯模糊，在后台纯属白烧 CPU 和电量。
    // 回到可见时 show 会强制重刷一遍，所以不会漏。
    if (self.window == nil || self.alpha < 0.05) {
        _lastAppliedIndex = NSNotFound;
        return;
    }

    [self applyActiveIndexAnimated:(idx != _lastAppliedIndex)];
    _lastAppliedIndex = idx;

    LFLyricLine *line = _track.lines[idx];
    LFLyricRow *row = _rows[idx];
    [row updateKaraokeAtTime:(time - line.time)
                      active:YES
                        mode:[self mode]
                       prefs:[LFPreferences shared]];

    if (_link.paused && self.window && self.alpha > 0.05) _link.paused = NO;
}

/// 屏幕中心此刻压着哪一行（二分：_rows 按 y 递增排列）。
- (NSInteger)visualAnchorIndex {
    NSInteger n = (NSInteger)_rows.count;
    if (n == 0) return NSNotFound;
    CGFloat midY = _scroll.contentOffset.y + self.bounds.size.height / 2.0;
    if (!isfinite(midY)) return NSNotFound;
    NSInteger lo = 0, hi = n - 1;
    while (lo < hi) {
        NSInteger m = (lo + hi) / 2;
        LFLyricRow *r = _rows[m];
        if (CGRectGetMidY(r.frame) < midY) lo = m + 1; else hi = m;
    }
    return lo;
}

- (void)applyActiveIndexAnimated:(BOOL)animated {
    NSInteger n = (NSInteger)_rows.count;
    if (n == 0) return;

    // 景深中心：自动跟随时跟着播放行走；用户自己翻歌词时跟着屏幕中心走。
    // 之前一律以播放行为中心，于是「往下翻十几行」= 那些行全部落在 10 行之外，
    // 被当成远处行折叠成 alpha 0 —— 一路往下滑就是一路灭掉，滑到最后整块空白。
    NSInteger anchor = _activeIndex;
    if (_userScrolling) {
        NSInteger va = [self visualAnchorIndex];
        if (va != NSNotFound) anchor = va;
    }
    if (anchor == NSNotFound) {
        anchor = [self visualAnchorIndex];
        if (anchor == NSNotFound) anchor = 0;
    }

    // 折叠只按「在不在视野里」判断，不再按「离中心行多远」。
    // 视野外的行反正看不见，折叠掉省下的才是真开销（每行一个 CAFilter 高斯模糊）；
    // 视野内的行无论如何都要正常上色，否则就是看得见的空白。
    CGFloat visTop = _scroll.contentOffset.y - self.bounds.size.height * 0.5;
    CGFloat visBottom = _scroll.contentOffset.y + self.bounds.size.height * 1.5;
    if (!isfinite(visTop) || !isfinite(visBottom)) {
        visTop = -CGFLOAT_MAX / 4;
        visBottom = CGFLOAT_MAX / 4;
    }

    for (NSInteger i = 0; i < n; i++) {
        LFLyricRow *row = _rows[i];
        if (CGRectGetMaxY(row.frame) < visTop || CGRectGetMinY(row.frame) > visBottom) {
            [row setCollapsed:YES];
            continue;
        }
        [row setCollapsed:NO];
        NSInteger d = i - anchor;
        if (d > 10) d = 10;      // 远处统一用最暗那一档，避免越远越算
        if (d < -10) d = -10;
        BOOL near = labs((long)d) <= 2;
        // 只有「真正在唱的那一句」才给高光色 / 翻译 / 扫光。
        // 手动翻歌词时中心行只做景深（缩放+透明），否则快速滑动时每换一个中心行
        // 就闪一次颜色和翻译，看起来就是「高光歌词乱抖」。
        BOOL highlight = (i == _activeIndex);
        [row updateDistance:d mode:[self mode] prefs:[LFPreferences shared]
                  animated:(animated && near) highlight:highlight];
    }
    _styledAnchor = anchor;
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

/// 立即对齐（切换排版、首次加载、面板改设置时用）
- (void)snapToActive {
    if (_activeIndex == NSNotFound || _activeIndex >= (NSInteger)_rows.count) return;
    _scroll.contentOffset = CGPointMake(0, [self offsetForRow:_activeIndex]);
}

- (void)onFrame {
    // 每帧都跑的代码必须自己兜住异常：这里抛一次就是 60 次/秒，
    // 冒到 runloop 顶层就是 SpringBoard 崩溃。
    @try {
        if (!self.window) { _link.paused = YES; return; }   // 已经不在屏幕上了，别再空转
        if (self.alpha < 0.05) { _link.paused = YES; return; }
        if (_activeIndex == NSNotFound || _activeIndex >= (NSInteger)_rows.count) return;
        if (_userScrolling) return;

        CGFloat target = [self offsetForRow:_activeIndex];
        CGFloat cur = _scroll.contentOffset.y;
        CGFloat delta = target - cur;
        if (fabs(delta) < 0.5) {
            if (cur != target) _scroll.contentOffset = CGPointMake(0, target);
            return;
        }
        // 用户翻到很远的地方、停下等自动跟随接管时，差一屏以上就直接对齐。
        // 否则 0.16 的插值会从几十行外一路糊着滑回来，观感像整块歌词被拽走。
        if (fabs(delta) > self.bounds.size.height * 1.2) {
            _scroll.contentOffset = CGPointMake(0, target);
            return;
        }
        // 临界阻尼感：0.16 的插值系数，60fps 下大约 0.35s 到位，不飘不跳
        CGFloat next = cur + delta * 0.16;
        _scroll.contentOffset = CGPointMake(0, next);   // x 恒为 0，杜绝水平偏移
    } @catch (NSException *e) {
        _link.paused = YES;
        NSLog(@"[LyricFlowX] onFrame 异常，已暂停滚动: %@", e);
    }
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    _userScrolling = YES;
    [self cancelResume];
}

/// 任何情况下都不许有横向偏移：contentOffset.x 一旦不为 0，整块歌词就整体左移，
/// 居中会变成偏左、左对齐会直接把开头的字推出屏幕。
/// 注意必须用 isfinite：NaN != 0 恒为 true，会变成「设 NaN → 又回调 → 又设」的死循环，
/// 主线程 100% 卡住 → SpringBoard 被 watchdog 杀掉 → 注销。
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    CGPoint o = scrollView.contentOffset;
    if (!isfinite(o.x) || !isfinite(o.y)) {
        scrollView.contentOffset = CGPointZero;
        return;
    }
    if (o.x != 0) {
        scrollView.contentOffset = CGPointMake(0, o.y);
    }

    // 手动翻歌词时，屏幕中心会一行一行地换。中心行变了就重排一次景深，
    // 否则新滑进来的行还挂着「视野外折叠」的 alpha 0，看得见滚不动、字是空的。
    // 只在跨行时重排（二分查一次），不是每帧重排几百行。
    if (_userScrolling && _rows.count) {
        NSInteger va = [self visualAnchorIndex];
        if (va != NSNotFound && va != _styledAnchor) {
            [self applyActiveIndexAnimated:NO];
        }
    }
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self scheduleResume];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self scheduleResume];
}

- (void)cancelResume {
    _resumeScheduled = NO;
    [_resumeTimer invalidate];
    _resumeTimer = nil;
}

/// 停手一会儿之后才把控制权还给自动跟随，具体几秒在设置里调（默认 4.5s）。
/// 旧版是写死的 2 秒，而且用的是 dispatch_after —— 排进队列就收不回来：
/// 手指一抬就排了 2 秒的队，惯性还在滑的时候自动跟随就抢回去了，
/// 甚至用户又开始拖了，那个旧 block 照样把 _userScrolling 清成 NO。
/// 于是「还没滑完就跳回正在播放那句」。现在改成可取消的定时器，
/// 而且发现还在拖、还在惯性滚动就先不排，等滚动真的停下来再计时。
- (void)scheduleResume {
    [_resumeTimer invalidate];
    _resumeTimer = nil;
    _resumeScheduled = YES;

    if (_scroll.isDragging || _scroll.isDecelerating) return;   // 等 didEndDecelerating

    NSTimeInterval delay = [LFPreferences shared].resumeDelaySeconds;
    if (!isfinite(delay) || delay < 0.5) delay = 4.5;

    __weak typeof(self) weakSelf = self;
    NSTimer *t = [NSTimer timerWithTimeInterval:delay repeats:NO block:^(NSTimer *timer) {
        typeof(self) s = weakSelf;
        if (!s) return;
        s->_resumeTimer = nil;
        if (s->_scroll.isDragging || s->_scroll.isDecelerating) {
            [s scheduleResume];        // 又动起来了，重新计时
            return;
        }
        s->_resumeScheduled = NO;
        s->_userScrolling = NO;
        [s applyActiveIndexAnimated:NO];
    }];
    _resumeTimer = t;
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
}

/// 用户拖动时若突然开始水平移动，把纵向拖动让给左右切样式
- (void)panHint:(UIPanGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        _userScrolling = YES;
    } else if (gr.state == UIGestureRecognizerStateEnded ||
               gr.state == UIGestureRecognizerStateCancelled) {
        [self scheduleResume];
    }
}

#pragma mark - 触摸

- (LFLyricRow *)rowAtPoint:(CGPoint)point {
    // 只认「真的落在歌词视图里」的点。
    // 关键：行是排在 _scroll 的内容坐标系里的，contentSize 远大于可视高度。
    // 如果 point 已经从视图里出去了（比如落在下面的播放器卡片上），
    // convert 之后照样能换算到内容里的某一行 —— 于是整块播放器都被判成「压在歌词上」，
    // 点封面、点进度条就跳歌。必须先把它挡在门外。
    if (!isfinite(point.x) || !isfinite(point.y)) return nil;
    if (!CGRectContainsPoint(CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height), point)) {
        return nil;
    }
    CGPoint p = [_scroll convertPoint:point fromView:self];
    for (LFLyricRow *row in _rows) {
        if (CGRectContainsPoint(row.frame, p)) return row;
    }
    return nil;
}

- (void)handleTap:(UITapGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateEnded) return;
    if (![LFPreferences shared].tapLineToSeek) return;

    // 手势挂在可滚动的歌词层上，触摸归属偶尔会越界到下面的播放器。
    // 这里再核一次范围：凡是过了「可摸下边界」的，一律不当成点歌词。
    CGPoint pt = [gr locationInView:self];
    if (!isfinite(pt.y) || pt.y < 0 || pt.y >= self.bounds.size.height) return;
    if (self.window) {
        CGPoint winPt = [self convertPoint:pt toView:nil];
        CGFloat winH = self.window.bounds.size.height;
        if (winH > 1 && winPt.y >= winH * [self touchLimitRatio]) return;
    }

    LFLyricRow *row = [self rowAtPoint:pt];
    if (!row) return;
    if (row.rowIndex == _activeIndex) return;
    // 点的是别的那一句（可能是翻出去十几行点的）：先结束「浏览态」，
    // 让自动跟随立刻接管并对齐到这一句，不必等 2 秒的恢复计时器。
    _userScrolling = NO;
    [self cancelResume];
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

/// 单指水平拖动：位移超过 56pt 且明显是横向时，切换一次排版。
/// 纵向为主的拖动完全不理会，交给 UIScrollView 正常滚歌词。
- (void)handleHorizontalPan:(UIPanGestureRecognizer *)gr {
    CGPoint t = [gr translationInView:self];

    switch (gr.state) {
        case UIGestureRecognizerStateBegan:
            _hpanDecided = NO;
            _hpanHorizontal = NO;
            _hpanFired = NO;
            break;

        case UIGestureRecognizerStateChanged: {
            if (_hpanFired) break;
            if (!_hpanDecided) {
                if (fabs(t.x) < 22) break;              // 还看不出方向
                _hpanDecided = YES;
                _hpanHorizontal = (fabs(t.x) > fabs(t.y) * 1.3);
            }
            if (_hpanHorizontal && fabs(t.x) > 56) {
                _hpanFired = YES;
                [self switchStyleForward:(t.x > 0)];
            }
            break;
        }

        default:
            _hpanDecided = NO;
            _hpanHorizontal = NO;
            _hpanFired = NO;
            break;
    }
}

- (void)switchStyleForward:(BOOL)forward {
    NSInteger mode = [self mode];
    if (forward) {
        mode = (mode >= 3) ? 1 : mode + 1;
    } else {
        mode = (mode <= 1) ? 3 : mode - 1;
    }
    _userScrolling = NO;
    [self cancelResume];
    [self.delegate lyricListView:self didChangeStyleTo:mode];
    [self showToast:LFStyleName(mode)];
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
    v.userInteractionEnabled = NO;   // 只是提示，不抢歌词的点击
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
    _toast.frame = CGRectMake((self.bounds.size.width - 240) / 2, 0, 240, 32);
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
    __weak typeof(self) weakSelf = self;
    _hudTimer = [NSTimer scheduledTimerWithTimeInterval:1.2 repeats:NO block:^(NSTimer *t) {
        typeof(self) s = weakSelf;
        if (!s) return;
        [UIView animateWithDuration:0.25 animations:^{ s->_hud.alpha = 0; }];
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
    __weak typeof(self) weakSelf = self;
    _toastTimer = [NSTimer scheduledTimerWithTimeInterval:1.4 repeats:NO block:^(NSTimer *t) {
        typeof(self) s = weakSelf;
        if (!s) return;
        [UIView animateWithDuration:0.25 animations:^{ s->_toast.alpha = 0; }];
    }];
}

#pragma mark - 触摸穿透

/// 每 0.5 秒量一次「锁屏播放器卡片的上边缘」。
///
/// 为什么需要这个：进度条有时候拖不动，是因为触摸边界压到了播放器卡片里。
/// 只要我们的滚动层收下了这次触摸，UIScrollView 的 pan 就会把拖动抢过去当滚歌词用，
/// 进度条永远收不到 —— 表现就是「有时候能拖、有时候拖不动」，完全取决于
/// 当前歌词滚到哪儿（那个高度上有没有行）以及设置里那条百分比线的位置。
///
/// 百分比只能猜个大概（不同机型、不同 iOS 版本卡片高度都不同），所以这里直接去宿主视图里
/// 找 MediaRemoteUI 那套 NowPlaying 视图，取它的顶边，按真实位置让位；
/// 找不到（类名变了 / 视图还没建好）就退回设置里的滑块值，行为与以前一致。
/// 沿 superview 链一路看到窗口：只要有一层 hidden 或 alpha≈0，就等于「看不见」。
/// 为什么必须看祖先：从锁屏长按打开相机时，SpringBoard 并不是把整个锁屏拆掉，
/// 而是把「锁屏内容」那一整层藏起来，相机画面从下面透上来。我们的歌词挂在这层的
/// 上一层（cover sheet 的根视图）上，于是它自己还亮着 —— 只判断自己的 hidden/alpha
/// 根本发现不了，表现就是歌词浮在取景框上。
static BOOL LFEffectivelyVisible(UIView *view) {
    UIView *cur = view;
    NSInteger guard = 0;
    while (cur && guard++ < 64) {
        if (cur.hidden) return NO;
        if (cur.alpha < 0.02) return NO;
        if ([cur isKindOfClass:[UIWindow class]]) break;
        cur = cur.superview;
    }
    return YES;
}

- (void)refreshPlayerTopY {
    UIView *host = self.superview;
    if (!host || !self.window) { _playerTopY = 0; _playerCardVisible = NO; return; }

    CGFloat winH = self.window.bounds.size.height;
    CGFloat winW = self.window.bounds.size.width;
    if (!isfinite(winH) || winH < 200 || !isfinite(winW) || winW < 100) {
        _playerTopY = 0;
        _playerCardVisible = NO;
        return;
    }

    CGFloat best = 0;
    UIView *bestView = nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:host];
    NSInteger guard = 0;
    while (stack.count && guard++ < 300) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        if (v == self) continue;                       // 别把自己量进去
        for (UIView *sub in v.subviews) [stack addObject:sub];

        if (!v.window || !LFEffectivelyVisible(v)) continue;   // 连祖先一起看，见上面的注释

        NSString *cls = NSStringFromClass([v class]);
        BOOL looksPlayer =
            [cls rangeOfString:@"NowPlaying" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cls rangeOfString:@"MediaControls" options:NSCaseInsensitiveSearch].location != NSNotFound;
        if (!looksPlayer) continue;

        CGRect r = [v convertRect:v.bounds toView:nil];   // window 坐标
        // 只要「卡片级」的视图：全屏背景会把边界压到屏幕顶上，小按钮只能量到卡片内部。
        if (r.size.height < 90 || r.size.height > winH * 0.6) continue;
        if (r.size.width < winW * 0.45) continue;
        if (r.origin.y < winH * 0.35) continue;

        if (best <= 0 || r.origin.y < best) {   // 取最靠上的那个顶边
            best = r.origin.y;
            bestView = v;
        }
    }
    _playerTopY = best;
    _playerCardVisible = (best > 0);
    if (bestView) _playerCardView = bestView;
    if (_playerCardVisible) _everSawPlayerCard = YES;
}

/// 卡片所在的「分支」——它是 host 的哪个直接子视图里的东西。
/// 相机 / 别的全屏界面是从 host 这一层插进来的，所以只要看「分支和歌词之间夹了什么」，
/// 以及「卡片中心点上到底是谁」，就能判断锁屏内容有没有被盖住，不用去猜相机的类名。
- (UIView *)hostBranchContainingView:(UIView *)view host:(UIView *)host {
    UIView *cur = view;
    NSInteger guard = 0;
    while (cur && guard++ < 40) {
        if (cur.superview == host) return cur;
        cur = cur.superview;
    }
    return nil;
}

/// 锁屏内容被别的东西盖住了吗？
/// 这就是「相机打开后歌词还浮着」的真正判据：
/// 相机那层是从锁屏根视图插进来的，压在时钟/播放器之上、我们的歌词之下
/// （歌词每 0.5 秒往最上层抬一次）。所以：
///   ① 分支与歌词之间夹着一个铺满屏幕的视图 → 被盖住；
///   ② 卡片中心点做 hitTest，命中的东西不在这条分支里 → 被盖住。
- (BOOL)lockScreenContentOccluded {
    UIView *host = self.superview;
    UIWindow *win = self.window;
    UIView *card = _playerCardView;
    if (!host || !win || !card || card.window != win) return NO;

    UIView *branch = [self hostBranchContainingView:card host:host];
    if (!branch) return NO;

    // 判据 A（只在能确认 Camera 进程在跑时才用，所以不会误杀）：
    // 内容分支之上、歌词之下多出一个铺满屏幕的层 —— 那就是相机那一层。
    // 正常情况下这里只会有通知中心/控件容器之类的透明层，而这条被进程检查守着，
    // 万一它们真的满屏也不会误判。
    if (LFCameraAppIsRunning()) {
        NSArray<UIView *> *subs = host.subviews;
        NSUInteger bIdx = [subs indexOfObject:branch];
        NSUInteger sIdx = [subs indexOfObject:self];
        if (bIdx != NSNotFound && sIdx != NSNotFound) {
            CGSize screen = win.bounds.size;
            for (NSUInteger i = bIdx + 1; i < sIdx; i++) {
                UIView *v = subs[i];
                if (v.hidden || v.alpha < 0.02) continue;
                CGRect r = [v convertRect:v.bounds toView:win];
                if (r.size.width >= screen.width * 0.9 &&
                    r.size.height >= screen.height * 0.9) return YES;
            }
        }
    }

    // 判据只有一条：卡片中心点上，最上层命中的视图还属不属于卡片所在的那条分支
    // （host 的哪个直接子视图里）。相机 / 别的全屏界面都是从 host 这一层插进来的，
    // 盖在时钟和播放器上面，所以这个点上命中的就是它们，不属于这条分支 → 判定被盖住。
    //
    // 本来还想看「分支与歌词之间夹了哪些铺满屏幕的层」，但锁屏上常驻着几个
    // 全屏但透明的容器（通知中心、控件容器），那条判据会把它们误判成遮挡物，
    // 表现是歌词整块不显示 —— 宁可少一条，也不能误杀。
    CGPoint c = [card convertPoint:CGPointMake(CGRectGetMidX(card.bounds),
                                               CGRectGetMidY(card.bounds))
                            toView:host];
    UIView *top = [host hitTest:c withEvent:nil];
    if (!top) {
        // 卡片中心点上一个能接触摸的东西都没有 —— 正常情况下那儿总有卡片自己的控件。
        // 这种反常只在能确认 Camera 在跑时才算遮挡，别拿它当常规依据。
        return LFCameraAppIsRunning();
    }
    // 命中的是我们自己（歌词的触摸区正好铺到那儿）就说明不了任何问题，这条判据放弃
    if (top != self && ![top isDescendantOfView:self]) {
        BOOL insideBranch = (top == branch ||
                             [top isDescendantOfView:branch] ||
                             [branch isDescendantOfView:top]);
        if (!insideBranch) {
            // 命中了分支以外的东西，还要再确认它到底挡住了画面没有，
            // 免得把锁屏上常驻的透明容器（通知中心、控件容器）当成遮挡物 ——
            // 那会把歌词永久藏掉，比现在这个毛病严重得多。
            // 两条确认：① Camera 进程在跑；② 命中的这层自己有实底（本地相机视图有）。
            if (LFCameraAppIsRunning() || LFHasOpaqueBacking(top, host)) return YES;
        }
    }
    return NO;
}

/// 当前生效的可触下边界（屏幕高度比例）。滑块值与自动量到的位置取更靠上的那个，
/// 所以用户把滑块调大也不会盖住播放器；调小则更保守，按用户的来。
- (CGFloat)touchLimitRatio {
    // 还没量到（刚上锁屏、播放器卡片刚重建）就当场量一次，别等下一个 0.5 秒的周期。
    // 只在 0 的时候补量，正常情况走 reassertVisibility 里的定时刷新，不会每次触摸都遍历视图树。
    if (_playerTopY <= 0) [self refreshPlayerTopY];

    CGFloat r = [LFPreferences shared].touchBottomRatio;
    if (_playerTopY > 0 && self.window) {
        CGFloat winH = self.window.bounds.size.height;
        if (isfinite(winH) && winH > 1) {
            // 再上移 6pt：手指有宽度，压在进度条最上沿时也不该被当成歌词
            CGFloat autoR = (_playerTopY - 6.0) / winH;
            if (autoR > 0.25 && autoR < 0.96 && autoR < r) r = autoR;
        }
    }
    return r;
}

#pragma mark - 相机页 / 触摸救援（对齐 danny 2.0.3）

/// 锁屏主页面（CSMainPageView）。它横向滑走的距离就是「相机页 / 负一屏」的唯一铁证：
/// 相机不管以相机 App、锁屏相机页还是别的形式出现，主页面总得先横着滑过去。
/// 只往下走一层广度优先、最多 600 个节点，找到就缓存，避免每 0.5 秒扫一遍整棵树。
- (UIView *)lockScreenMainPageView {
    if (_mainPageView && _mainPageView.window) return _mainPageView;
    UIWindow *win = self.window;
    if (!win) return nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:win];
    NSUInteger head = 0;
    while (head < queue.count && head < 600) {
        UIView *v = queue[head++];
        if ([NSStringFromClass([v class]) containsString:@"MainPage"]) {
            _mainPageView = v;
            return v;
        }
        for (UIView *sub in v.subviews) {
            if (queue.count >= 600) break;
            [queue addObject:sub];
        }
    }
    return nil;
}

/// 主页面相对屏幕横移了多少（0 = 锁屏主页，1 = 整页滑走）。
- (CGFloat)lockScreenPageShift {
    UIView *page = [self lockScreenMainPageView];
    UIWindow *win = self.window;
    if (!page || !win) return 0;
    CGRect r = [page convertRect:page.bounds toView:win];
    CGFloat w = win.bounds.size.width;
    if (!isfinite(r.origin.x) || !isfinite(w) || w < 1) return 0;
    CGFloat shift = fabs(r.origin.x) / w;
    if (!isfinite(shift)) return 0;
    return MIN(1.0, MAX(0.0, shift));
}

/// 触摸自检：在歌词舞台中心做一次真正的 hitTest，看那个点最后归谁。
/// 返回 nil = 没被挡（或挡的就是我们自己）；返回别的视图 = 被它压着。
/// 这不猜类名、不看透明度，比任何结构性推断都直接。
- (UIView *)touchBlocker {
    UIWindow *win = self.window;
    UIView *probe = _viewport ?: self;
    if (!win || !probe.window) return nil;
    if (probe.bounds.size.width < 1 || probe.bounds.size.height < 1) return nil;
    CGPoint p = [probe convertPoint:CGPointMake(CGRectGetMidX(probe.bounds),
                                               CGRectGetMidY(probe.bounds))
                            toView:win];
    if (!CGRectContainsPoint(win.bounds, p)) return nil;
    UIView *hit = [win hitTest:p withEvent:nil];
    if (!hit || hit == self || [hit isDescendantOfView:self]) return nil;
    if ([self isDescendantOfView:hit]) return nil;
    return hit;
}

- (UIView *)commonAncestorWith:(UIView *)other {
    if (!other) return nil;
    NSMutableSet<UIView *> *chain = [NSMutableSet set];
    for (UIView *v = self; v; v = v.superview) [chain addObject:v];
    for (UIView *v = other; v; v = v.superview) {
        if ([chain containsObject:v]) return v;
    }
    return nil;
}

/// 先把自己这一支抬到最上层；还被挡就找共同祖先，按窗口坐标换算好 frame 后
/// 跨分支插到「压着我们那一支」上面。换父视图不会跑位置。
- (BOOL)raiseAboveBlocker:(UIView *)blocker {
    UIView *host = self.superview;
    if (!host) return NO;
    [host bringSubviewToFront:self];
    UIView *still = [self touchBlocker];
    if (!still) return YES;

    UIView *common = [self commonAncestorWith:still];
    if (!common || common == self) return NO;
    UIView *branch = still;
    while (branch.superview && branch.superview != common) branch = branch.superview;
    if (branch.superview != common) return NO;
    if (self.superview == common) {
        NSArray<UIView *> *subs = common.subviews;
        NSUInteger si = [subs indexOfObjectIdenticalTo:self];
        NSUInteger bi = [subs indexOfObjectIdenticalTo:branch];
        if (si != NSNotFound && bi != NSNotFound && si > bi) return YES;
    }
    CGRect frame = [self convertRect:self.bounds toView:common];
    if (!isfinite(frame.origin.x) || !isfinite(frame.origin.y) ||
        !isfinite(frame.size.width) || !isfinite(frame.size.height)) {
        return NO;
    }
    [self removeFromSuperview];
    self.frame = frame;
    [common insertSubview:self aboveSubview:branch];
    return YES;
}

/// 相机页那种情况一帧直接收掉，不做淡出 —— 淡出会让画面先亮一下。
- (void)hideForCover {
    _wantVisible = NO;
    _link.paused = YES;
    [self.layer removeAllAnimations];
    self.alpha = 0;
}

/// 触摸判定分四条：
/// 1) 必须落在歌词视图自己的可见范围里（这条最要紧，详见 rowAtPoint 的注释）；
/// 2) 屏幕下边界由设置里的「歌词可摸到哪一行」滑块决定（默认屏幕高度 63%），
///    这条线以下只显示、不接收触摸 —— 刚好卡在锁屏播放器卡片的边缘；
/// 3) 屏幕最底部一条留给系统（上滑解锁 / 手电筒相机），最顶上也留给通知中心；
/// 4) 还必须真的压在某一行字上，空白处照旧穿透给锁屏。
///
/// 这里**不能**用「本视图高度的百分比」来划范围。旧版是 12%~76% 的视高，
/// 一旦用户在设置里把整块歌词往下挪，可见歌词的下半截就掉到 76% 之外 ——
/// 看得见、点不动，正是「点的地方和歌词对不上」。
/// 改成按屏幕坐标判断，歌词挪到哪里，可点区域就跟到哪里。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.05) return nil;
    if (!self.userInteractionEnabled) return nil;
    if (!self.window) return nil;

    // 必须压在歌词视图内
    CGFloat h = self.bounds.size.height;
    if (!isfinite(h) || h < 1) return nil;
    if (point.y < 0 || point.y >= h) return nil;
    if (point.x < 0 || point.x >= self.bounds.size.width) return nil;

    // 换算到窗口坐标，才是和「屏幕」对齐的
    CGPoint winPt = [self convertPoint:point toView:nil];
    CGFloat winH = self.window.bounds.size.height;
    if (isfinite(winH) && winH > 1) {
        // 下边界：滑块设定的比例。以下全是播放器卡片（封面、歌名、进度条、按钮），
        // 只显示、不接触摸，手指会穿透给系统播放器。
        CGFloat limit = [self touchLimitRatio];
        if (winPt.y >= winH * limit) return nil;
        if (winPt.y > winH - 120) return nil;      // 底部：上滑解锁、手电筒/相机
        if (winPt.y < winH * 0.06) return nil;     // 顶部：下拉通知中心
    }

    // 落在歌词舞台（_viewport）内就接住。
    // danny 2.0.3 的 hitTest 也是「整块歌词区域 → super」，不要求正好压在字上：
    // 行是异步排版的，搜索/通知中心回来之后行缓存可能还没重建，
    // 原来「必须 rowAtPoint」会让整块歌词看得见却一点都摸不着。
    if (!CGRectContainsPoint(_viewport.frame, point)) return nil;

    return [super hitTest:point withEvent:event];
}

#pragma mark - 手势代理

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    // 水平切样式的手势必须和纵向滚动共存，否则会被 scrollview 的 pan 吃掉
    if (gr == _hpan || other == _hpan) return YES;
    return NO;
}

@end
