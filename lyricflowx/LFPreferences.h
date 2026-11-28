#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 偏好（域：com.danny.lyricflowx）
@interface LFPreferences : NSObject

+ (instancetype)shared;

/// 总开关
@property (nonatomic, readonly) BOOL enabled;

/// 歌词排版：1 经典居中 / 2 对唱左对齐 / 3 紧凑居中
@property (nonatomic, readonly) NSInteger displayMode;

@property (nonatomic, readonly) BOOL showTranslation;
@property (nonatomic, readonly) BOOL karaokeWordSweep;
@property (nonatomic, readonly) BOOL depthBlurEnabled;
/// 歌词颜色跟随封面取色（默认 NO：一律纯白，不会每首歌变色）
@property (nonatomic, readonly) BOOL followArtworkColor;
@property (nonatomic, readonly) BOOL duetRightAlign;
@property (nonatomic, readonly) BOOL tapLineToSeek;
@property (nonatomic, readonly) BOOL longPressOffsetEnabled;

/// 字号倍数（0.8 ~ 1.4，默认 1.0）
@property (nonatomic, readonly) CGFloat lyricFontScale;

/// 按曲目保存的偏移（秒）
- (NSTimeInterval)offsetForTrackKey:(NSString *)trackKey;
- (void)setOffset:(NSTimeInterval)offset forTrackKey:(NSString *)trackKey;

/// 模式切换后写回（左右滑动切样式时用）
- (void)setDisplayModeValue:(NSInteger)mode;

@property (nonatomic, copy, nullable) void (^onChange)(void);

@end

extern NSString * const LFPreferencesDidChangeNotification;

NS_ASSUME_NONNULL_END
