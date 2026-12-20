#import "LFLyricFetcher.h"
#import "LFPreferences.h"
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>

/// 插件的「数据目录」：歌词缓存、手动配对、当前匹配记录都放这儿。
/// 设置面板（跑在设置进程里）和锁屏插件（跑在 SpringBoard 里）靠这几个文件对话 ——
/// 两边是不同进程，没有共享内存，落盘是最省事也最不会互相拖死的办法。
static NSString * const LFLyricSupportDir    = @"/var/mobile/Library/Caches/LyricFlowLite";
/// 跨进程共享的两份文件放 Preferences 目录：设置（跑在设置进程里）的沙盒
/// 只保证能读这条路径，Caches 那边不保证。文件名带点开头，cfprefsd 不会把它
/// 当成一个偏好域去接管，避免「写进去读了还是旧值」。
static NSString * const LFShareDir           = @"/var/mobile/Library/Preferences";
static NSString * const LFOverrideFileName   = @".lfx_overrides.plist";
static NSString * const LFNowPlayingFileName = @".lfx_now_playing.plist";

@interface LFLyricFetcher ()
- (void)rawSearchWithTitle:(NSString *)title artist:(NSString *)artist
                completion:(LFLyricFetchCompletion)completion;
+ (NSString *)cleanedTitle:(NSString *)title;
+ (NSString *)cleanedArtist:(NSString *)artist;

- (void)searchLRCLIBCandidates:(NSString *)title artist:(NSString *)artist
                    completion:(LFCandidateListHandler)completion;
- (void)searchNetEaseCandidates:(NSString *)title artist:(NSString *)artist
                     completion:(LFCandidateListHandler)completion;
- (void)searchQQCandidates:(NSString *)title artist:(NSString *)artist
                completion:(LFCandidateListHandler)completion;

- (void)netEaseLyricForId:(NSNumber *)songId title:(NSString *)title artist:(NSString *)artist
               completion:(LFLyricFetchCompletion)completion;
- (void)qqLyricForMid:(NSString *)mid title:(NSString *)title artist:(NSString *)artist
           completion:(LFLyricFetchCompletion)completion;

- (void)tagTrack:(LFLyricTrack *)track source:(NSString *)source title:(id)title artist:(id)artist;
- (void)mergeTranslation:(NSString *)tlrc intoTrack:(LFLyricTrack *)track;
- (void)GET:(NSString *)url headers:(NSDictionary *)headers handler:(void (^)(id json, NSError *err))handler;
- (NSString *)urlEncode:(NSString *)s;
- (NSString *)safeString:(id)v;
- (NSString *)cachePathForKey:(NSString *)key;
- (void)saveCache:(LFLyricTrack *)track forKey:(NSString *)key;
- (LFLyricTrack *)loadCacheForKey:(NSString *)key;
+ (NSString *)netEaseSongName:(NSDictionary *)song;
+ (NSString *)netEaseArtistName:(NSDictionary *)song;
+ (NSString *)qqSongName:(NSDictionary *)song;
+ (NSString *)qqSingerName:(NSDictionary *)song;

/// 播放器注入同步（网易云 / 酷狗）：读注入桥抓到的「App 自己那份歌词」
+ (nullable LFLyricTrack *)capturedTrackForTitle:(NSString *)title artist:(NSString *)artist duration:(NSTimeInterval)duration;
+ (void)mergeCaptureTranslationFromEntries:(NSArray *)entries intoTrack:(LFLyricTrack *)track wantTitle:(NSString *)wantTitle;
@end

@implementation LFLyricFetcher {
    NSCache *_memoryCache;
}

+ (instancetype)shared {
    static LFLyricFetcher *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[LFLyricFetcher alloc] init]; });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _memoryCache = [[NSCache alloc] init];
        _memoryCache.countLimit = 24;
    }
    return self;
}

#pragma mark - 繁简转换

+ (NSString *)simplifiedString:(NSString *)string {
    if (!string.length) return string;
    @try {
        // 先剔掉孤立代理、U+FFFC/U+FFFD 和 C0/C1 控制字符：
        // 内嵌 ID3 的本地 mp3（DJ 版这类最常见）经播放器上报后，标题里经常夹这些字符。
        // 它们进 CFStringTransform 没有意义，进 URL 则直接让 URLWithString 返回 nil。
        NSMutableString *clean = [NSMutableString stringWithCapacity:string.length];
        for (NSUInteger i = 0; i < string.length; i++) {
            unichar c = [string characterAtIndex:i];
            if (c == 0xFFFC || c == 0xFFFD) continue;
            if (c >= 0xD800 && c <= 0xDFFF) continue;
            if (c < 0x20 || c == 0x7F || (c >= 0x80 && c <= 0x9F)) continue;
            [clean appendFormat:@"%C", c];
        }
        NSMutableString *m = [clean mutableCopy];
        CFStringTransform((__bridge CFMutableStringRef)m, NULL,
                          CFSTR("Traditional-Simplified"), false);
        return [m copy];
    } @catch (NSException *e) {
        NSLog(@"[LyricFlowX] 繁简转换异常，用原文: %@", e);
        return string;
    }
}

+ (BOOL)containsTraditionalChinese:(NSString *)string {
    if (!string.length) return NO;
    NSString *simplified = [self simplifiedString:string];
    return ![simplified isEqualToString:string];
}

#pragma mark - 主入口

