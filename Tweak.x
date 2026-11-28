#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <notify.h>
#import <math.h>
#import <dlfcn.h>
#import "LFPreferences.h"
#import "LFLyricParser.h"
#import "LFLyricFetcher.h"
#import "LFLockScreenOverlay.h"

// ---------- MediaRemote 动态加载 ----------
// 不链接私有框架 MediaRemote（公开 SDK 无其 tbd/头文件），改用 dlopen/dlsym 获取。
static CFStringRef gMRTitle = NULL;
static CFStringRef gMRArtist = NULL;
static CFStringRef gMRDuration = NULL;
static CFStringRef gMRElapsed = NULL;
static CFStringRef gMRPlaybackRate = NULL;
static NSString *gMRNotifInfoDidChange = nil;
static NSString *gMRNotifIsPlayingDidChange = nil;
static void (*gMRGetNowPlayingInfo)(dispatch_queue_t, void (^)(CFDictionaryRef)) = NULL;

static CFStringRef LFMRString(const char *sym, void *handle) {
    CFStringRef *p = dlsym(handle, sym);
    return p ? *p : NULL;
}

static void LFLoadMediaRemote(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 兜底：这些 key 的字符串内容与符号名相同，dlsym 失败时直接用字面量，
        // 避免出现 gMRTitle == NULL 时用 nil 去下标字典（会抛异常）。
        gMRTitle = CFSTR("kMRMediaRemoteNowPlayingInfoTitle");
        gMRArtist = CFSTR("kMRMediaRemoteNowPlayingInfoArtist");
        gMRDuration = CFSTR("kMRMediaRemoteNowPlayingInfoDuration");
        gMRElapsed = CFSTR("kMRMediaRemoteNowPlayingInfoElapsedTime");
        gMRPlaybackRate = CFSTR("kMRMediaRemoteNowPlayingInfoPlaybackRate");

        void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (!h) return;
        gMRGetNowPlayingInfo = (void (*)(dispatch_queue_t, void (^)(CFDictionaryRef)))dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
        CFStringRef v = NULL;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoTitle", h))) gMRTitle = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoArtist", h))) gMRArtist = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoDuration", h))) gMRDuration = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoElapsedTime", h))) gMRElapsed = v;
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoPlaybackRate", h))) gMRPlaybackRate = v;
        CFStringRef *n = (CFStringRef *)dlsym(h, "kMRMediaRemoteNowPlayingInfoDidChangeNotification");
        gMRNotifInfoDidChange = n ? (__bridge NSString *)(*n) : nil;
        CFStringRef *n2 = (CFStringRef *)dlsym(h, "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification");
        gMRNotifIsPlayingDidChange = n2 ? (__bridge NSString *)(*n2) : nil;
    });
}

/// 带判空的查询包装
static void LFMRFetch(dispatch_queue_t q, void (^block)(CFDictionaryRef)) {
    if (gMRGetNowPlayingInfo) gMRGetNowPlayingInfo(q, block);
}

// ---------- 管理器 ----------
@interface LFManager : NSObject <LFLockScreenOverlayDelegate>

@property (nonatomic, weak) UIView *hostView;
@property (nonatomic, strong) LFLockScreenOverlay *overlay;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSTimer *graceTimer;

@property (nonatomic, copy) NSString *currentTitle;
@property (nonatomic, copy) NSString *currentArtist;
@property (nonatomic) NSTimeInterval currentDuration;
@property (nonatomic) NSTimeInterval currentOffset;
@property (nonatomic, copy) NSString *currentTrackKey;
@property (nonatomic) BOOL playing;

// 本地时间轴：MediaRemote 的 ElapsedTime 只在上报那一刻有效，
// 第三方 App 播放中不会持续更新，因此必须自己用「基准点 + 速率」推算。
@property (nonatomic) NSTimeInterval baseElapsed;
@property (nonatomic) NSTimeInterval baseStamp;
@property (nonatomic) double baseRate;
@property (nonatomic) BOOL hasBase;
@property (nonatomic) NSTimeInterval lastCalib;

+ (instancetype)shared;
- (void)start;
- (void)attachOverlayIfNeeded;
- (void)detachOverlay;

