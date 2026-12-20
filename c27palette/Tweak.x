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
static void LFLayoutEntryButton(void);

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
    // 第一优先：图层本身就是 AVCaptureVideoPreviewLayer 的视图（真正出画面的那一个）
    Class vpLayerCls = NSClassFromString(@"AVCaptureVideoPreviewLayer");
    if (vpLayerCls) {
        for (UIView *v in cands) {
            if (![v.layer isKindOfClass:vpLayerCls]) continue;
            CGFloat a = v.bounds.size.width * v.bounds.size.height;
            if (a <= 0.0) a = v.frame.size.width * v.frame.size.height;
            if (a > bestArea) {
                bestArea = a;
                best = v;
            }
        }
    }
    if (!best) {
        bestArea = -1.0;
        for (UIView *v in cands) {
            CGFloat a = v.bounds.size.width * v.bounds.size.height;
            if (a <= 0.0) a = v.frame.size.width * v.frame.size.height;
            if (a > bestArea) {
                bestArea = a;
                best = v;
            }
        }
    }
    if (best) {
        LFLog(@"preview candidate: %s layer=%s area=%.0f subviews=%lu",
              NSStringFromClass([best class]).UTF8String,
              NSStringFromClass([best.layer class]).UTF8String,
              bestArea, (unsigned long)best.subviews.count);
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
        // 只隐藏「链上每层父视图里、除通向预览的那个子视图以外」的兄弟。
        // 注意：链的最后一环是预览视图本身，绝不能去隐藏它的子视图——
        // 0.3.0 打开后整屏黑就是因为把预览容器（CAMPreviewView）里真正出画面的子视图也藏了。
        for (NSUInteger i = 0; i + 1 < chain.count; i++) {
            UIView *ancestor = chain[i];
            UIView *next = chain[i + 1];
            for (UIView *sub in [ancestor.subviews copy]) {
                if (sub == gPaletteView || sub == next) continue;
                if (sub.hidden) continue;
                NSString *cn = NSStringFromClass([sub class]);
                // 其它「Preview」相关视图也不藏，避免误伤真正的取景画面
                if ([cn rangeOfString:@"Preview" options:NSCaseInsensitiveSearch].location != NSNotFound &&
                    [cn rangeOfString:@"C27"].location == NSNotFound) {
                    continue;
                }
                [gHiddenRecords addObject:@[ sub, @(sub.hidden) ]];
                sub.hidden = YES;
            }
        }
        LFHideDannyPreview();
        LFLog(@"hidden %lu native views (preview kept: %@)",
              (unsigned long)gHiddenRecords.count,
              NSStringFromClass([preview class]));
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
    if (gEntryButton) gEntryButton.hidden = YES;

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
    if (gEntryButton) {
        gEntryButton.hidden = NO;
        if (gEntryButton.superview) {
            [gEntryButton.superview bringSubviewToFront:gEntryButton];
        }
        LFLayoutEntryButton();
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

#pragma mark - 右上角入口按钮（iOS 18 风格摄影风格图标，不挡实况）

static UIView *gNativeStyleButton = nil;
static int gEntrySearchAttempts = 0;
static int gCollectBudget = 0;

// 画 iOS 18 的摄影风格图标：圆角方框 + 3x3 点阵 + 中心实心点（纯白，无圆形底）
static UIImage *LFCreateStyleIcon(CGFloat size) {
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size) format:fmt];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        CGFloat s = size;
        UIColor *white = [UIColor whiteColor];

        CGFloat inset = s * 0.09;
        CGRect frameRect = CGRectInset(CGRectMake(0, 0, s, s), inset, inset);
        CGFloat radius = frameRect.size.width * 0.28;
        UIBezierPath *frame = [UIBezierPath bezierPathWithRoundedRect:frameRect cornerRadius:radius];
        frame.lineWidth = MAX(1.5, s * 0.062);
        [[white colorWithAlphaComponent:0.96] setStroke];
        [frame stroke];

        CGFloat cx = s * 0.5;
        CGFloat cy = s * 0.5;
        CGFloat step = s * 0.185;
        CGFloat dot = MAX(1.9, s * 0.072);
        [[white colorWithAlphaComponent:0.9] setFill];
        for (int iy = -1; iy <= 1; iy++) {
            for (int ix = -1; ix <= 1; ix++) {
                if (ix == 0 && iy == 0) continue;
                CGFloat px = cx + ix * step;
                CGFloat py = cy + iy * step;
                UIBezierPath *d = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(px - dot * 0.5, py - dot * 0.5, dot, dot)];
                [d fill];
            }
        }
        CGFloat cd = MAX(3.0, s * 0.14);
        UIBezierPath *center = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(cx - cd * 0.5, cy - cd * 0.5, cd, cd)];
        [center fill];
    }];
}

