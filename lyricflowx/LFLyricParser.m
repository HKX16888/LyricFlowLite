#import "LFLyricParser.h"

@implementation LFLyricWord
@end

@implementation LFLyricLine
@end

@implementation LFLyricTrack

- (NSInteger)indexForTime:(NSTimeInterval)t {
    NSInteger n = self.lines.count;
    if (n == 0) return NSNotFound;
    // 二分查找最后一个 time <= t 的行
    NSInteger lo = 0, hi = n - 1, ans = 0;
    while (lo <= hi) {
        NSInteger mid = (lo + hi) / 2;
        if (self.lines[mid].time <= t) {
            ans = mid;
            lo = mid + 1;
        } else {
            hi = mid - 1;
        }
    }
    return ans;
}

@end

@implementation LFLyricParser

/// 极端歌词的保险丝。
/// 见过的问题数据：同一句副歌被打上几百个时间标签、单行文本是整段 JSON、
/// 同一个时间点重复几百行。这些都会让上层铺出几百上千个 UIView + CAFilter，
/// 直接把 SpringBoard 拖到被 watchdog 杀掉 —— 症状就是"这首歌必定无限注销"。
static const NSUInteger kLFMaxLines = 900;
static const NSUInteger kLFMaxTextLength = 160;

+ (LFLyricTrack *)sanitize:(LFLyricTrack *)track {
    if (!track || !track.lines.count) return track;

    NSMutableArray<LFLyricLine *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (LFLyricLine *ly in track.lines) {
        if (ly.text.length > kLFMaxTextLength) {
            ly.text = [ly.text substringToIndex:kLFMaxTextLength];
        }
        // 同一时间点 + 同一文本只保留一条
        NSString *key = [NSString stringWithFormat:@"%ld|%@",
                         (long)(ly.time * 100.0 + 0.5), ly.text ?: @""];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [out addObject:ly];
        if (out.count >= kLFMaxLines) break;
    }
    if (out.count != track.lines.count) track.lines = out;
    return track;
}

+ (NSTimeInterval)timeFromTag:(NSString *)tag {
    // 支持 mm:ss.xx / mm:ss / hh:mm:ss.xx
    NSScanner *sc = [NSScanner scannerWithString:tag];
    double minutes = 0, seconds = 0;
    if (![sc scanDouble:&minutes]) return -1;
    if ([sc scanString:@":" intoString:NULL]) {
        if (![sc scanDouble:&seconds]) return -1;
    }
    return minutes * 60.0 + seconds;
}

+ (LFLyricTrack *)parse:(NSString *)raw {
    if (!raw.length) return nil;
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!s.length) return nil;

    LFLyricTrack *track = nil;
    if ([s hasPrefix:@"<?xml"] || [s containsString:@"<tt"]) {
        track = [self parseTTML:s];
    } else if ([s hasPrefix:@"{"]) {
        // JSON：可能是网易云 YRC / QQ音乐 QRC
        track = [self parseYRC:s];
    } else {
        track = [self parseLRC:s];
    }
    return [self sanitize:track];
}

#pragma mark - LRC

+ (LFLyricTrack *)parseLRC:(NSString *)s {
    NSMutableArray<LFLyricLine *> *lines = [NSMutableArray array];
    // 逐行解析 [mm:ss.xx] 标签
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\[(\\d{1,2}:\\d{1,2}(?:\\.\\d{1,3})?)\\]"
                                                                        options:0 error:nil];
    NSArray *rawLines = [s componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *rawLine in rawLines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!line.length) continue;
        NSArray<NSTextCheckingResult *> *matches = [re matchesInString:line options:0 range:NSMakeRange(0, line.length)];
        if (!matches.count) continue;
        // 提取纯文本（去掉所有时间标签）
        NSMutableString *text = [line mutableCopy];
        for (NSTextCheckingResult *m in [matches reverseObjectEnumerator]) {
            [text deleteCharactersInRange:m.range];
        }
        NSString *plain = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        // 一行歌词不该有 300 字；出现了说明这坨根本不是歌词（常见于把整个 JSON 当成
        // 一行 LRC 丢进来），铺进 UILabel 只会变成几百 KB 的排版垃圾。
        if (plain.length > 300) continue;
        if ([plain hasPrefix:@"{"] || [plain hasPrefix:@"<"]) continue;
        for (NSTextCheckingResult *m in matches) {
            NSString *tag = [line substringWithRange:[m rangeAtIndex:1]];
            NSTimeInterval t = [self timeFromTag:tag];
            if (t < 0) continue;
            LFLyricLine *ly = [LFLyricLine new];
            ly.time = t;
            ly.text = plain;
            [lines addObject:ly];
        }
    }
    if (!lines.count) return nil;
    [lines sortUsingComparator:^NSComparisonResult(LFLyricLine *a, LFLyricLine *b) {
        return a.time < b.time ? NSOrderedAscending : a.time > b.time ? NSOrderedDescending : NSOrderedSame;
    }];
    LFLyricTrack *track = [LFLyricTrack new];
    track.lines = lines;
    return track;
}

