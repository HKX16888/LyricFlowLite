#import <UIKit/UIKit.h>
#import "LFLyricParser.h"
#import "LFPalette.h"
#import "LFPreferences.h"

NS_ASSUME_NONNULL_BEGIN

/// 单行歌词（对应 1.4.1 的 LFLyricRowView）
/// 结构：baseLabel（暗色整行）+ sweepLabel（亮色，卡拉OK 用 mask 从左往右揭开）+ translationLabel
@interface LFLyricRow : UIView

@property (nonatomic, strong, readonly) LFLyricLine *line;
@property (nonatomic) NSInteger rowIndex;
@property (nonatomic) CGFloat rowHeight;

- (instancetype)initWithLine:(LFLyricLine *)line rowIndex:(NSInteger)rowIndex;

/// 排版：返回本行高度（与 1.4.1 同一套数值：inset 26/24、行距 10/7、字号 24.5/24/20.5）
- (CGFloat)layoutForWidth:(CGFloat)width
                     mode:(NSInteger)mode
                    prefs:(LFPreferences *)prefs
                  palette:(LFPalette *)palette;

- (void)applyPalette:(LFPalette *)palette mode:(NSInteger)mode prefs:(LFPreferences *)prefs;

/// 距离当前行多少行：0 为当前行。透明度/缩放/景深模糊按 1.4.1 的衰减表走
- (void)updateDistance:(NSInteger)distance
                  mode:(NSInteger)mode
                 prefs:(LFPreferences *)prefs
              animated:(BOOL)animated;

/// 同上，但由调用方决定这一行要不要按「当前行」上色。
/// 用户手动翻歌词时，屏幕中心行距离是 0、景深该最清楚，但它并不是正在唱的那句，
/// highlight 传 NO 就不会闪出高光色和翻译。
- (void)updateDistance:(NSInteger)distance
                  mode:(NSInteger)mode
                 prefs:(LFPreferences *)prefs
              animated:(BOOL)animated
             highlight:(BOOL)highlight;

/// 卡拉OK：progress 0~1 为本行已唱比例
- (void)updateKaraokeProgress:(CGFloat)progress
                       active:(BOOL)active
                         mode:(NSInteger)mode
                        prefs:(LFPreferences *)prefs;

/// 卡拉OK：直接用「本行内的相对时间」驱动（内部按逐字时间换算进度）
- (void)updateKaraokeAtTime:(NSTimeInterval)rowTime
                     active:(BOOL)active
                       mode:(NSInteger)mode
                      prefs:(LFPreferences *)prefs;

/// 当前行是否为卡拉OK 激活态（用于点击行跳转时取时间）
- (BOOL)isActiveStyle;

/// 丢掉「上次已应用的透明度/缩放」缓存，下一次 updateDistance 必定重刷
- (void)invalidateDistanceCache;

/// 远离当前行时彻底「收起来」：透明 + 释放高斯模糊滤镜（CAFilter 很贵，
/// 一首 500 行的歌全挂着滤镜会把 SpringBoard 内存和 GPU 一起拖死）。
- (void)setCollapsed:(BOOL)collapsed;

@end

NS_ASSUME_NONNULL_END