- (void)fetchLyricsForTitle:(NSString *)title
                     artist:(NSString *)artist
                   duration:(NSTimeInterval)duration
                 completion:(LFLyricFetchCompletion)completion {
    if (!title.length) {
        if (completion) completion(nil, [NSError errorWithDomain:@"LF" code:-1
                                                        userInfo:@{NSLocalizedDescriptionKey: @"无标题"}]);
        return;
    }
    NSString *trackKey = [LFLyricFetcher trackKeyForTitle:title artist:artist];

    // 0. 手动配对优先。用户既然亲手挑过一次，就永远不该再被自动匹配盖掉 ——
    //    所以这一步放在缓存前面，连自动缓存都要让路。
    NSDictionary *ov = [LFLyricFetcher overrideForTrackKey:trackKey];
    if (ov) {
        LFLyricTrack *manual = [LFLyricFetcher trackFromDictionary:ov[@"track"]];
        if (manual.lines.count) {
            manual.sourceName = @"手动配对";
            manual.sourceTitle = ov[@"title"];
            manual.sourceArtist = ov[@"artist"];
            if (completion) completion(manual, nil);
            return;
        }
    }

    // 0.5 播放器内同步：网易云 / 酷狗 注入桥抓到的 App 自己那份歌词。
    //     这份和 App 里显示的是同一份，有真逐字（网易云 YRC）也有翻译，不会配错歌。
    if ([LFPreferences shared].capturePlayerLyrics) {
        @try {
            LFLyricTrack *cap = [LFLyricFetcher capturedTrackForTitle:title artist:artist duration:duration];
            if (cap.lines.count >= 2) {
                cap.sourceTitle = title;
                cap.sourceArtist = artist;
                if (completion) completion(cap, nil);
                return;
            }
        } @catch (__unused NSException *e) {}
    }

    // 1. 本地缓存
    LFLyricTrack *cached = [self loadCacheForKey:trackKey];
    if (cached) {
        cached.sourceName = @"本地缓存";
        if (completion) completion(cached, nil);
        return;
    }

    // 2. 内存缓存
    LFLyricTrack *mem = [_memoryCache objectForKey:trackKey];
    if (mem) {
        mem.sourceName = mem.sourceName.length ? mem.sourceName : @"本次会话缓存";
        if (completion) completion(mem, nil);
        return;
    }

    // 3. 网络搜索（繁转简优先）
    NSString *simpleTitle = [LFLyricFetcher simplifiedString:title];
    NSString *simpleArtist = [LFLyricFetcher simplifiedString:artist];
    BOOL simplified = ![simpleTitle isEqualToString:title] || ![simpleArtist isEqualToString:artist];

    // 先搜简体（若不同），再回退原始
    [self searchWithTitle:simpleTitle artist:simpleArtist duration:duration completion:^(LFLyricTrack *t, NSError *e) {
        if (t || !simplified) {
            [self finish:t error:e trackKey:trackKey completion:completion];
        } else {
            [self searchWithTitle:title artist:artist duration:duration completion:^(LFLyricTrack *t2, NSError *e2) {
                [self finish:t2 error:e2 trackKey:trackKey completion:completion];
            }];
        }
    }];
}

- (void)finish:(LFLyricTrack *)track error:(NSError *)error trackKey:(NSString *)key
     completion:(LFLyricFetchCompletion)completion {
    if (track) {
        [_memoryCache setObject:track forKey:key];
        [self saveCache:track forKey:key];
    }
    if (completion) completion(track, error);
}

#pragma mark - 搜索（LRCLIB → 网易云 → QQ音乐）

- (void)searchWithTitle:(NSString *)title artist:(NSString *)artist duration:(NSTimeInterval)duration
             completion:(LFLyricFetchCompletion)completion {
    [self rawSearchWithTitle:title artist:artist completion:^(LFLyricTrack *t, NSError *e) {
        if (t) { if (completion) completion(t, nil); return; }

        // 三个源都没结果 → 把歌名洗一遍再试一次。
        // 各家曲库里同一首歌常见的写法是「歌名 (Live)」「歌名【某某版】」「歌名 feat. XXX」，
        // 而流媒体报上来的标题、曲库里的标题往往不一致，直搜必然落空。
        NSString *cleanTitle  = [LFLyricFetcher cleanedTitle:title];
        NSString *cleanArtist = [LFLyricFetcher cleanedArtist:artist];
        BOOL changed = ![cleanTitle isEqualToString:title] || ![cleanArtist isEqualToString:artist];
        if (!changed || !cleanTitle.length) {
            if (completion) completion(nil, e);
            return;
        }
        NSLog(@"[LyricFlowX] 换关键词重搜：%@ → %@", title, cleanTitle);
        [self rawSearchWithTitle:cleanTitle artist:cleanArtist completion:completion];
    }];
}

/// 三级回退，不再做二次清洗（由 searchWithTitle 负责，避免无限递归）
- (void)rawSearchWithTitle:(NSString *)title artist:(NSString *)artist
                completion:(LFLyricFetchCompletion)completion {
    [self fetchLRCLIB:title artist:artist completion:^(LFLyricTrack *t, NSError *e) {
        if (t) { if (completion) completion(t, nil); return; }
        [self fetchNetEase:title artist:artist completion:^(LFLyricTrack *t2, NSError *e2) {
            if (t2) { if (completion) completion(t2, nil); return; }
            [self fetchQQMusic:title artist:artist completion:completion];
        }];
    }];
}

#pragma mark - 歌名清洗（只用于降级搜索）

+ (NSString *)cleanedTitle:(NSString *)title {
    if (![title isKindOfClass:[NSString class]] || !title.length) return @"";
    NSString *t = title;
    // 去掉各种括号补充说明：(Live) （伴奏） [Remix] 【某某版】
    t = [t stringByReplacingOccurrencesOfString:@"[（(\\[【][^）)\\]】]{0,30}[）)\\]】]"
                                     withString:@""
                                        options:NSRegularExpressionSearch
                                          range:NSMakeRange(0, t.length)];
    // 去掉 feat. / ft. 之后的所有内容
    t = [t stringByReplacingOccurrencesOfString:@"\\s*[-–—]?\\s*(?:feat|ft|Feat|FT)\\.?\\s+.*$"
                                     withString:@""
                                        options:NSRegularExpressionSearch
                                          range:NSMakeRange(0, t.length)];
    t = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return t.length ? t : title;
}

