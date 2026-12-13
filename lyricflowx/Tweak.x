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
static CFStringRef gMRAlbum = NULL;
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
        gMRAlbum = CFSTR("kMRMediaRemoteNowPlayingInfoAlbum");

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
        if ((v = LFMRString("kMRMediaRemoteNowPlayingInfoAlbum", h))) gMRAlbum = v;

        CFStringRef *n = (CFStringRef *)dlsym(h, "kMRMediaRemoteNowPlayingInfoDidChangeNotification");
        gMRNotifInfoDidChange = n ? (__bridge NSString *)(*n) : nil;
        CFStringRef *n2 = (CFStringRef *)dlsym(h, "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification");
        gMRNotifIsPlayingDidChange = n2 ? (__bridge NSString *)(*n2) : nil;
    });
}

static void LFMRFetch(dispatch_queue_t q, void (^block)(CFDictionaryRef)) {
    if (gMRGetNowPlayingInfo) gMRGetNowPlayingInfo(q, block);
}

// ---------- 曲名归一化 ----------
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

/// 曲目键：歌手 + 曲名（都归一化过）。只用于每曲偏移的存取与日志，不参与任何崩溃判断。
/// 封面指纹：长度 + 前 512 字节的 FNV，够区分同一首歌 vs 换封面，成本可忽略。
static NSUInteger LFArtworkStamp(NSData *data) {
    if (![data isKindOfClass:[NSData class]] || data.length < 16) return 0;
    const uint8_t *p = (const uint8_t *)data.bytes;
    NSUInteger n = MIN((NSUInteger)data.length, (NSUInteger)512);
    uint64_t h = 1469598103934665603ULL;
    for (NSUInteger i = 0; i < n; i++) {
        h ^= p[i];
        h *= 1099511628211ULL;
    }
    return (NSUInteger)((h ^ (uint64_t)data.length) & 0xFFFFFFFFFFFFULL);
}

