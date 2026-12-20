// LyricFlowCapture —— 注入网易云音乐 / 酷狗音乐进程，抓它们自己请求到的那份歌词
// （网易云有 YRC 逐字 + 翻译，酷狗是 LRC），写到共享位置，锁屏插件优先用这份。
//
// 只 hook 公开的 Foundation / MediaPlayer 方法，不碰任何私有类名，App 升级也不容易失效：
//   1. NSJSONSerialization +JSONObjectWithData:options:error:
//        网易云歌词接口：{"yrc":{"lyric":"..."},"lrc":{...},"ytlrc":{...},"tlyric":{...}}
//        酷狗歌词接口：{"content":"base64(lrc)"} 或 {"lyric":"..."}
//   2. MPNowPlayingInfoCenter -setNowPlayingInfo:
//        当前曲目（歌名/歌手/时长），以及部分 App 会塞进 Now Playing 的内嵌歌词
//
// 写两份：
//   /var/mobile/Library/Caches/LyricFlowLite/capture_<bundle>.json   公共目录（越狱放行时可写）
//   <App 沙盒>/Library/Caches/lfx_capture.json                      沙盒里那份一定写得上
// 锁屏插件（SpringBoard）两处都读，文件里带自己的 bundle，按歌词归属匹配。

#import <Foundation/Foundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <notify.h>
#import <string.h>
#import <math.h>
#import <stdint.h>

static const char *const kLFCaptureUpdatedNotify = "com.danny.lyricflowx/playerLyricsUpdated";
static const NSUInteger kLFCaptureMaxEntries = 6;
static __thread BOOL gLFInCapture = NO;

#pragma mark - 小工具

static NSString *LFStr(id v) {
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

static NSString *LFHash16(NSString *s) {
    const char *bytes = s.UTF8String ?: "";
    uint64_t h = 1469598103934665603ULL;
    for (const unsigned char *p = (const unsigned char *)bytes; *p; p++) {
        h ^= (uint64_t)(*p);
        h *= 1099511628211ULL;
    }
    return [NSString stringWithFormat:@"%016llx", (unsigned long long)h];
}

static BOOL LFLooksLikeLRC(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length < 16 || s.length > 900000) return NO;
    static NSRegularExpression *re = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"\\[\\d{1,3}:\\d{1,2}(?:[.:]\\d{1,3})?\\]"
                                                       options:0 error:nil];
    });
    NSUInteger len = MIN(s.length, (NSUInteger)8192);
    return [re firstMatchInString:s options:0 range:NSMakeRange(0, len)] != nil;
}

static BOOL LFLooksLikeYRC(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length < 16 || s.length > 900000) return NO;
    static NSRegularExpression *re = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"(?m)^[ \\t]*\\[\\d{1,8},\\d{1,8}\\]"
                                                       options:0 error:nil];
    });
    NSUInteger len = MIN(s.length, (NSUInteger)8192);
    return [re firstMatchInString:s options:0 range:NSMakeRange(0, len)] != nil;
}

/// 酷狗的歌词正文是 base64 过的；网易云/QQ 有时是明文有时也是 base64。
/// 只认「解出来是像样的 LRC/YRC 文本」的，KRC 那种加密二进制（解出来不是 UTF-8）直接判否。
static NSString *LFDecodeBase64Lyric(NSString *raw, BOOL *wasBase64) {
    if (wasBase64) *wasBase64 = NO;
    if (![raw isKindOfClass:[NSString class]] || raw.length < 20 || raw.length > 900000) return nil;
    if (LFLooksLikeLRC(raw) || LFLooksLikeYRC(raw)) return raw;
    if ([raw rangeOfString:@"\n"].location != NSNotFound) return nil;
    NSData *d = [[NSData alloc] initWithBase64EncodedString:raw options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (d.length < 20) return nil;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s.length) return nil;
    if (LFLooksLikeLRC(s) || LFLooksLikeYRC(s)) {
        if (wasBase64) *wasBase64 = YES;
        return s;
    }
    return nil;
}

