// Camera27PaletteHost 0.3.0（独立精简版）
// 不再依赖 danny 的 Camera 27.3 移植版安装包：
//   - 本包自带精简后的风格引擎（Camera27Engine.dylib）与调色盘配方/渐变资源
//   - 启动时 dlopen 引擎并立刻覆盖 C27Config 布尔开关，关闭 Chrome / 液态玻璃 /
//     专业控制 / 直方图 / EXIF / 背景混音等全部其它模块
//   - 屏蔽引擎对原生控件显隐的改写（防止 iOS 17 二级菜单错乱）
//   - 隐藏引擎的实时预览层（iOS 17 上会畸变），取景由原生预览负责
//   - 自绘 iOS 18 风格调色盘（LFPalette18View），入口是右上角圆形按钮

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import "LFPalette18View.h"

@interface CAMViewfinderViewController : UIViewController
@end

@interface C27StylePreviewView : UIView
@end

@interface C27CameraCoordinator : NSObject
@end

@interface LFPaletteDelegate : NSObject <LFPalette18ViewDelegate>
- (void)handleEntryTap;
@end

static BOOL gPatched = NO;
static BOOL gPaletteOpen = NO;
static __unsafe_unretained CAMViewfinderViewController *gViewfinder = nil;
static LFPalette18View *gPaletteView = nil;
static UIButton *gEntryButton = nil;
static LFPaletteDelegate *gDelegate = nil;
static NSMutableArray *gHiddenRecords = nil;

static NSString *gCurCast = nil;
static long gTexPreset = 0;
static float gTexIntensity = 0.0f;
static float gTexGrain = 0.0f;

static void LFInstallConfigPatches(void);
static void LFOpenPalette(void);
static void LFDismissPalette(void);
static void LFEnsurePaletteChrome(void);

#pragma mark - 日志（排障用，写入 /var/mobile/Library/Caches/C27Palette.log）

static void LFLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    const char *path = "/var/mobile/Library/Caches/C27Palette.log";
    FILE *f = fopen(path, "a");
    if (f) {
        fputs(line.UTF8String, f);
        fclose(f);
    }
}

#pragma mark - 运行时桥接