+ (NSString *)cleanedArtist:(NSString *)artist {
    if (![artist isKindOfClass:[NSString class]] || !artist.length) return @"";
    // 「周杰伦/费玉清」这种合唱写法，曲库里通常只登记第一个
    NSString *a = artist;
    NSArray *seps = @[@"/", @"、", @"&", @",", @"，", @" x ", @" X ", @" vs. ", @" vs "];
    for (NSString *sep in seps) {
        NSRange r = [a rangeOfString:sep];
        if (r.location != NSNotFound && r.location > 0) {
            a = [a substringToIndex:r.location];
            break;
        }
    }
    a = [a stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return a.length ? a : artist;
}

#pragma mark - LRCLIB

- (void)fetchLRCLIB:(NSString *)title artist:(NSString *)artist completion:(LFLyricFetchCompletion)completion {
    NSString *url = [NSString stringWithFormat:@"https://lrclib.net/api/get?track_name=%@&artist_name=%@",
                     [self urlEncode:title], [self urlEncode:artist]];
    [self GET:url headers:@{@"User-Agent": @"LyricFlowLite/2.0"} handler:^(id json, NSError *err) {
        if (err || ![json isKindOfClass:[NSDictionary class]]) { if (completion) completion(nil, err); return; }
        NSString *lyric = json[@"syncedLyrics"];
        NSString *plain = json[@"plainLyrics"];
        NSString *raw = lyric.length ? lyric : plain;
        LFLyricTrack *track = raw.length ? [LFLyricParser parse:raw] : nil;
        [self tagTrack:track source:@"LRCLIB" title:json[@"trackName"] artist:json[@"artistName"]];
        if (completion) completion(track, nil);
    }];
}

#pragma mark - 网易云（搜索 → 歌词 + 翻译）

- (void)fetchNetEase:(NSString *)title artist:(NSString *)artist completion:(LFLyricFetchCompletion)completion {
    NSString *url = [NSString stringWithFormat:@"https://music.163.com/api/search/get/web?s=%@&type=1&offset=0&total=true&limit=10",
                     [self urlEncode:[NSString stringWithFormat:@"%@ %@", title, artist]]];
    [self GET:url headers:@{@"User-Agent": @"Mozilla/5.0"} handler:^(id json, NSError *err) {
        if (err || ![json isKindOfClass:[NSDictionary class]]) { if (completion) completion(nil, err); return; }
        NSArray *songs = json[@"result"][@"songs"];
        if (![songs isKindOfClass:[NSArray class]] || !songs.count) { if (completion) completion(nil, nil); return; }
        NSDictionary *song = [songs[0] isKindOfClass:[NSDictionary class]] ? songs[0] : nil;
        NSNumber *songId = song[@"id"];
        if (![songId isKindOfClass:[NSNumber class]]) songId = nil;
        if (!songId) { if (completion) completion(nil, nil); return; }
        [self netEaseLyricForId:songId
                          title:[LFLyricFetcher netEaseSongName:song]
                         artist:[LFLyricFetcher netEaseArtistName:song]
                     completion:completion];
    }];
}

- (void)netEaseLyricForId:(NSNumber *)songId title:(NSString *)title artist:(NSString *)artist
               completion:(LFLyricFetchCompletion)completion {
    NSString *url = [NSString stringWithFormat:@"https://music.163.com/api/song/lyric?id=%@&lv=1&kv=1&tv=-1", songId];
    [self GET:url headers:@{@"User-Agent": @"Mozilla/5.0"} handler:^(id json, NSError *err) {
        if (err || ![json isKindOfClass:[NSDictionary class]]) { if (completion) completion(nil, err); return; }
        NSString *lrc = json[@"lrc"][@"lyric"];
        NSString *tlrc = json[@"tlyric"][@"lyric"];
        LFLyricTrack *track = lrc.length ? [LFLyricParser parse:lrc] : nil;
        if (track && tlrc.length) {
            [self mergeTranslation:tlrc intoTrack:track];
        }
        [self tagTrack:track source:@"网易云" title:title artist:artist];
        if (completion) completion(track, nil);
    }];
}

#pragma mark - QQ音乐（搜索 → 歌词）

- (void)fetchQQMusic:(NSString *)title artist:(NSString *)artist completion:(LFLyricFetchCompletion)completion {
    NSString *url = [NSString stringWithFormat:@"https://c.y.qq.com/soso/fcgi-bin/client_search_cp?p=1&n=10&w=%@&format=json",
                     [self urlEncode:[NSString stringWithFormat:@"%@ %@", title, artist]]];
    [self GET:url headers:@{@"Referer": @"https://y.qq.com", @"User-Agent": @"Mozilla/5.0"} handler:^(id json, NSError *err) {
        if (err || ![json isKindOfClass:[NSDictionary class]]) { if (completion) completion(nil, err); return; }
        NSArray *list = json[@"data"][@"song"][@"list"];
        if (![list isKindOfClass:[NSArray class]] || !list.count) { if (completion) completion(nil, nil); return; }
        NSDictionary *song = [list[0] isKindOfClass:[NSDictionary class]] ? list[0] : nil;
        NSString *mid = song[@"songmid"];
        if (![mid isKindOfClass:[NSString class]] || !mid.length) { if (completion) completion(nil, nil); return; }
        [self qqLyricForMid:mid
                      title:[LFLyricFetcher qqSongName:song]
                     artist:[LFLyricFetcher qqSingerName:song]
                 completion:completion];
    }];
}

- (void)qqLyricForMid:(NSString *)mid title:(NSString *)title artist:(NSString *)artist
           completion:(LFLyricFetchCompletion)completion {
    NSString *url = [NSString stringWithFormat:@"https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=%@&format=json&nobase64=1", mid];
    [self GET:url headers:@{@"Referer": @"https://y.qq.com", @"User-Agent": @"Mozilla/5.0"} handler:^(id json, NSError *err) {
        if (err || ![json isKindOfClass:[NSDictionary class]]) { if (completion) completion(nil, err); return; }
        NSString *lrc = json[@"lyric"];
        NSString *trans = json[@"trans"];
        // QQ 返回的可能是 base64 或 JSON 包装的逐字，这里兼容纯文本 LRC
        LFLyricTrack *track = lrc.length ? [LFLyricParser parse:lrc] : nil;
        if (track && trans.length) [self mergeTranslation:trans intoTrack:track];
        [self tagTrack:track source:@"QQ音乐" title:title artist:artist];
        if (completion) completion(track, nil);
    }];
}

#pragma mark - 来源标记

- (void)tagTrack:(LFLyricTrack *)track source:(NSString *)source
           title:(id)title artist:(id)artist {
    if (![track isKindOfClass:[LFLyricTrack class]]) return;
    track.sourceName = source;
    if ([title isKindOfClass:[NSString class]] && [title length]) track.sourceTitle = title;
    if ([artist isKindOfClass:[NSString class]] && [artist length]) track.sourceArtist = artist;
}

+ (NSString *)netEaseSongName:(NSDictionary *)song {
    id n = song[@"name"];
    return [n isKindOfClass:[NSString class]] ? n : nil;
}

+ (NSString *)netEaseArtistName:(NSDictionary *)song {
    id arr = song[@"artists"];
    if (![arr isKindOfClass:[NSArray class]]) return nil;
    NSMutableArray *names = [NSMutableArray array];
    for (NSDictionary *a in arr) {
        id n = [a isKindOfClass:[NSDictionary class]] ? a[@"name"] : nil;
        if ([n isKindOfClass:[NSString class]] && [n length]) [names addObject:n];
        if (names.count >= 3) break;
    }
    return names.count ? [names componentsJoinedByString:@"/"] : nil;
}

+ (NSString *)qqSongName:(NSDictionary *)song {
    id n = song[@"songname"] ?: song[@"title"];
    return [n isKindOfClass:[NSString class]] ? n : nil;
}

+ (NSString *)qqSingerName:(NSDictionary *)song {
    id arr = song[@"singer"];
    if (![arr isKindOfClass:[NSArray class]]) return nil;
    NSMutableArray *names = [NSMutableArray array];
    for (NSDictionary *a in arr) {
        id n = [a isKindOfClass:[NSDictionary class]] ? a[@"name"] : nil;
        if ([n isKindOfClass:[NSString class]] && [n length]) [names addObject:n];
        if (names.count >= 3) break;
    }
    return names.count ? [names componentsJoinedByString:@"/"] : nil;
}

#pragma mark - 播放器注入同步（网易云 / 酷狗）

static NSString *LFCaptureStr(id v) {
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

/// 匹配用的归一化：繁转简、去空白、小写。App 里的歌名跟系统 Now Playing 常差全半角空格、繁体。
static NSString *LFCaptureNormString(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || !s.length) return @"";
    NSString *simple = [LFLyricFetcher simplifiedString:s];
    if (!simple.length) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:simple.length];
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSUInteger i = 0; i < simple.length; i++) {
        unichar c = [simple characterAtIndex:i];
        if ([ws characterIsMember:c]) continue;
        if (c == 0xFFFC || c == 0xFFFD) continue;
        [out appendFormat:@"%C", c];
    }
    return out.lowercaseString ?: @"";
}

