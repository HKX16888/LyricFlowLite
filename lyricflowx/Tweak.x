#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <notify.h>
#import <math.h>
#import <dlfcn.h>
#import <stdarg.h>
#import "LFPreferences.h"
#import "LFLyricParser.h"
#import "LFLyricFetcher.h"
#import "LFLyricListView.h"
#import "LFPalette.h"

// ---------- 崩溃现场记录（黑匣子） ----------
// 「某首歌必定注销」查了三轮都抓不到，说明靠读代码猜已经到极限了。
// 这里改成留现场：每个关键阶段往一个文件里追加一行（立刻 fflush + fclose，
// 崩了也不会丢），同时注册未捕获异常处理器。
// 下次启动时设置面板里「查看上次崩溃现场」就能看到最后停在哪一步，
// 是取词、铺行、还是每帧刷新 —— 一眼定位，不用再猜歌。
static NSString * const kLFTracePath = @"/var/mobile/Library/Preferences/.lfx_trace.log";

static void LFTrimTraceIfNeeded(void) {
    NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:kLFTracePath error:NULL];
    if ([a[NSFileSize] unsignedLongLongValue] > 48 * 1024) {
        [@"== 旧记录已清空 ==\n" writeToFile:kLFTracePath atomically:YES
                                     encoding:NSUTF8StringEncoding error:NULL];
    }
}

static void LFTrace(const char *fmt, ...) {
    @try {
        va_list ap;
        va_start(ap, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:[NSString stringWithUTF8String:fmt] arguments:ap];
        va_end(ap);
        if (!msg.length) return;
        NSString *line = [NSString stringWithFormat:@"%.1f %@\n",
                          [NSDate date].timeIntervalSince1970, msg];
        const char *p = line.UTF8String;
        FILE *f = fopen(kLFTracePath.UTF8String, "a");
        if (!f) return;
        fputs(p, f);
        fflush(f);       // 必须立刻落盘：崩溃时缓冲区里的内容会一起消失
        fclose(f);
    } @catch (__unused NSException *e) {}
}

static void LFUncaughtExceptionHandler(NSException *e) {
    LFTrace("FATAL %s: %s", e.name.UTF8String ?: "?", e.reason.UTF8String ?: "?");
    NSArray *stack = e.callStackSymbols;
    for (NSUInteger i = 0; i < stack.count && i < 18; i++) {
        LFTrace("  at %s", [stack[i] description].UTF8String ?: "?");
    }
}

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

// ---------- 启动看门狗（心跳式） ----------
// 旧设计有个致命缺陷：它在「锁屏出现」或「启动 20 秒」时就把标记删了，于是**运行中**的崩溃
// 它完全看不见 —— 而「某首歌播一会儿把 SpringBoard 弄死」正是运行中崩溃。所以旧看门狗
// 对这类问题形同虚设，表现就是无限注销。
//
// 现在改成心跳：标记文件一直存在，运行中每 20 秒刷新一次 mtime（表示「我还活着」）。
// 启动时若发现标记的 mtime 距现在不到 90 秒，说明上一次是「心跳还在跳的时候突然没了」
// = 崩溃（正常关机/重启会远超 90 秒）。连续两次就自我停用，保证你一定能进桌面。
static NSString * const kLFAlive     = @"/var/mobile/Library/Preferences/.lfx_alive";
static NSString * const kLFDisabled  = @"/var/mobile/Library/Preferences/.lfx_disabled";

static const NSInteger kLFCrashLimit = 2;      // 连续两次运行期崩溃 → 自我停用
static const NSTimeInterval kLFCrashWindow = 90.0;   // 心跳间隔 20s，90s 内算「刚崩过」

static NSInteger LFReadAliveCount(void) {
    NSString *s = [NSString stringWithContentsOfFile:kLFAlive
                                            encoding:NSUTF8StringEncoding
                                               error:NULL];
    return s.length ? s.integerValue : 0;
}

