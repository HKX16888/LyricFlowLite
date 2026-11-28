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
// 原理：dylib 一加载就写一个「正在启动」标记；等 SpringBoard 真正活下来（锁屏出现 / 开机 35 秒后）
// 再把它删掉。下次启动如果发现标记还在，说明上一轮没走完就崩了 —— 这时直接不加载任何东西，
// 让 SpringBoard 干干净净地起来。连续两次都这样，就写一个 disabled 文件彻底停用。
// 目的只有一个：无论代码写错什么，都不能让你的手机进不了桌面。
static NSString * const kLFBootMark   = @"/var/mobile/Library/Preferences/.lfx_booting";
static NSString * const kLFDisabled   = @"/var/mobile/Library/Preferences/.lfx_disabled";

static BOOL LFWatchdogCheckAndArm(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:kLFDisabled]) return YES;     // 已被判定会崩，本次完全不加载

    NSInteger fails = 0;
    NSString *s = [NSString stringWithContentsOfFile:kLFBootMark
                                            encoding:NSUTF8StringEncoding
                                               error:NULL];
    if (s.length) fails = s.integerValue;

    if (fails >= 1) {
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

+ (instancetype)shared;
- (void)startIfNeeded;
- (void)attachOverlayIfNeeded;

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
        NSString *title = info ? d[(__bridge id)gMRTitle] : nil;

        if (!title.length) {
            [s scheduleGracefulClear];
            return;
        }
        [s cancelPendingClear];

        NSString *artist = info ? d[(__bridge id)gMRArtist] : nil;
        NSNumber *durNum = info ? d[(__bridge id)gMRDuration] : nil;
        NSTimeInterval duration = durNum ? durNum.doubleValue : 0;

        BOOL changed = ![title isEqualToString:s.currentTitle] ||
                       ![artist isEqualToString:s.currentArtist];
        s.currentTitle = title;
        s.currentArtist = artist;
        s.currentDuration = duration;
        s.currentTrackKey = [NSString stringWithFormat:@"%@_%@", title, artist ?: @""];
        s.currentOffset = [[LFPreferences shared] offsetForTrackKey:s.currentTrackKey];
        s.overlay.currentOffset = s.currentOffset;

        // 封面配色（ColorFlow）
        NSData *art = info ? d[(__bridge id)gMRArtwork] : nil;
        if ([art isKindOfClass:[NSData class]] && art.length) {
            NSString *artKey = [NSString stringWithFormat:@"%lu-%@", (unsigned long)art.length, title];
            if (![artKey isEqualToString:s.currentArtworkKey]) {
                s.currentArtworkKey = artKey;
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                    LFPalette *p = [LFPalette paletteFromArtworkData:art];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (p && [artKey isEqualToString:s.currentArtworkKey]) {
                            s.overlay.palette = p;
                            [s.overlay refreshStyle];
                        }
                    });
                });
            }
        }

        if (changed) {
            NSNumber *el = info ? d[(__bridge id)gMRElapsed] : nil;
            NSNumber *rt = info ? d[(__bridge id)gMRPlaybackRate] : nil;
            [s rebaseElapsed:(el ? el.doubleValue : 0) rate:(rt ? rt.doubleValue : 1.0)];
            s.lastCalib = CACurrentMediaTime();

            [[LFLyricFetcher shared] fetchLyricsForTitle:title artist:artist duration:duration
                                               completion:^(LFLyricTrack *t, NSError *e) {
                typeof(self) ss = weakSelf;
                if (!ss) return;
                if ([title isEqualToString:ss.currentTitle]) {
                    [ss.overlay setLyricTrack:t];
                    [ss.overlay updateAtTime:[ss estimatedElapsed] + ss.currentOffset];
                }
            }];
        } else {
            [s.overlay show];
        }
    });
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

    if (!self.currentTitle.length) {
        NSTimeInterval now0 = CACurrentMediaTime();
        if (now0 - self.lastCalib < 1.0) return;
        self.lastCalib = now0;
        [self refreshNowPlaying];
        return;
    }
    if (!self.hasBase) return;

    [self.overlay setPlaying:self.playing];
    [self.overlay updateAtTime:[self estimatedElapsed] + self.currentOffset];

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
            BOOL rateChanged = ((mrRate > 0.01) != s.playing);
            NSTimeInterval drift = mrElapsed - [s estimatedElapsed];
            if (rateChanged || fabs(drift) > 0.6) {
                [s rebaseElapsed:mrElapsed rate:mrRate];
                [s.overlay setPlaying:s.playing];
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

    // 歌词区：屏幕 25.5% ~ 61.5%，把下面整块留给 iOS 原生播放器（约 63% 起）
    CGFloat W = self.hostView.bounds.size.width;
    CGFloat H = self.hostView.bounds.size.height;
    self.overlay.frame = CGRectMake(0, H * 0.255, W, H * 0.36);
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
        // 能走到这里说明锁屏已经正常显示 —— 本次启动成功了，撤掉看门狗标记
        LFWatchdogDisarm();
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

    // 兜底：开机后若一直没进锁屏，只要 SpringBoard 活过 20 秒也算启动成功
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ LFWatchdogDisarm(); });
}