#pragma mark - TTML (Apple Music)

+ (LFLyricTrack *)parseTTML:(NSString *)s {
    NSMutableArray<LFLyricLine *> *lines = [NSMutableArray array];
    // <p begin="mm:ss.xxx" end="mm:ss.xxx">text</p>
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"<p\\s+begin=\"(\\d+):(\\d+(?:\\.\\d+)?)\"\\s+end=\"(?:\\d+):(?:\\d+(?:\\.\\d+)?)\"[^>]*>(.*?)</p>"
        options:NSRegularExpressionDotMatchesLineSeparators error:nil];
    NSArray *matches = [re matchesInString:s options:0 range:NSMakeRange(0, s.length)];
    for (NSTextCheckingResult *m in matches) {
        NSString *min = [s substringWithRange:[m rangeAtIndex:1]];
        NSString *sec = [s substringWithRange:[m rangeAtIndex:2]];
        NSTimeInterval t = min.doubleValue * 60.0 + sec.doubleValue;
        NSString *text = [s substringWithRange:[m rangeAtIndex:3]];
        text = [self stripXML:text];
        LFLyricLine *ly = [LFLyricLine new];
        ly.time = t;
        ly.text = text;
        [lines addObject:ly];
    }
    if (!lines.count) return nil;
    [lines sortUsingComparator:^NSComparisonResult(LFLyricLine *a, LFLyricLine *b) {
        return a.time < b.time ? NSOrderedAscending : a.time > b.time ? NSOrderedDescending : NSOrderedSame;
    }];
    LFLyricTrack *track = [LFLyricTrack new];
    track.lines = lines;
    return track;
}

+ (NSString *)stripXML:(NSString *)s {
    NSString *r = [s stringByReplacingOccurrencesOfString:@"<[^>]+>" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, s.length)];
    return [r stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - YRC / QRC (逐字)

+ (LFLyricTrack *)parseYRC:(NSString *)s {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (!json) return [self parseLRC:s];
    NSArray *lyricArr = json[@"lyric"];
    if (![lyricArr isKindOfClass:[NSArray class]]) return [self parseLRC:s];

    NSMutableArray<LFLyricLine *> *lines = [NSMutableArray array];
    for (NSDictionary *item in lyricArr) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSTimeInterval t = [item[@"t"] doubleValue] / 1000.0;
        NSMutableString *text = [NSMutableString string];
        NSMutableArray<LFLyricWord *> *words = [NSMutableArray array];
        NSArray *chars = item[@"c"];
        if ([chars isKindOfClass:[NSArray class]]) {
            for (NSDictionary *c in chars) {
                NSString *ch = c[@"c"];
                if (!ch) continue;
                [text appendString:ch];
                LFLyricWord *w = [LFLyricWord new];
                w.text = ch;
                w.time = [c[@"t"] doubleValue] / 1000.0 - t; // 相对行起始
                w.duration = [c[@"d"] doubleValue] / 1000.0;
                [words addObject:w];
            }
        }
        LFLyricLine *ly = [LFLyricLine new];
        ly.time = t;
        ly.text = text;
        ly.words = words;
        [lines addObject:ly];
    }
    if (!lines.count) return nil;
    [lines sortUsingComparator:^NSComparisonResult(LFLyricLine *a, LFLyricLine *b) {
        return a.time < b.time ? NSOrderedAscending : a.time > b.time ? NSOrderedDescending : NSOrderedSame;
    }];
    LFLyricTrack *track = [LFLyricTrack new];
    track.lines = lines;
    return track;
}

@end
