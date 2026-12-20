// Camera27PaletteHost
// 只留 danny Camera27Port 的调色盘：原生相机 + 悬浮按钮 + C27StylePadView
// 通过强制覆盖 C27Config 的布尔 getter 关闭 Chrome/液态玻璃/专业/直方图/EXIF 等模块。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

@interface CAMViewfinderViewController : UIViewController
@end

@class C27PaletteDelegate;

static BOOL gPatched = NO;
static BOOL gPaletteOpen = NO;
static CAMViewfinderViewController *gViewfinder = nil; // unretained, owned by UIKit
static UIView *gSheetContainer = nil;
static UIView *gPadView = nil;
static UIButton *gEntryButton = nil;
static C27PaletteDelegate *gDelegate = nil;

static void LFInstallConfigPatches(void);
static void LFEnforceLegacyChrome(void);
static void LFOpenPalette(void);
static void LFDismissPalette(void);

#pragma mark - danny 类的运行时桥接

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

static void LFRefreshPreviewVisibility(void) {
    id coord = LFCoordinator();
    if (!coord) return;
    id spv = ((id (*)(id, SEL))objc_msgSend)(coord, sel_registerName("stylePreviewView"));
    if (spv) {
        ((void (*)(id, SEL))objc_msgSend)(spv, sel_registerName("refreshVisibility"));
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
    LFRefreshPreviewVisibility();
    if (persist && cfg) {
        ((void (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("synchronize"));
    }
}

#pragma mark - 强制开关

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
    id vc = ((id (*)(id, SEL))objc_msgSend)(coord, sel_registerName("viewfinderVC"));
    if (!vc) {
        ((void (*)(id, SEL, id))objc_msgSend)(coord, sel_registerName("attachToViewfinder:"), gViewfinder);
    }
}

static void LFEnforceLegacyChrome(void) {
    LFInstallConfigPatches();
    id coord = LFCoordinator();
    if (coord) {
        ((void (*)(id, SEL))objc_msgSend)(coord, sel_registerName("applyLegacyChromeVisibility"));
    }
    LFRefreshPreviewVisibility();
}

#pragma mark - 调色盘面板

static CGRect LFPadFrameForRoot(UIView *root) {
    CGRect b = root.bounds;
    CGFloat w = b.size.width - 32.0;
    if (w < 100.0) w = b.size.width;
    CGFloat h = 258.0;
    CGFloat bottom = 0.0;
    if (@available(iOS 11.0, *)) {
        bottom = root.safeAreaInsets.bottom;
    }
    CGFloat y = b.size.height - h - bottom - 16.0;
    if (y < 0.0) y = 0.0;
    return CGRectMake(16.0, y, w, h);
}

static void LFOpenPalette(void) {
    if (gPaletteOpen || !gViewfinder) return;
    UIView *root = gViewfinder.view;
    if (!root) return;

    LFInstallConfigPatches();
    LFEnsureAttached();

    Class padCls = objc_getClass("C27StylePadView");
    if (!padCls) return;

    UIView *container = [[UIView alloc] initWithFrame:root.bounds];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    container.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];

    id pad = ((id (*)(id, SEL))objc_msgSend)((id)padCls, sel_registerName("alloc"));
    pad = ((id (*)(id, SEL, CGRect))objc_msgSend)(pad, sel_registerName("initWithFrame:"), LFPadFrameForRoot(root));
    if (!pad) {
        [container release];
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(pad, sel_registerName("setDelegate:"), gDelegate);
    [container addSubview:(UIView *)pad];
    [root addSubview:container];

    gSheetContainer = container;
    gPadView = (UIView *)pad;
    gPaletteOpen = YES;
    if (gEntryButton) gEntryButton.hidden = YES;
}

static void LFDismissPalette(void) {
    if (!gPaletteOpen) return;
    id cfg = LFConfig();
    if (cfg) {
        ((void (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("synchronize"));
    }
    gPaletteOpen = NO;
    UIView *container = gSheetContainer;
    gSheetContainer = nil;
    gPadView = nil;
    [container removeFromSuperview];
    [container release];
    if (gEntryButton) gEntryButton.hidden = NO;
}

@interface C27PaletteDelegate : NSObject
- (void)handleEntryTap;
@end

@implementation C27PaletteDelegate

- (void)handleEntryTap {
    LFOpenPalette();
}

- (void)stylePadView:(id)pad didUpdateCastName:(NSString *)castName
             toneBias:(float)toneBias
            colorBias:(float)colorBias
        castIntensity:(float)castIntensity
        texturePreset:(NSInteger)texturePreset
     textureIntensity:(float)textureIntensity
         textureGrain:(float)textureGrain {
    (void)pad;
    LFApplyStyle(castName, toneBias, colorBias, castIntensity,
                 (long)texturePreset, textureIntensity, textureGrain, NO);
}

- (void)stylePadViewDidRequestDismiss:(id)pad {
    (void)pad;
    LFDismissPalette();
}

@end

#pragma mark - 悬浮入口按钮

static void LFSetupEntryButton(void) {
    if (gEntryButton || !gViewfinder) return;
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

    gEntryButton = btn;
}

#pragma mark - Hooks

%hook CAMViewfinderViewController

- (void)viewDidLoad {
    %orig;
    gViewfinder = self;
    if (!gDelegate) {
        gDelegate = [[C27PaletteDelegate alloc] init];
    }
    LFInstallConfigPatches();
    LFEnforceLegacyChrome();
    LFSetupEntryButton();
}

%end
