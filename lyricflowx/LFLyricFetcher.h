#import <Foundation/Foundation.h>
#import "LFLyricParser.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^LFLyricFetchCompletion)(LFLyricTrack * _Nullable track, NSError * _Nullable error);

/// 歌词获取器：本地缓存 → 三源搜索（LRCLIB / 网易云 / QQ音乐），支持繁转简搜索
@interface LFLyricFetcher : NSObject

+ (instancetype)shared;

/// 主入口：按曲目信息获取歌词（含缓存）
- (void)fetchLyricsForTitle:(NSString *)title
                     artist:(NSString *)artist
                   duration:(NSTimeInterval)duration
                 completion:(LFLyricFetchCompletion)completion;

/// 繁体中文 → 简体中文（CFStringTransform / ICU）
+ (NSString *)simplifiedString:(NSString *)string;

/// 判断字符串是否含繁体字
+ (BOOL)containsTraditionalChinese:(NSString *)string;

/// 清掉内存里的歌词缓存（设置里「清除歌词缓存」用；磁盘那份由设置进程删）
- (void)clearMemoryCache;

@end

NS_ASSUME_NONNULL_END