static BOOL LFCaptureTitleMatch(NSString *a, NSString *b) {
    if (!a.length || !b.length) return NO;
    if ([a isEqualToString:b]) return YES;
    // 允许「歌名 (Live版)」「歌名 - Remastered」这种后缀差一点；多出太多字的就别硬凑了
    if (a.length >= 2 && b.length >= 2) {
        if ([a containsString:b] && a.length - b.length <= 6) return YES;
        if ([b containsString:a] && b.length - a.length <= 6) return YES;
    }
    return NO;
}

/// 注入桥可能在两处落盘：公共缓存目录，或 App 自己的沙盒缓存目录。
/// 沙盒那份只能扫容器目录找（文件里自带 bundle，读出来再认）。
+ (NSArray<NSString *> *)captureFilePaths {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    [paths addObject:[LFLyricSupportDir stringByAppendingPathComponent:@"capture_com.netease.cloudmusic.json"]];
    [paths addObject:[LFLyricSupportDir stringByAppendingPathComponent:@"capture_com.kugou.kugou1002.json"]];
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *dirs = [fm contentsOfDirectoryAtPath:@"/var/mobile/Containers/Data/Application" error:NULL];
        for (NSString *d in dirs) {
            NSString *p = [NSString stringWithFormat:@"/var/mobile/Containers/Data/Application/%@/Library/Caches/lfx_capture.json", d];
            if ([fm fileExistsAtPath:p]) [paths addObject:p];
        }
    } @catch (__unused NSException *e) {}
    return paths;
}

+ (nullable LFLyricTrack *)trackFromCaptureEntry:(NSDictionary *)e bundle:(NSString *)bundle {
    if (![e isKindOfClass:[NSDictionary class]]) return nil;
    NSString *yrc = LFCaptureStr(e[@"yrc"]);
    NSString *lrc = LFCaptureStr(e[@"lrc"]);
    if (yrc.length < 16 && lrc.length < 16) return nil;

    NSString *label = @"播放器·同步";
    if ([bundle isEqualToString:@"com.netease.cloudmusic"]) label = @"网易云音乐·同步";
    else if ([bundle isEqualToString:@"com.kugou.kugou1002"]) label = @"酷狗音乐·同步";

    LFLyricTrack *track = nil;
    if (yrc.length > 16 && [LFLyricParser looksLikeTimedWordText:yrc]) {
        @try {
            LFLyricTrack *t = [LFLyricParser parseTimedWordText:yrc];
            if (t.lines.count >= 2) {
                // parseTimedWordText 不像 parse: 那样自动补逐字，没有逐字的行（翻译行常见）要补上
                [LFLyricParser prepareWordTimings:t];
                track = t;
                label = [label stringByAppendingString:@" YRC"];
            }
        } @catch (__unused NSException *e) {}
    }
    if ((!track || track.lines.count < 2) && lrc.length > 16) {
        @try {
            LFLyricTrack *t = [LFLyricParser parse:lrc];
            if (t.lines.count >= 2) {
                track = t;
                label = [label stringByAppendingString:@" LRC"];
            }
        } @catch (__unused NSException *e) {}
    }
    if (!track || track.lines.count < 2) return nil;

    track.sourceName = label;
    track.sourceTitle = LFCaptureStr(e[@"title"]);
    track.sourceArtist = LFCaptureStr(e[@"artist"]);
    return track;
}

+ (void)mergeCaptureTranslationFromEntries:(NSArray *)entries intoTrack:(LFLyricTrack *)track wantTitle:(NSString *)wantTitle {
    if (!track || !track.lines.count) return;
    BOOL has = NO;
    for (LFLyricLine *l in track.lines) {
        if (l.translation.length) { has = YES; break; }
    }
    if (has || ![entries isKindOfClass:[NSArray class]]) return;

    NSString *tlyric = nil, *ytlrc = nil;
    for (NSDictionary *e in entries) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *eTitle = LFCaptureNormString(LFCaptureStr(e[@"title"]));
        if (eTitle.length && wantTitle.length && !LFCaptureTitleMatch(eTitle, wantTitle)) continue;
        NSString *t = LFCaptureStr(e[@"tlyric"]);
        if (!tlyric.length && t.length > 8) tlyric = t;
        NSString *y = LFCaptureStr(e[@"ytlrc"]);
        if (!ytlrc.length && y.length > 8) ytlrc = y;
        if (tlyric.length && ytlrc.length) break;
    }
    // 翻译优先用标准 LRC 格式的 tlyric（行级对齐最稳），没有再用逐字翻译 ytlrc
    if (tlyric.length) [[LFLyricFetcher shared] mergeTranslation:tlyric intoTrack:track];
    BOOL merged = NO;
    for (LFLyricLine *l in track.lines) {
        if (l.translation.length) { merged = YES; break; }
    }
    if (!merged && ytlrc.length) [[LFLyricFetcher shared] mergeTranslation:ytlrc intoTrack:track];
}