// 原生 iOS 17 相机的「摄影风格」按钮：按 ivar 名 + 视图树（类名/无障碍标签）找
static UIView *LFSearchStyleButtonInTree(UIView *v) {
    if (!v) return nil;
    NSString *cn = NSStringFromClass([v class]);
    BOOL ours = ([cn rangeOfString:@"LFPalette"].location != NSNotFound) ||
                ([cn rangeOfString:@"C27"].location != NSNotFound);
    if (!ours) {
        NSString *label = v.accessibilityLabel ?: @"";
        NSString *lower = [label lowercaseString];
        BOOL isLive = ([label rangeOfString:@"实况"].location != NSNotFound) ||
                      ([lower rangeOfString:@"live"].location != NSNotFound);
        BOOL nameHit = ([cn rangeOfString:@"Style" options:NSCaseInsensitiveSearch].location != NSNotFound);
        BOOL labelHit = ([label rangeOfString:@"摄影风格"].location != NSNotFound) ||
                        ([lower rangeOfString:@"photographic"].location != NSNotFound) ||
                        ([lower rangeOfString:@"styles"].location != NSNotFound);
        if (!isLive && (nameHit || labelHit)) {
            BOOL interactive = [v isKindOfClass:[UIControl class]] ||
                                v.gestureRecognizers.count > 0 ||
                                (labelHit && v.isUserInteractionEnabled);
            CGSize sz = v.bounds.size;
            if (interactive &&
                sz.width >= 16.0 && sz.height >= 16.0 && sz.width <= 90.0 && sz.height <= 90.0 &&
                v.window && !v.hidden && v.alpha > 0.05 &&
                v != (UIView *)gEntryButton && v != (UIView *)gPaletteView) {
                return v;
            }
        }
    }
    for (UIView *s in v.subviews) {
        UIView *r = LFSearchStyleButtonInTree(s);
        if (r) return r;
    }
    return nil;
}

static UIView *LFFindNativeStyleButton(UIView *root) {
    if (!gViewfinder || !root) return nil;
    // 只查相机视图控制器自己的类层次（到 UIViewController 为止）。
    // 关键：必须先用 ivar 类型编码过滤非对象 ivar，否则 _overrideUserInterfaceStyle
    // 这类 NSInteger 被 object_getIvar 当指针发消息会直接让相机闪退（0.4.0 崩溃元凶）。
    Class stopCls = [UIViewController class];
    for (Class c = [gViewfinder class]; c && c != stopCls && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *nm = ivar_getName(ivars[i]);
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!nm || !type || type[0] != '@') continue;   // 只处理对象类型
            NSString *lower = [[NSString stringWithUTF8String:nm] lowercaseString];
            if ([lower rangeOfString:@"style"].location == NSNotFound) continue;
            id val = object_getIvar(gViewfinder, ivars[i]);
            if (!val || ![val isKindOfClass:[UIView class]]) continue;
            UIView *v = (UIView *)val;
            if (![v isDescendantOfView:root]) continue;
            CGSize sz = v.bounds.size;
            if (sz.width >= 16.0 && sz.height >= 16.0 && sz.width <= 90.0 && sz.height <= 90.0) {
                free(ivars);
                return v;
            }
        }
        free(ivars);
    }
    return LFSearchStyleButtonInTree(root);
}

// 收集顶部区域里已有的原生按钮（实况 / 闪光灯 / 上滑箭头等），入口要避开它们
static void LFCollectTopControls(UIView *v, UIView *root, NSMutableArray<NSValue *> *out, CGFloat topLimit) {
    if (!v || gCollectBudget <= 0) return;
    gCollectBudget--;
    if (v != (UIView *)gEntryButton && v != (UIView *)gPaletteView && v != gNativeStyleButton) {
        NSString *cn = NSStringFromClass([v class]);
        BOOL ours = ([cn rangeOfString:@"LFPalette"].location != NSNotFound) ||
                    ([cn rangeOfString:@"C27"].location != NSNotFound);
        if (!ours && v.window && !v.hidden && v.alpha > 0.05) {
            BOOL maybeButton = [v isKindOfClass:[UIControl class]] || v.accessibilityLabel.length > 0;
            CGSize sz = v.bounds.size;
            if (maybeButton && sz.width >= 12.0 && sz.width <= 100.0 &&
                sz.height >= 12.0 && sz.height <= 100.0) {
                CGRect r = [v convertRect:v.bounds toView:root];
                if (CGRectGetMidY(r) < topLimit) {
                    [out addObject:[NSValue valueWithCGRect:r]];
                }
            }
        }
    }
    for (UIView *s in v.subviews) LFCollectTopControls(s, root, out, topLimit);
}