static NSString *LFTrackKey(NSString *title, NSString *artist) {
    NSString *t = LFNormalizeTrackName(title);
    if (!t.length) return @"";
    NSString *a = LFNormalizeTrackName(artist);
    return [NSString stringWithFormat:@"%@ - %@", a.length ? a : @"未知歌手", t];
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

// ---------- 「标题里轮流变歌词」的国产 App 适配 ----------
// 这类 App 把当前这一句写进 Now Playing 的 title，每换一句标题就变一次。
// 旧逻辑把「标题变了」当成「切歌了」：清空歌词 → 用歌词当歌名去搜 → 搜不到或搜错，
// 于是整首歌一直在闪、一直是别的歌的歌词。以下字段用来把「同一首歌里的标题变化」
// 和真正的切歌分开。
@property (nonatomic, copy) NSString *songID;        // 歌手|时长|封面指纹
@property (nonatomic, copy) NSString *songTitle;     // 这首歌真正的歌名（第一次上报的标题）
@property (nonatomic, copy) NSString *albumTitle;
@property (nonatomic) NSUInteger artworkStamp;
@property (nonatomic) NSInteger titleFlips;          // 同一身份下标题变了几次
@property (nonatomic) NSInteger unmatchedFlips;      // 连续几次标题没对上歌词
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *reportedLines;
@property (nonatomic) BOOL usingPlayerLines;         // 正在用「上报行」自建的时间轴
@property (nonatomic) BOOL lineSyncActive;           // 已用标题行对齐过进度
@property (nonatomic, strong) NSMutableArray<NSNumber *> *flipTimes;   // 最近标题变化的时刻

/// 锁屏本体是不是真的在屏上（默认 YES）。
/// 长按相机 / 解锁 / 全屏应用时置 NO，歌词层就不再每 0.5 秒把自己顶回可见 ——
/// 否则打开相机后歌词会浮在取景框上面。
@property (nonatomic) BOOL lockScreenPresented;

+ (instancetype)shared;
- (void)startIfNeeded;
- (void)attachOverlayIfNeeded;
- (void)fetchLyricsForCurrent;
- (void)timerTickInner;

/// 处理「同一首歌里标题变了」：先用它对行，对不上就攒着，够几行就自己搭一条时间轴。
- (void)handleReportedLine:(NSString *)text;
- (void)buildTrackFromReportedLines;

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

- (instancetype)init {
    if ((self = [super init])) {
        // 默认当锁屏是显示的：第一次进锁屏时还没收到任何回调，别一上来就把歌词藏了
        _lockScreenPresented = YES;
    }
    return self;
}

- (void)setLockScreenPresented:(BOOL)presented {
    if (_lockScreenPresented == presented) return;
    _lockScreenPresented = presented;
    self.overlay.lockScreenPresented = presented;
    if (presented) {
        // 回到锁屏（相机退出 / 解锁后又锁上）：补铺一次再让它自己显示
        [self attachOverlayIfNeeded];
        [self.overlay show];
    } else {
        [self.overlay hide];
    }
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

    // 旧版的崩溃保护 / 单曲隔离已经整体移除，它们留下的标记文件同样清掉。
    // 丢到后台队列做，绝不在锁屏出现这条路径上碰磁盘。
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        NSArray<NSString *> *stale = @[
            @"/var/mobile/Library/Preferences/.lfx_alive",
            @"/var/mobile/Library/Preferences/.lfx_disabled",
            @"/var/mobile/Library/Preferences/.lfx_booting",
            @"/var/mobile/Library/Preferences/.lfx_inflight",
            @"/var/mobile/Library/Preferences/.lfx_blacklist.plist",
        ];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *p in stale) {
            [fm removeItemAtPath:p error:NULL];
        }
    });

    // 设置里「清除歌词缓存」：磁盘那份由设置进程删，内存这份在 SpringBoard 里，
    // 不走通知的话会一直命中旧歌词，看起来像「清了没用」。
    static int clearToken = 0;
    notify_register_dispatch("com.danny.lyricflowx/clearCache", &clearToken,
                             dispatch_get_main_queue(), ^(int token) {
        [[LFLyricFetcher shared] clearMemoryCache];
    });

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
    // 无条件按它截断会让时间轴卡死在某个位置 —— 又一种「歌词不走了」。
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
    // 关掉「优先使用播放器上报的歌词行」：把自建时间轴撤掉，回到正常取词，
    // 否则它会一直用那份只有几行的临时歌词，看起来像「歌词变少了」。
    if (![LFPreferences shared].preferPlayerLyricLines && self.usingPlayerLines) {
        self.usingPlayerLines = NO;
        self.lineSyncActive = NO;
        self.unmatchedFlips = 0;
        self.reportedLines = [NSMutableArray array];
        [self.overlay clear];
        [self fetchLyricsForCurrent];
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
        NSString *album  = info ? d[(__bridge id)gMRAlbum]  : nil;
        // 归一化：去零宽字符/全角空格/换行，压掉多余空格。
        // 不这么做的话，标题里夹一个不可见字符就会让下面的 equal 判断反复失效，
        // 表现成「一直以为切歌了」→ 反复重建歌词层，是最容易把 SpringBoard 拖死的一条路径。
        title  = [title isKindOfClass:[NSString class]]  ? LFNormalizeTrackName(title)  : @"";
        artist = [artist isKindOfClass:[NSString class]] ? LFNormalizeTrackName(artist) : @"";
        album  = [album isKindOfClass:[NSString class]]  ? LFNormalizeTrackName(album)  : @"";

        if (!title.length) {
            [s scheduleGracefulClear];
            return;
        }
        [s cancelPendingClear];

        NSNumber *durNum = info ? d[(__bridge id)gMRDuration] : nil;
        NSNumber *elNum  = info ? d[(__bridge id)gMRElapsed]  : nil;
        NSNumber *rtNum  = info ? d[(__bridge id)gMRPlaybackRate] : nil;
        NSTimeInterval duration = [durNum isKindOfClass:[NSNumber class]] ? durNum.doubleValue : 0;

        NSData *art = info ? d[(__bridge id)gMRArtwork] : nil;
        NSUInteger stamp = LFArtworkStamp(art);

        // 身份 = 歌手 + 时长 + 封面指纹。歌词标题一句一换，但这三样通常不变。
        // 用它来判断「还是不是同一首歌」，才不会把换行当成换歌。
        // 有些 App 上报时会漏字段（artist 空一拍、duration 0 一拍）：
        // 只要封面还是同一张，就沿用上一次的值，免得身份抖一下就被当成切歌。
        BOOL sameArtwork = (stamp != 0 && stamp == s.artworkStamp);
        if (sameArtwork && !artist.length && s.currentArtist.length) artist = s.currentArtist;
        // duration 报 0 只代表「这次没报」，不是真的 0 秒：沿用上一次，别让身份抖一下
        if (duration <= 0.5 && s.currentDuration > 0.5) duration = s.currentDuration;
        NSString *ident = [NSString stringWithFormat:@"%@|%.0f|%lu",
                           artist, MAX(0.0, duration), (unsigned long)stamp];
        BOOL weakIdentity = (artist.length == 0 && duration <= 0.5 && stamp == 0);
        NSTimeInterval est = [s estimatedElapsed];
        BOOL elapsedBack = ([elNum isKindOfClass:[NSNumber class]] && s.hasBase &&
                            elNum.doubleValue + 2.0 < est);
        BOOL sameSong = (s.songID.length && [ident isEqualToString:s.songID] &&
                         !weakIdentity && !elapsedBack);
        // 更硬的一条：同一张封面 + 时长几乎一致，就算 App 连歌手字段也一起改（少数播放器
        // 会把「歌词 - 歌手」整串塞进 now playing），也仍判定为同一首。
        // 否则每换一句都会清屏重取，表现就是「一直在闪、一直不是这首歌」。
        if (!sameSong && !elapsedBack && stamp != 0 && stamp == s.artworkStamp &&
            s.currentDuration > 5.0 && fabs(duration - s.currentDuration) <= 1.5) {
            sameSong = YES;
            s.songID = ident;
        }
        if (!sameSong && !elapsedBack && rapidRotation &&
            s.currentDuration > 5.0 && fabs(duration - s.currentDuration) <= 1.5) {
            sameSong = YES;
            s.songID = ident;
        }
        // 时长经常是第二拍才上报：artist/封面都没变、只是时长从 0 变成真值，
        // 这不算换歌，补上时长继续走，免得白白清一次屏。
        BOOL durationLearned = (s.songID.length && !sameSong && !elapsedBack &&
                                stamp == s.artworkStamp &&
                                artist.length && [artist isEqualToString:(s.currentArtist ?: @"")] &&
                                s.currentDuration <= 0.5 && duration > 0.5);
        if (durationLearned) {
            s.songID = ident;
            s.currentDuration = duration;
            sameSong = YES;
        }
        BOOL titleChanged = ![title isEqualToString:(s.currentTitle ?: @"")] ||
                            ![artist isEqualToString:(s.currentArtist ?: @"")];

        // 记录最近的标题变化时刻。一首歌里几秒换一次标题，只可能是「把歌词写进标题」，
        // 不可能是真的切歌 —— 这条兜底在 App 连歌手/时长一起改、身份对不上时也能救回来。
        NSTimeInterval nowC = CACurrentMediaTime();
        if (!s.flipTimes) s.flipTimes = [NSMutableArray array];
        while (s.flipTimes.count && nowC - s.flipTimes.firstObject.doubleValue > 45.0) {
            [s.flipTimes removeObjectAtIndex:0];
        }
        if (titleChanged) [s.flipTimes addObject:@(nowC)];
        BOOL rapidRotation = (s.flipTimes.count >= 5);

        if (!sameSong) {
            // ---------- 真·切歌 ----------
            s.songID = ident;
            s.songTitle = title;
            s.albumTitle = album;
            s.artworkStamp = stamp;
            s.titleFlips = 0;
            s.unmatchedFlips = 0;
            s.reportedLines = [NSMutableArray array];
            s.flipTimes = [NSMutableArray array];
            s.usingPlayerLines = NO;
            s.lineSyncActive = NO;

            s.currentTitle    = title;
            s.currentArtist   = artist;
            s.currentDuration = duration;
            s.currentTrackKey = LFTrackKey(title, artist);

            LFTrace("track: %s | %s (dur %.0f)", title.UTF8String, artist.UTF8String, duration);
            s.currentOffset = [[LFPreferences shared] offsetForTrackKey:s.currentTrackKey];
            s.overlay.currentOffset = s.currentOffset;

            s.lastMRElapsed = 0;
            s.hasLastMR = NO;
            [s rebaseElapsed:([elNum isKindOfClass:[NSNumber class]] ? elNum.doubleValue : 0)
                        rate:([rtNum isKindOfClass:[NSNumber class]] ? rtNum.doubleValue : 1.0)];
            if ([elNum isKindOfClass:[NSNumber class]]) {
                s.lastMRElapsed = elNum.doubleValue;
                s.hasLastMR = YES;
            }

            [s.overlay clear];          // 换歌：先把上一首撤掉
            [s fetchLyricsForCurrent];
        } else if (titleChanged) {
            // ---------- 同一首歌，标题变了 ----------
            // 网易云 / QQ 音乐这类 App 把「当前这一句」写进标题，每两秒换一次。
            // 以前这里被当成切歌：清空 → 拿歌词去搜歌名 → 永远搜错，
            // 这就是「歌词一直闪、一直是别的歌」的根源。现在只把它当成「行位置上报」。
            s.currentTitle = title;
            s.currentDuration = duration;

            BOOL backToSongName = (s.songTitle.length &&
                                   [title caseInsensitiveCompare:s.songTitle] == NSOrderedSame);
            if (!backToSongName) {
                s.titleFlips++;
                [s handleReportedLine:title];
            }
        } else {
            // ---------- 同一句标题：只做「明显拖动」的校准 ----------
            s.currentDuration = duration;
            if ([elNum isKindOfClass:[NSNumber class]] && s.hasBase) {
                NSTimeInterval e = elNum.doubleValue;
                if ([s mrElapsedIsFresh:e]) {
                    s.lastMRElapsed = e;
                    s.hasLastMR = YES;
                    // 已经在按「上报的歌词行」对齐：它那个 elapsed 经常是旧的，
                    // 再拿它纠偏就会把行位置拽回去，所以这条路径主动让位。
                    BOOL trust = !(s.lineSyncActive && s.titleFlips >= 2);
                    if (trust && fabs(e - est) > 1.5) {
                        double r = [rtNum isKindOfClass:[NSNumber class]] ? rtNum.doubleValue : 1.0;
                        [s rebaseElapsed:e rate:r];
                    }
                }
            }
            if (s.lockScreenPresented) [s.overlay show];
        }

        // 封面配色（只有用户主动开了「跟随封面取色」才做，默认白字，不白白烧 CPU）。
        // key 用封面指纹，不再拼标题 —— 否则标题每换一句就重新取一次色。
        if ([LFPreferences shared].followArtworkColor &&
            [art isKindOfClass:[NSData class]] && art.length && stamp) {
            NSString *artKey = [NSString stringWithFormat:@"%lu", (unsigned long)stamp];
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

#pragma mark - 播放器上报的歌词行（国产 App 适配）

/// 同一首歌里标题换了一句：先拿它去对现成歌词的某一行。
/// 对上了就是一次「精确到行」的进度上报（比 elapsed 可信），直接把时间轴钉到那一行；
/// 对不上就攒起来，攒够几行用它们自己搭一条时间轴（完全不依赖网络）。
- (void)handleReportedLine:(NSString *)text {
    if (!text.length) return;
    if (![LFPreferences shared].preferPlayerLyricLines) return;

    NSTimeInterval now = [self estimatedElapsed];
    BOOL found = NO;
    NSTimeInterval t = [self.overlay timeForLineMatchingText:text nearTime:now found:&found];
    if (found) {
        self.unmatchedFlips = 0;
        self.lineSyncActive = YES;
        if (fabs(t - now) > 0.9) {
            [self rebaseElapsed:t rate:(self.playing ? 1.0 : 0.0)];
            [self.overlay updateAtTime:t + self.currentOffset];
        }
        return;
    }

    self.unmatchedFlips++;
    if (!self.reportedLines) self.reportedLines = [NSMutableArray array];
    [self.reportedLines addObject:@{@"t": @(now), @"s": text}];
    while (self.reportedLines.count > 400) [self.reportedLines removeObjectAtIndex:0];

    // 从头到尾一次都没对上（歌词库匹配成了别的歌，或者根本没取到词）：
    // 用 App 自己报上来的行搭时间轴。要求连续 3 行都没对上，避开「刚好在间奏」。
    if (!self.lineSyncActive && self.unmatchedFlips >= 3 && self.reportedLines.count >= 3) {
        [self buildTrackFromReportedLines];
    }
}

- (void)buildTrackFromReportedLines {
    if (self.reportedLines.count < 2) return;
    NSMutableArray<LFLyricLine *> *lines = [NSMutableArray array];
    for (NSDictionary *o in self.reportedLines) {
        NSString *t = o[@"s"];
        if (![t isKindOfClass:[NSString class]] || !t.length) continue;
        LFLyricLine *l = [[LFLyricLine alloc] init];
        l.time = MAX(0.0, [o[@"t"] doubleValue]);
        l.text = t;
        l.words = @[];
        [lines addObject:l];
    }
    if (lines.count < 2) return;

    [lines sortUsingComparator:^NSComparisonResult(LFLyricLine *a, LFLyricLine *b) {
        if (a.time < b.time) return NSOrderedAscending;
        if (a.time > b.time) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    // 同一句被重复上报（App 刷新标题）时只留第一次
    NSMutableArray<LFLyricLine *> *dedup = [NSMutableArray array];
    NSString *last = nil;
    for (LFLyricLine *l in lines) {
        if (last && [l.text isEqualToString:last]) continue;
        [dedup addObject:l];
        last = l.text;
    }
    if (dedup.count < 2) return;

    @try {
        LFLyricTrack *tr = [[LFLyricTrack alloc] init];
        tr.lines = dedup;
        self.usingPlayerLines = YES;
        self.lineSyncActive = YES;
        [self.overlay setLyricTrack:tr];
        [self.overlay updateAtTime:[self estimatedElapsed] + self.currentOffset];
        LFTrace("player-line track: %lu lines", (unsigned long)dedup.count);
    } @catch (NSException *e) {
        NSLog(@"[LyricFlowX] 用上报行搭时间轴失败: %@", e);
    }
}

/// 取当前这首歌的歌词。拿不到就保持现状（绝不清空），由 timerTick 每 3 秒重试一次。
- (void)fetchLyricsForCurrent {
    @try {
        // 用「这首歌真正的歌名」去搜。currentTitle 在有歌词标题的 App 上
        // 每两秒就变成一句歌词，拿它搜等于每句都搜错。
        NSString *title = self.songTitle.length ? self.songTitle : self.currentTitle;
        NSString *artist = self.currentArtist;
        if (!title.length) return;
        // 已经在用播放器上报的歌词行自建时间轴，就不必再去网上找（也找不到对的时候）
        if (self.usingPlayerLines) return;

        NSString *key = LFTrackKey(title, artist);
        self.lyricFetchedAt = CACurrentMediaTime();
        NSTimeInterval duration = self.currentDuration;
        LFTrace("fetch start: %s (dur %.0f)", key.UTF8String, duration);

        __weak typeof(self) weakSelf = self;
        [[LFLyricFetcher shared] fetchLyricsForTitle:title artist:artist duration:duration
                                           completion:^(LFLyricTrack *t, NSError *e) {
            @try {
                typeof(self) s = weakSelf;
                if (!s) return;
                // 已经切歌 / 已经不是同一首（标题会变，所以比的是歌名，不是 currentTitle）
                NSString *nowSong = s.songTitle.length ? s.songTitle : s.currentTitle;
                if (![title isEqualToString:(nowSong ?: @"")]) return;
                // 已经用播放器上报的行搭好时间轴了：别让晚到的网络歌词把它顶掉
                if (s.usingPlayerLines) return;
                if (t.lines.count) {
                    LFTrace("fetch ok: %lu lines", (unsigned long)t.lines.count);
                    LFTrace("render begin");
                    [s.overlay setLyricTrack:t];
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

            // 按「上报的歌词行」对齐时，行位置比它的 elapsed 可信（很多国产 App
            // 只在开播时报一次，之后一直缓存），别把它拽回去。
            BOOL trustMR = !(s.lineSyncActive && s.titleFlips >= 2);
            if (fresh && s.playing && trustMR &&
                fabs(mrElapsed - [s estimatedElapsed]) > 0.8) {
                [s rebaseElapsed:mrElapsed rate:1.0];
                [s.overlay updateAtTime:[s estimatedElapsed] + s.currentOffset];
            }
        });
    });
}

#pragma mark - Overlay 附着

- (void)attachOverlayIfNeeded {
    if (!self.hostView) return;
    // 锁屏不在屏上（长按相机 / 解锁 / 全屏应用）时别铺、更别往最上层抬 ——
    // 一抬就会压在相机取景框上面
    if (!self.lockScreenPresented) return;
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

    // 歌词区：默认屏幕 13% ~ 67%，下面留给 iOS 原生播放器。
    // 上下位置可以在设置里用滑块微调（负=上移），改完立刻生效 ——
    // 偏好变化的回调会再走一遍 attachOverlayIfNeeded，这里就是唯一的重排入口。
    // 夹在 -2%~36% 之间：再往上会顶到时钟，再往下会压到播放器。
    CGFloat W = self.hostView.bounds.size.width;
    CGFloat H = self.hostView.bounds.size.height;
    CGFloat y = H * 0.13 + [LFPreferences shared].lyricVerticalOffset;
    if (!isfinite(y)) y = H * 0.13;
    CGFloat minY = -H * 0.02;
    CGFloat maxY = H * 0.36;
    if (y < minY) y = minY;
    if (y > maxY) y = maxY;
    self.overlay.frame = CGRectMake(0, y, W, H * 0.54);
    // 这里故意不再 bringSubviewToFront：锁屏相机是后插进 cover sheet 的子视图，
    // 一抬就把歌词抬到取景框上面（1.4.1 全程没调用过这个 selector）。
    // 加进来时 addSubview 本来就在最上层；之后层级交给 overlay 自己的心跳去判断。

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
    // 点行跳转：先本地对齐（一定生效），再尝试让播放器真的 seek。
    //
    // 这里必须把「每曲偏移」抵掉。显示用的时间是 estimatedElapsed + currentOffset，
    // 如果直接 seek 到 time，加回偏移就变成 time + currentOffset ——
    // 设了 -1.5s 的歌，点哪一行都会落到它前面 1.5 秒那一句上，
    // 表现就是「点的地方和高亮那一行对不上」，而且越往后越明显。
    // 播放器真正该去的位置是 time - currentOffset。
    NSTimeInterval target = time - self.currentOffset;
    if (!isfinite(target) || target < 0) target = 0;
    [self rebaseElapsed:target rate:(self.playing ? 1.0 : 0.0)];
    if (gMRSetElapsedTime) gMRSetElapsedTime(target);
    [self.overlay updateAtTime:time];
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

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    // 锁屏要出现了：允许歌词层重新显示（相机退出、解锁后再锁屏都会走到这里）
    @try { [LFManager shared].lockScreenPresented = YES; } @catch (__unused NSException *e) {}
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    @try {
        // 看门狗不再「撤防」：它靠心跳维持，运行中每 20 秒刷新一次时间戳。
        // 锁屏出现 ≠ 这一轮安全了 —— 真正把系统搞死的是之后渲染某首歌。
        [LFManager shared].hostView = self.view;
        [LFManager shared].lockScreenPresented = YES;
        [[LFManager shared] startIfNeeded];
        [[LFManager shared] attachOverlayIfNeeded];
    } @catch (__unused NSException *e) {
        NSLog(@"[LyricFlowX] viewDidAppear 出错: %@", e);
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    @try {
        // 锁屏被推开（解锁 / 长按相机进相机 / 全屏应用）：
        // 标记成「不在屏上」，挡住 0.5 秒一次的 reassert 把歌词又救回来。
        // 之前只 hide 一次，0.5 秒后就被 reassert 顶回 alpha 1 —— 于是歌词浮在相机上面。
        [LFManager shared].lockScreenPresented = NO;
    } @catch (__unused NSException *e) {}
}

%end

%end

%ctor {
    // 崩溃现场（黑匣子）：只做两件极轻的事 —— 注册异常处理器、必要时清空旧日志。
    // 绝不在这里 dlopen / 读偏好 / 建 runloop，那些都会拖死 SpringBoard 启动。
    LFTrimTraceIfNeeded();
    NSSetUncaughtExceptionHandler(&LFUncaughtExceptionHandler);
    LFTrace("---- boot ----");

    %init(LFMain);
}