+ (nullable LFLyricTrack *)capturedTrackForTitle:(NSString *)title artist:(NSString *)artist duration:(NSTimeInterval)duration {
    (void)artist;   // 歌名 + 时长已经够认出「App 当前播的这首」，歌手写法两边差太多，不拿它硬卡
    if (!title.length) return nil;
    NSString *wantTitle = LFCaptureNormString(title);
    if (!wantTitle.length) return nil;

    NSMutableArray<NSDictionary *> *roots = [NSMutableArray array];
    for (NSString *p in [self captureFilePaths]) {
        @try {
            NSData *data = [NSData dataWithContentsOfFile:p options:NSDataReadingMappedIfSafe error:nil];
            if (data.length < 32 || data.length > 6 * 1024 * 1024) continue;
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) [roots addObject:obj];
        } @catch (__unused NSException *e) {}
    }
    if (!roots.count) return nil;

    // 最近写入的优先（当前正播放的那个 App 最后写）
    [roots sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ta = [a[@"ts"] respondsToSelector:@selector(doubleValue)] ? [a[@"ts"] doubleValue] : 0;
        double tb = [b[@"ts"] respondsToSelector:@selector(doubleValue)] ? [b[@"ts"] doubleValue] : 0;
        if (ta > tb) return NSOrderedAscending;
        if (ta < tb) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    double now = CFAbsoluteTimeGetCurrent();
    for (NSDictionary *root in roots) {
        @try {
            double rootTs = [root[@"ts"] respondsToSelector:@selector(doubleValue)] ? [root[@"ts"] doubleValue] : 0;
            if (rootTs > 0 && now - rootTs > 600.0) continue;   // 十分钟前的残留记录不采信
            NSDictionary *np = [root[@"nowPlaying"] isKindOfClass:[NSDictionary class]] ? root[@"nowPlaying"] : nil;
            NSString *npTitle = LFCaptureStr(np[@"title"]);
            double npDur = [np[@"duration"] respondsToSelector:@selector(doubleValue)] ? [np[@"duration"] doubleValue] : 0;

            BOOL rootIsCurrent = LFCaptureTitleMatch(LFCaptureNormString(npTitle), wantTitle);
            if (rootIsCurrent && duration > 5 && npDur > 5 && fabs(duration - npDur) > 15.0) rootIsCurrent = NO;

            NSArray *entries = [root[@"entries"] isKindOfClass:[NSArray class]] ? root[@"entries"] : nil;
            if (!entries.count) continue;

            NSDictionary *primary = nil;
            for (NSDictionary *e in entries) {
                if (![e isKindOfClass:[NSDictionary class]]) continue;
                NSString *yrc = LFCaptureStr(e[@"yrc"]);
                NSString *lrc = LFCaptureStr(e[@"lrc"]);
                if (yrc.length < 16 && lrc.length < 16) continue;
                double eDur = [e[@"duration"] respondsToSelector:@selector(doubleValue)] ? [e[@"duration"] doubleValue] : 0;
                if (duration > 5 && eDur > 5 && fabs(duration - eDur) > 15.0) continue;
                NSString *eTitle = LFCaptureStr(e[@"title"]);
                BOOL entryTitleOK = LFCaptureTitleMatch(LFCaptureNormString(eTitle), wantTitle);
                if (entryTitleOK || (rootIsCurrent && !eTitle.length)) {
                    primary = e;
                    break;
                }
            }
            if (!primary) continue;

            NSString *bundle = LFCaptureStr(root[@"bundle"]);
            LFLyricTrack *track = [self trackFromCaptureEntry:primary bundle:bundle];
            if (!track || track.lines.count < 2) continue;
            [self mergeCaptureTranslationFromEntries:entries intoTrack:track wantTitle:wantTitle];
            return track;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

#pragma mark - 翻译合并（按时间对齐）

- (void)mergeTranslation:(NSString *)tlrc intoTrack:(LFLyricTrack *)track {
    LFLyricTrack *transTrack = [LFLyricParser parse:tlrc];
    if (!transTrack || !transTrack.lines.count) return;
    // 简单按时间对齐：为每行主歌词找最近的翻译行
    for (LFLyricLine *line in track.lines) {
        LFLyricLine *best = nil;
        NSTimeInterval bestDiff = 5.0; // 容差 5 秒
        for (LFLyricLine *t in transTrack.lines) {
            NSTimeInterval d = fabs(t.time - line.time);
            if (d < bestDiff) { bestDiff = d; best = t; }
        }
        if (best) line.translation = best.text;
    }
}

#pragma mark - 网络工具

- (void)GET:(NSString *)url headers:(NSDictionary *)headers handler:(void (^)(id json, NSError *err))handler {
    @try {
        // 关键防线：标题里混进控制字符 / U+FFFC 时，拼出来的 URL 是非法的，
        // URLWithString: 返回 nil，接着 requestWithURL:nil 会抛 NSInvalidArgumentException。
        // 这个异常如果冒到 NSTimer 回调就是 SpringBoard 崩溃 → 注销 → 重启后同一首歌再崩。
        NSURL *u = [url isKindOfClass:[NSString class]] && url.length ? [NSURL URLWithString:url] : nil;
        if (!u) {
            NSLog(@"[LyricFlowX] 非法 URL，跳过：%@", url);
            if (handler) handler(nil, [NSError errorWithDomain:@"LF" code:-2
                                                       userInfo:@{NSLocalizedDescriptionKey: @"非法 URL"}]);
            return;
        }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u
                                                            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                        timeoutInterval:15.0];
        [headers enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *s) { [req setValue:v forHTTPHeaderField:k]; }];
        NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    if (err || !data) { if (handler) handler(nil, err); return; }
                    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                    if (handler) handler(json, nil);
                } @catch (NSException *e) {
                    NSLog(@"[LyricFlowX] 解析响应异常: %@", e);
                    if (handler) handler(nil, nil);
                }
            });
        }];
        [task resume];
    } @catch (NSException *e) {
        NSLog(@"[LyricFlowX] 请求异常: %@", e);
        if (handler) handler(nil, nil);
    }
}

