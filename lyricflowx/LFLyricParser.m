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
    // 空行（只有空白/全角空格/零宽字符）会占掉一整行高度，
    // 滚起来就是歌词中间凭空裂开一道缝，而且它也没法点、不该出现在列表里。
    NSMutableCharacterSet *blankSet = [[NSCharacterSet whitespaceAndNewlineCharacterSet] mutableCopy];
    [blankSet addCharactersInString:@"\u3000\u200B\u200C\u200D\uFEFF"];

    for (LFLyricLine *ly in track.lines) {
        if (!ly.text.length) continue;
        NSString *stripped = [ly.text stringByTrimmingCharactersInSet:blankSet];
        if (!stripped.length) continue;                 // 整行都是空白 —— 直接丢掉
        ly.text = stripped;                             // 顺手去掉首尾空白，扫光起点才对得上第一个字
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
    } else if ([self looksLikeTimedWordText:s]) {
        // 网易云 YRC / ytlrc：行首是 [起始ms,时长ms]，后面跟 (字起点ms,字时长ms,0)字
        track = [self parseTimedWordText:s];
    } else {
        track = [self parseLRC:s];
    }
    track = [self sanitize:track];
    [self prepareWordTimings:track];
    return track;
}

+ (void)prepareWordTimings:(LFLyricTrack *)track {
    if (![track isKindOfClass:[LFLyricTrack class]]) return;
    [self synthesizeWordTimings:track];
}

#pragma mark - 逐字时间轴合成

/// 把一行拆成「字形簇」（emoji、组合字符不会被劈成两半）
+ (NSArray<NSString *> *)graphemesOf:(NSString *)s {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if (!s.length) return out;
    [s enumerateSubstringsInRange:NSMakeRange(0, s.length)
                          options:NSStringEnumerationByComposedCharacterSequences
                       usingBlock:^(NSString *sub, NSRange r, NSRange er, BOOL *stop) {
        if (sub.length) [out addObject:sub];
    }];
    return out;
}

/// 逐字时间轴只在 YRC / QRC 这类本身就带逐字时间的源里才有。
/// Apple Music 的 TTML（我们只取到行级 begin/end）和绝大多数第三方源给的都是一句一个
/// 时间戳的 LRC —— 此时 `line.words` 是空的，行内判定 `words.count > 1` 永远不成立，
/// 于是「卡拉OK 扫光」开关打开也整首没有效果。
///
/// 这里按行的时长均分给每个字，自己造一份词级时间轴：
/// 扫光速度 = 这一句唱完的速度，虽然没有真正的逐字对齐，但视觉上是连续推进的，
/// 与 1.4.1 的行为一致。
+ (void)synthesizeWordTimings:(LFLyricTrack *)track {
    NSArray<LFLyricLine *> *lines = track.lines;
    NSUInteger n = lines.count;
    if (!n) return;

    for (NSUInteger i = 0; i < n; i++) {
        LFLyricLine *ly = lines[i];
        if (ly.words.count > 1) continue;          // 源里本来就有逐字时间，原样用
        if (!ly.text.length) continue;

        NSTimeInterval dur;
        if (i + 1 < n) {
            dur = lines[i + 1].time - ly.time;
        } else {
            dur = (NSTimeInterval)ly.text.length * 0.26;   // 最后一行没有下一句，按字数估
        }
        if (!isfinite(dur) || dur < 0.4) dur = 0.4;
        if (dur > 10.0) dur = 10.0;   // 长间奏别让扫光慢慢爬十几秒

        NSArray<NSString *> *gs = [self graphemesOf:ly.text];
        NSUInteger total = gs.count;
        if (total < 2) continue;

        // 超长行合并成块，避免一次造出几百个对象
        NSUInteger chunk = (total + 79) / 80;
        if (chunk < 1) chunk = 1;
        NSUInteger units = (total + chunk - 1) / chunk;
        NSTimeInterval step = dur / (NSTimeInterval)units;

        NSMutableArray<LFLyricWord *> *words = [NSMutableArray arrayWithCapacity:units];
        NSUInteger idx = 0;
        for (NSUInteger u = 0; u < units; u++) {
            NSMutableString *seg = [NSMutableString string];
            for (NSUInteger k = 0; k < chunk && idx < total; k++, idx++) {
                [seg appendString:gs[idx]];
            }
            if (!seg.length) break;
            LFLyricWord *w = [LFLyricWord new];
            w.text = seg;
            w.time = step * (NSTimeInterval)u;
            w.duration = step;
            [words addObject:w];
        }
        if (words.count > 1) {
            ly.words = words;
            ly.wordsSynthesized = YES;
        }
    }
}


#pragma mark - YRC / 逐字翻译文本（[start,dur](wStart,wDur,flag)字）