@end

@implementation LFManager

+ (instancetype)shared {
    static LFManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[LFManager alloc] init]; });
    return instance;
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

    // 偏好变化（设置面板改开关）→ 刷新
    [LFPreferences shared].onChange = ^{
        [[LFManager shared] prefsDidChange];
    };

    // 定时推进
    // 0.1s 一次：歌词行切换（0.3s 动画）与逐字卡拉OK 都靠它驱动，
    // 不再依赖 MediaRemote 的实时回报（那里拿不到连续进度）。
    self.timer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(timerTick)
                                       userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}

#pragma mark - 本地时间轴

/// 当前估算播放进度（秒）
- (NSTimeInterval)estimatedElapsed {
    if (!self.hasBase) return 0;
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval e = self.baseElapsed + (now - self.baseStamp) * self.baseRate;
    if (self.currentDuration > 1.0 && e > self.currentDuration) e = self.currentDuration;
    return e < 0 ? 0 : e;
}

/// 用 MediaRemote 的一次采样重新对齐基准点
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
    }
    // 字号等变化时刷新布局
    [self.overlay setNeedsLayout];
}

#pragma mark - 播放信息

- (void)nowPlayingChanged:(NSNotification *)note {
    [self refreshNowPlaying];
}

- (void)playingStateChanged:(NSNotification *)note {
    [self refreshNowPlaying];
}

- (void)refreshNowPlaying {
    __weak typeof(self) weakSelf = self;
    LFMRFetch(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
        NSDictionary *d = (__bridge NSDictionary *)info;
        NSString *title = info ? d[(__bridge id)gMRTitle] : nil;

        if (title.length) {
            // 有 title：取消任何待定的「宽限期清空」
            [weakSelf cancelPendingClear];

            NSString *artist = d[(__bridge id)gMRArtist];
            NSNumber *durNum = d[(__bridge id)gMRDuration];
            NSTimeInterval duration = durNum ? durNum.doubleValue : 0;

            BOOL changed = ![title isEqualToString:weakSelf.currentTitle] ||
                           ![artist isEqualToString:weakSelf.currentArtist];
            weakSelf.currentTitle = title;
            weakSelf.currentArtist = artist;
            weakSelf.currentDuration = duration;
            weakSelf.currentTrackKey = [NSString stringWithFormat:@"%@_%@", title, artist ?: @""];
            weakSelf.currentOffset = [[LFPreferences shared] offsetForTrackKey:weakSelf.currentTrackKey];
            weakSelf.overlay.currentOffset = weakSelf.currentOffset;

            if (changed) {
                // 换歌：重设时间轴基准点，进度归零重算
                NSNumber *el = info ? d[(__bridge id)gMRElapsed] : nil;
                NSNumber *rt = info ? d[(__bridge id)gMRPlaybackRate] : nil;
                [weakSelf rebaseElapsed:(el ? el.doubleValue : 0)
                                   rate:(rt ? rt.doubleValue : 1.0)];
                weakSelf.lastCalib = CACurrentMediaTime();

                // 曲目变化：重新获取歌词
                [[LFLyricFetcher shared] fetchLyricsForTitle:title artist:artist duration:duration
                                                   completion:^(LFLyricTrack *t, NSError *e) {
                    if ([title isEqualToString:weakSelf.currentTitle]) {
                        [weakSelf.overlay setLyricTrack:t];
                        [weakSelf.overlay updateAtTime:[weakSelf estimatedElapsed] + weakSelf.currentOffset];
                    }
                }];
            } else {
                // 曲目没变（如亮屏恢复）：若已有歌词数据则恢复显示
                [weakSelf.overlay show];
            }
        } else {
            // 关键修复：title 为空不立即清空。
            // 网易云/酷狗/QQ音乐播放中会间歇性上报一次「title 为空」的 MediaRemote info，
            // 若立即 clear 会导致歌词显示几秒就消失（旧 1.4.1 正是这个 bug）。
            // 这里改为「宽限期」：延迟 5 秒，期间恢复 title 则取消，仍为空才真正清空。
            [weakSelf scheduleGracefulClear];
        }
    });
}

