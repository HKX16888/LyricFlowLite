#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <notify.h>
#import <math.h>
#import <dlfcn.h>
#import "LFPreferences.h"
#import "LFLyricParser.h"
#import "LFLyricFetcher.h"
#import "LFLyricListView.h"
#import "LFPalette.h"

// ---------- MediaRemote 动态加载（不链接私有框架） ----------
static CFStringRef gMRTitle = NULL;
static CFStringRef gMRArtist = NULL;
static CFStringRef gMRDuration = NULL;
static CFStringRef gMRElapsed = NULL;
static CFStringRef gMRPlaybackRate = NULL;
static CFStringRef gMRArtwork = NULL;
static NSString *gMRNotifInfoDidChange = nil;
static NSString *gMRNotifIsPlayingDidChange = nil;
static void (*gMRGetNowPlayingInfo)(dispatch_queue_t, void (^)(CFDictionaryRef)) = NULL;
static void (*gMRSetElapsedTime)(double) = NULL;

static CFStringRef LFMRString(const char *sym, void *handle) {
    CFStringRef *p = dlsym(handle, sym);
    return p ? *p : NULL;
}

static void LFLoadMediaRemote(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gMRTitle = CFSTR("kMRMediaRemoteNowPlayingInfoTitle");
        gMRArtist = CFSTR("kMRMediaRemoteNowPlayingInfoArtist");
        gMRDuration = CFSTR("kMRMediaRemoteNowPlayingInfoDuration");
        gMRElapsed = CFSTR("kMRMediaRemoteNowPlayingInfoElapsedTime");
        gMRPlaybackRate = CFSTR("kMRMediaRemoteNowPlayingInfoPlaybackRate");
        gMRArtwork = CFSTR("kMRMediaRemoteNowPlayingInfoArtworkData");

        void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (!h) return;
        gMRGetNowPlayingInfo = (void (*)(dispatch_queue_t, void (^)(CFDictionaryRef)))
            dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
        gMRSetElapsedTime = (void (*)(double))dlsym(h, "MRMediaRemoteSetElapsedTime");

        CFStringRef v = NULL;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoTitle", h))) gMRTitle = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoArtist", h))) gMRArtist = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoDuration", h))) gMRDuration = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoElapsedTime", h))) gMRElapsed = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoPlaybackRate", h))) gMRPlaybackRate = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoArtworkData", h))) gMRArtwork = v;

        CFStringRef *n = (CFStringRef *)dlsym(h, "kMRMediaRemoteNowPlayingInfoDidChangeNotification");
        gMRNotifInfoDidChange = n ? (__bridge NSString *)(*n) : nil;
        CFStringRef *n2 = (CFStringRef *)dlsym(h, "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification");
        gMRNotifIsPlayingDidChange = n2 ? (__bridge NSString *)(*n2) : nil;
    });
}

static void LFMRFetch(dispatch_queue_t q, void (^block)(CFDictionaryRef)) {
    if (gMRGetNowPlayingInfo) gMRGetNowPlayingInfo(q, block);
}

// ---------- 启动看门狗 ----------
// 原理：dylib 一加载就写一个「本次启动还没稳定」的标记，**45 秒**之后才删。
// 只要在这 45 秒内 SpringBoard 崩了（渲染炸了、卡死被 watchdog 杀），标记就留在盘上；
// 下次启动读到标记就 +1。连续两次都没活过 45 秒，说明这插件在这台机器上必然崩，
// 直接写 disabled 文件彻底不加载 —— 让你至少能进桌面，再把日志发给开发者。
// 这一步是为了兜住「某一首歌触发无限注销」这种运行期崩溃：
// 旧版在锁屏一出现就撤防，所以运行中崩溃它完全看不见，会一直循环下去。
static NSString * const kLFBootMark   = @"/var/mobile/Library/Preferences/.lfx_booting";
static NSString * const kLFDisabled   = @"/var/mobile/Library/Preferences/.lfx_disabled";

static const NSInteger kLFBootCrashLimit = 2;    // 连续两次短命启动 → 自我停用

