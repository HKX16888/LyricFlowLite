#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <dispatch/dispatch.h>

// ============================================================
//  LyricFlowNoCard 1.1.0（带诊断面板）
//  外挂给原版 LyricFlow：隐藏插件自带播放器卡片 + 让原生 Now Playing 留在锁屏。
//  这一版额外做两件事：
//   1) 主动把系统播放器那一块的 alpha / hidden 复原（防止被插件压成 0）
//   2) 左上角显示 7 号小字调试面板，把真实类名 / 透明度打出来
// ============================================================

static BOOL LFInstalled = NO;
static UIView *gOverlay = nil;
static UILabel *gLabel = nil;

static void LFNoopImp(void) { }
static void LFTick(int left);

static NSString *LFCls(id v) {
	return v ? NSStringFromClass([v class]) : @"nil";
}

static id LFGet(id obj, NSString *name) {
	if (!obj) return nil;
	SEL s = NSSelectorFromString(name);
	if (!s || ![obj respondsToSelector:s]) return nil;
	return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

static void LFHide(id v) {
	if (!v || ![v isKindOfClass:[UIView class]]) return;
	UIView *u = (UIView *)v;
	if (!u.hidden) u.hidden = YES;
}

// ---------- 1. 隐藏插件自己的播放器卡片 ----------
static void (*orig_buildPlayerCard)(id, SEL);
static void rep_buildPlayerCard(id self, SEL _cmd) {
	if (orig_buildPlayerCard) orig_buildPlayerCard(self, _cmd);
	gOverlay = (UIView *)self;
	LFHide(LFGet(self, @"playerCard"));
	for (UIView *s in [(UIView *)self subviews]) {
		if ([LFCls(s) isEqualToString:@"LFPlayerCardView"]) LFHide(s);
	}
}

static void (*orig_applyVisibleMode)(id, SEL, BOOL);
static void rep_applyVisibleMode(id self, SEL _cmd, BOOL animated) {
	if (orig_applyVisibleMode) orig_applyVisibleMode(self, _cmd, animated);
	gOverlay = (UIView *)self;
	LFHide(LFGet(self, @"playerCard"));
}

static void (*orig_updateWithTrack)(id, SEL, id, id, BOOL, BOOL, BOOL);
static void rep_updateWithTrack(id self, SEL _cmd, id track, id palette,
                                BOOL lyricsOpen, BOOL liked, BOOL likeSupported) {
	if (orig_updateWithTrack)
		orig_updateWithTrack(self, _cmd, track, palette, lyricsOpen, liked, likeSupported);
	LFHide(self);
}

// ---------- 2. 把系统播放器的透明度强行复原 ----------
static void LFRestoreTree(UIView *v, int depth) {
	if (!v || depth > 12) return;
	if (v.hidden) v.hidden = NO;
	if (v.alpha < 1.0) v.alpha = 1.0;
	for (UIView *s in v.subviews) LFRestoreTree(s, depth + 1);
}

static BOOL LFIsMediaView(UIView *v) {
	NSString *cn = LFCls(v);
	if ([cn rangeOfString:@"NowPlaying"].location != NSNotFound) return YES;
	if ([cn rangeOfString:@"MRU"].location != NSNotFound) return YES;
	if ([cn rangeOfString:@"MediaControls"].location != NSNotFound) return YES;
	return NO;
}

static void LFCollectMedia(UIView *v, int depth, NSMutableArray *out) {
	if (!v || depth > 10 || [out count] > 6) return;
	if (LFIsMediaView(v)) [out addObject:v];
	for (UIView *s in v.subviews) LFCollectMedia(s, depth + 1, out);
}

static void LFRestoreMedia(void) {
	NSMutableArray *ms = [NSMutableArray array];
	for (UIWindow *w in [[UIApplication sharedApplication] windows]) LFCollectMedia(w, 0, ms);
	for (UIView *v in ms) LFRestoreTree(v, 0);
}

static void (*orig_syncAll)(id, SEL, BOOL);
static void rep_syncAll(id self, SEL _cmd, BOOL animated) {
	if (orig_syncAll) orig_syncAll(self, _cmd, animated);
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		LFRestoreMedia();
	});
}