/// 无 title 时启动宽限期定时器（不立即清空）
- (void)scheduleGracefulClear {
    if (self.graceTimer) return; // 已在宽限期内
    __weak typeof(self) weakSelf = self;
    self.graceTimer = [NSTimer timerWithTimeInterval:5.0 repeats:NO block:^(NSTimer *t) {
        weakSelf.graceTimer = nil;
        // 到期再确认一次：确实无 title 才清空
        LFMRFetch(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
            NSDictionary *d = (__bridge NSDictionary *)info;
            NSString *title = info ? d[(__bridge id)gMRTitle] : nil;
            if (!title.length) {
                weakSelf.currentTitle = nil;
                weakSelf.currentArtist = nil;
                [weakSelf.overlay clear];
            }
        });
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.graceTimer forMode:NSRunLoopCommonModes];
}

/// 恢复 title 时取消宽限期清空
- (void)cancelPendingClear {
    [self.graceTimer invalidate];
    self.graceTimer = nil;
}

- (void)timerTick {
    if (![LFPreferences shared].enabled) return;

    // 还没拿到歌名就主动去问一次（不能只靠通知，SpringBoard 里有通知不触发的情况）
    // 注意节流：timer 是 0.1s，这里最多 1 秒问一次 MediaRemote，否则会拖死主线程
    if (!self.currentTitle.length) {
        NSTimeInterval now0 = CACurrentMediaTime();
        if (now0 - self.lastCalib < 1.0) return;
        self.lastCalib = now0;
        [self refreshNowPlaying];
        return;
    }
    if (!self.hasBase) return;

    // 1) 用本地推算的时间喂 UI（这是歌词能连续滚动的关键）
    [self.overlay setPlaying:self.playing];
    [self.overlay updateAtTime:[self estimatedElapsed] + self.currentOffset];

    // 2) 每 2 秒向 MediaRemote 采样一次，只用来纠偏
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
            // 偏差超过 0.6 秒（seek / 暂停后恢复）或播放状态变了，才重新对齐，
            // 否则保留本地插值，避免每 2 秒画面跳一下。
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
    if (![LFPreferences shared].enabled) { [self.overlay removeFromSuperview]; return; }

    if (!self.overlay) {
        self.overlay = [[LFLockScreenOverlay alloc] initWithFrame:CGRectZero];
        self.overlay.delegate = self;
    }
    if (self.overlay.superview != self.hostView) {
        [self.hostView addSubview:self.overlay];
    }
    // 布局到屏幕中下部（时钟与通知之下、原生播放器区域之上）
    CGFloat W = self.hostView.bounds.size.width;
    CGFloat H = self.hostView.bounds.size.height;
    self.overlay.frame = CGRectMake(0, H * 0.30, W, H * 0.38);
    [self.hostView bringSubviewToFront:self.overlay];

    [self refreshNowPlaying];
}

- (void)detachOverlay {
    // 锁屏离开只隐藏，不清数据，亮屏立即恢复
    [self.overlay hide];
}

#pragma mark - 长按偏移回调（持久化）

- (void)overlay:(LFLockScreenOverlay *)overlay didChangeOffsetTo:(NSTimeInterval)offset {
    self.currentOffset = offset;
    [[LFPreferences shared] setOffset:offset forTrackKey:self.currentTrackKey];
}

- (void)overlayDidResetOffset:(LFLockScreenOverlay *)overlay {
    self.currentOffset = 0;
    overlay.currentOffset = 0;
    [[LFPreferences shared] setOffset:0 forTrackKey:self.currentTrackKey];
}

@end

// ---------- Hook 锁屏控制器 ----------

// 私有类声明（CoverSheet 框架无公开头文件，SDK 中不存在）
@interface CSCoverSheetViewController : UIViewController
@end

%hook CSCoverSheetViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [LFManager shared].hostView = self.view;
    [[LFManager shared] attachOverlayIfNeeded];
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    [[LFManager shared] detachOverlay];
}

%end

// ---------- 构造 ----------
%ctor {
    [[LFManager shared] start];
}