static inline id LFMsg0(id obj, const char *sel) {
    if (!obj) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static inline void LFMsg0Void(id obj, const char *sel) {
    if (!obj) return;
    ((void (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}
static inline BOOL LFResponds(id obj, const char *sel) {
    return obj && [obj respondsToSelector:sel_registerName(sel)];
}

static id LFConfig(void) {
    Class c = objc_getClass("C27Config");
    if (!c) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("sharedConfig"));
}

static id LFRenderer(void) {
    Class c = objc_getClass("C27StyleEngineRenderer");
    if (!c) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("sharedRenderer"));
}

static id LFCoordinator(void) {
    Class c = objc_getClass("C27CameraCoordinator");
    if (!c) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("sharedCoordinator"));
}

// 自带的风格引擎（从 danny 的包中抽出的精简依赖：只保留引擎与配方资源）
static void LFLoadEngineIfNeeded(void) {
    if (objc_getClass("C27Config")) return;
    const char *paths[] = {
        "/var/jb/Library/Application Support/Camera27Palette/Camera27Engine.dylib",
        "/var/jb/Library/MobileSubstrate/DynamicLibraries/Camera27Port.dylib",
        NULL
    };
    for (int i = 0; paths[i]; i++) {
        void *h = dlopen(paths[i], RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            LFLog(@"engine loaded: %s", paths[i]);
            return;
        }
        const char *err = dlerror();
        LFLog(@"engine dlopen failed: %s (%s)", paths[i], err ? err : "?");
    }
}

// ---- 引擎类方法直接覆盖（引擎是后 dlopen 的，Logos %hook 可能因类尚未加载而失效）----

static void LFHideDannyPreview(void);

static void LFCoordApplyLegacyChrome(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    LFHideDannyPreview();
}
static void LFCoordBringNative(id self, SEL _cmd, id arg) {
    (void)self; (void)_cmd; (void)arg;
    LFHideDannyPreview();
}
static void LFPreviewRefresh(id self, SEL _cmd) {
    (void)_cmd;
    UIView *v = (UIView *)self;
    v.hidden = YES;
    v.alpha = 0.0;
    v.userInteractionEnabled = NO;
}

static void LFInstallEngineOverrides(void) {
    Class coord = objc_getClass("C27CameraCoordinator");
    if (coord) {
        Method m1 = class_getInstanceMethod(coord, sel_registerName("applyLegacyChromeVisibility"));
        if (m1) method_setImplementation(m1, (IMP)LFCoordApplyLegacyChrome);
        Method m2 = class_getInstanceMethod(coord, sel_registerName("bringNativeCoreControlsToFrontIfNeeded:"));
        if (m2) method_setImplementation(m2, (IMP)LFCoordBringNative);
        LFLog(@"coordinator overrides installed");
    }
    Class spvCls = objc_getClass("C27StylePreviewView");
    if (spvCls) {
        Method mr = class_getInstanceMethod(spvCls, sel_registerName("refreshVisibility"));
        if (mr) method_setImplementation(mr, (IMP)LFPreviewRefresh);
        LFLog(@"preview refresh override installed");
    }
}

// 屏蔽引擎的实时预览层（iOS 17 上画面畸变/色块拉伸）
static void LFHideDannyPreview(void) {
    id coord = LFCoordinator();
    if (!coord) return;
    UIView *spv = (UIView *)LFMsg0(coord, "stylePreviewView");
    if (spv) {
        spv.hidden = YES;
        spv.alpha = 0.0;
        spv.userInteractionEnabled = NO;
    }
    UIView *chrome = (UIView *)LFMsg0(coord, "chromeOverlay");
    if (chrome) {
        chrome.hidden = YES;
        chrome.userInteractionEnabled = NO;
    }
}

static void LFApplyStyle(NSString *cast, float tone, float color, float intensity,
                         long preset, float texIntensity, float grain, BOOL persist) {
    id cfg = LFConfig();
    if (cfg) {
        if (cast) {
            ((void (*)(id, SEL, id))objc_msgSend)(cfg, sel_registerName("setActiveStyleCast:"), cast);
        }
        ((void (*)(id, SEL, float))objc_msgSend)(cfg, sel_registerName("setStyleToneBias:"), tone);
        ((void (*)(id, SEL, float))objc_msgSend)(cfg, sel_registerName("setStyleColorBias:"), color);
        ((void (*)(id, SEL, float))objc_msgSend)(cfg, sel_registerName("setStylePaletteIntensity:"), intensity);
        ((void (*)(id, SEL, long))objc_msgSend)(cfg, sel_registerName("setTexturePreset:"), preset);
        ((void (*)(id, SEL, float))objc_msgSend)(cfg, sel_registerName("setTextureIntensity:"), texIntensity);
        ((void (*)(id, SEL, float))objc_msgSend)(cfg, sel_registerName("setTextureGrain:"), grain);
    }
    id renderer = LFRenderer();
    if (renderer) {
        ((void (*)(id, SEL, id, float, float, float, long, float, float))objc_msgSend)(
            renderer,
            sel_registerName("setActiveCast:toneBias:colorBias:castIntensity:texturePreset:textureIntensity:textureGrain:"),
            cast ? cast : @"Standard", tone, color, intensity, preset, texIntensity, grain);
    }
    LFHideDannyPreview();
    if (persist && cfg) {
        ((void (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("synchronize"));
    }
}

#pragma mark - 配置开关

static BOOL LFRetYES(id self, SEL _cmd) { (void)self; (void)_cmd; return YES; }
static BOOL LFRetNO(id self, SEL _cmd) { (void)self; (void)_cmd; return NO; }

static void LFForceBoolGetter(Class cls, const char *selName, BOOL value) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel_registerName(selName));
    if (!m) return;
    method_setImplementation(m, (IMP)(value ? LFRetYES : LFRetNO));
}

static void LFInstallConfigPatches(void) {
    if (gPatched) return;
    Class cfg = objc_getClass("C27Config");
    if (!cfg) return;
    gPatched = YES;

    // 保留：调色盘 / 风格引擎 / 质感 / 照片 App 无损重调
    LFForceBoolGetter(cfg, "enabled", YES);
    LFForceBoolGetter(cfg, "enableStyleEngine", YES);
    LFForceBoolGetter(cfg, "enableTextureStyles", YES);
    LFForceBoolGetter(cfg, "enablePhotosNonDestructiveEdit", YES);
    LFForceBoolGetter(cfg, "preserveStyleOnLaunch", YES);

    // 关闭：新版 Chrome / 液态玻璃 / 专业控制 / 直方图 / EXIF / 背景混音 / 调试图层
    LFForceBoolGetter(cfg, "enableChromeUI", NO);
    LFForceBoolGetter(cfg, "enableLiquidGlass", NO);
    LFForceBoolGetter(cfg, "livePreviewTextureStyles", NO);
    LFForceBoolGetter(cfg, "enableProControls", NO);
    LFForceBoolGetter(cfg, "enableHistogram", NO);
    LFForceBoolGetter(cfg, "histogramVisible", NO);
    LFForceBoolGetter(cfg, "enableBackgroundAudioMix", NO);
    LFForceBoolGetter(cfg, "enableDebugHUD", NO);
    LFForceBoolGetter(cfg, "customExifEnabled", NO);

    LFLog(@"C27Config patches installed");
}

static void LFEnsureAttached(void) {
    id coord = LFCoordinator();
    if (!coord || !gViewfinder) return;
    id vc = LFMsg0(coord, "viewfinderVC");
    if (!vc) {
        ((void (*)(id, SEL, id))objc_msgSend)(coord, sel_registerName("attachToViewfinder:"), gViewfinder);
    }
}

static void LFEnsurePreviewHiddenNow(void) {
    LFHideDannyPreview();
    id coord = LFCoordinator();
    if (!coord) return;
    UIView *spv = (UIView *)LFMsg0(coord, "stylePreviewView");
    if (spv && !spv.hidden) {
        spv.hidden = YES;
        spv.alpha = 0.0;
    }
}

static void LFEnsurePaletteChrome(void) {
    LFLoadEngineIfNeeded();
    LFInstallEngineOverrides();
    LFInstallConfigPatches();
    LFEnsureAttached();
    LFEnsurePreviewHiddenNow();
}

static void LFSchedulePreviewGuard(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        LFEnsurePreviewHiddenNow();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            LFSchedulePreviewGuard();
        });
    });
}