// ---------- 3. 调试面板 ----------
static void LFRefreshLabel(void) {
	if (!gLabel) return;
	NSMutableString *m = [NSMutableString string];
	[m appendFormat:@"LF2 inst=%d\n", (int)LFInstalled];
	if (gOverlay) {
		[m appendString:@"-- overlay --\n"];
		for (UIView *s in [gOverlay subviews]) {
			[m appendFormat:@"%@ h%d a%.2f w%d h%d\n", LFCls(s), (int)s.hidden, s.alpha,
			 (int)s.frame.size.width, (int)s.frame.size.height];
			if ([m length] > 700) break;
		}
	} else {
		[m appendString:@"overlay=nil\n"];
	}
	NSMutableArray *ms = [NSMutableArray array];
	for (UIWindow *w in [[UIApplication sharedApplication] windows]) LFCollectMedia(w, 0, ms);
	[m appendFormat:@"-- media %lu --\n", (unsigned long)[ms count]];
	for (UIView *v in ms) {
		[m appendFormat:@"M %@ h%d a%.2f y%d h%d\n", LFCls(v), (int)v.hidden, v.alpha,
		 (int)v.frame.origin.y, (int)v.frame.size.height];
		int n = 0;
		for (UIView *c in [v subviews]) {
			[m appendFormat:@" .%@ h%d a%.2f\n", LFCls(c), (int)c.hidden, c.alpha];
			if (++n >= 4 || [m length] > 1500) break;
		}
		if ([m length] > 1500) break;
	}
	if ([m length] > 1800) m = [[m substringToIndex:1800] mutableCopy];
	gLabel.text = m;
}

static void LFSetupLabel(void) {
	if (gLabel) return;
	CGRect scr = [UIScreen mainScreen].bounds;
	UIWindow *w = nil;
	for (UIScene *sc in [[UIApplication sharedApplication] connectedScenes]) {
		if ([sc isKindOfClass:[UIWindowScene class]]) {
			w = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)sc];
			break;
		}
	}
	if (!w) w = [[UIWindow alloc] initWithFrame:scr];
	w.windowLevel = UIWindowLevelAlert + 500;
	w.backgroundColor = [UIColor clearColor];
	w.userInteractionEnabled = NO;
	UIViewController *vc = [[UIViewController alloc] init];
	vc.view.backgroundColor = [UIColor clearColor];
	w.rootViewController = vc;
	[w setHidden:NO];

	UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(6, 90, scr.size.width - 12, 460)];
	l.font = [UIFont fontWithName:@"Menlo" size:7.0] ?: [UIFont systemFontOfSize:7.0];
	l.numberOfLines = 0;
	l.textColor = [UIColor whiteColor];
	l.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.6];
	l.userInteractionEnabled = NO;
	[vc.view addSubview:l];
	gLabel = l;
	LFTick(240);
}

static void LFTick(int left) {
	if (left <= 0) {
		if (gLabel) gLabel.hidden = YES;
		return;
	}
	LFRefreshLabel();
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		LFTick(left - 1);
	});
}

// ---------- 安装 ----------
static BOOL LFInstall(void) {
	if (LFInstalled) return YES;
	Class card    = objc_getClass("LFPlayerCardView");
	Class coord   = objc_getClass("LFLockScreenCoordinator");
	Class overlay = objc_getClass("LFLockScreenOverlayView");
	Class engine  = objc_getClass("LFMediaEngine");
	if (!card || !coord || !overlay || !engine) return NO;

	MSHookMessageEx(overlay, NSSelectorFromString(@"buildPlayerCard"),
	                (IMP)&rep_buildPlayerCard, (IMP *)&orig_buildPlayerCard);
	MSHookMessageEx(overlay, NSSelectorFromString(@"applyVisibleModeAnimated:"),
	                (IMP)&rep_applyVisibleMode, (IMP *)&orig_applyVisibleMode);
	MSHookMessageEx(card, NSSelectorFromString(@"updateWithTrack:palette:lyricsOpen:liked:likeSupported:"),
	                (IMP)&rep_updateWithTrack, (IMP *)&orig_updateWithTrack);

	MSHookMessageEx(coord, NSSelectorFromString(@"sweepNativeMediaInView:csView:depth:"),
	                (IMP)&LFNoopImp, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressMediaDescendantsInView:depth:"),
	                (IMP)&LFNoopImp, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressPlatterChainFromView:"),
	                (IMP)&LFNoopImp, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"suppressMediaViewAndEnclosingPlatter:"),
	                (IMP)&LFNoopImp, NULL);
	MSHookMessageEx(coord, NSSelectorFromString(@"syncAllStateAnimated:"),
	                (IMP)&rep_syncAll, (IMP *)&orig_syncAll);

	MSHookMessageEx(engine, NSSelectorFromString(@"scheduleDeferredTrackClear"),
	                (IMP)&LFNoopImp, NULL);

	LFInstalled = YES;
	LFSetupLabel();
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
		LFAttemptInstall(75);
	});
}
