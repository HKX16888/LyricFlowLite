#import <UIKit/UIKit.h>
#import <notify.h>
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
        void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (!h) return;
        gMRGetNowPlayingInfo = (void (*)(dispatch_queue_t, void (^)(CFDictionaryRef)))dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
        gMRTitle = LFMRString("kMRMediaRemoteNowPlayingInfoTitle", h);
        gMRArtist = LFMRString("kMRMediaRemoteNowPlayingInfoArtist", h);
        gMRDuration = LFMRString("kMRMediaRemoteNowPlayingInfoDuration", h);
        gMRElapsed = LFMRString("kMRMediaRemoteNowPlayingInfoElapsedTime", h);
        gMRPlaybackRate = LFMRString("kMRMediaRemoteNowPlayingInfoPlaybackRate", h);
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

    // 定时推进（0.5s 一次，仅本地查询 MediaRemote，开销极小）
    self.timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(timerTick)
                                       userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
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
                // 曲目变化：重新获取歌词
                [[LFLyricFetcher shared] fetchLyricsForTitle:title artist:artist duration:duration
                                                   completion:^(LFLyricTrack *t, NSError *e) {
                    if ([title isEqualToString:weakSelf.currentTitle]) {
                        [weakSelf.overlay setLyricTrack:t];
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
    if (!self.currentTitle.length) return;
    if (self.overlay.alpha < 0.05) return;

    __weak typeof(self) weakSelf = self;
    LFMRFetch(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
        if (!info) return;
        NSDictionary *d = (__bridge NSDictionary *)info;
        NSNumber *elapsed = d[(__bridge id)gMRElapsed];
        NSNumber *rate = d[(__bridge id)gMRPlaybackRate];
        weakSelf.playing = (rate.doubleValue > 0);
        [weakSelf.overlay setPlaying:weakSelf.playing];
        NSTimeInterval t = elapsed ? elapsed.doubleValue : 0;
        [weakSelf.overlay updateAtTime:(t + weakSelf.currentOffset)];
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