- (NSString *)urlEncode:(NSString *)s {
    if (![s isKindOfClass:[NSString class]] || !s.length) return @"";
    // 只保留 RFC 3986 的 unreserved 字符。
    // 之前用 URLQueryAllowedCharacterSet，它把 & = + ? / # 都当合法字符放过，
    // 于是《AC/DC》《A&B》《1+1》这类歌名会把 query 截断或改写，三个歌词源全部搜不到 ——
    // 表现就是「这首歌永远没歌词」，然后每 3 秒重试一次，白烧 CPU 和电。
    static NSCharacterSet *keep = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keep = [NSCharacterSet characterSetWithCharactersInString:
                @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [s stringByAddingPercentEncodingWithAllowedCharacters:keep] ?: @"";
}

#pragma mark - 候选搜索（手动配对）

- (void)searchCandidatesForTitle:(NSString *)title
                          artist:(NSString *)artist
                      completion:(LFCandidateListHandler)completion {
    if (!completion) return;
    NSString *t = [title isKindOfClass:[NSString class]] ? title : @"";
    NSString *a = [artist isKindOfClass:[NSString class]] ? artist : @"";
    if (!t.length) { completion(@[]); return; }

    NSMutableArray *bag = [NSMutableArray array];
    NSLock *lock = [[NSLock alloc] init];
    __block BOOL delivered = NO;
    __block NSInteger pending = 3;

    void (^maybeDeliver)(void) = ^{
        [lock lock];
        BOOL go = (!delivered && pending <= 0);
        NSArray *snap = go ? [bag copy] : nil;
        if (go) delivered = YES;
        [lock unlock];
        if (go) dispatch_async(dispatch_get_main_queue(), ^{ completion(snap ?: @[]); });
    };

    void (^collect)(NSArray *) = ^(NSArray *items) {
        [lock lock];
        if ([items isKindOfClass:[NSArray class]] && items.count) [bag addObjectsFromArray:items];
        if (pending > 0) pending -= 1;
        [lock unlock];
        maybeDeliver();
    };

    // 兜底：任何一个源挂住，12 秒后也有结果可看（已经回来的那几条照样能用）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [lock lock];
        BOOL go = !delivered;
        NSArray *snap = go ? [bag copy] : nil;
        if (go) delivered = YES;
        [lock unlock];
        if (go) completion(snap ?: @[]);
    });

    [self searchLRCLIBCandidates:t artist:a completion:collect];
    [self searchNetEaseCandidates:t artist:a completion:collect];
    [self searchQQCandidates:t artist:a completion:collect];
}

- (void)searchLRCLIBCandidates:(NSString *)title artist:(NSString *)artist
                    completion:(LFCandidateListHandler)completion {
    NSString *url = [NSString stringWithFormat:@"https://lrclib.net/api/search?track_name=%@&artist_name=%@",
                     [self urlEncode:title], [self urlEncode:artist]];
    [self GET:url headers:@{@"User-Agent": @"LyricFlowLite/2.0"} handler:^(id json, NSError *err) {
        NSMutableArray *out = [NSMutableArray array];
        if ([json isKindOfClass:[NSArray class]]) {
            for (id o in (NSArray *)json) {
                if (![o isKindOfClass:[NSDictionary class]]) continue;
                NSString *raw = o[@"syncedLyrics"];
                if (![raw isKindOfClass:[NSString class]] || !raw.length) raw = o[@"plainLyrics"];
                if (![raw isKindOfClass:[NSString class]] || !raw.length) continue;
                NSDictionary *c = @{@"source": @"LRCLIB",
                                    @"title": [self safeString:o[@"trackName"]],
                                    @"artist": [self safeString:o[@"artistName"]],
                                    @"duration": [o[@"duration"] isKindOfClass:[NSNumber class]] ? o[@"duration"] : @0,
                                    @"ident": [self safeString:o[@"id"]],
                                    @"lrc": raw};
                [out addObject:c];
                if (out.count >= 5) break;
            }
        }
        if (completion) completion(out);
    }];
}

- (void)searchNetEaseCandidates:(NSString *)title artist:(NSString *)artist
                     completion:(LFCandidateListHandler)completion {
    NSString *url = [NSString stringWithFormat:@"https://music.163.com/api/search/get/web?s=%@&type=1&offset=0&total=true&limit=8",
                     [self urlEncode:[NSString stringWithFormat:@"%@ %@", title, artist]]];
    [self GET:url headers:@{@"User-Agent": @"Mozilla/5.0"} handler:^(id json, NSError *err) {
        NSMutableArray *out = [NSMutableArray array];
        NSArray *songs = nil;
        if ([json isKindOfClass:[NSDictionary class]]) {
            id r = json[@"result"];
            if ([r isKindOfClass:[NSDictionary class]]) {
                id s = r[@"songs"];
                if ([s isKindOfClass:[NSArray class]]) songs = s;
            }
        }
        if ([songs isKindOfClass:[NSArray class]]) {
            for (id o in songs) {
                if (![o isKindOfClass:[NSDictionary class]]) continue;
                NSNumber *sid = o[@"id"];
                if (![sid isKindOfClass:[NSNumber class]]) continue;
                NSNumber *ms = [o[@"duration"] isKindOfClass:[NSNumber class]] ? o[@"duration"] : @0;
                NSString *name = [LFLyricFetcher netEaseSongName:o];
                NSString *singer = [LFLyricFetcher netEaseArtistName:o];
                if (!name.length) continue;
                [out addObject:@{@"source": @"网易云",
                                 @"title": name,
                                 @"artist": singer ?: @"",
                                 @"duration": @(ms.doubleValue / 1000.0),
                                 @"ident": sid.stringValue}];
                if (out.count >= 5) break;
            }
        }
        if (completion) completion(out);
    }];
}