#pragma mark - 风格列表（从引擎的 C27StyleRecipeStore 读取）

static id LFSharedStore(void) {
    Class cls = objc_getClass("C27StyleRecipeStore");
    if (!cls) return nil;
    id store = nil;
    if ([(id)cls respondsToSelector:sel_registerName("sharedStore")]) {
        store = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("sharedStore"));
    }
    if (!store && [(id)cls respondsToSelector:sel_registerName("sharedInstance")]) {
        store = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("sharedInstance"));
    }
    if (!store) {
        id obj = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("alloc"));
        store = ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName("init"));
    }
    return store;
}

static NSArray<LFPalette18StyleItem *> *LFBuildStyles(void) {
    NSMutableArray<LFPalette18StyleItem *> *out = [NSMutableArray array];
    id store = LFSharedStore();
    if (store) {
        id stylesObj = LFMsg0(store, "allStyles");
        if (![stylesObj isKindOfClass:[NSArray class]] || [(NSArray *)stylesObj count] == 0) {
            if (LFResponds(store, "loadAllRecipes")) LFMsg0Void(store, "loadAllRecipes");
            if (LFResponds(store, "buildStyleCatalog")) LFMsg0Void(store, "buildStyleCatalog");
            stylesObj = LFMsg0(store, "allStyles");
        }
        if ([stylesObj isKindOfClass:[NSArray class]]) {
            for (id d in (NSArray *)stylesObj) {
                @autoreleasepool {
                    if (!d) continue;
                    NSString *cast = LFMsg0(d, "castName");
                    if (![cast isKindOfClass:[NSString class]] || cast.length == 0) continue;

                    NSString *zh = LFMsg0(d, "displayNameZH");
                    NSString *en = LFMsg0(d, "displayNameEN");
                    NSString *disp = nil;
                    if ([zh isKindOfClass:[NSString class]] && zh.length) disp = zh;
                    else if ([en isKindOfClass:[NSString class]] && en.length) disp = en;
                    else disp = cast;

                    LFPalette18StyleItem *it = [[LFPalette18StyleItem alloc] init];
                    it.castName = cast;
                    it.displayName = disp;
                    it.defaultTone = ((float (*)(id, SEL))objc_msgSend)(d, sel_registerName("defaultToneBias"));
                    it.defaultColor = ((float (*)(id, SEL))objc_msgSend)(d, sel_registerName("defaultColorBias"));
                    it.defaultIntensity = ((float (*)(id, SEL))objc_msgSend)(d, sel_registerName("defaultCastIntensity"));
                    if (LFResponds(d, "defaultTexturePreset")) {
                        it.defaultTexturePreset = ((long (*)(id, SEL))objc_msgSend)(d, sel_registerName("defaultTexturePreset"));
                    }
                    if (LFResponds(d, "defaultTextureIntensity")) {
                        it.defaultTextureIntensity = ((float (*)(id, SEL))objc_msgSend)(d, sel_registerName("defaultTextureIntensity"));
                    }
                    if (LFResponds(d, "defaultTextureGrain")) {
                        it.defaultTextureGrain = ((float (*)(id, SEL))objc_msgSend)(d, sel_registerName("defaultTextureGrain"));
                    }
                    [out addObject:it];
                }
            }
        }
    }
    if (out.count == 0) {
        NSArray<NSString *> *names = @[
            @"Standard", @"BrightPop", @"WarmAuthentic", @"Earthy", @"CloudCover",
            @"DreamyHues", @"Colorful", @"Cool", @"BlushWarm", @"GoldWarm",
            @"TanWarm", @"Neutral", @"StarkBW", @"LongGray", @"UrbanCool", @"NoFilter"
        ];
        for (NSString *n in names) {
            LFPalette18StyleItem *it = [[LFPalette18StyleItem alloc] init];
            it.castName = n;
            it.displayName = [n isEqualToString:@"Standard"] ? @"标准" : n;
            it.defaultTone = 0.0f;
            it.defaultColor = 0.0f;
            it.defaultIntensity = 1.0f;
            [out addObject:it];
        }
    }
    LFLog(@"styles built: %lu", (unsigned long)out.count);
    return out;
}

