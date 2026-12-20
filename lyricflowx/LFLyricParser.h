#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 单个逐字片段（卡拉OK用）
@interface LFLyricWord : NSObject
@property (nonatomic) NSTimeInterval time;   // 相对该行的起始时间（秒）
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic, copy) NSString *text;
@end

/// 一行歌词
@interface LFLyricLine : NSObject
@property (nonatomic) NSTimeInterval time;      // 绝对起始时间（秒）
@property (nonatomic, copy) NSString *text;     // 本行文本（已去掉逐字标记）
@property (nonatomic, copy, nullable) NSString *translation; // 翻译
@property (nonatomic, copy) NSArray<LFLyricWord *> *words;   // 逐字时间轴（可为空）
/// words 是「按行时长均分」造出来的（源里只有行级时间戳），不是曲库给的逐字时间。
/// 手动配对把歌词存成 plist 时靠它决定要不要存逐字表：造出来的不必存，
/// 还原后照行时间重算一遍一模一样；真逐字（QRC/YRC）才值得落盘。
@property (nonatomic) BOOL wordsSynthesized;
@end

/// 整首歌词
@interface LFLyricTrack : NSObject
@property (nonatomic, copy) NSArray<LFLyricLine *> *lines;

/// 这份歌词是哪来的：LRCLIB / 网易云 / QQ音乐 / 本地缓存 / 手动配对。
/// 只在「取词」这一层填，解析器本身不碰 —— 它不知道也不该知道来源。
@property (nonatomic, copy, nullable) NSString *sourceName;
/// 曲库里那份歌词自己的歌名/歌手。上报的歌名和曲库写法常常不一样，
/// 设置里的「当前匹配」靠这两项让用户一眼看出是不是配错了歌。
@property (nonatomic, copy, nullable) NSString *sourceTitle;
@property (nonatomic, copy, nullable) NSString *sourceArtist;

/// 给定播放时间，返回当前应高亮的行下标（无匹配返回 NSNotFound）
- (NSInteger)indexForTime:(NSTimeInterval)t;
@end

/// 歌词解析器：自动识别 LRC / TTML / YRC / QRC / 纯文本
@interface LFLyricParser : NSObject

/// 主入口：从任意歌词字符串解析（自动识别格式）
+ (nullable LFLyricTrack *)parse:(NSString *)raw;

/// 把 "mm:ss.xx" 或 "mm:ss" 解析成秒
+ (NSTimeInterval)timeFromTag:(NSString *)tag;

/// 网易云 YRC / 逐字翻译这类「[起始ms,时长ms](字起点ms,字时长ms,0)字」文本格式。
/// 它跟 JSON 版 QRC 不是一回事：行首是毫秒对，没有冒号。
+ (BOOL)looksLikeTimedWordText:(NSString *)raw;
+ (nullable LFLyricTrack *)parseTimedWordText:(NSString *)raw;

/// 给一行级时间戳的歌词补一份逐字时间轴（已有真逐字的行不动）。
/// 从 plist / 缓存之类的「只剩行时间」的副本还原时必须再过一遍，
/// 否则 words 是空的，卡拉OK 扫光判定 words.count > 1 永远不成立 —— 整首不扫。
+ (void)prepareWordTimings:(LFLyricTrack *)track;

@end

NS_ASSUME_NONNULL_END
