#import <UIKit/UIKit.h>
#import "LFLyricParser.h"

NS_ASSUME_NONNULL_BEGIN

@class LFLockScreenOverlay;

@protocol LFLockScreenOverlayDelegate <NSObject>
/// 长按偏移调整，offset 为新的绝对偏移值（秒）
- (void)overlay:(LFLockScreenOverlay *)overlay didChangeOffsetTo:(NSTimeInterval)offset;
/// 重置偏移
- (void)overlayDidResetOffset:(LFLockScreenOverlay *)overlay;
@end

/// 锁屏歌词悬浮层（轻量，无 Metal 重特效，纯 CALayer/UIKit 动画）
@interface LFLockScreenOverlay : UIView

@property (nonatomic, weak, nullable) id<LFLockScreenOverlayDelegate> delegate;

/// 当前曲目的歌词偏移量（秒），由上层同步、HUD 展示用
@property (nonatomic) NSTimeInterval currentOffset;

/// 设置当前歌词
- (void)setLyricTrack:(nullable LFLyricTrack *)track;

/// 更新播放进度（传入的是未加偏移的 elapsedTime，内部会叠加偏好偏移）
- (void)updateAtTime:(NSTimeInterval)time;

/// 播放/暂停状态
- (void)setPlaying:(BOOL)playing;

/// 清空并隐藏（真正停止播放时）
- (void)clear;

/// 仅隐藏（锁屏离开时），保留歌词数据，亮屏可立即恢复
- (void)hide;

/// 若已有歌词数据，恢复显示（亮屏时调用）
- (void)show;

@end

NS_ASSUME_NONNULL_END