#pragma mark - 找原生预览视图（打开调色盘时只保留预览，其余兄弟全部隐藏）

static void LFWalkPreviewCandidates(UIView *v, NSMutableArray<UIView *> *out) {
    if (!v) return;
    NSString *cn = NSStringFromClass([v class]);
    NSString *ln = NSStringFromClass([v.layer class]);
    BOOL layerMatch = ([ln rangeOfString:@"VideoPreview" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                      ([ln rangeOfString:@"PreviewLayer" options:NSCaseInsensitiveSearch].location != NSNotFound);
    BOOL nameMatch = ([cn rangeOfString:@"Preview" options:NSCaseInsensitiveSearch].location != NSNotFound);
    if ((layerMatch || nameMatch) &&
        [cn rangeOfString:@"C27"].location == NSNotFound &&
        [cn rangeOfString:@"LFPalette"].location == NSNotFound &&
        ![v isKindOfClass:[UIControl class]]) {
        [out addObject:v];
    }
    for (UIView *s in v.subviews) LFWalkPreviewCandidates(s, out);
}

static UIView *LFFindPreview(UIView *root) {
    if (!root) return nil;
    NSMutableArray<UIView *> *cands = [NSMutableArray array];
    LFWalkPreviewCandidates(root, cands);
    if (cands.count == 0 && root.window) {
        LFWalkPreviewCandidates(root.window, cands);
    }
    UIView *best = nil;
    CGFloat bestArea = -1.0;
    for (UIView *v in cands) {
        CGFloat a = v.bounds.size.width * v.bounds.size.height;
        if (a <= 0.0) a = v.frame.size.width * v.frame.size.height;
        if (a > bestArea) {
            bestArea = a;
            best = v;
        }
    }
    if (best) {
        LFLog(@"preview candidate: %s area=%.0f subviews=%lu",
              NSStringFromClass([best class]).UTF8String, bestArea, (unsigned long)best.subviews.count);
    }
    return best;
}

// 沿 root -> 预览视图 链，隐藏链上每一层的兄弟视图（除调色盘自身），关闭时恢复。
// 找不到预览链时什么都不隐藏，避免把取景也藏掉变黑屏。
static void LFSetPaletteChromeHidden(BOOL hide) {
    UIView *root = gViewfinder ? gViewfinder.view : nil;
    if (hide) {
        if (!gHiddenRecords) gHiddenRecords = [NSMutableArray array];
        [gHiddenRecords removeAllObjects];
        if (!root) return;

        UIView *preview = LFFindPreview(root);
        NSMutableArray<UIView *> *chain = [NSMutableArray array];
        BOOL valid = NO;
        if (preview) {
            for (UIView *v = preview; v; v = v.superview) {
                [chain insertObject:v atIndex:0];
                if (v == root) { valid = YES; break; }
            }
        }
        if (!valid) {
            LFLog(@"preview chain invalid, skip hiding native chrome");
            LFHideDannyPreview();
            return;
        }
        for (NSUInteger i = 0; i < chain.count; i++) {
            UIView *ancestor = chain[i];
            UIView *next = (i + 1 < chain.count) ? chain[i + 1] : nil;
            for (UIView *sub in [ancestor.subviews copy]) {
                if (sub == gPaletteView) continue;
                if (next && sub == next) continue;
                if (sub.hidden) continue;
                [gHiddenRecords addObject:@[ sub, @(sub.hidden) ]];
                sub.hidden = YES;
            }
        }
        LFHideDannyPreview();
        LFLog(@"hidden %lu native views", (unsigned long)gHiddenRecords.count);
    } else {
        for (NSArray *rec in gHiddenRecords) {
            UIView *v = rec[0];
            BOOL wasHidden = [rec[1] boolValue];
            v.hidden = wasHidden;
        }
        [gHiddenRecords removeAllObjects];
    }
}

#pragma mark - 拍照转发

static void LFWalkFindShutter(UIView *v, UIView **best, CGFloat *bestArea) {
    if (!v) return;
    NSString *cn = NSStringFromClass([v class]);
    if ([cn rangeOfString:@"Shutter"].location != NSNotFound &&
        [cn rangeOfString:@"LFPalette"].location == NSNotFound &&
        [cn rangeOfString:@"C27"].location == NSNotFound) {
        CGFloat a = v.bounds.size.width * v.bounds.size.height;
        if (a > *bestArea) {
            *bestArea = a;
            *best = v;
        }
    }
    for (UIView *s in v.subviews) LFWalkFindShutter(s, best, bestArea);
}

static UIView *LFFindShutterView(UIView *root) {
    UIView *best = nil;
    CGFloat bestArea = 0.0;
    LFWalkFindShutter(root, &best, &bestArea);
    return best;
}

static void LFForwardCapture(void) {
    UIView *root = gViewfinder ? gViewfinder.view : nil;
    UIView *shutter = root ? LFFindShutterView(root) : nil;

    if ([shutter isKindOfClass:[UIControl class]]) {
        [(UIControl *)shutter sendActionsForControlEvents:UIControlEventTouchUpInside];
        return;
    }

    NSArray<NSString *> *viewSels = @[
        @"takePicture", @"handleTouchUp", @"_handleTouchUp",
        @"_handleShutterButtonTapped", @"handleShutterButtonTapped",
        @"_shutterButtonTouchUpInside", @"shutterButtonTouchUpInside"
    ];
    for (NSString *name in viewSels) {
        SEL s = NSSelectorFromString(name);
        if (shutter && [shutter respondsToSelector:s]) {
            ((void (*)(id, SEL))objc_msgSend)(shutter, s);
            return;
        }
    }

    NSArray<NSString *> *vcSels = @[
        @"capturePhoto", @"takePicture", @"captureStillImage",
        @"_handleShutterButtonTapped", @"handleShutterButtonTapped"
    ];
    for (NSString *name in vcSels) {
        SEL s = NSSelectorFromString(name);
        if (gViewfinder && [gViewfinder respondsToSelector:s]) {
            ((void (*)(id, SEL))objc_msgSend)(gViewfinder, s);
            return;
        }
    }
}

#pragma mark - 调色盘生命周期

static void LFOpenPalette(void) {
    if (gPaletteOpen || !gViewfinder) return;
    UIView *root = gViewfinder.view;
    if (!root) return;

    LFEnsurePaletteChrome();

    id cfg = LFConfig();
    NSString *cast = nil;
    float tone = 0.0f, color = 0.0f, intensity = 1.0f;
    if (cfg) {
        id c = LFMsg0(cfg, "activeStyleCast");
        if ([c isKindOfClass:[NSString class]]) cast = (NSString *)c;
        tone = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("styleToneBias"));
        color = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("styleColorBias"));
        intensity = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("stylePaletteIntensity"));
        gTexPreset = ((long (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("texturePreset"));
        gTexIntensity = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("textureIntensity"));
        gTexGrain = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("textureGrain"));
    }
    gCurCast = cast ? [cast copy] : @"Standard";

    NSArray<LFPalette18StyleItem *> *styles = LFBuildStyles();

    LFPalette18View *pv = [[LFPalette18View alloc] initWithFrame:root.bounds
                                                         styles:styles
                                                    currentCast:gCurCast
                                                            tone:tone
                                                           color:color
                                                       intensity:intensity];
    pv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    pv.delegate = gDelegate;
    [root addSubview:pv];

    gPaletteView = pv;
    gPaletteOpen = YES;

    LFSetPaletteChromeHidden(YES);
    [root bringSubviewToFront:pv];
    [pv setNeedsLayout];
    LFLog(@"palette opened root=%@", NSStringFromClass([root class]));
}

