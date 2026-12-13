#import <UIKit/UIKit.h>

/// 「当前歌词 / 手动配对」页。
///
/// 为什么放在设置里、为什么是二级页：
/// 锁屏上直接弹搜索框会跟长按相机、下拉搜索抢手势（这两个 bug 前面已经踩过一轮），
/// 所以换歌词这种事不放在锁屏上做。设置里点一行进来，能看到这首歌到底用了哪一份、
/// 开头几句长什么样，觉得不对就自己搜一份换上 —— 全程不碰锁屏的触摸逻辑。
@interface LFPNowPlayingController : UIViewController

- (instancetype)init;

@end
