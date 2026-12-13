#import <Foundation/Foundation.h>
#import "LFLyricParser.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^LFLyricFetchCompletion)(LFLyricTrack * _Nullable track, NSError * _Nullable error);
/// 候选列表（手动配对用）：每条是 source / title / artist / duration / ident / lrc(可选) 的字典
typedef void (^LFCandidateListHandler)(NSArray<NSDictionary *> *candidates);
typedef void (^LFCandidateTrackHandler)(LFLyricTrack * _Nullable track, NSError * _Nullable error);

/// 歌词获取器：手动配对 → 本地缓存 → 三源搜索（LRCLIB / 网易云 / QQ音乐），支持繁转简搜索
@interface LFLyricFetcher : NSObject

+ (instancetype)shared;

/// 主入口：按曲目信息获取歌词（含手动配对与缓存）
- (void)fetchLyricsForTitle:(NSString *)title
                     artist:(NSString *)artist
                   duration:(NSTimeInterval)duration
                 completion:(LFLyricFetchCompletion)completion;

/// 繁体中文 → 简体中文（CFStringTransform / ICU）
+ (NSString *)simplifiedString:(NSString *)string;

/// 判断字符串是否含繁体字
+ (BOOL)containsTraditionalChinese:(NSString *)string;

#pragma mark - 手动配对

/// 曲目键。缓存、手动配对、设置面板三处必须用同一个拼法，否则「配了不生效」。
+ (NSString *)trackKeyForTitle:(NSString *)title artist:(NSString *)artist;

/// 全部手动配对：key → {track: 序列化后的歌词, from: 来源, title/artist, time}
+ (NSDictionary<NSString *, NSDictionary *> *)overrides;
/// 某一首的手动配对（没有则 nil）
+ (nullable NSDictionary *)overrideForTrackKey:(NSString *)key;
/// 存一份手动配对（会同时清掉这首歌的自动缓存）
+ (BOOL)saveOverrideTrack:(LFLyricTrack *)track
                     from:(NSString *)from
               forTrackKey:(NSString *)key
                    title:(NSString *)title
                   artist:(NSString *)artist;
/// 删掉某一首的手动配对
+ (BOOL)removeOverrideForTrackKey:(NSString *)key;

/// 歌词 ←→ 字典（手动配对落盘用；带上翻译，双语不会丢）
+ (nullable NSDictionary *)dictionaryForTrack:(LFLyricTrack *)track;
+ (nullable LFLyricTrack *)trackFromDictionary:(NSDictionary *)dict;

/// 清掉某首歌的自动缓存（下次取词重新联网），并清内存缓存
- (void)removeCacheForTitle:(NSString *)title artist:(NSString *)artist;
+ (void)clearMemoryCache;

#pragma mark - 当前匹配记录（插件写、设置读）

/// 插件每次取词完写一条：这是哪首歌、用的是哪一份、第一句是什么
+ (void)recordNowPlaying:(NSDictionary *)record;
+ (nullable NSDictionary *)nowPlayingRecord;

#pragma mark - 候选搜索（设置里的手动配对页）

/// 三个源并发搜，汇总成候选列表（各家最多几条，带来源和时长，方便挑对的那份）
- (void)searchCandidatesForTitle:(NSString *)title
                          artist:(NSString *)artist
                      completion:(LFCandidateListHandler)completion;

/// 取某一条候选的完整歌词（网易云 / QQ 需要再请求一次，LRCLIB 直接带回来）
- (void)fetchTrackForCandidate:(NSDictionary *)candidate
                    completion:(LFCandidateTrackHandler)completion;

@end

NS_ASSUME_NONNULL_END