static BOOL LFWatchdogCheckAndArm(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:kLFDisabled]) return YES;     // 已被判定会崩，本次完全不加载

    NSInteger fails = 0;
    NSString *s = [NSString stringWithContentsOfFile:kLFBootMark
                                            encoding:NSUTF8StringEncoding
                                               error:NULL];
    if (s.length) fails = s.integerValue;

    if (fails >= kLFBootCrashLimit) {
        [@"1" writeToFile:kLFDisabled atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [fm removeItemAtPath:kLFBootMark error:NULL];
        return YES;
    }
    NSString *n = [NSString stringWithFormat:@"%ld", (long)(fails + 1)];
    [n writeToFile:kLFBootMark atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    return NO;
}

static void LFWatchdogDisarm(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [[NSFileManager defaultManager] removeItemAtPath:kLFBootMark error:NULL];
    });
}

// ---------- 管理器 ----------
@interface LFManager : NSObject <LFLyricListViewDelegate>

@property (nonatomic, weak) UIView *hostView;
@property (nonatomic, strong) LFLyricListView *overlay;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSTimer *graceTimer;

@property (nonatomic, copy) NSString *currentTitle;
@property (nonatomic, copy) NSString *currentArtist;
@property (nonatomic, copy) NSString *currentArtworkKey;
@property (nonatomic) NSTimeInterval currentDuration;
@property (nonatomic) NSTimeInterval currentOffset;
@property (nonatomic, copy) NSString *currentTrackKey;
@property (nonatomic) BOOL playing;

// 本地时间轴：第三方 App 的 ElapsedTime 只上报一次，必须自己推算
@property (nonatomic) NSTimeInterval baseElapsed;
@property (nonatomic) NSTimeInterval baseStamp;
@property (nonatomic) double baseRate;
@property (nonatomic) BOOL hasBase;
@property (nonatomic) NSTimeInterval lastCalib;

// 关键：第三方 App 只在开始播放时上报一次 ElapsedTime，之后一直是同一个旧值。
// 每次采样都拿它去"纠偏"，就会把本地推算的时间反复拉回旧值 —— 歌词看着看着就停住不动了。
// 所以这里要记住上次拿到的值，值没变说明是过期数据，直接忽略。
@property (nonatomic) NSTimeInterval lastMRElapsed;
@property (nonatomic) BOOL hasLastMR;
@property (nonatomic) NSTimeInterval lyricFetchedAt;
@property (nonatomic) NSTimeInterval lastReassert;

+ (instancetype)shared;
- (void)startIfNeeded;
- (void)attachOverlayIfNeeded;
- (void)fetchLyricsForCurrent;

@end

@implementation LFManager

+ (instancetype)shared {
    static LFManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[LFManager alloc] init]; });
    return instance;
}

/// 只在锁屏真正出现之后调用（viewDidAppear）。绝不在 dylib 加载阶段调用 ——
/// 那时候 cfprefsd / MediaRemote / 主 runloop 都还没就绪，一阻塞就是 SpringBoard 启动超时。
- (void)startIfNeeded {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            [self start];
        } @catch (__unused NSException *e) {
            NSLog(@"[LyricFlowX] start failed: %@", e);
        }
    });
}

- (void)start {
    LFLoadMediaRemote();

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (gMRNotifInfoDidChange) {
        [nc addObserver:self selector:@selector(nowPlayingChanged:) name:gMRNotifInfoDidChange object:nil];
    }
    if (gMRNotifIsPlayingDidChange) {
        [nc addObserver:self selector:@selector(playingStateChanged:) name:gMRNotifIsPlayingDidChange object:nil];
    }

    __weak typeof(self) weakSelf = self;
    [LFPreferences shared].onChange = ^{
        [weakSelf prefsDidChange];
    };

    // 0.1s 驱动：行切换 + 逐字扫光都靠它
    self.timer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(timerTick)
                                       userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}

#pragma mark - 本地时间轴

- (NSTimeInterval)estimatedElapsed {
    if (!self.hasBase) return 0;
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval e = self.baseElapsed + (now - self.baseStamp) * self.baseRate;
    if (self.currentDuration > 1.0 && e > self.currentDuration) e = self.currentDuration;
    return e < 0 ? 0 : e;
}

- (void)rebaseElapsed:(NSTimeInterval)elapsed rate:(double)rate {
    self.baseElapsed = elapsed;
    self.baseStamp = CACurrentMediaTime();
    self.baseRate = (rate > 0.01) ? 1.0 : 0.0;
    self.hasBase = YES;
    self.playing = (rate > 0.01);
}

