#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 偏好管理：读取 com.danny.lyricflowlite.plist
@interface LFPreferences : NSObject

+ (instancetype)shared;

/// 总开关（锁屏歌词是否显示）
@property (nonatomic, readonly) BOOL enabled;

/// 长按歌词偏移功能开关（用户要求的独立开关）
@property (nonatomic, readonly) BOOL longPressOffsetEnabled;

/// 显示双语翻译
@property (nonatomic, readonly) BOOL showTranslation;

/// 逐字卡拉OK扫光（有逐字时间轴时）
@property (nonatomic, readonly) BOOL karaokeEnabled;

/// 歌词主字号
@property (nonatomic, readonly) CGFloat fontSize;

/// 当前播放行的偏移量（秒），按曲目 key 存储
- (NSTimeInterval)offsetForTrackKey:(NSString *)trackKey;
- (void)setOffset:(NSTimeInterval)offset forTrackKey:(NSString *)trackKey;

/// 偏好变化时广播（供各视图刷新）
@property (nonatomic, copy, nullable) void (^onChange)(void);

@end

/// 偏好变化通知名
extern NSString * const LFPreferencesDidChangeNotification;

NS_ASSUME_NONNULL_END
