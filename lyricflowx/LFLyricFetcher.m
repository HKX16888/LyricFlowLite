#import "LFLyricFetcher.h"
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>

@interface LFLyricFetcher ()
- (void)rawSearchWithTitle:(NSString *)title artist:(NSString *)artist
                completion:(LFLyricFetchCompletion)completion;
+ (NSString *)cleanedTitle:(NSString *)title;
+ (NSString *)cleanedArtist:(NSString *)artist;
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
    }
    return self;
}

- (void)clearMemoryCache {
    [_memoryCache removeAllObjects];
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
        if (completion) completion(nil, [NSError errorWithDomain:@"LF" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"无标题"}]);
        return;
    }
    NSString *trackKey = [self trackKeyForTitle:title artist:artist];

    // 1. 本地缓存
    LFLyricTrack *cached = [self loadCacheForKey:trackKey];
    if (cached) {
        if (completion) completion(cached, nil);
        return;
    }

    // 2. 内存缓存
    LFLyricTrack *mem = [_memoryCache objectForKey:trackKey];
    if (mem) {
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
        NSNumber *songId = songs[0][@"id"];
        [self netEaseLyricForId:songId completion:completion];
    }];
}

- (void)netEaseLyricForId:(NSNumber *)songId completion:(LFLyricFetchCompletion)completion {
    NSString *url = [NSString stringWithFormat:@"https://music.163.com/api/song/lyric?id=%@&lv=1&kv=1&tv=-1", songId];
    [self GET:url headers:@{@"User-Agent": @"Mozilla/5.0"} handler:^(id json, NSError *err) {
        if (err || ![json isKindOfClass:[NSDictionary class]]) { if (completion) completion(nil, err); return; }
        NSString *lrc = json[@"lrc"][@"lyric"];
        NSString *tlrc = json[@"tlyric"][@"lyric"];
        LFLyricTrack *track = lrc.length ? [LFLyricParser parse:lrc] : nil;
        if (track && tlrc.length) {
            [self mergeTranslation:tlrc intoTrack:track];
        }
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
        NSString *mid = list[0][@"songmid"];
        [self qqLyricForMid:mid completion:completion];
    }];
}

- (void)qqLyricForMid:(NSString *)mid completion:(LFLyricFetchCompletion)completion {
    NSString *url = [NSString stringWithFormat:@"https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=%@&format=json&nobase64=1", mid];
    [self GET:url headers:@{@"Referer": @"https://y.qq.com", @"User-Agent": @"Mozilla/5.0"} handler:^(id json, NSError *err) {
        if (err || ![json isKindOfClass:[NSDictionary class]]) { if (completion) completion(nil, err); return; }
        NSString *lrc = json[@"lyric"];
        NSString *trans = json[@"trans"];
        // QQ 返回的可能是 base64 或 JSON 包装的逐字，这里兼容纯文本 LRC
        LFLyricTrack *track = lrc.length ? [LFLyricParser parse:lrc] : nil;
        if (track && trans.length) [self mergeTranslation:trans intoTrack:track];
        if (completion) completion(track, nil);
    }];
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

#pragma mark - 缓存

- (NSString *)trackKeyForTitle:(NSString *)title artist:(NSString *)artist {
    return [NSString stringWithFormat:@"%@_%@", title, artist ?: @""];
}

- (NSString *)cachePathForKey:(NSString *)key {
    NSString *dir = @"/var/mobile/Library/Caches/LyricFlowLite";
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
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

@end