- (void)prefsDidChange {
    [self attachOverlayIfNeeded];
    if (![LFPreferences shared].enabled) {
        [self.overlay clear];
        return;
    }
    // 刚打开「跟随封面取色」：把取色缓存清掉，重新从当前封面取一次
    if ([LFPreferences shared].followArtworkColor) {
        self.currentArtworkKey = nil;
        [self refreshNowPlaying];
    }
    [self.overlay refreshStyle];
}

#pragma mark - 播放信息

- (void)nowPlayingChanged:(NSNotification *)note { [self refreshNowPlaying]; }
- (void)playingStateChanged:(NSNotification *)note { [self refreshNowPlaying]; }

- (void)refreshNowPlaying {
    __weak typeof(self) weakSelf = self;
    LFMRFetch(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
        typeof(self) s = weakSelf;
        if (!s) return;
        NSDictionary *d = (__bridge NSDictionary *)info;

        NSString *title  = info ? d[(__bridge id)gMRTitle]  : nil;
        NSString *artist = info ? d[(__bridge id)gMRArtist] : nil;
        if ([title isKindOfClass:[NSString class]]) {
            title = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        } else { title = nil; }
        if ([artist isKindOfClass:[NSString class]]) {
            artist = [artist stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        } else { artist = nil; }

        if (!title.length) {
            [s scheduleGracefulClear];
            return;
        }
        [s cancelPendingClear];

        NSNumber *durNum = info ? d[(__bridge id)gMRDuration] : nil;
        NSNumber *elNum  = info ? d[(__bridge id)gMRElapsed]  : nil;
        NSNumber *rtNum  = info ? d[(__bridge id)gMRPlaybackRate] : nil;
        NSTimeInterval duration = durNum ? durNum.doubleValue : 0;

        BOOL changed = ![title isEqualToString:s.currentTitle] ||
                       ![artist isEqualToString:s.currentArtist];

        s.currentTitle    = title;
        s.currentArtist   = artist;
        s.currentDuration = duration;
        s.currentTrackKey = [NSString stringWithFormat:@"%@_%@", title, artist ?: @""];

        if (changed) {
            s.currentOffset = [[LFPreferences shared] offsetForTrackKey:s.currentTrackKey];
            s.overlay.currentOffset = s.currentOffset;

            s.lastMRElapsed = 0;
            s.hasLastMR = NO;
            [s rebaseElapsed:(elNum ? elNum.doubleValue : 0)
                        rate:(rtNum ? rtNum.doubleValue : 1.0)];
            if (elNum) { s.lastMRElapsed = elNum.doubleValue; s.hasLastMR = YES; }

            [s.overlay clear];          // 换歌：先把上一首撤掉
            [s fetchLyricsForCurrent];
        } else {
            // 同一首歌：只有「进度被明显拖动」才重新对齐，否则完全交给本地时间轴
            if (elNum && s.hasBase) {
                NSTimeInterval e = elNum.doubleValue;
                if (fabs(e - [s estimatedElapsed]) > 1.5) {
                    [s rebaseElapsed:e rate:(rtNum ? rtNum.doubleValue : 1.0)];
                    s.lastMRElapsed = e;
                    s.hasLastMR = YES;
                }
            }
            [s.overlay show];
        }

        // 封面配色（只有用户主动开了「跟随封面取色」才做，默认白字，不白白烧 CPU）
        NSData *art = info ? d[(__bridge id)gMRArtwork] : nil;
        if ([LFPreferences shared].followArtworkColor &&
            [art isKindOfClass:[NSData class]] && art.length) {
            NSString *artKey = [NSString stringWithFormat:@"%lu-%@", (unsigned long)art.length, title];
            if (![artKey isEqualToString:s.currentArtworkKey]) {
                s.currentArtworkKey = artKey;
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                    LFPalette *p = [LFPalette paletteFromArtworkData:art];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        typeof(self) ss = weakSelf;
                        if (!ss) return;
                        if (p && [artKey isEqualToString:ss.currentArtworkKey]) {
                            ss.overlay.palette = p;
                            [ss.overlay refreshStyle];
                        }
                    });
                });
            }
        }
    });
}

