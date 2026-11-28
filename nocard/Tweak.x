#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <dispatch/dispatch.h>

// ============================================================
//  LyricFlowNoCard
//  给「原版 LyricFlow 1.4.1」当外挂：不动它一个字节，只做两件事
//   1) 把插件自带的那张播放器卡片隐藏（帧还在，所以歌词位置不变）
//   2) 不再让插件去隐藏系统原生 Now Playing（底部那个位置让给苹果播放器）
//   3) 顺手停掉 1.4.1 的「1.6 秒后清空歌曲」，修网易云/酷狗歌词两秒消失
//  全部走运行时消息拦截，出问题卸掉这个插件就完全恢复原样。
// ============================================================

static BOOL LFInstalled = NO;

// 什么都不做的空实现：用来顶掉"隐藏系统播放器"那一串函数
static void LFNoopImp(void) { }

// 安全地取属性（getter 不存在就返回 nil）
static id LFGet(id obj, NSString *name) {
	if (!obj) return nil;
	SEL s = NSSelectorFromString(name);
	if (!s) return nil;
	if (![obj respondsToSelector:s]) return nil;
	return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

// 只在状态真的变了才改，避免触发无意义的 layout 循环
static void LFHide(id card) {
	if (!card) return;
	if (![card isKindOfClass:[UIView class]]) return;
	UIView *v = (UIView *)card;
	if (!v.hidden) v.hidden = YES;
	if (v.alpha < 1.0) v.alpha = 1.0;
}

// ---------- 1. 卡片：建好之后立刻隐藏 ----------
static void (*orig_buildPlayerCard)(id, SEL);
static void rep_buildPlayerCard(id self, SEL _cmd) {
	if (orig_buildPlayerCard) orig_buildPlayerCard(self, _cmd);
	LFHide(LFGet(self, @"playerCard"));
}

// 切显示模式时再兜一次（有些模式会重新 setCompactLayout）
static void (*orig_applyVisibleMode)(id, SEL, BOOL);
static void rep_applyVisibleMode(id self, SEL _cmd, BOOL animated) {
	if (orig_applyVisibleMode) orig_applyVisibleMode(self, _cmd, animated);
	LFHide(LFGet(self, @"playerCard"));
}

// 卡片自己刷新数据时也兜一次
static void (*orig_updateWithTrack)(id, SEL, id, id, BOOL, BOOL, BOOL);
static void rep_updateWithTrack(id self, SEL _cmd, id track, id palette,
                                BOOL lyricsOpen, BOOL liked, BOOL likeSupported) {
	if (orig_updateWithTrack)
		orig_updateWithTrack(self, _cmd, track, palette, lyricsOpen, liked, likeSupported);
	LFHide(self);
}

// ---------- 安装 ----------
static BOOL LFInstall(void) {
	if (LFInstalled) return YES;

	Class card    = objc_getClass("LFPlayerCardView");
	Class coord   = objc_getClass("LFLockScreenCoordinator");
	Class overlay = objc_getClass("LFLockScreenOverlayView");
	Class engine  = objc_getClass("LFMediaEngine");

	if (!card || !coord || !overlay || !engine) return NO;

	// 1) 隐藏插件自己的播放器卡片
	MSHookMessageEx(overlay, NSSelectorFromString(@"buildPlayerCard"),
	                (IMP)&rep_buildPlayerCard, (IMP *)&orig_buildPlayerCard);
	MSHookMessageEx(overlay, NSSelectorFromString(@"applyVisibleModeAnimated:"),
	                (IMP)&rep_applyVisibleMode, (IMP *)&orig_applyVisibleMode);
	MSHookMessageEx(card, NSSelectorFromString(@"updateWithTrack:palette:lyricsOpen:liked:likeSupported:"),
	                (IMP)&rep_updateWithTrack, (IMP *)&orig_updateWithTrack);

	// 2) 让系统原生 Now Playing 留在锁屏上
	MSHookMessageEx(coord, NSSelectorFromString(@"sweepNativeMediaInView:csView:depth:"),
	                (IMP)&LFNoopImp, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressMediaDescendantsInView:depth:"),
	                (IMP)&LFNoopImp, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressPlatterChainFromView:"),
	                (IMP)&LFNoopImp, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressMediaViewAndEnclosingPlatter:"),
	                (IMP)&LFNoopImp, NULL);

	// 3) 修「歌词两秒后消失」：1.4.1 里这个 1.6 秒延时清空是元凶
	MSHookMessageEx(engine, NSSelectorFromString(@"scheduleDeferredTrackClear"),
	                (IMP)&LFNoopImp, NULL);

	LFInstalled = YES;
	return YES;
}

static void LFAttemptInstall(int left);

static void LFAttemptInstall(int left) {
	if (LFInstall()) return;
	if (left <= 0) return;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		LFAttemptInstall(left - 1);
	});
}

__attribute__((constructor)) static void LFInit(void) {
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		LFAttemptInstall(75);   // 最多等 15 秒，等 LyricFlow.dylib 的类注册完
	});
}
