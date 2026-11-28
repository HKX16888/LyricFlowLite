#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 由封面提取的配色（对应 1.4.1 的 ColorFlow / LFThemePalette）
@interface LFPalette : NSObject

@property (nonatomic, strong) UIColor *activeColor;        // 当前行已唱 / 高亮
@property (nonatomic, strong) UIColor *inactiveColor;      // 当前行未唱、非当前行
@property (nonatomic, strong) UIColor *translationColor;   // 翻译
@property (nonatomic, strong) UIColor *glowColor;

+ (instancetype)defaultPalette;

/// 从封面图数据提取主色；失败返回 nil
+ (nullable instancetype)paletteFromArtworkData:(nullable NSData *)data;

@end

NS_ASSUME_NONNULL_END