/// 取当前这首歌的歌词。拿不到就保持现状（绝不清空），由 timerTick 每 3 秒重试一次。
- (void)fetchLyricsForCurrent {
    NSString *title = self.currentTitle;
    NSString *artist = self.currentArtist;
    if (!title.length) return;

    self.lyricFetchedAt = CACurrentMediaTime();
    NSTimeInterval duration = self.currentDuration;

    __weak typeof(self) weakSelf = self;
    [[LFLyricFetcher shared] fetchLyricsForTitle:title artist:artist duration:duration
                                       completion:^(LFLyricTrack *t, NSError *e) {
        typeof(self) s = weakSelf;
        if (!s) return;
        if (![title isEqualToString:s.currentTitle]) return;   // 已经切歌
        if (t.lines.count) {
            if (t.lines.count > 200) {
                NSLog(@"[LyricFlowX] 超长歌词 %@ - %@：%lu 行（已按安全阀处理）",
                      title, artist ?: @"", (unsigned long)t.lines.count);
            }
            [s.overlay setLyricTrack:t];
            [s.overlay updateAtTime:[s estimatedElapsed] + s.currentOffset];
        }
    }];
}

- (void)scheduleGracefulClear {
    if (self.graceTimer) return;
    __weak typeof(self) weakSelf = self;
    self.graceTimer = [NSTimer timerWithTimeInterval:5.0 repeats:NO block:^(NSTimer *t) {
        typeof(self) s = weakSelf;
        if (!s) return;
        s.graceTimer = nil;
        LFMRFetch(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
            NSDictionary *d = (__bridge NSDictionary *)info;
            NSString *title = info ? d[(__bridge id)gMRTitle] : nil;
            if (!title.length) {
                s.currentTitle = nil;
                s.currentArtist = nil;
                [s.overlay clear];
            }
        });
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.graceTimer forMode:NSRunLoopCommonModes];
}

- (void)cancelPendingClear {
    [self.graceTimer invalidate];
    self.graceTimer = nil;
}

- (void)timerTick {
    if (![LFPreferences shared].enabled) return;

    // 可见性守护（0.5s 一次）：锁屏层级被系统重建 / 被别的插件压制时，
    // 视图会留在原地但画面没了 —— 只有点得着、看不见。这里反复把状态推回去。
    NSTimeInterval nowR = CACurrentMediaTime();
    if (nowR - self.lastReassert > 0.5) {
        self.lastReassert = nowR;
        UIView *host = self.hostView;
        if (host && host.window) {
            @try {
                if (!self.overlay || self.overlay.superview != host || self.overlay.window == nil) {
                    [self attachOverlayIfNeeded];
                } else {
                    [self.overlay reassertVisibility];
                }
            } @catch (NSException *e) {
                NSLog(@"[LyricFlowX] reassert 异常: %@", e);
            }
        }
    }

    if (!self.currentTitle.length) {
        NSTimeInterval now0 = CACurrentMediaTime();
        if (now0 - self.lastCalib < 1.0) return;
        self.lastCalib = now0;
        [self refreshNowPlaying];
        return;
    }

    // 歌词没拿到就重试（3 秒最多一次），修「开头有歌词、播一会儿就没了」
    if (![self.overlay hasLyrics]) {
        NSTimeInterval now1 = CACurrentMediaTime();
        if (now1 - self.lyricFetchedAt > 3.0) {
            [self fetchLyricsForCurrent];
        }
    }

    if (self.hasBase) {
        @try {
            [self.overlay setPlaying:self.playing];
            [self.overlay updateAtTime:[self estimatedElapsed] + self.currentOffset];
        } @catch (NSException *e) {
            NSLog(@"[LyricFlowX] 更新歌词异常，已清空: %@", e);
            [self.overlay clear];
        }
    }

    NSTimeInterval now = CACurrentMediaTime();
    if (now - self.lastCalib < 2.0) return;
    self.lastCalib = now;

    __weak typeof(self) weakSelf = self;
    LFMRFetch(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^(CFDictionaryRef info) {
        if (!info) return;
        NSDictionary *d = (__bridge NSDictionary *)info;
        NSNumber *el = d[(__bridge id)gMRElapsed];
        NSNumber *rt = d[(__bridge id)gMRPlaybackRate];
        NSTimeInterval mrElapsed = el ? el.doubleValue : 0;
        double mrRate = rt ? rt.doubleValue : 1.0;

        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) s = weakSelf;
            if (!s) return;

            BOOL nowPlaying = (mrRate > 0.01);
            if (nowPlaying != s.playing) {
                [s rebaseElapsed:mrElapsed rate:mrRate];
                s.lastMRElapsed = mrElapsed;
                s.hasLastMR = YES;
                [s.overlay setPlaying:s.playing];
                [s.overlay updateAtTime:[s estimatedElapsed] + s.currentOffset];
                return;
            }

            // elapsed 和上次一模一样 → 这是缓存里的过期值。
            // 拿它纠偏会把时间每秒往回拉一次，歌词就"走着走着停住"，所以直接忽略。
            if (s.hasLastMR && fabs(mrElapsed - s.lastMRElapsed) < 0.25) return;

            s.lastMRElapsed = mrElapsed;
            s.hasLastMR = YES;

            if (fabs(mrElapsed - [s estimatedElapsed]) > 0.8) {
                [s rebaseElapsed:mrElapsed rate:mrRate];
                [s.overlay updateAtTime:[s estimatedElapsed] + s.currentOffset];
            }
        });
    });
}