static void LFDismissPalette(void) {
    if (!gPaletteOpen) return;
    id cfg = LFConfig();
    if (cfg) {
        ((void (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("synchronize"));
    }
    gPaletteOpen = NO;
    LFPalette18View *pv = gPaletteView;
    gPaletteView = nil;
    [pv removeFromSuperview];
    LFSetPaletteChromeHidden(NO);
    if (gEntryButton && gEntryButton.superview) {
        [gEntryButton.superview bringSubviewToFront:gEntryButton];
    }
    LFLog(@"palette dismissed");
}

#pragma mark - 委托

@implementation LFPaletteDelegate

- (void)handleEntryTap {
    LFOpenPalette();
}

- (void)palette18:(LFPalette18View *)view
    didChangeCast:(NSString *)castName
             tone:(float)toneBias
            color:(float)colorBias
        intensity:(float)intensity
           commit:(BOOL)commit {
    LFPalette18StyleItem *item = view.currentStyle;
    BOOL castChanged = !(gCurCast && castName && [gCurCast isEqualToString:castName]);
    if (castChanged) {
        gCurCast = castName ? [castName copy] : @"Standard";
        if (item) {
            gTexPreset = item.defaultTexturePreset;
            gTexIntensity = item.defaultTextureIntensity;
            gTexGrain = item.defaultTextureGrain;
        }
    }
    LFApplyStyle(castName, toneBias, colorBias, intensity, gTexPreset, gTexIntensity, gTexGrain, commit);
    if (commit && view.superview) {
        [view.superview bringSubviewToFront:view];
    }
}

- (void)palette18DidRequestClose:(LFPalette18View *)view {
    (void)view;
    LFDismissPalette();
}

- (void)palette18DidRequestCapture:(LFPalette18View *)view {
    (void)view;
    LFForwardCapture();
}

@end

#pragma mark - 右上角入口按钮（iOS 18 风格）

static void LFSetupEntryButton(void) {
    if (!gViewfinder) return;
    UIView *root = gViewfinder.view;
    if (!root) return;

    if (gEntryButton && gEntryButton.superview == root) {
        if (!gPaletteOpen) [root bringSubviewToFront:gEntryButton];
        return;
    }
    if (gEntryButton) {
        [gEntryButton removeFromSuperview];
        gEntryButton = nil;
    }

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.layer.cornerRadius = 20.0;
    btn.layer.masksToBounds = YES;
    btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.42];
    btn.layer.borderWidth = 0.7;
    btn.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.22] CGColor];

    UIImage *img = nil;
    if (@available(iOS 13.0, *)) {
        img = [UIImage systemImageNamed:@"camera.filters"];
        if (!img) img = [UIImage systemImageNamed:@"paintpalette.fill"];
    }
    if (img) {
        UIImageSymbolConfiguration *conf =
            [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightMedium];
        UIImage *tinted = [img imageByApplyingSymbolConfiguration:conf];
        if (tinted) {
            [btn setImage:tinted forState:UIControlStateNormal];
            btn.tintColor = [UIColor colorWithRed:1.0 green:0.80 blue:0.0 alpha:1.0];
        }
    }
    if (!btn.currentImage) {
        [btn setTitle:@"调色" forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        [btn setTitleColor:[UIColor colorWithRed:1.0 green:0.80 blue:0.0 alpha:1.0]
                  forState:UIControlStateNormal];
    }
    btn.accessibilityLabel = @"摄影风格";
    [btn addTarget:gDelegate action:@selector(handleEntryTap) forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:btn];

    UILayoutGuide *safe = root.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [btn.widthAnchor constraintEqualToConstant:40.0],
        [btn.heightAnchor constraintEqualToConstant:40.0],
        [btn.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-14.0],
        [btn.topAnchor constraintEqualToAnchor:safe.topAnchor constant:6.0],
    ]];

    gEntryButton = btn;
    if (!gPaletteOpen) [root bringSubviewToFront:btn];
}

