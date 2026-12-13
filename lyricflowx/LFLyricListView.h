#import <UIKit/UIKit.h>
#import "LFLyricParser.h"
#import "LFPalette.h"

NS_ASSUME_NONNULL_BEGIN

@class LFLyricListView;

@protocol LFLyricListViewDelegate <NSObject>
- (void)lyricListView:(LFLyricListView *)view didChangeOffsetTo:(NSTimeInterval)offset;
- (void)lyricListViewDidResetOffset:(LFLyricListView *)view;
- (void)lyricListView:(LFLyricListView *)view didSelectLineAtTime:(NSTimeInterval)time;
- (void)lyricListView:(LFLyricListView *)view didChangeStyleTo:(NSInteger)mode;
@end

/// 锁屏歌词列表（对应 1.4.1 的 lyricsStageContainer + lyricsScrollView + LFLyricRowView）
/// 只做歌词：不隐藏/不压制系统 Now Playing，播放器完全交给 iOS 原生
@interface LFLyricListView : UIView

@property (nonatomic, weak, nullable) id<LFLyricListViewDelegate> delegate;
@property (nonatomic) NSTimeInterval currentOffset;
@property (nonatomic, strong, nullable) LFPalette *palette;

/// 锁屏本体现在是不是真的在屏上。默认 YES。
/// 从锁屏长按相机、解锁、全屏应用时置 NO —— 这时候 reassertVisibility 不许再把歌词
/// 「救」回来，否则画面会浮在相机取景框上面（还点得着，很怪）。
@property (nonatomic) BOOL lockScreenPresented;

- (void)setLyricTrack:(nullable LFLyricTrack *)track;

/// time 为「已叠加偏移」的播放时间
- (void)updateAtTime:(NSTimeInterval)time;

/// 是否已经有解析好的歌词（用于失败重试判断）
- (BOOL)hasLyrics;

/// 在已铺好的歌词里找「和这段文字是同一句」的那一行，返回它的起始时间。
/// 用于国产 App 把当前歌词写进 Now Playing 标题的场景 —— 标题每换一句，
/// 就把它当成一次「精确到行」的进度上报，比它自己上报的 elapsed 可信得多。
/// nearTime 用来消歧（副歌会重复，取离当前进度最近的那一处）。
- (NSTimeInterval)timeForLineMatchingText:(nullable NSString *)text
                                 nearTime:(NSTimeInterval)nearTime
                                    found:(nullable BOOL *)found;
- (void)setPlaying:(BOOL)playing;

/// 偏好改了（模式/字号/翻译/模糊）后调用，重排并回到当前行
- (void)refreshStyle;

- (void)clear;
- (void)hide;
- (void)show;

/// 周期性「重新声明」自己该是可见的（对应 1.4.1 的 updateReassertTimer）。
/// 锁屏层级随时会被系统重建、被别的插件压制，歌单一过 30 秒就容易出现
/// 「视图还在、画面没了」，所以每隔 0.5 秒强制把可见状态推回去。
- (void)reassertVisibility;

/// 底部一句话提示（切样式、取词失败等）
- (void)showToast:(NSString *)text;

@end

NS_ASSUME_NONNULL_END
