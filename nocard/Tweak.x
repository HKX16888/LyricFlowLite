#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <stdarg.h>

// ============================================================
//  LyricFlowNoCard 1.2.0
//  目标：LyricFlow 1.4.1 全部功能保留，只去掉它自己的播放器卡片，
//        底部换成 iOS 原生 Now Playing 播放器。
//
//  v1.2.0 相对 1.1.0 的关键修正（1.1.0 为什么"没用 + 掉功能"）：
//   1) 1.1.0 把有返回值的函数用 void 空实现替换，调用方拿到的 x0 是
//      上一个函数留下的垃圾值 → 插件内部判断错乱 → "功能没了"。
//      本版所有空实现都显式 return 0。
//   2) 1.1.0 拦的是 sweep/suppress 这几个"入口"，但插件真正动手压
//      alpha / hidden 的是 applySuppression:toView:collapseHeight:。
//      而且插件有 updateReassertTimer 会周期性地重新压一遍，
//      所以拦入口没用，必须拦到最底层那个执行函数。
//      → 本版直接 hook applySuppression / suppressExactView，
//        遇到系统播放器子树就跳过，其他视图（背景折叠）照常。
//   3) 卡片改成 removeFromSuperview（hidden 会被 layout 重置回来）。
//        卡片对象仍然存活，preferredHeight 仍返回 148 / 92，
//        所以歌词布局、留白与 1.4.1 完全一致。
// ============================================================

static BOOL LFInstalled = NO;

// ---------------- 日志 ----------------
static void LFLog(NSString *fmt, ...) {
	va_list ap;
	va_start(ap, fmt);
	NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
	va_end(ap);
	NSString *line = [s stringByAppendingString:@"\n"];
	NSString *path = @"/var/mobile/LFNC.log";
	NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
	NSFileManager *fm = [NSFileManager defaultManager];
	if (![fm fileExistsAtPath:path]) {
		[d writeToFile:path atomically:YES];
		return;
	}
	NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
	if (!fh) return;
	@try { [fh seekToEndOfFile]; [fh writeData:d]; }
	@catch (__unused NSException *e) { }
	[fh closeFile];
}

// ---------------- 系统播放器识别 ----------------
static BOOL LFIsMediaChain(id v) {
	if (!v || ![v isKindOfClass:[UIView class]]) return NO;
	UIView *p = (UIView *)v;
	int guard = 0;
	while (p && guard++ < 40) {
		NSString *cn = NSStringFromClass([p class]);
		if ([cn rangeOfString:@"Media"].location != NSNotFound ||
		    [cn rangeOfString:@"NowPlaying"].location != NSNotFound ||
		    [cn rangeOfString:@"MRU"].location != NSNotFound ||
		    [cn rangeOfString:@"Artwork"].location != NSNotFound) {
			return YES;
		}
		p = p.superview;
	}
	return NO;
}

// ---------------- 空实现：必须显式返回 0 ----------------
static uintptr_t LFRet0(id self, SEL _cmd) { return 0; }

// ---------------- 1. 底层：不压制系统播放器 ----------------
static void (*orig_applySupp)(id, SEL, BOOL, id, uintptr_t);
static void rep_applySupp(id self, SEL _cmd, BOOL suppress, id view, uintptr_t h) {
	if (suppress && LFIsMediaChain(view)) {
		return;   // 系统播放器：不 hidden、不 alpha=0、不折叠
	}
	if (orig_applySupp) orig_applySupp(self, _cmd, suppress, view, h);
}

static void (*orig_suppExact)(id, SEL, id, uintptr_t);
static void rep_suppExact(id self, SEL _cmd, id view, uintptr_t h) {
	if (LFIsMediaChain(view)) return;
	if (orig_suppExact) orig_suppExact(self, _cmd, view, h);
}

// ---------------- 2. 卡片：从视图树里摘掉（对象保留） ----------------
static BOOL LFStripCardsIn(UIView *v, int depth) {
	if (!v || depth > 14) return NO;
	BOOL hit = NO;
	for (UIView *s in [v.subviews copy]) {
		NSString *cn = NSStringFromClass([s class]);
		if ([cn isEqualToString:@"LFPlayerCardView"]) {
			[s removeFromSuperview];
			hit = YES;
			continue;
		}
		if (LFStripCardsIn(s, depth + 1)) hit = YES;
	}
	return hit;
}

