// Camera27PaletteHost 0.2.0
// 只保留 danny Camera27Port 的调色盘引擎：
//  - 原生相机界面 + 自绘 iOS 18 风格调色盘（LFPalette18View）
//  - 关掉 danny 的实时预览层（iOS 17 上会画面畸变/拉伸），取景保持原生清晰
//  - 打开调色盘时隐藏原生控件，关闭时恢复
//  - 入口：优先插入原相机上滑二级菜单的「滤镜」按钮旁，找不到时回退到悬浮按钮

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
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
static UIButton *gFallbackEntry = nil;
static UIButton *gNativeEntry = nil;
static __unsafe_unretained UIView *gFilterButtonRef = nil;
static BOOL gNativeEntrySwizzled = NO;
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

// 屏蔽 danny 的实时预览层（iOS 17 上画面会畸变/色块拉伸，取景改由原生预览负责）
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
}

static void LFEnsureAttached(void) {
    id coord = LFCoordinator();
    if (!coord || !gViewfinder) return;
    id vc = LFMsg0(coord, "viewfinderVC");
    if (!vc) {
        ((void (*)(id, SEL, id))objc_msgSend)(coord, sel_registerName("attachToViewfinder:"), gViewfinder);
    }
}

static void LFEnsurePaletteChrome(void) {
    LFInstallConfigPatches();
    LFEnsureAttached();
    LFHideDannyPreview();
}

#pragma mark - 风格列表（来自 danny 的 C27StyleRecipeStore）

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
    return out;
}

#pragma mark - 隐藏原生控件（打开调色盘时）

static void LFWalkFindPreview(UIView *v, UIView **best, CGFloat *bestArea) {
    if (!v) return;
    NSString *cn = NSStringFromClass([v class]);
    if ([cn rangeOfString:@"PreviewView"].location != NSNotFound &&
        [cn rangeOfString:@"C27"].location == NSNotFound &&
        [cn rangeOfString:@"LFPalette"].location == NSNotFound) {
        CGFloat a = v.bounds.size.width * v.bounds.size.height;
        if (a > *bestArea) {
            *bestArea = a;
            *best = v;
        }
    }
    for (UIView *s in v.subviews) LFWalkFindPreview(s, best, bestArea);
}

static UIView *LFFindPreview(UIView *root) {
    UIView *best = nil;
    CGFloat bestArea = 0.0;
    LFWalkFindPreview(root, &best, &bestArea);
    return best;
}