#pragma mark - Hooks

%hook CAMViewfinderViewController

- (void)viewDidLoad {
    %orig;
    gViewfinder = self;
    if (!gDelegate) {
        gDelegate = [[LFPaletteDelegate alloc] init];
    }
    LFEnsurePaletteChrome();
    LFSetupEntryButton();
    LFLog(@"viewDidLoad hooked");
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    gViewfinder = self;
    LFEnsurePaletteChrome();
    LFSetupEntryButton();
}

- (void)viewWillLayoutSubviews {
    %orig;
    if (gEntryButton && gEntryButton.superview == self.view && !gPaletteOpen) {
        [self.view bringSubviewToFront:gEntryButton];
    }
}

%end

%hook C27StylePreviewView

// iOS 17 上引擎的 Metal 实时预览会畸变，永远隐藏
- (void)refreshVisibility {
    self.hidden = YES;
    self.alpha = 0.0;
    self.userInteractionEnabled = NO;
}

- (void)didMoveToWindow {
    %orig;
    self.hidden = YES;
    self.alpha = 0.0;
    self.userInteractionEnabled = NO;
}

%end

%hook C27CameraCoordinator

- (void)attachToViewfinder:(id)viewfinder {
    %orig;
    LFHideDannyPreview();
}

// 不再让引擎改写原生控件显隐（iOS 17 二级菜单错乱元凶之一）
- (void)applyLegacyChromeVisibility {
    LFHideDannyPreview();
}

- (void)bringNativeCoreControlsToFrontIfNeeded:(id)arg {
    (void)arg;
    LFHideDannyPreview();
}

%end

%ctor {
    // 1) 加载自带的精简引擎  2) 覆盖引擎里会捣乱的方法  3) 立刻覆盖开关
    LFLoadEngineIfNeeded();
    LFInstallEngineOverrides();
    LFInstallConfigPatches();
    LFSchedulePreviewGuard();
}