static void LFStripCards(void) {
	for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
		LFStripCardsIn(w, 0);
	}
}

static void (*orig_overlayLayout)(id, SEL);
static void rep_overlayLayout(id self, SEL _cmd) {
	if (orig_overlayLayout) orig_overlayLayout(self, _cmd);
	// 布局之后立刻摘一次，避免卡片被重新 add 回来
	for (UIView *s in [(UIView *)self subviews]) {
		if ([NSStringFromClass([s class]) isEqualToString:@"LFPlayerCardView"]) {
			[s removeFromSuperview];
		}
	}
}

static void (*orig_buildCard)(id, SEL);
static void rep_buildCard(id self, SEL _cmd) {
	if (orig_buildCard) orig_buildCard(self, _cmd);
	for (UIView *s in [(UIView *)self subviews]) {
		if ([NSStringFromClass([s class]) isEqualToString:@"LFPlayerCardView"]) {
			[s removeFromSuperview];
		}
	}
	LFLog(@"[card] buildPlayerCard stripped, overlay=%p", self);
}

// ---------------- 3. 巡检兜底 ----------------
static void LFTick(int left) {
	if (!LFInstalled) return;
	LFStripCards();
	if (left <= 0) return;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		LFTick(left - 1);
	});
}

// ---------------- 安装 ----------------
static BOOL LFInstall(void) {
	if (LFInstalled) return YES;

	Class coord   = objc_getClass("LFLockScreenCoordinator");
	Class overlay = objc_getClass("LFLockScreenOverlayView");
	Class engine  = objc_getClass("LFMediaEngine");
	if (!coord || !overlay) return NO;

	// (1) 底层执行函数
	MSHookMessageEx(coord, NSSelectorFromString(@"applySuppression:toView:collapseHeight:"),
	                (IMP)&rep_applySupp, (IMP *)&orig_applySupp);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressExactView:collapseHeight:"),
	                (IMP)&rep_suppExact, (IMP *)&orig_suppExact);

	// (2) 入口函数，返回值一律 0
	MSHookMessageEx(coord, NSSelectorFromString(@"sweepNativeMediaInView:csView:depth:"),
	                (IMP)&LFRet0, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressMediaDescendantsInView:depth:"),
	                (IMP)&LFRet0, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressPlatterChainFromView:"),
	                (IMP)&LFRet0, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressMediaViewAndEnclosingPlatter:"),
	                (IMP)&LFRet0, NULL);

	// (3) 停掉周期性重新压制
	MSHookMessageEx(coord, NSSelectorFromString(@"updateReassertTimer"),
	                (IMP)&LFRet0, NULL);

	// (4) 卡片
	MSHookMessageEx(overlay, NSSelectorFromString(@"layoutSubviews"),
	                (IMP)&rep_overlayLayout, (IMP *)&orig_overlayLayout);
	MSHookMessageEx(overlay, NSSelectorFromString(@"buildPlayerCard"),
	                (IMP)&rep_buildCard, (IMP *)&orig_buildCard);

	// (5) 网易云/酷狗歌词 1.6 秒消失
	if (engine) {
		MSHookMessageEx(engine, NSSelectorFromString(@"scheduleDeferredTrackClear"),
		                (IMP)&LFRet0, NULL);
	}

	LFInstalled = YES;
	LFLog(@"[init] installed ok (coord=%p overlay=%p engine=%p)", coord, overlay, engine);
	LFStripCards();
	LFTick(1000000);   // 每秒巡检一次（只在锁屏有卡片时才有实际动作）
	return YES;
}

static void LFAttemptInstall(int left) {
	if (LFInstall()) return;
	if (left <= 0) {
		LFLog(@"[init] FAILED: LFLockScreenCoordinator/LFLockScreenOverlayView not found");
		return;
	}
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		LFAttemptInstall(left - 1);
	});
}

__attribute__((constructor)) static void LFInit(void) {
	// 清掉上次的日志
	[[NSFileManager defaultManager] removeItemAtPath:@"/var/mobile/LFNC.log" error:nil];
	LFLog(@"[boot] LyricFlowNoCard 1.2.0 loaded");
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		LFAttemptInstall(150);
	});
}