- (void)searchQQCandidates:(NSString *)title artist:(NSString *)artist
                completion:(LFCandidateListHandler)completion {
    NSString *url = [NSString stringWithFormat:@"https://c.y.qq.com/soso/fcgi-bin/client_search_cp?p=1&n=8&w=%@&format=json",
                     [self urlEncode:[NSString stringWithFormat:@"%@ %@", title, artist]]];
    [self GET:url headers:@{@"Referer": @"https://y.qq.com", @"User-Agent": @"Mozilla/5.0"} handler:^(id json, NSError *err) {
        NSMutableArray *out = [NSMutableArray array];
        NSArray *list = nil;
        if ([json isKindOfClass:[NSDictionary class]]) {
            id data = json[@"data"];
            if ([data isKindOfClass:[NSDictionary class]]) {
                id song = data[@"song"];
                if ([song isKindOfClass:[NSDictionary class]]) {
                    id l = song[@"list"];
                    if ([l isKindOfClass:[NSArray class]]) list = l;
                }
            }
        }
        if ([list isKindOfClass:[NSArray class]]) {
            for (id o in list) {
                if (![o isKindOfClass:[NSDictionary class]]) continue;
                NSString *mid = o[@"songmid"];
                if (![mid isKindOfClass:[NSString class]] || !mid.length) continue;
                NSString *name = [LFLyricFetcher qqSongName:o];
                if (!name.length) continue;
                NSNumber *interval = [o[@"interval"] isKindOfClass:[NSNumber class]] ? o[@"interval"] : @0;
                [out addObject:@{@"source": @"QQ音乐",
                                 @"title": name,
                                 @"artist": [LFLyricFetcher qqSingerName:o] ?: @"",
                                 @"duration": interval,
                                 @"ident": mid}];
                if (out.count >= 5) break;
            }
        }
        if (completion) completion(out);
    }];
}

- (NSString *)safeString:(id)v {
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v description];
    return @"";
}

- (void)fetchTrackForCandidate:(NSDictionary *)candidate
                    completion:(LFCandidateTrackHandler)completion {
    if (!completion) return;
    if (![candidate isKindOfClass:[NSDictionary class]]) { completion(nil, nil); return; }

    NSString *source = candidate[@"source"];
    NSString *ident  = candidate[@"ident"];
    NSString *lrc    = candidate[@"lrc"];
    NSString *title  = candidate[@"title"];
    NSString *artist = candidate[@"artist"];

    void (^apply)(LFLyricTrack *) = ^(LFLyricTrack *t) {
        if (![t isKindOfClass:[LFLyricTrack class]] || !t.lines.count) { completion(nil, nil); return; }
        t.sourceName = source;
        t.sourceTitle = title;
        t.sourceArtist = artist;
        completion(t, nil);
    };

    // LRCLIB 的搜索结果里已经带着歌词正文，不用再请求一次
    if ([lrc isKindOfClass:[NSString class]] && lrc.length) {
        apply([LFLyricParser parse:lrc]);
        return;
    }
    if ([source isEqualToString:@"网易云"] && ident.length) {
        [self netEaseLyricForId:@([ident longLongValue]) title:title artist:artist
                     completion:^(LFLyricTrack *t, NSError *e) { apply(t); }];
        return;
    }
    if ([source isEqualToString:@"QQ音乐"] && ident.length) {
        [self qqLyricForMid:ident title:title artist:artist
                 completion:^(LFLyricTrack *t, NSError *e) { apply(t); }];
        return;
    }
    completion(nil, nil);
}

#pragma mark - 手动配对存取

+ (NSString *)supportDirectory {
    static NSString *dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [[NSFileManager defaultManager] createDirectoryAtPath:LFLyricSupportDir
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        dir = LFLyricSupportDir;
    });
    return dir;
}

+ (NSString *)overridesFilePath {
    return [LFShareDir stringByAppendingPathComponent:LFOverrideFileName];
}

+ (NSString *)nowPlayingFilePath {
    return [LFShareDir stringByAppendingPathComponent:LFNowPlayingFileName];
}

+ (NSString *)trackKeyForTitle:(NSString *)title artist:(NSString *)artist {
    // 缓存文件、手动配对、设置面板三处都调这一个 —— 之前偏移按「歌手 - 歌名」、
    // 缓存按「歌名_歌手」，两套拼法各写各的，改一处另一处就对不上。
    return [NSString stringWithFormat:@"%@_%@", title ?: @"", artist ?: @""];
}

+ (NSDictionary<NSString *, NSDictionary *> *)overrides {
    id d = [NSDictionary dictionaryWithContentsOfFile:[self overridesFilePath]];
    return [d isKindOfClass:[NSDictionary class]] ? d : @{};
}

+ (NSDictionary *)overrideForTrackKey:(NSString *)key {
    if (!key.length) return nil;
    id d = [self overrides][key];
    return [d isKindOfClass:[NSDictionary class]] ? d : nil;
}

+ (BOOL)saveOverrideTrack:(LFLyricTrack *)track from:(NSString *)from forTrackKey:(NSString *)key
                    title:(NSString *)title artist:(NSString *)artist {
    if (![track isKindOfClass:[LFLyricTrack class]] || !track.lines.count || !key.length) return NO;
    NSDictionary *payload = [self dictionaryForTrack:track];
    if (!payload) return NO;

    NSMutableDictionary *all = [[self overrides] mutableCopy] ?: [NSMutableDictionary dictionary];
    all[key] = @{@"track": payload,
                 @"from": from ?: track.sourceName ?: @"",
                 @"title": title ?: track.sourceTitle ?: @"",
                 @"artist": artist ?: track.sourceArtist ?: @"",
                 @"time": @([[NSDate date] timeIntervalSince1970])};
    BOOL ok = [all writeToFile:[self overridesFilePath] atomically:YES];
    if (!ok) {
        NSLog(@"[LyricFlowX] 手动配对写入失败: %@", [self overridesFilePath]);
        return NO;
    }
    // 自动缓存作废，否则下次取词还是先命中旧的那份
    [[self shared] removeCacheForTitle:title artist:artist];
    [self clearMemoryCache];
    return YES;
}

