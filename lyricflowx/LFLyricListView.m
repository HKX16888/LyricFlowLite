#import "LFLyricListView.h"
#import "LFLyricRow.h"
#import "LFPreferences.h"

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
@property (nonatomic) NSTimeInterval lastHideAt;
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

@implementation LFLyricListView {
    BOOL _hpanDecided;
    BOOL _hpanHorizontal;
    BOOL _hpanFired;
}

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
    _lastHideAt = CACurrentMediaTime();
    _link.paused = YES;
    [UIView animateWithDuration:0.2 animations:^{ self.alpha = 0; }];
}

- (void)show {
    if (!_rows.count) return;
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
}

/// 每 0.5 秒被管理器调用一次：把「我应该是可见的」这件事反复推回去。
/// 锁屏上的 Now Playing 卡片会被系统重建、被别的插件压制、被原版 LyricFlow 的
/// reassert 定时器顺手压掉，光靠一次性的 show 顶不住 —— 1.4.1 也是靠同一个套路活着。
- (void)reassertVisibility {
    if (!_rows.count) return;
    if (!self.window) return;      // 已经不在任何窗口里（比如已解锁），别硬拉
    // 刚被 hide（解锁过渡里 viewWillDisappear 调的）就先别急着推回来。
    // 两个动作互相覆盖的后果就是画面闪一下再回来 —— 解锁时特别明显。
    if (!_wantVisible && CACurrentMediaTime() - _lastHideAt < 2.0) return;
    _wantVisible = YES;            // 锁屏在，就该看得见

    if (self.hidden) self.hidden = NO;
    if (self.alpha < 0.9) self.alpha = 1;
    if (_viewport.hidden) _viewport.hidden = NO;
    if (_scroll.hidden) _scroll.hidden = NO;

    if (_fadeMask.frame.size.height < 1) _fadeMask.frame = _viewport.bounds;
    if (!_viewport.layer.mask) _viewport.layer.mask = _fadeMask;

    // 行被别的代码设成透明/隐藏时，强制按当前距离重刷一遍
    NSInteger active = _activeIndex;
    if (active != NSNotFound && active < (NSInteger)_rows.count) {
        for (LFLyricRow *row in _rows) [row invalidateDistanceCache];
        [self applyActiveIndexAnimated:NO];
    }

    if (_link.paused && self.window) _link.paused = NO;
}

- (void)setPlaying:(BOOL)playing {
    // 暂停时歌词停在当前帧，不额外处理
}

- (BOOL)hasLyrics {
    return _rows.count > 0;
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

- (void)applyActiveIndexAnimated:(BOOL)animated {
    NSInteger active = _activeIndex;
    if (active == NSNotFound) active = 0;
    NSInteger n = (NSInteger)_rows.count;
    for (NSInteger i = 0; i < n; i++) {
        NSInteger d = i - active;
        // 只处理当前行上下 10 行：更远的行本来就在遮罩外看不见，
        // 却要每帧算一次衰减、并且各自挂一个 CAFilter 高斯模糊。
        // 一首 500 行的长歌词 = 500 个滤镜，内存+GPU 一起炸，
        // 表现就是「特定一首歌必定无限注销」。
        if (labs((long)d) > 10) {
            [_rows[i] setCollapsed:YES];
            continue;
        }
        [_rows[i] setCollapsed:NO];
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
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self scheduleResume];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self scheduleResume];
}

- (void)cancelResume {
    _resumeScheduled = NO;
}

- (void)scheduleResume {
    if (_resumeScheduled) return;
    _resumeScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) s = weakSelf;
        if (!s) return;
        s->_resumeScheduled = NO;
        s->_userScrolling = NO;
    });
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

/// 只在「当前行上下约 2.5 行」内接收触摸，其余穿透给锁屏。
/// 这段区域足够滚歌词、点左右滑切样式，又不会挡住底部上滑解锁。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.05) return nil;
    if (_activeIndex != NSNotFound && _activeIndex < (NSInteger)_rows.count) {
        LFLyricRow *row = _rows[_activeIndex];
        CGFloat centerY = row.frame.origin.y + row.bounds.size.height / 2.0 - _scroll.contentOffset.y;
        CGFloat band = MAX(96.0, row.bounds.size.height * 2.5);
        if (fabs(point.y - centerY) <= band) {
            return [super hitTest:point withEvent:event];
        }
    }
    return nil;
}

#pragma mark - 手势代理

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    // 水平切样式的手势必须和纵向滚动共存，否则会被 scrollview 的 pan 吃掉
    if (gr == _hpan || other == _hpan) return YES;
    return NO;
}

@end