#pragma mark - Overlay 附着

- (void)attachOverlayIfNeeded {
    if (!self.hostView) return;
    if (![LFPreferences shared].enabled) {
        [self.overlay removeFromSuperview];
        return;
    }

    if (!self.overlay) {
        self.overlay = [[LFLyricListView alloc] initWithFrame:CGRectZero];
        self.overlay.delegate = self;
        self.overlay.palette = [LFPalette defaultPalette];
    }
    if (self.overlay.superview != self.hostView) {
        [self.hostView addSubview:self.overlay];
    }

    // 歌词区：屏幕 13% ~ 67%，下面留给 iOS 原生播放器
    CGFloat W = self.hostView.bounds.size.width;
    CGFloat H = self.hostView.bounds.size.height;
    self.overlay.frame = CGRectMake(0, H * 0.13, W, H * 0.54);
    [self.hostView bringSubviewToFront:self.overlay];

    [self refreshNowPlaying];
}

#pragma mark - LFLyricListViewDelegate

- (void)lyricListView:(LFLyricListView *)view didChangeOffsetTo:(NSTimeInterval)offset {
    self.currentOffset = offset;
    [[LFPreferences shared] setOffset:offset forTrackKey:self.currentTrackKey];
}

- (void)lyricListViewDidResetOffset:(LFLyricListView *)view {
    self.currentOffset = 0;
    view.currentOffset = 0;
    [[LFPreferences shared] setOffset:0 forTrackKey:self.currentTrackKey];
}

- (void)lyricListView:(LFLyricListView *)view didSelectLineAtTime:(NSTimeInterval)time {
    // 点行跳转：先本地对齐（一定生效），再尝试让播放器真的 seek
    [self rebaseElapsed:time rate:(self.playing ? 1.0 : 0.0)];
    if (gMRSetElapsedTime) gMRSetElapsedTime(time);
    [self.overlay updateAtTime:time + self.currentOffset];
}

- (void)lyricListView:(LFLyricListView *)view didChangeStyleTo:(NSInteger)mode {
    [[LFPreferences shared] setDisplayModeValue:mode];
}

@end

// ---------- Hook 锁屏控制器 ----------
@interface CSCoverSheetViewController : UIViewController
@end

%group LFMain

%hook CSCoverSheetViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    @try {
        // 注意：这里不再撤看门狗。锁屏出现 ≠ 启动成功，真正渲染一首歌可能才崩，
        // 撤防要等 %ctor 那个 45 秒计时器。
        [LFManager shared].hostView = self.view;
        [[LFManager shared] startIfNeeded];
        [[LFManager shared] attachOverlayIfNeeded];
    } @catch (__unused NSException *e) {
        NSLog(@"[LyricFlowX] viewDidAppear 出错: %@", e);
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    @try { [[LFManager shared].overlay hide]; } @catch (__unused NSException *e) {}
}

%end

%end

%ctor {
    // 看门狗判定本次不该加载 → 一条语句都不执行，SpringBoard 照常启动
    if (LFWatchdogCheckAndArm()) return;

    %init(LFMain);

    // 活过 45 秒才算这一轮启动成功（期间任何崩溃都会留在标记里）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ LFWatchdogDisarm(); });
}