+ (NSString *)decodeEntities:(NSString *)s {
    if (!s.length) return @"";
    if ([s rangeOfString:@"&"].location == NSNotFound) return s;
    NSMutableString *r = [s mutableCopy];
    [r replaceOccurrencesOfString:@"&amp;"  withString:@"&"  options:0 range:NSMakeRange(0, r.length)];
    [r replaceOccurrencesOfString:@"&lt;"   withString:@"<"  options:0 range:NSMakeRange(0, r.length)];
    [r replaceOccurrencesOfString:@"&gt;"   withString:@">"  options:0 range:NSMakeRange(0, r.length)];
    [r replaceOccurrencesOfString:@"&quot;" withString:@"\"" options:0 range:NSMakeRange(0, r.length)];
    [r replaceOccurrencesOfString:@"&apos;" withString:@"'"  options:0 range:NSMakeRange(0, r.length)];
    [r replaceOccurrencesOfString:@"&#39;"  withString:@"'"  options:0 range:NSMakeRange(0, r.length)];
    return r;
}

+ (BOOL)looksLikeTimedWordText:(NSString *)raw {
    if (raw.length < 8) return NO;
    static NSRegularExpression *re = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"(?m)^[ \t]*\\[\\d{1,8},\\d{1,8}\\]"
                                                       options:0 error:nil];
    });
    return [re firstMatchInString:raw options:0 range:NSMakeRange(0, raw.length)] != nil;
}

/// 「作词：某某」这类制作信息行。YRC 里常混在 [0,0] 行里，铺出来会占掉锁屏一行歌词。
+ (BOOL)isCreditText:(NSString *)t {
    if (t.length == 0 || t.length > 40) return NO;
    if ([t rangeOfString:@":"].location == NSNotFound && [t rangeOfString:@"："].location == NSNotFound) return NO;
    static NSArray<NSString *> *kP = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kP = @[@"作词", @"作曲", @"编曲", @"填词", @"词", @"曲", @"制作", @"监制", @"混音", @"母带",
               @"录音", @"配唱", @"和声", @"吉他", @"贝斯", @"鼓", @"键盘", @"弦乐", @"出品", @"发行",
               @"企划", @"统筹", @"宣传", @"封面", @"OP", @"SP", @"Produced", @"Written", @"Composed",
               @"Arranged", @"Mixed", @"Mastered", @"Lyrics", @"Music"];
    });
    for (NSString *p in kP) {
        if ([t hasPrefix:p]) return YES;
    }
    return NO;
}

+ (LFLyricTrack *)parseTimedWordText:(NSString *)s {
    if (!s.length) return nil;
    NSRegularExpression *lineRe = [NSRegularExpression regularExpressionWithPattern:@"^\\[(\\d{1,8}),(\\d{1,8})\\](.*)$"
                                                                           options:0 error:nil];
    NSRegularExpression *wordRe = [NSRegularExpression regularExpressionWithPattern:@"\\((\\d{1,8}),(\\d{1,8}),\\d+\\)([^\\(]*)"
                                                                           options:0 error:nil];

    NSMutableArray<LFLyricLine *> *lines = [NSMutableArray array];
    for (NSString *rawLine in [s componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!line.length || [line hasPrefix:@"{"]) continue;
        NSTextCheckingResult *lm = [lineRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (!lm) continue;

        double startMs = [[line substringWithRange:[lm rangeAtIndex:1]] doubleValue];
        double durMs   = [[line substringWithRange:[lm rangeAtIndex:2]] doubleValue];
        double startS  = startMs / 1000.0;
        if (!isfinite(startS) || startS < 0 || startS > 36000) continue;
        NSString *body = [line substringWithRange:[lm rangeAtIndex:3]];

        NSArray<NSTextCheckingResult *> *wms = [wordRe matchesInString:body options:0 range:NSMakeRange(0, body.length)];
        NSMutableString *text = [NSMutableString string];
        NSMutableArray<LFLyricWord *> *words = [NSMutableArray arrayWithCapacity:wms.count];
        for (NSTextCheckingResult *wm in wms) {
            double ws = [[body substringWithRange:[wm rangeAtIndex:1]] doubleValue];
            double wd = [[body substringWithRange:[wm rangeAtIndex:2]] doubleValue];
            NSString *wt = [self decodeEntities:[body substringWithRange:[wm rangeAtIndex:3]]];
            if (!wt.length) continue;
            LFLyricWord *w = [LFLyricWord new];
            w.text = wt;
            // 源里是绝对毫秒，我们这一层的 words.time 一律是「相对本行起点」
            w.time = MAX(0.0, (ws - startMs) / 1000.0);
            w.duration = MAX(0.04, wd / 1000.0);
            [words addObject:w];
            [text appendString:wt];
        }
        if (!wms.count) {
            // 有些 ytlrc 行没有逐字括号，只有 [start,dur] 纯文本
            [text appendString:[self decodeEntities:body]];
        }
        NSString *plain = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!plain.length || plain.length > 300) continue;
        if ([plain hasPrefix:@"{"] || [plain hasPrefix:@"<"]) continue;
        if ([self isCreditText:plain]) continue;

        LFLyricLine *ly = [LFLyricLine new];
        ly.time = startS;
        ly.text = plain;
        if (words.count > 1) ly.words = words;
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