// 沿 root -> 原生预览视图 的层级链，把链上每一层的兄弟视图（除调色盘自身）全部隐藏，
// 这样原生控件/模式栏/遮罩不会再叠在调色盘上；关闭时按记录恢复。
static void LFSetPaletteChromeHidden(BOOL hide) {
    UIView *root = gViewfinder ? gViewfinder.view : nil;
    if (hide) {
        if (!gHiddenRecords) gHiddenRecords = [NSMutableArray array];
        [gHiddenRecords removeAllObjects];
        if (!root) return;

        UIView *preview = LFFindPreview(root);
        NSMutableArray<UIView *> *chain = [NSMutableArray array];
        if (preview) {
            for (UIView *v = preview; v; v = v.superview) {
                [chain insertObject:v atIndex:0];
                if (v == root) break;
            }
        }
        if (chain.count == 0 || chain[0] != root) {
            [chain removeAllObjects];
            [chain addObject:root];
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

    // 常见私有动作兜底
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
        // 保持调色盘在最上层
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

#pragma mark - 入口按钮

static void LFSetupFallbackEntry(void) {
    if (gFallbackEntry || !gViewfinder) return;
    UIView *root = gViewfinder.view;
    if (!root) return;

    UIButton *btn = [[UIButton alloc] initWithFrame:CGRectMake(0, 0, 46, 46)];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.layer.cornerRadius = 23.0;
    btn.layer.masksToBounds = YES;
    btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.5];
    btn.layer.borderWidth = 0.8;
    btn.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.35] CGColor];
    if (@available(iOS 13.0, *)) {
        UIImage *img = [UIImage systemImageNamed:@"paintpalette.fill"];
        if (img) {
            UIImageSymbolConfiguration *conf =
                [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightMedium];
            UIImage *tinted = [img imageByApplyingSymbolConfiguration:conf];
            if (tinted) {
                [btn setImage:tinted forState:UIControlStateNormal];
                btn.tintColor = [UIColor whiteColor];
            }
        }
    }
    if (!btn.currentImage) {
        [btn setTitle:@"调色" forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    }
    btn.accessibilityLabel = @"调色盘";
    [btn addTarget:gDelegate action:@selector(handleEntryTap) forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:btn];

    [NSLayoutConstraint activateConstraints:@[
        [btn.widthAnchor constraintEqualToConstant:46.0],
        [btn.heightAnchor constraintEqualToConstant:46.0],
        [btn.trailingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.trailingAnchor constant:-10.0],
        [btn.centerYAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.centerYAnchor constant:-30.0],
    ]];

    gFallbackEntry = btn;
}

// 在原生相机上滑二级菜单里找「滤镜」按钮（CAMFilterButton / 文案含 滤镜·Filters），
// 在它旁边放一个同尺寸的调色盘按钮；找不到就不动，用悬浮按钮兜底。
static void LFWalkFindFilter(UIView *v, UIView **found) {
    if (!v || *found) return;
    NSString *cn = NSStringFromClass([v class]);
    if ([cn rangeOfString:@"Filter" options:NSCaseInsensitiveSearch].location != NSNotFound &&
        [cn rangeOfString:@"C27"].location == NSNotFound &&
        [v isKindOfClass:[UIControl class]] &&
        v.bounds.size.width >= 24.0 && v.bounds.size.height >= 24.0) {
        *found = v;
        return;
    }
    NSString *label = v.accessibilityLabel ?: @"";
    if ([label rangeOfString:@"滤镜"].location != NSNotFound ||
        [label rangeOfString:@"Filters"].location != NSNotFound) {
        if ([v isKindOfClass:[UIControl class]] || v.gestureRecognizers.count > 0) {
            *found = v;
            return;
        }
    }
    for (UIView *s in v.subviews) LFWalkFindFilter(s, found);
}

static UIView *LFFindNativeFilterButton(UIView *root) {
    UIView *found = nil;
    LFWalkFindFilter(root, &found);
    return found;
}

static void LFInstallNativeEntryIfFound(void) {
    if (gNativeEntry || !gViewfinder) return;
    UIView *root = gViewfinder.view;
    if (!root) return;

    UIView *filterBtn = LFFindNativeFilterButton(root);
    if (!filterBtn || !filterBtn.superview) return;
    UIView *superview = filterBtn.superview;
    CGFloat side = MAX(filterBtn.bounds.size.width, 34.0);

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.36];
    btn.layer.cornerRadius = side * 0.5;
    btn.layer.masksToBounds = YES;
    if (@available(iOS 13.0, *)) {
        UIImage *img = [UIImage systemImageNamed:@"paintpalette.fill"];
        if (img) {
            UIImageSymbolConfiguration *conf =
                [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightMedium];
            UIImage *tinted = [img imageByApplyingSymbolConfiguration:conf];
            if (tinted) {
                [btn setImage:tinted forState:UIControlStateNormal];
                btn.tintColor = [UIColor whiteColor];
            }
        }
    }
    if (!btn.currentImage) {
        [btn setTitle:@"调色" forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    }
    btn.accessibilityLabel = @"调色盘";
    [btn addTarget:gDelegate action:@selector(handleEntryTap) forControlEvents:UIControlEventTouchUpInside];

    gNativeEntry = btn;
    gFilterButtonRef = filterBtn;

    if ([superview isKindOfClass:[UIStackView class]]) {
        UIStackView *stack = (UIStackView *)superview;
        [stack addArrangedSubview:btn];
        [NSLayoutConstraint activateConstraints:@[
            [btn.widthAnchor constraintEqualToConstant:side],
            [btn.heightAnchor constraintEqualToConstant:side],
        ]];
    } else {
        [superview addSubview:btn];
        btn.frame = CGRectMake(filterBtn.frame.origin.x - side - 10.0,
                               filterBtn.frame.origin.y + (filterBtn.frame.size.height - side) * 0.5,
                               side, side);
        if (!gNativeEntrySwizzled) {
            Class svCls = [superview class];
            Method m = class_getInstanceMethod(svCls, @selector(layoutSubviews));
            if (m) {
                __block IMP origImp = method_getImplementation(m);
                IMP newImp = imp_implementationWithBlock(^(UIView *sv, SEL _cmd) {
                    ((void (*)(id, SEL))origImp)(sv, _cmd);
                    UIView *fb = gFilterButtonRef;
                    UIButton *ne = gNativeEntry;
                    if (ne && fb && ne.superview == sv && fb.superview == sv) {
                        CGRect f = fb.frame;
                        CGFloat s = MAX(f.size.width, 34.0);
                        ne.frame = CGRectMake(f.origin.x - s - 10.0,
                                              f.origin.y + (f.size.height - s) * 0.5,
                                              s, s);
                        ne.layer.cornerRadius = s * 0.5;
                    }
                });
                method_setImplementation(m, newImp);
                gNativeEntrySwizzled = YES;
            }
        }
    }

    if (gFallbackEntry && !gFallbackEntry.hidden) {
        gFallbackEntry.hidden = YES;
    }
}

#pragma mark - Hooks

%hook CAMViewfinderViewController

- (void)viewDidLoad {
    %orig;
    gViewfinder = self;
    if (!gDelegate) {
        gDelegate = [[LFPaletteDelegate alloc] init];
    }
    LFInstallConfigPatches();
    LFEnsureAttached();
    LFSetupFallbackEntry();
    LFInstallNativeEntryIfFound();

    __weak CAMViewfinderViewController *weakVC = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (weakVC) {
            LFEnsureAttached();
            LFInstallNativeEntryIfFound();
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (weakVC) {
            LFInstallNativeEntryIfFound();
        }
    });
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    gViewfinder = self;
    LFEnsurePaletteChrome();
    LFSetupFallbackEntry();
    LFInstallNativeEntryIfFound();
}

%end

%hook C27StylePreviewView

// iOS 17 上 danny 的 Metal 实时预览会畸变，直接永远隐藏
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

- (void)applyLegacyChromeVisibility {
    %orig;
    LFHideDannyPreview();
}

%end

%ctor {
    // 尽早覆盖 C27Config 的布尔 getter，避免 danny 在 attach 前读到默认值
    LFInstallConfigPatches();
}
