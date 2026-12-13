#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 偏好管理。
/// 注意：域必须是 com.danny.lyricflowx —— 设置面板（Root.plist 里的 defaults）写的就是这个，
/// 早先代码读的是 com.danny.lyricflowlite，两边对不上，导致「改了设置完全没反应」。
@interface LFPreferences : NSObject

+ (instancetype)shared;

/// 总开关（锁屏歌词是否显示）
@property (nonatomic, readonly) BOOL enabled;

/// 排版模式：1 居中景深模糊 / 2 左对齐卡拉OK双语 / 3 ColorFlow 封面自适应
@property (nonatomic, readonly) NSInteger displayMode;
/// 单指左右滑切样式时写回（会持久化并广播刷新）
- (void)setDisplayModeValue:(NSInteger)mode;

/// 非当前行高斯景深模糊
@property (nonatomic, readonly) BOOL depthBlurEnabled;

/// 逐字卡拉OK扫光
@property (nonatomic, readonly) BOOL karaokeWordSweep;

/// 显示双语翻译 / 副歌词
@property (nonatomic, readonly) BOOL showTranslation;

/// 对唱副声部自动右对齐
@property (nonatomic, readonly) BOOL duetRightAlign;

/// 点击任意歌词行跳转进度
@property (nonatomic, readonly) BOOL tapLineToSeek;

/// 长按上下拖动调歌词偏移
@property (nonatomic, readonly) BOOL longPressOffsetEnabled;

/// 歌词颜色跟随封面取色（关闭 = 一律纯白）
@property (nonatomic, readonly) BOOL followArtworkColor;

/// 优先使用播放器上报的歌词行。
/// 网易云 / QQ 音乐这类国产 App 接入系统播放器后，常常把「当前这一句歌词」
/// 写进 Now Playing 的标题里循环变化。开启时把它当作「当前行」来对齐，
/// 拿不到现成歌词时还会用这些行自己搭一条时间轴（不走网络）。
@property (nonatomic, readonly) BOOL preferPlayerLyricLines;

/// 字号倍数（0.8 ~ 1.4）
@property (nonatomic, readonly) CGFloat lyricFontScale;

/// 歌词整体上下偏移（pt，负=上移，正=下移，范围 -200 ~ 200）
@property (nonatomic, readonly) CGFloat lyricVerticalOffset;

/// 手动滑动歌词后，等多少秒才恢复自动跟随（0.5 ~ 15）
@property (nonatomic, readonly) NSTimeInterval resumeDelaySeconds;

/// 歌词可触区的下边界，占屏幕高度的比例（0.45 ~ 0.75，默认 0.63）。
/// 这条线以下只显示、不接收触摸 —— 用来刚好卡住锁屏播放器卡片的边缘，
/// 免得点封面、进度条也跳歌。不同机型播放器高度不同，所以做成可调。
@property (nonatomic, readonly) CGFloat touchBottomRatio;

/// 歌词整体不透明度（0.2 ~ 1.0，默认 1.0）。乘在每一行自己的透明度之上，
/// 用来做「半透明歌词」，让锁屏壁纸透出来。
@property (nonatomic, readonly) CGFloat lyricOpacity;

/// 行间额外空隙（pt，-10 ~ 20，默认 0，正=更松）。
/// 加在每行原有的上下留白上，摊到相邻两行之间，等于「行距」。
@property (nonatomic, readonly) CGFloat lyricLineSpacing;

/// 歌词字体族：0 = 系统（SF Pro）/ 1 = 苹方 / 2 = 宋体 / 3 = 楷体 / 4 = 圆体。
/// 存整数而不是字体名，是为了避开 PSSliderCell 那种「值类型对不上就不生效」的坑；
/// 名称映射集中在下面的 lyricFontOfSize:weight: 里，系统里没有的字体自动逐级降级。
@property (nonatomic, readonly) NSInteger lyricFontFamily;

/// 歌词字重：300 细 / 400 常规 / 500 中等 / 600 半粗 / 700 粗（默认 600）。
/// 只有「系统」字体支持任意字重；中文字体各家族的档位有限，
/// 取不到时会向细的一侧找最近的档，再不行才退回系统字体。
@property (nonatomic, readonly) NSInteger lyricFontWeight;

/// 按当前字体设置创建歌词字体。
/// 主歌词传 prefs.lyricFontWeight，翻译行传比它细一档的值（调用方自己算）。
/// 任何一步取不到都会退回系统字体，绝不会返回 nil。
+ (UIFont *)lyricFontOfSize:(CGFloat)size weight:(CGFloat)weight;

/// 歌词主字号（基准 22pt × 倍数）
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