static CGRect LFEntryFrameForRoot(UIView *root) {
    const CGFloat side = 44.0;
    CGFloat W = root.bounds.size.width;
    UIEdgeInsets insets = root.safeAreaInsets;
    CGFloat top = insets.top;
    if (top < 20.0) top = 20.0;
    CGFloat right = insets.right;

    // 1) 找到原生摄影风格按钮：顶替它的位置，并把原生按钮藏起来（最多尝试 10 次，避免每次布局都扫全树）
    if (!gNativeStyleButton && gEntrySearchAttempts < 10) {
        gEntrySearchAttempts++;
        UIView *found = LFFindNativeStyleButton(root);
        if (found) {
            gNativeStyleButton = found;
            LFLog(@"native style button: %@ frame=%@",
                  NSStringFromClass([found class]),
                  NSStringFromCGRect([found convertRect:found.bounds toView:root]));
        }
    }
    UIView *native = gNativeStyleButton;
    if (native) {
        native.hidden = YES;
        native.userInteractionEnabled = NO;
        if ([native isDescendantOfView:root]) {
            CGRect nr = [native convertRect:native.bounds toView:root];
            if (nr.size.width > 1.0 && nr.size.height > 1.0) {
                CGFloat cx = CGRectGetMidX(nr);
                CGFloat cy = CGRectGetMidY(nr);
                return CGRectMake(cx - side * 0.5, cy - side * 0.5, side, side);
            }
        }
    }

    // 2) 否则放右上角，并避开顶部已有的原生按钮（实况为首要避让对象）
    NSMutableArray<NSValue *> *avoid = [NSMutableArray array];
    gCollectBudget = 500;
    LFCollectTopControls(root, root, avoid, top + 96.0);
    CGFloat startX = W - right - 6.0 - side;
    CGFloat y = top + 2.0;
    for (int k = 0; k < 5; k++) {
        CGRect cand = CGRectMake(startX - k * (side + 2.0), y, side, side);
        BOOL hit = NO;
        for (NSValue *val in avoid) {
            CGRect r = [val CGRectValue];
            if (CGRectIntersectsRect(cand, CGRectInset(r, -3.0, -3.0))) { hit = YES; break; }
        }
        if (!hit) return cand;
    }
    return CGRectMake(startX, y, side, side);
}

static void LFLayoutEntryButton(void) {
    if (!gEntryButton || gPaletteOpen) return;
    UIView *root = gViewfinder ? gViewfinder.view : nil;
    if (!root || gEntryButton.superview != root) return;
    CGRect f = LFEntryFrameForRoot(root);
    if (!CGRectEqualToRect(f, gEntryButton.frame)) {
        gEntryButton.frame = f;
    }
}

static void LFSetupEntryButton(void) {
    if (!gViewfinder) return;
    UIView *root = gViewfinder.view;
    if (!root) return;

    if (gEntryButton && gEntryButton.superview == root) {
        if (!gPaletteOpen) [root bringSubviewToFront:gEntryButton];
        LFLayoutEntryButton();
        return;
    }
    if (gEntryButton) {
        [gEntryButton removeFromSuperview];
        gEntryButton = nil;
    }
    gNativeStyleButton = nil;

    // iOS 18 的样子：无底色无边框的小图标（44pt 热区、27pt 图标），不再是大圆钮
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.backgroundColor = [UIColor clearColor];
    btn.frame = CGRectMake(0, 0, 44.0, 44.0);
    btn.adjustsImageWhenHighlighted = NO;
    btn.accessibilityLabel = @"摄影风格";
    UIImage *icon = LFCreateStyleIcon(27.0);
    [btn setImage:icon forState:UIControlStateNormal];
    btn.imageView.contentMode = UIViewContentModeScaleAspectFit;
    [btn addTarget:gDelegate action:@selector(handleEntryTap) forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:btn];

    gEntryButton = btn;
    LFLayoutEntryButton();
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
    gEntrySearchAttempts = 0;
    LFEnsurePaletteChrome();
    LFSetupEntryButton();
}

- (void)viewDidLayoutSubviews {
    %orig;
    if (gEntryButton) {
        LFLayoutEntryButton();
        if (!gPaletteOpen && gEntryButton.superview == self.view) {
            [self.view bringSubviewToFront:gEntryButton];
        }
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