+ (BOOL)removeOverrideForTrackKey:(NSString *)key {
    if (!key.length) return NO;
    NSMutableDictionary *all = [[self overrides] mutableCopy];
    if (!all[key]) return NO;
    [all removeObjectForKey:key];
    BOOL ok = [all writeToFile:[self overridesFilePath] atomically:YES];
    [self clearMemoryCache];
    return ok;
}

+ (NSDictionary *)dictionaryForTrack:(LFLyricTrack *)track {
    if (![track isKindOfClass:[LFLyricTrack class]] || !track.lines.count) return nil;
    NSMutableArray *arr = [NSMutableArray array];
    for (LFLyricLine *l in track.lines) {
        if (![l isKindOfClass:[LFLyricLine class]]) continue;
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        d[@"t"] = @(l.time);
        d[@"x"] = l.text ?: @"";
        if (l.translation.length) d[@"tr"] = l.translation;
        // 真逐字（曲库给的 QRC / YRC）才落盘；我们按行时长均分造的那份不存 ——
        // 还原时照行时间重算一模一样，存下来只是把 plist 撑成几倍大。
        if (l.words.count > 1 && !l.wordsSynthesized) {
            NSMutableArray *ws = [NSMutableArray arrayWithCapacity:l.words.count];
            for (LFLyricWord *w in l.words) {
                if (![w isKindOfClass:[LFLyricWord class]]) continue;
                [ws addObject:@{@"t": @(w.time), @"d": @(w.duration), @"x": w.text ?: @""}];
            }
            if (ws.count > 1) d[@"w"] = ws;
        }
        [arr addObject:d];
        if (arr.count >= 3000) break;   // 极端长的逐字稿，别把 plist 写爆
    }
    if (!arr.count) return nil;
    return @{@"lines": arr};
}

+ (LFLyricTrack *)trackFromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *arr = dict[@"lines"];
    if (![arr isKindOfClass:[NSArray class]] || !arr.count) return nil;

    NSMutableArray *lines = [NSMutableArray array];
    for (id item in arr) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *item2 = item;
        LFLyricLine *line = [[LFLyricLine alloc] init];
        NSNumber *t = item2[@"t"];
        line.time = [t isKindOfClass:[NSNumber class]] ? t.doubleValue : 0;
        NSString *x = item2[@"x"];
        line.text = [x isKindOfClass:[NSString class]] ? x : @"";
        NSString *tr = item2[@"tr"];
        if ([tr isKindOfClass:[NSString class]] && tr.length) line.translation = tr;

        NSArray *ws = item2[@"w"];
        if ([ws isKindOfClass:[NSArray class]] && ws.count > 1) {
            NSMutableArray *words = [NSMutableArray arrayWithCapacity:ws.count];
            for (id wi in ws) {
                if (![wi isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *wd = wi;
                LFLyricWord *w = [[LFLyricWord alloc] init];
                id wt = wd[@"t"], wdur = wd[@"d"], wx = wd[@"x"];
                w.time = [wt isKindOfClass:[NSNumber class]] ? [wt doubleValue] : 0;
                w.duration = [wdur isKindOfClass:[NSNumber class]] ? [wdur doubleValue] : 0;
                w.text = [wx isKindOfClass:[NSString class]] ? wx : @"";
                if (w.text.length) [words addObject:w];
            }
            if (words.count > 1) line.words = words;
        }
        if (line.text.length) [lines addObject:line];
    }
    if (!lines.count) return nil;

    LFLyricTrack *track = [[LFLyricTrack alloc] init];
    track.lines = lines;
    // 从 plist 还原出来的只有行时间：必须在这里补逐字表，否则这一份整首没有扫光。
    // （旧的配对记录里本来就没有 w，走的就是这条补算路径，不用让用户重配一遍。）
    [LFLyricParser prepareWordTimings:track];
    return track;
}

#pragma mark - 当前匹配记录

+ (void)recordNowPlaying:(NSDictionary *)record {
    if (![record isKindOfClass:[NSDictionary class]] || !record.count) return;
    @try {
        [record writeToFile:[self nowPlayingFilePath] atomically:YES];
    } @catch (NSException *e) {
        NSLog(@"[LyricFlowX] 写匹配记录失败: %@", e);
    }
}

+ (NSDictionary *)nowPlayingRecord {
    @try {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[self nowPlayingFilePath]];
        return ([d isKindOfClass:[NSDictionary class]] && d.count) ? d : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark - 缓存

- (NSString *)cachePathForKey:(NSString *)key {
    NSString *dir = [LFLyricFetcher supportDirectory];
    // 歌名里带 "/"（如 "AC/DC"）会被当路径分隔符，写到一个不存在的子目录 → 缓存永远写不进去，
    // 每次播放都重新联网。统一洗成下划线。
    NSMutableString *safe = [NSMutableString string];
    NSUInteger maxLen = MIN(key.length, (NSUInteger)120);
    for (NSUInteger i = 0; i < maxLen; i++) {
        unichar c = [key characterAtIndex:i];
        if (c == '/' || c == ':' || c == '\\' || c == '?' || c == '*' || c == '\0') {
            [safe appendString:@"_"];
        } else {
            [safe appendFormat:@"%C", c];
        }
    }
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.lrc", safe]];
}

- (void)saveCache:(LFLyricTrack *)track forKey:(NSString *)key {
    // 简单序列化为 LRC 文本缓存
    NSMutableString *lrc = [NSMutableString string];
    for (LFLyricLine *line in track.lines) {
        [lrc appendFormat:@"[%02d:%05.2f]%@\n", (int)(line.time / 60), fmod(line.time, 60.0), line.text];
    }
    [lrc writeToFile:[self cachePathForKey:key] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (LFLyricTrack *)loadCacheForKey:(NSString *)key {
    NSString *p = [self cachePathForKey:key];
    NSString *raw = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
    return raw.length ? [LFLyricParser parse:raw] : nil;
}

- (void)removeCacheForTitle:(NSString *)title artist:(NSString *)artist {
    if (!title.length) return;
    NSString *key = [LFLyricFetcher trackKeyForTitle:title artist:artist];
    [[NSFileManager defaultManager] removeItemAtPath:[self cachePathForKey:key] error:NULL];
    [_memoryCache removeObjectForKey:key];
}

+ (void)clearMemoryCache {
    LFLyricFetcher *f = [self shared];
    if (f) [f->_memoryCache removeAllObjects];
}

@end