/// 返回 YES 表示本次不该加载（已判定会崩）
static BOOL LFWatchdogCheckAndArm(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:kLFDisabled]) return YES;

    NSInteger fails = LFReadAliveCount();
    NSDictionary *attrs = [fm attributesOfItemAtPath:kLFAlive error:NULL];
    NSDate *mt = attrs[NSFileModificationDate];
    NSTimeInterval age = mt ? -[mt timeIntervalSinceNow] : 1e9;
    BOOL recentCrash = (age >= 0 && age < kLFCrashWindow);

    // 标记很旧 → 上次是正常关机/长时间没开机，不是崩溃，计数归零
    if (!recentCrash) fails = 0;

    if (fails >= kLFCrashLimit) {
        [@"1" writeToFile:kLFDisabled atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        NSLog(@"[LyricFlowX] 运行期连续崩溃 %ld 次，已自我停用", (long)fails);
        return YES;
    }

    NSString *n = [NSString stringWithFormat:@"%ld", (long)(fails + 1)];
    [n writeToFile:kLFAlive atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    return NO;
}

/// 心跳：保持计数不变，只把 mtime 刷新成「现在」。每 20 秒一次。
static void LFWatchdogHeartbeat(void) {
    static NSTimeInterval last = 0;
    NSTimeInterval now = CACurrentMediaTime();
    if (last > 0 && now - last < 20.0) return;
    last = now;

    if ([[NSFileManager defaultManager] fileExistsAtPath:kLFDisabled]) return;
    NSInteger fails = LFReadAliveCount();
    NSString *n = [NSString stringWithFormat:@"%ld", (long)fails];
    [n writeToFile:kLFAlive atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

// ---------- 单曲隔离 ----------
// 「某一首歌固定触发无限注销」的机制是这样的：切歌 → 取歌词 → 铺几百行 → 那一份数据把
// SpringBoard 拖死 → 注销 → 重启后音乐还在放同一首歌 → 又走一遍 → 再死。看门狗只能在整个
// 插件崩两次之后把它全关掉，等于为了这一首歌牺牲所有歌。
//
// 这里改成按曲目隔离：开始为某首歌取歌词时，先落一个「正在处理这首歌」的标记；
// 这首歌安稳活过 60 秒才把标记删掉。启动时若标记还在，说明上次就是被它带崩的 → 拉黑，
// 以后遇到这首歌直接跳过歌词，其余歌曲完全不受影响。用户不必知道是哪一首歌。
static NSString * const kLFInflight  = @"/var/mobile/Library/Preferences/.lfx_inflight";
static NSString * const kLFBlacklist = @"/var/mobile/Library/Preferences/.lfx_blacklist.plist";

/// 曲名归一化：去掉零宽字符、全角空格、换行，压掉连续空格，限长。
/// 目的不只是「好看」—— MediaRemote 有时候报上来的标题带不可见字符，
/// 用它做 equal 比较会反复判定成「切歌了」，于是反复 clear + 重新取词 + 重建几百行，
/// 这本身就是一条能把 SpringBoard 拖死的路径。
static NSString *LFNormalizeTrackName(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || !s.length) return @"";
    NSMutableString *m = [NSMutableString stringWithCapacity:s.length];
    NSUInteger n = MIN(s.length, (NSUInteger)200);
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [s characterAtIndex:i];
        // 零宽空格/连接符、BOM、不换行空格：全部丢掉
        if (c == 0x200B || c == 0x200C || c == 0x200D || c == 0xFEFF ||
            c == 0x00A0 || c == 0x2007 || c == 0x202F || c == 0x2060) continue;
        // U+FFFC 对象替换符 / U+FFFD 替换符 / 孤立代理：本地文件（尤其是内嵌 ID3 的
        // mp3、DJ 版这类）经播放器上报到 NowPlayingInfo 时很常见。
        // 这类字符会让 NSURL URLWithString: 直接返回 nil，接着 requestWithURL:nil
        // 抛 NSInvalidArgumentException，一路冒到 NSTimer 回调 → SpringBoard 崩溃 → 注销；
        // 重启后同一首歌同样的标题 → 再崩 → 就是「这首歌无限注销」。
        if (c == 0xFFFC || c == 0xFFFD) continue;
        if (c >= 0xD800 && c <= 0xDFFF) continue;
        // 制表/换行先当空格，其余控制字符（C0 / DEL / C1）一律丢掉
        if (c == '\t' || c == '\n' || c == '\r') c = ' ';
        else if (c < 0x20 || c == 0x7F || (c >= 0x80 && c <= 0x9F)) continue;
        if (c == 0x3000) c = ' ';
        [m appendFormat:@"%C", c];
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *p in [m componentsSeparatedByString:@" "]) {
        if (p.length) [parts addObject:p];
    }
    NSString *t = [parts componentsJoinedByString:@" "];
    if (t.length > 120) {
        NSUInteger cut = 120;
        unichar last = [t characterAtIndex:cut - 1];
        if (last >= 0xD800 && last <= 0xDBFF) cut -= 1;   // 别把 emoji 切成半个
        t = [t substringToIndex:cut];
    }
    return t;
}

/// 黑名单键：歌手 + 曲名（都归一化过）。繁体原样保留 —— 繁简转换只用在搜索上。
static NSString *LFInflightKey(NSString *title, NSString *artist) {
    NSString *t = LFNormalizeTrackName(title);
    if (!t.length) return @"";
    NSString *a = LFNormalizeTrackName(artist);
    return [NSString stringWithFormat:@"%@ - %@", a.length ? a : @"未知歌手", t];
}

static NSMutableArray<NSString *> *LFLoadBlacklist(void) {
    NSArray *a = [NSArray arrayWithContentsOfFile:kLFBlacklist];
    return [a isKindOfClass:[NSArray class]] ? [a mutableCopy] : [NSMutableArray array];
}

static BOOL LFIsBlacklisted(NSString *key) {
    if (!key.length) return NO;
    return [LFLoadBlacklist() containsObject:key];
}

static void LFAddBlacklist(NSString *key) {
    if (!key.length) return;
    NSMutableArray *bl = LFLoadBlacklist();
    if ([bl containsObject:key]) return;
    [bl addObject:key];
    while (bl.count > 40) [bl removeObjectAtIndex:0];   // 只留最近 40 条
    [bl writeToFile:kLFBlacklist atomically:YES];
    NSLog(@"[LyricFlowX] 已隔离曲目：%@", key);
    LFTrace("blacklist += %s (total %lu)", key.UTF8String, (unsigned long)bl.count);

    // 兜底：如果已经隔离了 5 首不同的歌，说明问题不在某一首歌身上，
    // 而是这套渲染在这台机器上根本跑不稳。与其让你一直注销，不如整体停用，
    // 至少手机是能用的；设置里可以一键解除。
    if (bl.count >= 5) {
        [@"1" writeToFile:@"/var/mobile/Library/Preferences/.lfx_disabled" atomically:YES
                 encoding:NSUTF8StringEncoding error:NULL];
        LFTrace("safe-mode: 已隔离 %lu 首，整体停用插件", (unsigned long)bl.count);
    }
}

/// 启动时调用：上一轮遗留下来的 inflight 标记 = 上次崩在这首歌上。
/// 用文件修改时间做窗口（15 分钟），避免正常关机/隔夜重启被误判成「刚崩过」。
static NSString *gLFLastPoisonKey = nil;   // 本次启动刚隔离掉的曲目（用于提示用户）

static void LFCheckInflight(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = kLFInflight;
    if (![fm fileExistsAtPath:path]) return;

    NSString *s = [NSString stringWithContentsOfFile:path
                                            encoding:NSUTF8StringEncoding
                                               error:NULL];
    NSString *key = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
    NSDate *mtime = attrs[NSFileModificationDate];
    NSTimeInterval age = mtime ? -[mtime timeIntervalSinceNow] : 1e9;

    if (key.length && age >= 0 && age < 900) {
        LFAddBlacklist(key);
        gLFLastPoisonKey = key;
        LFTrace("boot: 上轮崩在 [%s]（%.0fs 前），已隔离", key.UTF8String, age);
    } else if (key.length) {
        NSLog(@"[LyricFlowX] inflight 标记过期（%.0fs），不隔离：%@", age, key);
        LFTrace("boot: inflight 过期 %.0fs，不隔离 %s", age, key.UTF8String);
    }
    [fm removeItemAtPath:path error:NULL];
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

/// 当前正在「观察」的曲目（已经铺了歌词、还没确认安全）
@property (nonatomic, copy) NSString *inflightKey;
@property (nonatomic) NSTimeInterval inflightAt;
@property (nonatomic) NSTimeInterval inflightTouchedAt;

// 切歌去抖：新标题要连续稳定 1.2 秒才认。三方播放器（酷狗）的上报会抖，
// 旧逻辑一抖就 clear + 重新取词，屏幕上的歌词就闪。
@property (nonatomic) BOOL hasPendingTransition;
@property (nonatomic, copy) NSString *pendingTitle;
@property (nonatomic, copy) NSString *pendingArtist;
@property (nonatomic) NSTimeInterval pendingDuration;
@property (nonatomic) NSTimeInterval pendingElapsed;
@property (nonatomic) double pendingRate;
@property (nonatomic) NSTimeInterval pendingSince;

/// 屏幕上这批歌词属于哪首歌。用它区分「已经换成新歌的歌词」和「还留着上一首的」。
/// 没有它就没法在「切歌后旧歌词暂留、新歌词没到」这段时间里正确重试。
@property (nonatomic, copy) NSString *lyricsTrackKey;
@property (nonatomic) NSTimeInterval trackChangeAt;
/// 已经提示过「这首歌被跳过」的曲目，避免每 3 秒弹一次
@property (nonatomic, copy) NSString *blacklistNotifiedKey;

+ (instancetype)shared;
- (void)startIfNeeded;
- (void)attachOverlayIfNeeded;
- (void)fetchLyricsForCurrent;
- (void)markInflight:(NSString *)key;
- (void)timerTickInner;

/// MediaRemote 上报的 elapsed 是否「真的推进了」。
/// 三方播放器基本是「一首歌只在开始时报一次」，之后系统里一直缓存同一个旧值。
/// 拿缓存值去纠偏＝把本地时间轴往回拉，这正是「解锁回来歌词停在上次进度」的成因。
- (BOOL)mrElapsedIsFresh:(NSTimeInterval)e;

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
    // 先处理上一轮遗留的「崩在哪首歌」标记，再开始干活
    @try {
        LFCheckInflight();
    } @catch (__unused NSException *e) {}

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
    // 时长只用来兜「跑到歌末之后」这一种情况，而且必须留余量。
    // 三方 App 上报的 duration 经常是错的（试听版 / 带广告 / 报的是单曲时长），
    // 无条件按它截断会让时间轴卡死在某个位置 —— 又是一种「歌词不走了」。
    if (self.currentDuration > 15.0 && e > self.currentDuration + 3.0) {
        e = self.currentDuration + 3.0;
    }
    return e < 0 ? 0 : e;
}

- (void)rebaseElapsed:(NSTimeInterval)elapsed rate:(double)rate {
    self.baseElapsed = elapsed;
    self.baseStamp = CACurrentMediaTime();
    self.baseRate = (rate > 0.01) ? 1.0 : 0.0;
    self.hasBase = YES;
    self.playing = (rate > 0.01);
}

/// 见头文件说明。这是「解锁回来歌词不准」的核心判据。
- (BOOL)mrElapsedIsFresh:(NSTimeInterval)e {
    // 第一次读到，没有比较基准 —— 先接受，否则刚启动时永远对不上。
    if (!self.hasLastMR) return YES;
    // 比上次读到的推进了（>0.25s）：是真值，可以用来校准。
    if (fabs(e - self.lastMRElapsed) > 0.25) return YES;
    // 和上次一模一样：缓存里的旧值。不能用 —— 用了就是把时间往回拉。
    // 无脑纠偏的后果：解锁几十秒后回来，歌词先是停在解锁那个进度，
    // 再从那里继续走，一眼就落后；只有「暂停再播放」（会强制重新上报）才恢复。
    return NO;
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
        // 归一化：去零宽字符/全角空格/换行，压掉多余空格。
        // 不这么做的话，标题里夹一个不可见字符就会让下面的 equal 判断反复失效，
        // 表现成「一直以为切歌了」→ 反复重建歌词层，是最容易把 SpringBoard 拖死的一条路径。
        title  = [title isKindOfClass:[NSString class]]  ? LFNormalizeTrackName(title)  : @"";
        artist = [artist isKindOfClass:[NSString class]] ? LFNormalizeTrackName(artist) : @"";

        // 歌手缺失时沿用上一次的值。
        // 酷狗音乐这类三方 App 上报 NowPlayingInfo 时，标题和歌手并不是每次一起给：
        // 同一个标题下，这一条带 artist、下一条不带，交替出现。
        // 旧逻辑把「歌手由有变空」也判成换了歌 → clear + 重新取词 + 重建 →
        // 屏幕上就是「一会儿有一会儿没有」地闪；Apple Music 上报是完整的，所以不闪。
        // 判定换歌只能看标题，歌手只是附注。
        if (title.length && !artist.length && s.currentArtist.length &&
            [title isEqualToString:s.currentTitle]) {
            artist = s.currentArtist;
        }

        if (!title.length) {
            [s scheduleGracefulClear];
            return;
        }
        [s cancelPendingClear];

        NSNumber *durNum = info ? d[(__bridge id)gMRDuration] : nil;
        NSNumber *elNum  = info ? d[(__bridge id)gMRElapsed]  : nil;
        NSNumber *rtNum  = info ? d[(__bridge id)gMRPlaybackRate] : nil;
        NSTimeInterval duration = [durNum isKindOfClass:[NSNumber class]] ? durNum.doubleValue : 0;

        if ([title isEqualToString:s.currentTitle]) {
            // ---------- 同一首歌 ----------
            // 只补全可能缺的字段，绝不 clear。clear 一次就是画面消失一次。
            s.hasPendingTransition = NO;
            s.pendingTitle = nil;
            if (artist.length)   s.currentArtist = artist;
            if (duration > 1.0)  s.currentDuration = duration;
            // 故意不重算 currentTrackKey：它要用来和 lyricsTrackKey 比对。
            // 酷狗的歌手是后补的（先报标题、再补歌手），如果这里跟着变 key，
            // 就会被自己判成「歌词不属于这首歌」，于是反复重取 —— 又是一轮闪。

            // 只有「进度被明显拖动」才重新对齐，否则完全交给本地时间轴。
            //
            // 关键：这里必须先确认 elapsed 是「推进过的真值」。
            // 解锁几十秒再回锁屏会走到这里（viewDidAppear → attachOverlayIfNeeded
            // → refreshNowPlaying），而 MediaRemote 里放的往往还是解锁前那次上报的
            // 缓存值。原来的写法只看「差值 > 1.5s」，于是几十秒的差值把本地时间轴
            // 硬拉回旧值 —— 你看到的「歌词还是上次的进度，然后从那里继续走」。
            if ([elNum isKindOfClass:[NSNumber class]] && s.hasBase) {
                NSTimeInterval e = elNum.doubleValue;
                if ([s mrElapsedIsFresh:e]) {
                    s.lastMRElapsed = e;
                    s.hasLastMR = YES;
                    if (fabs(e - [s estimatedElapsed]) > 1.5) {
                        double r = [rtNum isKindOfClass:[NSNumber class]] ? rtNum.doubleValue : 1.0;
                        [s rebaseElapsed:e rate:r];
                    }
                }
            }
            [s.overlay show];
        } else {
            // ---------- 可能是切歌，也可能是上报抖动 ----------
            // 要求「新标题连续出现 1.2 秒」才真的切：抖动只持续一两帧，切歌是持续的。
            // 在确认之前旧歌词留在屏上，确认后由新歌词一次性替换 —— 全程不出现空白帧。
            NSTimeInterval nowP = CACurrentMediaTime();
            if (!s.hasPendingTransition || ![title isEqualToString:s.pendingTitle]) {
                s.pendingTitle    = title;
                s.pendingArtist   = artist;
                s.pendingDuration = duration;
                s.pendingElapsed  = [elNum isKindOfClass:[NSNumber class]] ? elNum.doubleValue : 0;
                s.pendingRate     = [rtNum isKindOfClass:[NSNumber class]] ? rtNum.doubleValue : 1.0;
                s.pendingSince    = nowP;
                s.hasPendingTransition = YES;
                LFTrace("pending: %s", title.UTF8String);
            }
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
    @try {
        NSString *title = self.currentTitle;
        NSString *artist = self.currentArtist;
        if (!title.length) return;

        // 这首歌以前把 SpringBoard 带崩过 → 直接跳过，只给一句提示，绝不再碰它的歌词数据
        NSString *key = LFInflightKey(title, artist);
        if (LFIsBlacklisted(key)) {
            // 把重试计时推到 10 分钟后：这首歌不再重试，也不会每 3 秒弹一次提示
            self.lyricFetchedAt = CACurrentMediaTime() + 600;
            if (![key isEqualToString:self.blacklistNotifiedKey]) {
                self.blacklistNotifiedKey = key;
                [self.overlay clear];
                [self.overlay showToast:@"该曲目曾导致系统不稳定，已跳过歌词"];
            }
            return;
        }

        self.lyricFetchedAt = CACurrentMediaTime();
        NSTimeInterval duration = self.currentDuration;
        LFTrace("fetch start: %s (dur %.0f)", key.UTF8String, duration);

        __weak typeof(self) weakSelf = self;
        [[LFLyricFetcher shared] fetchLyricsForTitle:title artist:artist duration:duration
                                           completion:^(LFLyricTrack *t, NSError *e) {
            @try {
                typeof(self) s = weakSelf;
                if (!s) return;
                if (![title isEqualToString:s.currentTitle]) return;   // 已经切歌
                if (t.lines.count) {
                    LFTrace("fetch ok: %lu lines", (unsigned long)t.lines.count);
                    // 马上要铺行了 —— 先落「正在处理这首歌」的标记。
                    // 如果这一份数据真会把 SpringBoard 拖死，下次启动就读得到是哪首歌。
                    [s markInflight:key];
                    LFTrace("render begin");
                    [s.overlay setLyricTrack:t];
                    s.lyricsTrackKey = s.currentTrackKey;   // 屏上这批歌词属于哪首歌
                    LFTrace("render end");
                    [s.overlay updateAtTime:[s estimatedElapsed] + s.currentOffset];
                    LFTrace("render first update ok");
                } else {
                    LFTrace("fetch empty");
                }
            } @catch (NSException *ex) {
                NSLog(@"[LyricFlowX] 铺行异常（已拦下，仅清空歌词）: %@", ex);
                @try { [self.overlay clear]; } @catch (__unused NSException *e2) {}
            }
        }];
    } @catch (NSException *e) {
        NSLog(@"[LyricFlowX] fetchLyricsForCurrent 异常（已拦下）: %@", e);
    }
}

/// 记下「当前这首歌已经铺了歌词」。60 秒内没出事就由 timerTick 撤掉；
/// 如果这段时间 SpringBoard 崩了，标记会留在盘上，下次启动把这首歌拉黑。
- (void)markInflight:(NSString *)key {
    if (!key.length) return;
    self.inflightKey = key;
    self.inflightAt = CACurrentMediaTime();
    self.inflightTouchedAt = self.inflightAt;
    [key writeToFile:kLFInflight atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    LFTrace("inflight: %s", key.UTF8String);
}

/// 切歌确认（去抖通过后调用）。
/// 关键约定：**不 clear**。旧歌词留在屏上，等新歌词拿到后由 setLyricTrack 一次性替换，
/// 全程没有空白帧 —— 这才是「不闪」的根本。真的拿不到，8 秒后由 timerTick 淡出。
- (void)commitPendingTransition {
    if (!self.hasPendingTransition || !self.pendingTitle.length) return;
    NSString *title  = self.pendingTitle;
    NSString *artist = self.pendingArtist ?: @"";
    NSString *key    = LFInflightKey(title, artist);

    self.hasPendingTransition = NO;
    self.pendingTitle = nil;

    // 换歌了：上一首的「罪证」不再有效，清掉。
    // （如果上一首已经把系统搞崩，根本走不到这里 —— 标记会留在盘上，下次启动就被隔离。
    //   而「持续刷新」保证了播到一半才崩也能被算到那首歌头上。）
    if (self.inflightKey.length && ![self.inflightKey isEqualToString:key]) {
        self.inflightKey = nil;
        self.inflightAt = 0;
        [[NSFileManager defaultManager] removeItemAtPath:kLFInflight error:NULL];
    }
    LFTrace("track: %s | %s (dur %.0f)", title.UTF8String, artist.UTF8String, self.pendingDuration);

    self.currentTitle    = title;
    self.currentArtist   = artist;
    self.currentDuration = self.pendingDuration;
    self.currentTrackKey = [NSString stringWithFormat:@"%@_%@", title, artist];
    self.currentOffset   = [[LFPreferences shared] offsetForTrackKey:self.currentTrackKey];
    self.overlay.currentOffset = self.currentOffset;

    self.lastMRElapsed = 0;
    self.hasLastMR = NO;
    [self rebaseElapsed:self.pendingElapsed rate:self.pendingRate];
    if (self.pendingElapsed > 0) {
        self.lastMRElapsed = self.pendingElapsed;
        self.hasLastMR = YES;
    }

    self.trackChangeAt = CACurrentMediaTime();
    [self fetchLyricsForCurrent];
}

- (void)scheduleGracefulClear {
    if (self.graceTimer) return;
    __weak typeof(self) weakSelf = self;
    // 12 秒宽限：酷狗这类 App 偶发一两条「没有标题」的上报很常见。
    // 以前是 5 秒就清空，正好撞上它一次抽风，屏幕就黑一下。
    self.graceTimer = [NSTimer timerWithTimeInterval:12.0 repeats:NO block:^(NSTimer *t) {
        typeof(self) s = weakSelf;
        if (!s) return;
        s.graceTimer = nil;
        LFMRFetch(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
            NSDictionary *d = (__bridge NSDictionary *)info;
            NSString *title = info ? d[(__bridge id)gMRTitle] : nil;
            if (!title.length) {
                s.currentTitle = nil;
                s.currentArtist = nil;
                s.lyricsTrackKey = nil;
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

/// NSTimer 的 selector 是「不能被异常打断」的地方：一旦有异常从这里冒出去，
/// 就是 App 级崩溃（SpringBoard 注销），而且重启后同一首歌会再走一遍 —— 无限循环。
/// 所以整段逻辑都套在 @try 里，异常只允许导致「这次不更新」。
- (void)timerTick {
    @try {
        [self timerTickInner];
    } @catch (NSException *e) {
        NSLog(@"[LyricFlowX] timerTick 异常（已拦下）: %@", e);
        @try { [self.overlay clear]; } @catch (__unused NSException *e2) {}
    }
}

- (void)timerTickInner {
    // 看门狗心跳：每 20 秒把「我还活着」写进标记文件。
    // 一旦运行中崩溃，标记的时间戳就停在崩溃前那一刻，下次启动据此判定是崩溃而非正常关机。
    LFWatchdogHeartbeat();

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

    // 切歌去抖：新标题稳定满 1.2 秒才真的切过去。
    // 抖动只持续一两帧，切歌是持续的 —— 这样酷狗那种时有时无的上报就不会触发重建。
    if (self.hasPendingTransition) {
        NSTimeInterval nowT = CACurrentMediaTime();
        if (nowT - self.pendingSince > 1.2) {
            [self commitPendingTransition];
        }
    }

    // 歌词没拿到就重试（3 秒最多一次）。
    // 注意这里不能只判断 hasLyrics：切歌后旧歌词还留在屏上（为了不闪），
    // 所以 hasLyrics 仍是 YES。必须比较「屏上这批歌词属于哪首歌」。
    BOOL lyricsMatchTrack = (self.lyricsTrackKey.length &&
                             [self.lyricsTrackKey isEqualToString:self.currentTrackKey]);
    if (!lyricsMatchTrack) {
        NSTimeInterval now1 = CACurrentMediaTime();
        if (now1 - self.lyricFetchedAt > 3.0) {
            [self fetchLyricsForCurrent];
        }
        // 新歌词 8 秒都拿不到 → 别一直挂着上一首的歌词，淡出。
        if (self.trackChangeAt > 0 && now1 - self.trackChangeAt > 8.0) {
            self.trackChangeAt = 0;
            self.lyricsTrackKey = nil;
            [self.overlay clear];
        }
    }

    // 只要这首歌还在放、歌词还在屏上，就持续把「罪证」刷新成现在。
    //
    // 旧版写的是「安稳活过 60 秒就撤掉标记」，这等于只认『一开始就崩』：
    // 播了两分钟才崩的那种，标记早就被删了，下次启动查不到，于是永远循环、
    // 永远隔离不掉——这就是你说的「还是无限注销」。
    // 现在改成：切到别的歌才撤标记。于是任何时刻崩，重启后都能准确算到这首歌头上。
    if (self.inflightKey.length) {
        NSTimeInterval tn = CACurrentMediaTime();
        if (tn - self.inflightTouchedAt > 10.0 && [self.overlay hasLyrics]) {
            self.inflightTouchedAt = tn;
            [self.inflightKey writeToFile:kLFInflight atomically:YES
                                 encoding:NSUTF8StringEncoding error:NULL];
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
        BOOL hasElapsed = [el isKindOfClass:[NSNumber class]];
        BOOL hasRate    = [rt isKindOfClass:[NSNumber class]];
        NSTimeInterval mrElapsed = hasElapsed ? el.doubleValue : 0;
        double mrRate = hasRate ? rt.doubleValue : 0;

        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) s = weakSelf;
            if (!s) return;

            // 「推进过的」才算真值；一模一样的就是缓存，绝不拿来校准。
            BOOL fresh = hasElapsed && [s mrElapsedIsFresh:mrElapsed];
            if (fresh) {
                s.lastMRElapsed = mrElapsed;
                s.hasLastMR = YES;
            }

            // 播放状态：只有播放器明确给出 rate 才改。
            // 字段缺失时保持原状态 —— 三方 App 在解锁 / 切后台后经常整段不上报 rate，
            // 旧代码把「缺字段」当成 0，于是判成暂停，时间轴就地冻结，
            // 回到锁屏后再从冻结处继续走，自然就落后了。
            if (hasRate) {
                BOOL nowPlaying = (mrRate > 0.01);
                if (nowPlaying != s.playing) {
                    // 暂停：钉在本地算出的此刻；恢复：有真值就用真值对齐，
                    // 没有就接着本地时间走 —— 任何情况下都不往回拉。
                    NSTimeInterval anchor = fresh ? mrElapsed : [s estimatedElapsed];
                    [s rebaseElapsed:anchor rate:(nowPlaying ? 1.0 : 0.0)];
                    [s.overlay setPlaying:s.playing];
                    [s.overlay updateAtTime:[s estimatedElapsed] + s.currentOffset];
                    return;
                }
            }

            if (fresh && s.playing && fabs(mrElapsed - [s estimatedElapsed]) > 0.8) {
                [s rebaseElapsed:mrElapsed rate:1.0];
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

    // 上次启动崩在某首歌上，这次已经把它隔离掉了 —— 明确告诉用户是哪一首，
    // 这样他知道「这首歌为什么没歌词」，也不用再猜。
    if (gLFLastPoisonKey.length) {
        NSString *key = gLFLastPoisonKey;
        gLFLastPoisonKey = nil;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            typeof(self) s2 = weakSelf;
            if (!s2) return;
            [s2.overlay showToast:[NSString stringWithFormat:@"上次崩溃的曲目已隔离：%@", key]];
        });
    }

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
        // 看门狗不再「撤防」：它靠心跳维持，运行中每 20 秒刷新一次时间戳。
        // 锁屏出现 ≠ 这一轮安全了 —— 真正把系统搞死的是之后渲染某首歌。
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

    // 崩溃现场（黑匣子）：只做两件极轻的事 —— 注册异常处理器、必要时清空旧日志。
    // 绝不在这里 dlopen / 读偏好 / 建 runloop，那些都会拖死 SpringBoard 启动。
    LFTrimTraceIfNeeded();
    NSSetUncaughtExceptionHandler(&LFUncaughtExceptionHandler);
    LFTrace("---- boot ----");

    %init(LFMain);
    // 之后靠 timerTick 里的 LFWatchdogHeartbeat 维持「我还活着」的时间戳。
}