/// 把一行带时间/逐字标签的歌词还原成纯文字（只为识别「歌名被写成了歌词」的情况）
static NSString *LFPlainFromTimedLine(NSString *raw) {
    if (!raw.length) return @"";
    NSString *s = raw;
    while (s.length && [s hasPrefix:@"["]) {
        NSRange r = [s rangeOfString:@"]"];
        if (r.location == NSNotFound) break;
        s = [s substringFromIndex:(r.location + 1)];
    }
    static NSRegularExpression *wre = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        wre = [NSRegularExpression regularExpressionWithPattern:@"\\(\\d+,\\d+,\\d+\\)" options:0 error:nil];
    });
    @try {
        s = [wre stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    } @catch (__unused NSException *e) {}
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - JSON 歌词扫描

typedef void (^LFJSONFieldsHandler)(NSDictionary *fields);

static void LFScanJSONObject(id obj, NSInteger depth, NSInteger *outCount, LFJSONFieldsHandler handler) {
    if (!obj || depth > 4 || !handler || *outCount >= 3) return;

    if ([obj isKindOfClass:[NSArray class]]) {
        NSArray *arr = (NSArray *)obj;
        NSUInteger n = MIN(arr.count, (NSUInteger)10);
        for (NSUInteger i = 0; i < n; i++) {
            LFScanJSONObject(arr[i], depth + 1, outCount, handler);
            if (*outCount >= 3) return;
        }
        return;
    }
    if (![obj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = (NSDictionary *)obj;

    // 1) 网易云音乐标准歌词响应
    id yrcObj = d[@"yrc"], lrcObj = d[@"lrc"], ytlrcObj = d[@"ytlrc"], tlyricObj = d[@"tlyric"];
    NSString *yrc = [yrcObj isKindOfClass:[NSDictionary class]] ? LFStr(((NSDictionary *)yrcObj)[@"lyric"]) : LFStr(yrcObj);
    NSString *lrc = [lrcObj isKindOfClass:[NSDictionary class]] ? LFStr(((NSDictionary *)lrcObj)[@"lyric"]) : LFStr(lrcObj);
    NSString *ytlrc = [ytlrcObj isKindOfClass:[NSDictionary class]] ? LFStr(((NSDictionary *)ytlrcObj)[@"lyric"]) : LFStr(ytlrcObj);
    NSString *tlyric = [tlyricObj isKindOfClass:[NSDictionary class]] ? LFStr(((NSDictionary *)tlyricObj)[@"lyric"]) : LFStr(tlyricObj);

    BOOL hasY = yrc.length > 16 && (LFLooksLikeYRC(yrc) || LFLooksLikeLRC(yrc));
    BOOL hasL = lrc.length > 16 && (LFLooksLikeLRC(lrc) || LFLooksLikeYRC(lrc));
    if (hasY || hasL) {
        NSMutableDictionary *f = [NSMutableDictionary dictionary];
        f[@"format"] = @"netease";
        if (hasY) f[@"yrc"] = yrc;
        if (hasL) f[@"lrc"] = lrc;
        if (ytlrc.length > 8 && (LFLooksLikeYRC(ytlrc) || LFLooksLikeLRC(ytlrc))) f[@"ytlrc"] = ytlrc;
        if (tlyric.length > 8 && (LFLooksLikeYRC(tlyric) || LFLooksLikeLRC(tlyric))) f[@"tlyric"] = tlyric;
        (*outCount)++;
        handler(f);
        return;
    }

    // 2) 通用关键字：lyric / lrc / yrc / krc / content / klyric
    //    酷狗：{"content":"base64(lrc)"}；其它 App 直出 lyric 文本
    NSArray *keys = d.allKeys;
    if (keys.count <= 64) {
        for (NSString *k in keys) {
            if (![k isKindOfClass:[NSString class]]) continue;
            NSString *lk = k.lowercaseString;
            BOOL keyish = ([lk containsString:@"lyric"] || [lk isEqualToString:@"lrc"] ||
                           [lk isEqualToString:@"yrc"] || [lk isEqualToString:@"krc"] ||
                           [lk isEqualToString:@"content"] || [lk isEqualToString:@"klyric"]);
            if (!keyish) continue;
            NSString *raw = LFStr(d[k]);
            if (!raw.length) continue;
            BOOL isB64 = NO;
            NSString *s = LFDecodeBase64Lyric(raw, &isB64);
            if (!s.length) continue;
            BOOL isY = LFLooksLikeYRC(s);
            NSMutableDictionary *f = [NSMutableDictionary dictionary];
            f[@"format"] = isY ? @"yrc" : @"lrc";
            f[isY ? @"yrc" : @"lrc"] = s;
            (*outCount)++;
            handler(f);
            return;
        }
    }

    // 3) 往子对象里找（限制数组/键数量，防大响应遍历）
    if (keys.count > 24) return;
    for (id v in d.allValues) {
        if ([v isKindOfClass:[NSDictionary class]] || [v isKindOfClass:[NSArray class]]) {
            LFScanJSONObject(v, depth + 1, outCount, handler);
            if (*outCount >= 3) return;
        }
    }
}

#pragma mark - 采集与落盘

@interface LFCaptureStore : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *sandboxFile;
@property (nonatomic, copy) NSString *sharedFile;
@property (nonatomic, strong) dispatch_queue_t ioQueue;
@property (nonatomic, copy) NSString *currentTitle;
@property (nonatomic, copy) NSString *currentArtist;
@property (nonatomic, copy) NSString *currentAlbum;
@property (nonatomic, assign) double currentDuration;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *entries;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *artistByTitle;
@property (nonatomic, strong) NSMutableArray<NSString *> *lyricSamples;
@property (nonatomic, copy) NSString *lastInlineLyrics;

+ (instancetype)shared;
- (void)start;
- (void)noteNowPlaying:(NSDictionary *)info;
- (void)captureFields:(NSDictionary *)fields;
@end

@implementation LFCaptureStore

+ (instancetype)shared {
    static LFCaptureStore *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[LFCaptureStore alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _ioQueue = dispatch_queue_create("com.danny.lyricflowx.capture", DISPATCH_QUEUE_SERIAL);
        _entries = [NSMutableArray array];
        _artistByTitle = [NSMutableDictionary dictionary];
        _lyricSamples = [NSMutableArray array];
        _bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"unknown";
        NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *cacheDir = caches.firstObject ?: NSTemporaryDirectory();
        _sandboxFile = [cacheDir stringByAppendingPathComponent:@"lfx_capture.json"];
        _sharedFile = [NSString stringWithFormat:@"/var/mobile/Library/Caches/LyricFlowLite/capture_%@.json", _bundleID];
    }
    return self;
}

- (void)start {
    // 初始化都在 init 里做完了。这里只是留一个明确的入口，方便 %ctor 里调用。
}

/// 国产播放器老毛病：把当前歌词写进 Now Playing 的 title，隔几秒换一句。
/// 这种 title 不能拿来认歌，否则歌词和歌名永远对不上。
- (BOOL)titleLooksLikeLyric:(NSString *)t {
    if (!t.length) return NO;
    if (t.length > 42) return YES;
    if ([t rangeOfString:@"\n"].location != NSNotFound) return YES;
    if ([t containsString:@"♪"] || [t containsString:@"♫"]) return YES;
    if ([t hasPrefix:@"("] || [t hasPrefix:@"（"]) return YES;
    if ([t rangeOfString:@"："].location != NSNotFound) return YES;
    for (NSString *line in self.lyricSamples) {
        if (line.length >= 4 && ([t containsString:line] || [line containsString:t])) return YES;
    }
    return NO;
}

- (BOOL)artistLooksLikeLyric:(NSString *)c {
    NSString *s = [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!s.length) return YES;
    if ([s containsString:@"："] || [s containsString:@":"] || [s containsString:@"\n"] ||
        [s containsString:@"♪"] || [s containsString:@"♫"] || [s hasPrefix:@"("]) {
        return YES;
    }
    return NO;
}

- (void)noteNowPlaying:(NSDictionary *)info {
    if (![info isKindOfClass:[NSDictionary class]] || info.count == 0) return;
    NSString *title = LFStr(info[MPMediaItemPropertyTitle]) ?: @"";
    NSString *artist = LFStr(info[MPMediaItemPropertyArtist]) ?: @"";
    NSString *album = LFStr(info[MPMediaItemPropertyAlbumTitle]) ?: @"";
    id durObj = info[MPMediaItemPropertyPlaybackDuration];
    double dur = [durObj respondsToSelector:@selector(doubleValue)] ? [durObj doubleValue] : 0.0;
    if (!isfinite(dur) || dur < 0.0) dur = 0.0;
    NSString *lyrics = LFStr(info[MPMediaItemPropertyLyrics]) ?: @"";
    NSDictionary *snap = @{@"title": title, @"artist": artist, @"album": album,
                           @"duration": @(dur), @"lyrics": lyrics};
    dispatch_async(self.ioQueue, ^{
        gLFInCapture = YES;
        @try { [self handleNowPlayingLocked:snap]; } @catch (__unused NSException *e) {}
        gLFInCapture = NO;
    });
}

- (void)handleNowPlayingLocked:(NSDictionary *)snap {
    NSString *title = [(NSString *)snap[@"title"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *artist = [(NSString *)snap[@"artist"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *album = (NSString *)snap[@"album"] ?: @"";
    double dur = [snap[@"duration"] doubleValue];
    NSString *inlineLyrics = (NSString *)snap[@"lyrics"];

    if (inlineLyrics.length > 20 && (LFLooksLikeLRC(inlineLyrics) || LFLooksLikeYRC(inlineLyrics)) &&
        ![inlineLyrics isEqualToString:(self.lastInlineLyrics ?: @"")]) {
        self.lastInlineLyrics = [inlineLyrics copy];
        BOOL isY = LFLooksLikeYRC(inlineLyrics);
        NSDictionary *f = @{@"format": isY ? @"yrc" : @"lrc",
                            (isY ? @"yrc" : @"lrc"): inlineLyrics};
        [self recordFieldsLocked:f];
    }

    BOOL changed = NO;
    BOOL titleChanged = NO;
    if (title.length && ![title isEqualToString:(self.currentTitle ?: @"")]) {
        if (!self.currentTitle.length || ![self titleLooksLikeLyric:title]) {
            titleChanged = YES;
            self.currentTitle = title;
            NSString *saved = self.artistByTitle[title];
            if (saved.length) {
                self.currentArtist = saved;
            } else if (artist.length && ![self artistLooksLikeLyric:artist]) {
                self.artistByTitle[title] = artist;
                self.currentArtist = artist;
            } else {
                self.currentArtist = @"";
            }
            changed = YES;
        }
    }
    if (!self.currentArtist.length && artist.length && ![self artistLooksLikeLyric:artist]) {
        self.currentArtist = artist;
        if (self.currentTitle.length) self.artistByTitle[self.currentTitle] = artist;
        changed = YES;
    }
    if (album.length && titleChanged) self.currentAlbum = album;
    if (dur > 1.0 && fabs(dur - self.currentDuration) > 0.5) {
        self.currentDuration = dur;
        changed = YES;
    }

    // 歌词比 Now Playing 先到（App 启动、预加载）：把最近 5 秒内没绑上歌名的条目补绑到当前这首歌
    if (titleChanged && self.currentTitle.length) {
        double now = CFAbsoluteTimeGetCurrent();
        for (NSMutableDictionary *e in self.entries) {
            NSString *et = LFStr(e[@"title"]);
            if (et.length) continue;
            double ts = [e[@"ts"] isKindOfClass:[NSNumber class]] ? [e[@"ts"] doubleValue] : 0;
            if (now - ts > 5.0) continue;
            e[@"title"] = self.currentTitle;
            e[@"artist"] = self.currentArtist ?: @"";
            e[@"duration"] = @(self.currentDuration);
            changed = YES;
        }
    }

    if (changed) [self flushLocked:YES];
}

- (void)noteSamplesLocked:(NSString *)src {
    if (!src.length) return;
    NSUInteger n = 0;
    for (NSString *raw in [src componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *p = LFPlainFromTimedLine(raw);
        if (p.length >= 2 && p.length <= 30) {
            [self.lyricSamples addObject:p];
            if (++n >= 40) break;
        }
    }
    while (self.lyricSamples.count > 120) [self.lyricSamples removeObjectAtIndex:0];
}

- (void)recordFieldsLocked:(NSDictionary *)fields {
    if (![fields isKindOfClass:[NSDictionary class]] || fields.count == 0) return;
    NSString *yrc = LFStr(fields[@"yrc"]) ?: @"";
    NSString *lrc = LFStr(fields[@"lrc"]) ?: @"";
    NSString *ytlrc = LFStr(fields[@"ytlrc"]) ?: @"";
    NSString *tlyric = LFStr(fields[@"tlyric"]) ?: @"";
    if (!yrc.length && !lrc.length) return;

    NSString *sig = LFHash16([NSString stringWithFormat:@"%@|%@|%@|%@", yrc, lrc, ytlrc, tlyric]);
    double now = CFAbsoluteTimeGetCurrent();

    if (self.entries.count) {
        NSMutableDictionary *top = self.entries.firstObject;
        if ([LFStr(top[@"sig"]) isEqualToString:sig]) {
            // 内容没变：只刷新时间和当前曲目绑定，不重复写盘
            top[@"ts"] = @(now);
            top[@"title"] = self.currentTitle ?: @"";
            top[@"artist"] = self.currentArtist ?: @"";
            top[@"duration"] = @(self.currentDuration);
            return;
        }
    }

    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    NSString *fmt = LFStr(fields[@"format"]);
    if (fmt.length) e[@"format"] = fmt;
    if (yrc.length) e[@"yrc"] = yrc;
    if (lrc.length) e[@"lrc"] = lrc;
    if (ytlrc.length) e[@"ytlrc"] = ytlrc;
    if (tlyric.length) e[@"tlyric"] = tlyric;
    e[@"sig"] = sig;
    e[@"bundle"] = self.bundleID;
    e[@"ts"] = @(now);
    e[@"title"] = self.currentTitle ?: @"";
    e[@"artist"] = self.currentArtist ?: @"";
    e[@"duration"] = @(self.currentDuration);

    [self.entries insertObject:e atIndex:0];
    while (self.entries.count > kLFCaptureMaxEntries) [self.entries removeLastObject];
    [self noteSamplesLocked:(yrc.length ? yrc : lrc)];

    [self flushLocked:YES];
}

- (void)flushLocked:(BOOL)notify {
    NSDictionary *root = @{
        @"v": @1,
        @"bundle": self.bundleID ?: @"",
        @"ts": @(CFAbsoluteTimeGetCurrent()),
        @"nowPlaying": @{
            @"title": self.currentTitle ?: @"",
            @"artist": self.currentArtist ?: @"",
            @"album": self.currentAlbum ?: @"",
            @"duration": @(self.currentDuration),
        },
        @"entries": [self.entries copy] ?: @[],
    };
    NSData *json = nil;
    @try {
        json = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    } @catch (__unused NSException *e) {}
    if (json.length == 0) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    // ① 自己的沙盒缓存（SpringBoard 在越狱环境可以按容器路径读到）
    NSString *sandboxDir = [self.sandboxFile stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:sandboxDir withIntermediateDirectories:YES attributes:nil error:nil];
    [json writeToFile:self.sandboxFile atomically:YES];

    // ② 公共缓存目录（沙盒放行时两边都能直接读，拦住了前面那份也还在）
    NSString *sharedDir = [self.sharedFile stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:sharedDir withIntermediateDirectories:YES attributes:nil error:nil];
    [json writeToFile:self.sharedFile atomically:YES];

    if (notify) notify_post(kLFCaptureUpdatedNotify);
}

- (void)captureFields:(NSDictionary *)fields {
    if (![fields isKindOfClass:[NSDictionary class]] || fields.count == 0) return;
    NSDictionary *copy = [fields copy];
    dispatch_async(self.ioQueue, ^{
        gLFInCapture = YES;
        @try { [self recordFieldsLocked:copy]; } @catch (__unused NSException *e) {}
        gLFInCapture = NO;
    });
}

@end

#pragma mark - Hooks

%hook NSJSONSerialization

+ (id)JSONObjectWithData:(NSData *)data options:(NSJSONReadingOptions)opt error:(NSError **)error {
    id obj = %orig;
    @try {
        if (!gLFInCapture && data.length >= 24 && data.length <= 4 * 1024 * 1024 &&
            ([obj isKindOfClass:[NSDictionary class]] || [obj isKindOfClass:[NSArray class]])) {
            const char *b = (const char *)data.bytes;
            if (b) {
                size_t len = (size_t)data.length;
                if (memmem(b, len, "lyric", 5) || memmem(b, len, "lrc", 3) ||
                    memmem(b, len, "yrc", 3) || memmem(b, len, "krc", 3) ||
                    memmem(b, len, "content", 7)) {
                    gLFInCapture = YES;
                    NSInteger count = 0;
                    LFScanJSONObject(obj, 0, &count, ^(NSDictionary *fields) {
                        [[LFCaptureStore shared] captureFields:fields];
                    });
                    gLFInCapture = NO;
                }
            }
        }
    } @catch (__unused NSException *e) {
        gLFInCapture = NO;
    }
    return obj;
}

%end

%hook MPNowPlayingInfoCenter

- (void)setNowPlayingInfo:(NSDictionary<NSString *, id> *)nowPlayingInfo {
    %orig;
    @try {
        if (!gLFInCapture && [nowPlayingInfo isKindOfClass:[NSDictionary class]] && nowPlayingInfo.count > 0) {
            [[LFCaptureStore shared] noteNowPlaying:nowPlayingInfo];
        }
    } @catch (__unused NSException *e) {}
}

%end

%ctor {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        if ([bid isEqualToString:@"com.netease.cloudmusic"] ||
            [bid isEqualToString:@"com.kugou.kugou1002"]) {
            [[LFCaptureStore shared] start];
        }
    }
}
