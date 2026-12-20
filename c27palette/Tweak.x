// Camera27PaletteHost 0.8.0（独立精简版）
// 不再依赖 danny 的 Camera 27.3 移植版安装包：
//   - 本包自带精简后的风格引擎（Camera27Engine.dylib）与调色盘配方/渐变资源
//   - 启动时 dlopen 引擎（临时改掉 mainBundle.bundleIdentifier，屏蔽引擎自带的
//     iOS 18 相机 hook，避免它在 iOS 17 上崩溃/改写原生控件/增加相册观察者）
//   - 自己挂载实时预览：AVCaptureVideoDataOutput 抽帧 → C27FrameBus →
//     C27StylePreviewView(Metal) 叠加在原生取景窗上，取景窗实时变色
//   - 拍后在 CAMPersistenceController 写文件前把当前风格烘焙进照片像素
//     （先缩到最长边 2016 渲染再高质量放大回原尺寸，控制 Metal 显存峰值；
//       标记/日志写在 App 沙盒 Caches，保证崩溃自保护可靠生效）
//   - 自绘 iOS 18 风格调色盘（LFPalette18View），入口与原生实况按钮同一行

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import <unistd.h>
#import <stdlib.h>
#include <math.h>
#import "LFPalette18View.h"

@interface CAMViewfinderViewController : UIViewController
@end

@interface C27StylePreviewView : UIView
@end

@interface C27CameraCoordinator : NSObject
@end

@interface LFPalettePreviewClipView : UIView
@end

// 自己挂的取景抽帧器：AVCaptureVideoDataOutput → C27FrameBus（实时预览的输入）
@interface LFTapRelay : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) AVCaptureVideoDataOutput *output;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) BOOL attached;
@property (nonatomic, assign) unsigned long frames;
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

// 实时预览
static UIView *gPreviewClip = nil;
static UIView *gStylePreviewView = nil;
static LFTapRelay *gTapRelay = nil;
static __unsafe_unretained AVCaptureVideoPreviewLayer *gNativePreviewLayer = nil;
static volatile int gPreviewPaused = 0;
static CGSize gPreviewTexSize = {3.0, 4.0};
static BOOL gFrontCamera = NO;
static double gLastPreviewLayoutLog = 0.0;
static volatile BOOL gStyleRenderActive = YES;
static volatile long gPreviewFrames = 0;
static __weak AVCaptureSession *gTapSession = nil;

static NSString *gCurCast = nil;
static long gTexPreset = 0;
static float gTexIntensity = 0.0f;
static float gTexGrain = 0.0f;

static void LFInstallConfigPatches(void);
static void LFOpenPalette(void);
static void LFDismissPalette(void);
static void LFEnsurePaletteChrome(void);
static void LFLayoutEntryButton(void);
static id LFSharedStore(void);
static id LFSharedBus(void);
static void LFEnsurePreviewPipeline(void);
static void LFLayoutStylePreview(void);
static BOOL LFCurrentStyleIsActive(void);
static void LFRefreshStylePreviewVisibility(void);
static UIView *LFFindPreview(UIView *root);

#pragma mark - 日志与标记（写在 App 沙盒 Caches 里，沙盒内一定可写）

static NSString *LFCacheDir(void) {
    static NSString *dir = nil;
    if (!dir) {
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *base = paths.firstObject;
        if (base.length == 0) base = NSTemporaryDirectory();
        dir = [base copy];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                    withIntermediateDirectories:YES
                                                     attributes:nil
                                                          error:NULL];
    }
    return dir;
}

static NSString *LFCacheFile(NSString *name) {
    return [LFCacheDir() stringByAppendingPathComponent:name];
}

static void LFLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!d) return;
    FILE *f = fopen(LFCacheFile(@"C27Palette.log").UTF8String, "a");
    if (f) {
        fwrite(d.bytes, 1, d.length, f);
        fclose(f);
    }
    // 尽量在常见路径也留一份（沙盒外通常没权限，失败忽略）
    FILE *f2 = fopen("/var/mobile/Library/Caches/C27Palette.log", "a");
    if (f2) {
        fwrite(d.bytes, 1, d.length, f2);
        fclose(f2);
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

static id LFSharedBus(void) {
    Class c = objc_getClass("C27FrameBus");
    if (!c) return nil;
    if ([c respondsToSelector:sel_registerName("sharedBus")]) {
        return ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("sharedBus"));
    }
    return nil;
}

// 自带的风格引擎（从 danny 的包中抽出的精简依赖：只保留引擎与配方资源）
// dlopen 引擎期间临时把 mainBundle.bundleIdentifier 变成别的值：引擎的 __init_offsets
// 只在它是 com.apple.camera 时才安装一整套 iOS 18 Camera hook（在 iOS 17 上会冲突/崩溃）。
// 这些 hook 我们不需要：实时预览与写盘烘焙由本 tweak 自己做。
static IMP gOrigBundleIdentifierIMP = NULL;
static volatile int gEngineBootstrapping = 0;

static NSString *LFBundleIdentifierBootstrap(id self, SEL _cmd) {
    if (gEngineBootstrapping && self == [NSBundle mainBundle]) return @"com.hkx.c27palette.bootstrap";
    if (gOrigBundleIdentifierIMP) return ((id (*)(id, SEL))gOrigBundleIdentifierIMP)(self, _cmd);
    return nil;
}

static void LFInstallBundleIdentifierGuard(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class bcls = objc_getClass("NSBundle");
    Method m = bcls ? class_getInstanceMethod(bcls, sel_registerName("bundleIdentifier")) : NULL;
    if (!m) return;
    gOrigBundleIdentifierIMP = method_setImplementation(m, (IMP)LFBundleIdentifierBootstrap);
    installed = YES;
    LFLog(@"engine bootstrap: bundleIdentifier guard installed");
}

static void LFLoadEngineIfNeeded(void) {
    if (objc_getClass("C27Config")) return;
    const char *paths[] = {
        "/var/jb/Library/Application Support/Camera27Palette/Camera27Engine.dylib",
        "/var/jb/Library/MobileSubstrate/DynamicLibraries/Camera27Port.dylib",
        NULL
    };
    LFInstallBundleIdentifierGuard();
    gEngineBootstrapping = 1;
    for (int i = 0; paths[i]; i++) {
        void *h = dlopen(paths[i], RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            gEngineBootstrapping = 0;
            LFLog(@"engine loaded (native camera hooks suppressed): %s", paths[i]);
            return;
        }
        const char *err = dlerror();
        LFLog(@"engine dlopen failed: %s (%s)", paths[i], err ? err : "?");
    }
    gEngineBootstrapping = 0;
}

// ---- 引擎类方法直接覆盖（引擎是后 dlopen 的，Logos %hook 可能因类尚未加载而失效）----

static void LFHideDannyChromeOnly(void);

static void LFCoordApplyLegacyChrome(id self, SEL _cmd) {
    (void)_cmd;
    (void)self;
    LFHideDannyChromeOnly();
}
static void LFCoordBringNative(id self, SEL _cmd, id arg) {
    (void)_cmd; (void)self; (void)arg;
    LFHideDannyChromeOnly();
}
// 引擎原本在拍后把待处理照片入队，再由相册变更观察者异步重渲染并写成
// PHContentEditingOutput 编辑版本。相机 App 通常只有「仅添加照片」权限，
// 观察者根本注册不上；而且我们已在写文件前把风格烘焙进像素，这里直接空操作避免二次调色。
static void LFCoordIgnorePendingStill(id self, SEL _cmd, id photo) {
    (void)self; (void)_cmd; (void)photo;
}

static void LFInstallEngineOverrides(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class coord = objc_getClass("C27CameraCoordinator");
    if (coord) {
        installed = YES;
        Method m1 = class_getInstanceMethod(coord, sel_registerName("applyLegacyChromeVisibility"));
        if (m1) method_setImplementation(m1, (IMP)LFCoordApplyLegacyChrome);
        Method m2 = class_getInstanceMethod(coord, sel_registerName("bringNativeCoreControlsToFrontIfNeeded:"));
        if (m2) method_setImplementation(m2, (IMP)LFCoordBringNative);
        Method m3 = class_getInstanceMethod(coord, sel_registerName("recordPendingStillFromPhoto:"));
        if (m3) method_setImplementation(m3, (IMP)LFCoordIgnorePendingStill);
        // 注意：不再覆盖 C27StylePreviewView 的 refreshVisibility，让引擎自己的
        // needsLivePreviewPass / addConsumer 逻辑正常工作，取景窗才能实时变色。
        LFLog(@"coordinator overrides installed (preview kept alive)");
    }
}

// 只藏引擎自带的新版 chrome 浮层，同样不碰实时预览层
static void LFHideDannyChromeOnly(void) {
    id coord = LFCoordinator();
    if (!coord) return;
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
    gStyleRenderActive = LFCurrentStyleIsActive();
    LFHideDannyChromeOnly();
    LFRefreshStylePreviewVisibility();
    if (persist && cfg) {
        ((void (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("synchronize"));
    }
}

#pragma mark - 拍后烘焙风格（写文件前直接改像素，不依赖相册权限）

// ---- 烘焙自保护：任何一次烘焙/预热导致进程被杀，下次启动自动降级为「不烘焙」 ----
// 标记文件放在 Caches：
//   C27.bake.running —— 正在渲染（正常结束会删除；若下次启动还在，说明上次死在这里）
//   C27.bake.failed  —— 最近一次失败/崩溃时间戳；6 小时内不再烘焙，相机与相册保持可用
//   C27.nobake       —— 手动开关：存在则永不烘焙（可用于排障）
static BOOL gBakeDisabled = NO;
static BOOL gBakeGuardDone = NO;
static id gBakeLock = nil;
static NSString *LFBakeRunningPath(void) { return LFCacheFile(@"C27.bake.running"); }
static NSString *LFBakeFailedPath(void) { return LFCacheFile(@"C27.bake.failed"); }
static NSString *LFNoBakePath(void) { return LFCacheFile(@"C27.nobake"); }

static double LFFileAge(NSString *path) {
    struct stat st;
    if (stat(path.UTF8String, &st) != 0) return -1.0;
    return [[NSDate date] timeIntervalSince1970] - (double)st.st_mtime;
}
static void LFMarkerWrite(NSString *path, NSString *text) {
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    [d writeToFile:path options:NSDataWritingAtomic error:NULL];
}
static void LFMarkerClear(NSString *path) {
    unlink(path.UTF8String);
}

static void LFBakeGuardCheck(void) {
    if (gBakeGuardDone) return;
    gBakeGuardDone = YES;
    if (!gBakeLock) gBakeLock = [[NSObject alloc] init];

    if (access(LFNoBakePath().UTF8String, F_OK) == 0) {
        gBakeDisabled = YES;
        LFLog(@"bake: disabled (C27.nobake present)");
        return;
    }
    if (access(LFBakeRunningPath().UTF8String, F_OK) == 0) {
        NSString *step = [NSString stringWithContentsOfFile:LFBakeRunningPath()
                                                  encoding:NSUTF8StringEncoding
                                                     error:NULL];
        LFLog(@"bake: previous session died during bake/warmup step=[%@]", step ?: @"?");
        LFMarkerClear(LFBakeRunningPath());
        LFMarkerWrite(LFBakeFailedPath(),
                      [NSString stringWithFormat:@"%.0f", [[NSDate date] timeIntervalSince1970]]);
    }
    double age = LFFileAge(LFBakeFailedPath());
    if (age >= 0.0 && age < 15.0 * 60.0) {
        gBakeDisabled = YES;
        LFLog(@"bake: recent failure %.0fs ago -> disabled this session (camera still saves photos)",
              age);
    }
}

// 按目标尺寸高质量缩放 CGImage（RGBA8，小图渲染 / 放大回原尺寸都用它）
static CGImageRef LFCreateScaledImage(CGImageRef src, size_t w, size_t h) {
    if (!src || w == 0 || h == 0) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return NULL;
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), src);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return out;
}

// 读当前配置判断风格是否真的需要出图（与渲染器 needsLivePreviewPass 的判定一致）
static BOOL LFCurrentStyleIsActive(void) {
    id cfg = LFConfig();
    if (!cfg) return NO;
    NSString *cast = LFMsg0(cfg, "activeStyleCast");
    if (![cast isKindOfClass:[NSString class]] || cast.length == 0) cast = @"Standard";
    float tone = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("styleToneBias"));
    float color = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("styleColorBias"));
    long preset = ((long (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("texturePreset"));
    float texInt = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("textureIntensity"));
    float grain = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("textureGrain"));

    BOOL paletteActive;
    Class ps = objc_getClass("C27PaletteStage");
    if (ps && [ps respondsToSelector:sel_registerName("isIdentityCast:toneBias:colorBias:")]) {
        paletteActive = !((BOOL (*)(id, SEL, id, float, float))objc_msgSend)(
            (id)ps, sel_registerName("isIdentityCast:toneBias:colorBias:"), cast, tone, color);
    } else {
        paletteActive = !([cast isEqualToString:@"Standard"] || [cast isEqualToString:@"None"]);
    }
    BOOL texActive;
    Class ts = objc_getClass("C27TextureStage");
    if (ts && [ts respondsToSelector:sel_registerName("isActiveForPreset:intensity:")]) {
        texActive = ((BOOL (*)(id, SEL, long, float))objc_msgSend)(
            (id)ts, sel_registerName("isActiveForPreset:intensity:"), preset, texInt);
    } else {
        texActive = (preset > 0 && texInt > 0.001f);
    }
    BOOL grainActive;
    Class gs = objc_getClass("C27GrainStage");
    if (gs && [gs respondsToSelector:sel_registerName("isActiveForGrainIntensity:")]) {
        grainActive = ((BOOL (*)(id, SEL, float))objc_msgSend)(
            (id)gs, sel_registerName("isActiveForGrainIntensity:"), grain);
    } else {
        grainActive = (grain > 0.001f);
    }
    return paletteActive || texActive || grainActive;
}

// 把当前风格应用到一张照片数据（HEIC/HEIF/JPEG）上，返回重新编码后的数据；
// 不需要调色或不是支持的图片格式时返回 nil（调用方原样写盘）。
static NSData *LFMaybeRenderPhotoDataInner(NSData *data) {
    if (data.length < 128) return nil;

    id cfg = LFConfig();
    id renderer = LFRenderer();
    if (!cfg || !renderer) return nil;

    NSString *cast = LFMsg0(cfg, "activeStyleCast");
    if (![cast isKindOfClass:[NSString class]] || cast.length == 0) cast = @"Standard";
    float tone = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("styleToneBias"));
    float color = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("styleColorBias"));
    float intensity = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("stylePaletteIntensity"));
    long preset = ((long (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("texturePreset"));
    float texInt = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("textureIntensity"));
    float grain = ((float (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("textureGrain"));

    if (!LFCurrentStyleIsActive()) return nil;

    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;
    CFStringRef type = CGImageSourceGetType(src);
    NSString *typeStr = type ? [(__bridge NSString *)type copy] : @"";
    BOOL supported = ([typeStr isEqualToString:@"public.heic"] ||
                      [typeStr isEqualToString:@"public.heif"] ||
                      [typeStr isEqualToString:@"public.jpeg"]);
    if (!supported) {   // ProRAW 等格式留给系统，不乱动
        CFRelease(src);
        return nil;
    }
    CGImageRef srcImg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    if (!srcImg) {
        CFRelease(src);
        LFLog(@"bake: decode failed type=%@", typeStr);
        return nil;
    }
    size_t pw = CGImageGetWidth(srcImg);
    size_t ph = CGImageGetHeight(srcImg);
    if (pw == 0 || ph == 0) {
        CGImageRelease(srcImg);
        CFRelease(src);
        return nil;
    }
    // 控制 Metal 显存峰值：最长边超过 2016 先缩到 2016（约原图 1/2 边长）交给引擎渲染，渲染后再高质量放大回原尺寸
    const size_t kLFMaxRenderSide = 2016;
    size_t rw = pw, rh = ph;
    CGImageRef renderSrc = NULL;
    if (MAX(pw, ph) > kLFMaxRenderSide) {
        if (pw >= ph) {
            rw = kLFMaxRenderSide;
            rh = (size_t)llround((double)ph * (double)kLFMaxRenderSide / (double)pw);
        } else {
            rh = kLFMaxRenderSide;
            rw = (size_t)llround((double)pw * (double)kLFMaxRenderSide / (double)ph);
        }
        if (rw > 0 && rh > 0) renderSrc = LFCreateScaledImage(srcImg, rw, rh);
    }
    BOOL downscaled = (renderSrc != NULL);
    if (!renderSrc) {
        rw = pw;
        rh = ph;
        renderSrc = CGImageRetain(srcImg);
    }
    CGImageRelease(srcImg);
    UIImage *inImage = [UIImage imageWithCGImage:renderSrc];
    CGImageRelease(renderSrc);

    id coord = LFCoordinator();
    BOOL front = NO;
    BOOL night = NO;
    if (coord) {
        front = ((BOOL (*)(id, SEL))objc_msgSend)(coord, sel_registerName("lastFrontCamera"));
        night = ((BOOL (*)(id, SEL))objc_msgSend)(coord, sel_registerName("lastNightMode"));
    }

    // 确认 Metal 上下文（首次调用会在后台/写盘线程在线编译 MSL 着色器）
    Class mc = objc_getClass("C27MetalContext");
    if (mc) {
        id ctx = ((id (*)(id, SEL))objc_msgSend)((id)mc, sel_registerName("sharedContext"));
        if (!ctx) {
            CFRelease(src);
            LFLog(@"bake: metal context unavailable cast=%@", cast);
            return nil;
        }
    }

    LFMarkerWrite(LFBakeRunningPath(), @"bake:render");
    NSDate *t0 = [NSDate date];
    UIImage *outImage = ((UIImage *(*)(id, SEL, id, id, id, id, id,
                                       float, float, float, long, float, float, BOOL, BOOL))objc_msgSend)(
        renderer,
        sel_registerName("renderStillImage:personMatte:skinMatte:skyMatte:castName:toneBias:colorBias:castIntensity:texturePreset:textureIntensity:textureGrain:isFrontCamera:isNightMode:"),
        inImage, nil, nil, nil, cast, tone, color, intensity, preset, texInt, grain, front, night);
    LFMarkerWrite(LFBakeRunningPath(), @"bake:encode");
    double renderMs = -[t0 timeIntervalSinceNow] * 1000.0;
    CGImageRef outCG = outImage ? outImage.CGImage : NULL;
    if (!outCG || outCG == inImage.CGImage) {
        CFRelease(src);
        LFLog(@"bake: render returned input cast=%@ (%.0fms)", cast, renderMs);
        return nil;
    }
    LFLog(@"bake: render ok %.0fms cast=%@ render=%zux%zu%s", renderMs, cast, rw, rh,
          downscaled ? " (downscaled)" : "");

    CGImageRef finalCG = CGImageRetain(outCG);
    if (downscaled && (rw != pw || rh != ph)) {
        CGImageRef up = LFCreateScaledImage(outCG, pw, ph);
        if (up) {
            CGImageRelease(finalCG);
            finalCG = up;
        } else {
            LFLog(@"bake: upscale failed, keep %zux%zu", rw, rh);
        }
    }

    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    NSMutableData *outData = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)outData, type, 1, NULL);
    if (dest) {
        CGImageDestinationAddImage(dest, finalCG, (__bridge CFDictionaryRef)props);
    }
    BOOL ok = dest && CGImageDestinationFinalize(dest);
    if (dest) CFRelease(dest);
    BOOL fallbackJPEG = NO;
    if (!ok) {
        // HEIC 编码失败时退回 JPEG
        [outData setLength:0];
        fallbackJPEG = YES;
        dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)outData, CFSTR("public.jpeg"), 1, NULL);
        if (dest) {
            CGImageDestinationAddImage(dest, finalCG, (__bridge CFDictionaryRef)props);
            ok = CGImageDestinationFinalize(dest);
            CFRelease(dest);
        }
    }
    CGImageRelease(finalCG);
    CFRelease(src);
    if (!ok || outData.length == 0) {
        LFLog(@"bake: encode failed cast=%@ type=%@", cast, typeStr);
        return nil;
    }
    double ms = -[t0 timeIntervalSinceNow] * 1000.0;
    LFLog(@"bake: ok cast=%@ type=%@%@ tone=%.2f color=%.2f int=%.2f tex=%ld/%.2f/%.2f grain=%.2f %zux%zu -> %luB %.0fms",
          cast, typeStr, fallbackJPEG ? @"->jpeg" : @"", tone, color, intensity, preset, texInt, grain,
          pw, ph, (unsigned long)outData.length, ms);
    return [outData copy];
}

// 0.8.1 安全版：先彻底关闭写盘 Metal 烘焙（0.7/0.8 拍照闪退且无照片，优先保证照片能保存）
static BOOL gLFStillBakeEnabled = NO;

static NSData *LFMaybeRenderPhotoData(id dataObj) {
    LFBakeGuardCheck();
    if (!gLFStillBakeEnabled) return nil;
    if (gBakeDisabled) return nil;
    if (![dataObj isKindOfClass:[NSData class]]) return nil;
    NSData *data = (NSData *)dataObj;

    NSData *result = nil;
    @synchronized(gBakeLock) {
        @autoreleasepool {
            @try {
                result = LFMaybeRenderPhotoDataInner(data);
            } @catch (NSException *e) {
                LFLog(@"bake: exception %@: %@", e.name, e.reason);
                result = nil;
            }
        }
        LFMarkerClear(LFBakeRunningPath());
    }
    return result;
}

// ---- 调色盘打开后在后台预热一次：提前编译 Metal 着色器管线，避免写盘时才第一次编译 ----

static UIImage *LFWarmupTestImage(void) {
    const size_t w = 96, h = 72;
    uint8_t *buf = (uint8_t *)calloc(w * h * 4, 1);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!buf || !cs) {
        if (buf) free(buf);
        if (cs) CGColorSpaceRelease(cs);
        return nil;
    }
    for (size_t y = 0; y < h; y++) {
        for (size_t x = 0; x < w; x++) {
            uint8_t *p = buf + (y * w + x) * 4;
            p[0] = (uint8_t)(40 + x * 160 / w);
            p[1] = (uint8_t)(60 + y * 140 / h);
            p[2] = 120;
            p[3] = 255;
        }
    }
    CGContextRef ctx = CGBitmapContextCreate(buf, w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(buf);
        return nil;
    }
    CGImageRef cg = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    free(buf);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

static void LFStartWarmupIfNeeded(void) {
    static BOOL sScheduled = NO;
    LFBakeGuardCheck();
    if (!gLFStillBakeEnabled) return;
    if (sScheduled || gBakeDisabled) return;
    sScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                @synchronized(gBakeLock) {
                    @try {
                        id cfg = LFConfig();
                        id renderer = LFRenderer();
                        if (!cfg || !renderer) return;
                        if (access(LFBakeRunningPath().UTF8String, F_OK) == 0) return;   // 已有烘焙在跑
                        UIImage *test = LFWarmupTestImage();
                        if (!test) return;

                        // 选一个非 Standard 的风格，确保真的走 Metal 渲染而不是直接返回原图
                        NSString *cast = @"BrightPop";
                        float tone = 0.0f, color = 0.0f, intensity = 1.0f;
                        long preset = 0;
                        float texInt = 0.0f, grain = 0.0f;
                        id store = LFSharedStore();
                        id stylesObj = store ? LFMsg0(store, "allStyles") : nil;
                        Class psc = objc_getClass("C27PaletteStage");
                        if (psc && [stylesObj isKindOfClass:[NSArray class]]) {
                            for (id d in (NSArray *)stylesObj) {
                                NSString *cn = LFMsg0(d, "castName");
                                if (![cn isKindOfClass:[NSString class]] || cn.length == 0) continue;
                                float tt = ((float (*)(id, SEL))objc_msgSend)(d, sel_registerName("defaultToneBias"));
                                float cc = ((float (*)(id, SEL))objc_msgSend)(d, sel_registerName("defaultColorBias"));
                                BOOL ident = ((BOOL (*)(id, SEL, id, float, float))objc_msgSend)(
                                    (id)psc, sel_registerName("isIdentityCast:toneBias:colorBias:"), cn, tt, cc);
                                if (!ident) { cast = [cn copy]; tone = tt; color = cc; break; }
                            }
                        }
                        if ([cast isEqualToString:@"Standard"]) cast = @"BrightPop";

                        LFMarkerWrite(LFBakeRunningPath(), @"warmup:render");
                        NSDate *t0 = [NSDate date];
                        UIImage *out = ((UIImage *(*)(id, SEL, id, id, id, id, id,
                                                      float, float, float, long, float, float, BOOL, BOOL))objc_msgSend)(
                            renderer,
                            sel_registerName("renderStillImage:personMatte:skinMatte:skyMatte:castName:toneBias:colorBias:castIntensity:texturePreset:textureIntensity:textureGrain:isFrontCamera:isNightMode:"),
                            test, nil, nil, nil, cast, tone, color, intensity, preset, texInt, grain, NO, NO);
                        double ms = -[t0 timeIntervalSinceNow] * 1000.0;
                        BOOL ok = out && out.CGImage && out.CGImage != test.CGImage;
                        LFLog(@"warmup: %@ %.0fms cast=%@", ok ? @"ok" : @"no-change", ms, cast);
                    } @catch (NSException *e) {
                        LFLog(@"warmup: exception %@: %@", e.name, e.reason);
                    }
                    LFMarkerClear(LFBakeRunningPath());
                }
            }
        });
    });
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

#pragma mark - 实时预览管线（自己抽帧 → C27FrameBus → C27StylePreviewView）

static id LFValueForKeySafe(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (NSException *e) {
        return nil;
    }
}

static AVCaptureSession *LFFindSessionInObject(id obj, int depth) {
    if (!obj || depth < 0) return nil;
    if ([obj isKindOfClass:[AVCaptureSession class]]) return (AVCaptureSession *)obj;
    for (Class c = [obj class]; c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        if (!ivars) continue;
        for (unsigned int i = 0; i < n; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id val = object_getIvar(obj, ivars[i]);
            if (!val) continue;
            if ([val isKindOfClass:[AVCaptureSession class]]) {
                free(ivars);
                return (AVCaptureSession *)val;
            }
            if (depth > 0) {
                NSString *cn = NSStringFromClass([val class]);
                if ([cn rangeOfString:@"Capture" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [cn rangeOfString:@"Engine" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    AVCaptureSession *s = LFFindSessionInObject(val, depth - 1);
                    if (s) {
                        free(ivars);
                        return s;
                    }
                }
            }
        }
        free(ivars);
    }
    return nil;
}

static id LFCaptureEngineFromViewfinder(void) {
    if (!gViewfinder) return nil;
    id ctrl = LFValueForKeySafe(gViewfinder, @"_captureController");
    if (!ctrl) ctrl = LFValueForKeySafe(gViewfinder, @"captureController");
    if (!ctrl) return nil;
    id engine = LFValueForKeySafe(ctrl, @"_captureEngine");
    if (!engine) engine = LFValueForKeySafe(ctrl, @"captureEngine");
    return engine;
}

static AVCaptureSession *LFFindCaptureSession(void) {
    if (!gViewfinder) return nil;
    id engine = LFCaptureEngineFromViewfinder();
    if (engine) {
        id s = LFValueForKeySafe(engine, @"_captureSession");
        if (!s) s = LFValueForKeySafe(engine, @"captureSession");
        if ([s isKindOfClass:[AVCaptureSession class]]) return (AVCaptureSession *)s;
        AVCaptureSession *found = LFFindSessionInObject(engine, 1);
        if (found) return found;
    }
    return LFFindSessionInObject(gViewfinder, 2);
}

static BOOL LFCurrentDeviceIsFront(void) {
    id engine = LFCaptureEngineFromViewfinder();
    id dev = engine ? LFValueForKeySafe(engine, @"currentCameraDevice") : nil;
    if (!dev) dev = engine ? LFValueForKeySafe(engine, @"_currentCameraDevice") : nil;
    if ([dev isKindOfClass:[AVCaptureDevice class]]) {
        return ((AVCaptureDevice *)dev).position == AVCaptureDevicePositionFront;
    }
    return gFrontCamera;
}

@implementation LFTapRelay

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.hkx.c27palette.tap", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (BOOL)attachToSession:(AVCaptureSession *)session {
    if (!session) return NO;
    if (self.output && [session.outputs containsObject:self.output]) {
        self.attached = YES;
        return YES;
    }
    if (!self.output) {
        AVCaptureVideoDataOutput *out = [[AVCaptureVideoDataOutput alloc] init];
        out.alwaysDiscardsLateVideoFrames = YES;
        NSArray<NSNumber *> *fmts = out.availableVideoCVPixelFormatTypes;
        OSType chosen = 0;
        for (NSNumber *n in fmts) {
            if (n.unsignedIntValue == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) { chosen = n.unsignedIntValue; break; }
        }
        if (!chosen) {
            for (NSNumber *n in fmts) {
                if (n.unsignedIntValue == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { chosen = n.unsignedIntValue; break; }
            }
        }
        if (!chosen && fmts.count > 0) chosen = fmts.firstObject.unsignedIntValue;
        if (chosen) {
            out.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(chosen) };
        }
        [out setSampleBufferDelegate:self queue:self.queue];
        self.output = out;
        LFLog(@"preview tap: created VideoDataOutput fmt=0x%x", chosen);
    }
    if (![session.outputs containsObject:self.output]) {
        BOOL ok = NO;
        [session beginConfiguration];
        if ([session canAddOutput:self.output]) {
            [session addOutput:self.output];
            ok = YES;
        }
        [session commitConfiguration];
        if (!ok) {
            LFLog(@"preview tap: canAddOutput=NO");
            return NO;
        }
        LFLog(@"preview tap: added output to session (outputs=%lu)", (unsigned long)session.outputs.count);
    }
    for (AVCaptureConnection *c in self.output.connections) {
        if (c.supportsVideoOrientation) {
            c.videoOrientation = AVCaptureVideoOrientationPortrait;
        }
    }
    self.attached = YES;
    return YES;
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    (void)output;
    if (!sampleBuffer) return;
    if (gPreviewPaused) return;
    if (!gStyleRenderActive) return;

    BOOL front = NO;
    NSArray<AVCaptureInputPort *> *ports = connection.inputPorts;
    if (ports.count > 0) {
        AVCaptureInputPort *p = ports.firstObject;
        if ([p respondsToSelector:sel_registerName("sourceDevice")]) {
            AVCaptureDevice *d = ((AVCaptureDevice *(*)(id, SEL))objc_msgSend)(p, sel_registerName("sourceDevice"));
            if ([d isKindOfClass:[AVCaptureDevice class]]) front = (d.position == AVCaptureDevicePositionFront);
        }
    }
    gFrontCamera = front;

    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (pb) {
        size_t w = CVPixelBufferGetWidth(pb);
        size_t h = CVPixelBufferGetHeight(pb);
        if (w > 0 && h > 0) {
            // 引擎 ingest 会对 width > height 的横向缓冲转 90°，预览纹理的显示尺寸按竖屏算
            CGSize ts = (w > h) ? CGSizeMake((CGFloat)h, (CGFloat)w) : CGSizeMake((CGFloat)w, (CGFloat)h);
            if (!CGSizeEqualToSize(ts, gPreviewTexSize)) gPreviewTexSize = ts;
        }
    }

    id bus = LFSharedBus();
    if (!bus) return;
    ((void (*)(id, SEL, CMSampleBufferRef, BOOL))objc_msgSend)(
        bus, sel_registerName("ingestSampleBuffer:isFrontCamera:"), sampleBuffer, front);

    long f = ++gPreviewFrames;
    if (f == 1 || f % 300 == 0) {
        LFLog(@"preview tap: frames=%ld tex=%.0fx%.0f front=%d", f, gPreviewTexSize.width, gPreviewTexSize.height, front ? 1 : 0);
    }
}

@end

// 对齐/挂载引擎的 Metal 预览层（带按纹理宽高比的 aspect-fill 铺满裁剪，修掉拉伸畸变）
static void LFLayoutStylePreview(void) {
    UIView *root = gViewfinder ? gViewfinder.view : nil;
    if (!root) return;
    id coord = LFCoordinator();
    UIView *spv = coord ? (UIView *)LFMsg0(coord, "stylePreviewView") : nil;
    if (!spv) spv = gStylePreviewView;
    UIView *native = nil;
    if (spv.superview) {
        native = spv.superview;   // 引擎 coordinator 已挂好，直接沿用它的预览容器
    } else {
        native = LFFindPreview(root);
    }
    if (!native) return;

    if (!spv) {
        Class spvCls = objc_getClass("C27StylePreviewView");
        if (!spvCls) return;
        spv = [[spvCls alloc] initWithFrame:native.bounds];
        spv.userInteractionEnabled = NO;
        [native addSubview:spv];
        if (coord && LFResponds(coord, "setStylePreviewView:")) {
            ((void (*)(id, SEL, id))objc_msgSend)(coord, sel_registerName("setStylePreviewView:"), spv);
        }
        LFLog(@"preview: created own C27StylePreviewView");
    }
    if (spv.superview != native) {
        [spv removeFromSuperview];
        [native addSubview:spv];
        LFLog(@"preview: parented stylePreviewView -> %@", NSStringFromClass([native class]));
    }
    gStylePreviewView = spv;
    gNativePreviewLayer = nil;
    native.clipsToBounds = YES;

    CGSize ts = gPreviewTexSize;
    if (ts.width < 1.0 || ts.height < 1.0) ts = CGSizeMake(3.0, 4.0);
    CGRect b = native.bounds;
    if (b.size.width < 1.0 || b.size.height < 1.0) return;
    CGFloat scale = MAX(b.size.width / ts.width, b.size.height / ts.height);
    CGFloat w = ts.width * scale;
    CGFloat h = ts.height * scale;
    CGRect f = CGRectMake(CGRectGetMidX(b) - w * 0.5, CGRectGetMidY(b) - h * 0.5, w, h);
    if (!CGRectEqualToRect(spv.frame, f)) spv.frame = f;
    spv.userInteractionEnabled = NO;
    spv.layer.masksToBounds = YES;

    if ([spv respondsToSelector:sel_registerName("refreshVisibility")]) {
        ((void (*)(id, SEL))objc_msgSend)(spv, sel_registerName("refreshVisibility"));
    }
    if (gStyleRenderActive) {
        if (spv.hidden) spv.hidden = NO;
        spv.alpha = 1.0;
    } else {
        spv.hidden = YES;
        spv.alpha = 0.0;
    }

    double now = [[NSDate date] timeIntervalSince1970];
    if (now - gLastPreviewLayoutLog > 5.0) {
        gLastPreviewLayoutLog = now;
        LFLog(@"preview layout: native=%s bounds=%.0fx%.0f frame=%.0fx%.0f tex=%.0fx%.0f hidden=%d active=%d frames=%ld attached=%d",
              NSStringFromClass([native class]).UTF8String, b.size.width, b.size.height, w, h,
              ts.width, ts.height, spv.hidden ? 1 : 0, gStyleRenderActive ? 1 : 0,
              (long)gPreviewFrames, gTapRelay.attached ? 1 : 0);
    }
}

static void LFRefreshStylePreviewVisibility(void) {
    if ([NSThread isMainThread]) {
        LFLayoutStylePreview();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            LFLayoutStylePreview();
        });
    }
}

static void LFEnsurePreviewPipeline(void) {
    if (!gViewfinder) return;
    if (!objc_getClass("C27Config")) return;
    LFEnsureAttached();
    gStyleRenderActive = LFCurrentStyleIsActive();
    gFrontCamera = LFCurrentDeviceIsFront();

    if (!gTapRelay) {
        gTapRelay = [[LFTapRelay alloc] init];
    }
    if (!gTapSession) {
        AVCaptureSession *s = LFFindCaptureSession();
        if (s) gTapSession = s;
    }
    AVCaptureSession *session = gTapSession;
    if (session && session.isRunning) {
        AVCaptureVideoDataOutput *out = gTapRelay.output;
        if (!out || ![session.outputs containsObject:out]) {
            __weak AVCaptureSession *weakSession = session;
            dispatch_async(gTapRelay.queue, ^{
                AVCaptureSession *strongSession = weakSession;
                if (strongSession) [gTapRelay attachToSession:strongSession];
            });
        }
    }
    LFLayoutStylePreview();
}

static void LFEnsurePaletteChrome(void) {
    LFLoadEngineIfNeeded();
    LFInstallEngineOverrides();
    LFInstallConfigPatches();
    LFEnsurePreviewPipeline();
}

static void LFSchedulePreviewGuard(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        LFEnsurePreviewPipeline();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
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
    static __unsafe_unretained UIView *lastLogged = nil;
    if (best && best != lastLogged) {
        lastLogged = best;
        LFLog(@"preview candidate: %s layer=%s area=%.0f subviews=%lu",
              NSStringFromClass([best class]).UTF8String,
              NSStringFromClass([best.layer class]).UTF8String,
              bestArea, (unsigned long)best.subviews.count);
    }
    return best;
}

// 打开调色盘时隐藏原生控件。
// 只藏「按钮类小控件」和网格/水平仪这类纯装饰层，绝不碰预览视图及其祖先，
// 也不再整链隐藏兄弟——面板本身是全屏黑底+取景窗镂空，洞外的控件本来就看不见。
static void LFCollectControlsToHide(UIView *v, UIView *root, NSSet<UIView *> *previewAncestors) {
    if (!v) return;
    if (v == (UIView *)gPaletteView || v == (UIView *)gEntryButton) return;   // 不进入我们自己的视图
    NSString *cn = NSStringFromClass([v class]);
    if ([cn hasPrefix:@"LFPalette"] || [cn rangeOfString:@"C27"].location != NSNotFound) return; // danny 的另由 LFHideDannyPreview 处理
    if (v != root && ![previewAncestors containsObject:v]) {
        CGSize sz = v.bounds.size;
        BOOL isControl = [v isKindOfClass:[UIControl class]];
        BOOL smallLabeled = (sz.width > 0.5 && sz.height > 0.5 &&
                             sz.width <= 120.0 && sz.height <= 120.0 &&
                             v.accessibilityLabel.length > 0);
        NSString *lc = [cn lowercaseString];
        BOOL gridOrLevel = ([lc rangeOfString:@"grid"].location != NSNotFound ||
                            [lc rangeOfString:@"level"].location != NSNotFound);
        BOOL overlaySmall = ([lc rangeOfString:@"overlay"].location != NSNotFound) &&
                            !(sz.width >= root.bounds.size.width * 0.9 &&
                              sz.height >= root.bounds.size.height * 0.5);
        if (!v.hidden && (isControl || smallLabeled || gridOrLevel || overlaySmall)) {
            if (!gHiddenRecords) gHiddenRecords = [NSMutableArray array];
            [gHiddenRecords addObject:@[ v, @(v.hidden) ]];
            v.hidden = YES;
            return;
        }
    }
    for (UIView *s in [v.subviews copy]) {
        LFCollectControlsToHide(s, root, previewAncestors);
    }
}

static void LFSetPaletteChromeHidden(BOOL hide) {
    UIView *root = gViewfinder ? gViewfinder.view : nil;
    if (!gHiddenRecords) gHiddenRecords = [NSMutableArray array];
    if (hide) {
        [gHiddenRecords removeAllObjects];
        if (!root) return;
        UIView *preview = LFFindPreview(root);
        NSMutableSet<UIView *> *ancestors = [NSMutableSet set];
        if (preview) {
            for (UIView *v = preview; v; v = v.superview) {
                [ancestors addObject:v];
                if (v == root) break;
            }
        }
        LFCollectControlsToHide(root, root, ancestors);
        LFHideDannyChromeOnly();
        LFLog(@"hidden %lu native controls (preview: %@)",
              (unsigned long)gHiddenRecords.count,
              preview ? NSStringFromClass([preview class]) : @"none");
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

static void LFWalkGatherShutters(UIView *v, NSMutableArray<UIView *> *out) {
    if (!v) return;
    NSString *cn = NSStringFromClass([v class]);
    if ([cn rangeOfString:@"LFPalette"].location == NSNotFound &&
        [cn rangeOfString:@"C27"].location == NSNotFound &&
        [cn rangeOfString:@"Shutter" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        [out addObject:v];
    }
    for (UIView *s in v.subviews) LFWalkGatherShutters(s, out);
}

// viewfinder 上的快门控件（shutterControl 属性 / _shutterControl ivar）
static id LFViewfinderShutterControl(void) {
    if (!gViewfinder) return nil;
    if ([gViewfinder respondsToSelector:sel_registerName("shutterControl")]) {
        id c = LFMsg0(gViewfinder, "shutterControl");
        if (c && [c isKindOfClass:[UIView class]]) return c;
    }
    NSArray<NSString *> *keys = @[ @"_shutterControl", @"_dynamicShutterControl", @"_shutterButton" ];
    for (NSString *k in keys) {
        @try {
            id c = [gViewfinder valueForKey:k];
            if (c && [c isKindOfClass:[UIView class]]) return c;
        } @catch (__unused NSException *e) {}
    }
    for (Class cls = [gViewfinder class]; cls && cls != [UIViewController class] && cls != [NSObject class]; cls = class_getSuperclass(cls)) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(cls, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *nm = ivar_getName(ivars[i]);
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!nm || !type || type[0] != '@') continue;
            NSString *lower = [[NSString stringWithUTF8String:nm] lowercaseString];
            if ([lower rangeOfString:@"shutter"].location == NSNotFound) continue;
            id val = object_getIvar(gViewfinder, ivars[i]);
            if (val && [val isKindOfClass:[UIView class]]) {
                free(ivars);
                return val;
            }
        }
        free(ivars);
    }
    return nil;
}

// 对对象调用第一个能响应的 selector；返回是否调用了
static BOOL LFInvokeSelector(id obj, NSArray<NSString *> *names) {
    if (!obj) return NO;
    for (NSString *name in names) {
        SEL s = NSSelectorFromString(name);
        if (![obj respondsToSelector:s]) continue;
        ((void (*)(id, SEL))objc_msgSend)(obj, s);
        return YES;
    }
    return NO;
}

static BOOL LFTriggerShutterView(UIView *v) {
    if (!v) return NO;
    NSString *cn = NSStringFromClass([v class]);
    // 1) 快门按钮类：直接按 UIControl 的按钮事件触发（CAMShutterButton 等是 UIButton/UIControl）
    if ([v isKindOfClass:[UIControl class]]) {
        UIControl *c = (UIControl *)v;
        [c sendActionsForControlEvents:UIControlEventTouchUpInside];
        LFLog(@"capture: sendActions TouchUpInside -> %@", cn);
        return YES;
    }
    // 2) 非 UIControl：试快门控件的内部方法
    NSArray<NSString *> *sels = @[
        @"handleTouchUpInside", @"_handleTouchUpInside", @"handleTouchUp",
        @"_handleTouchUp", @"shutterButtonTouchUpInside", @"_shutterButtonTouchUpInside",
        @"handleShutterButtonTapped", @"_handleShutterButtonTapped",
        @"takePicture", @"_takePicture", @"capturePhoto"
    ];
    if (LFInvokeSelector(v, sels)) {
        LFLog(@"capture: invoked method on %@", cn);
        return YES;
    }
    return NO;
}

static void LFForwardCapture(void) {
    // 0) 最可靠：直接调 viewfinder 自己的静物拍照流程（绕过被面板隐藏/替换的按钮控件）
    if (gViewfinder) {
        NSArray<NSString *> *vcSels = @[ @"_captureStillImageWithCurrentSettings",
                                         @"captureStillImageWithCurrentSettings" ];
        for (NSString *name in vcSels) {
            SEL s = NSSelectorFromString(name);
            if (![gViewfinder respondsToSelector:s]) continue;
            ((void (*)(id, SEL))objc_msgSend)(gViewfinder, s);
            LFLog(@"capture: viewfinder %@", name);
            return;
        }
        id ctrl = LFValueForKeySafe(gViewfinder, @"_captureController");
        if (!ctrl) ctrl = LFValueForKeySafe(gViewfinder, @"captureController");
        NSArray<NSString *> *ctrlSels = @[ @"captureStillImageWithCurrentSettings",
                                           @"_captureStillImageWithCurrentSettings",
                                           @"captureStillImage" ];
        for (NSString *name in ctrlSels) {
            SEL s = NSSelectorFromString(name);
            if (!ctrl || ![ctrl respondsToSelector:s]) continue;
            ((void (*)(id, SEL))objc_msgSend)(ctrl, s);
            LFLog(@"capture: controller %@", name);
            return;
        }
    }
    UIView *root = gViewfinder ? gViewfinder.view : nil;
    NSMutableArray<UIView *> *cands = [NSMutableArray array];
    if (root) LFWalkGatherShutters(root, cands);
    UIView *vcShutter = (UIView *)LFViewfinderShutterControl();
    if (vcShutter && ![cands containsObject:vcShutter]) [cands insertObject:vcShutter atIndex:0];

    NSMutableString *desc = [NSMutableString string];
    for (UIView *v in cands) [desc appendFormat:@"%@[%dx%d] ", NSStringFromClass([v class]), (int)v.bounds.size.width, (int)v.bounds.size.height];
    LFLog(@"capture: candidates=[%@]", desc);

    // 优先顺序：类名含 ShutterButton 的控件 > vc 的快门控件内部的小按钮 > 小尺寸快门 UIControl > 其它
    UIView *best = nil;
    NSInteger bestScore = 0;
    NSMutableArray<UIView *> *pool = [cands mutableCopy];
    if (vcShutter && ![pool containsObject:vcShutter]) [pool addObject:vcShutter];
    for (UIView *v in pool) {
        if (v == root) continue;
        NSString *cn = NSStringFromClass([v class]);
        CGFloat area = v.bounds.size.width * v.bounds.size.height;
        NSInteger score = 0;
        if ([cn rangeOfString:@"ShutterButton" options:NSCaseInsensitiveSearch].location != NSNotFound) score += 1000;
        if ([v isKindOfClass:[UIControl class]]) score += 200;
        if (area > 0 && area < 22000) score += 100;         // 真正按钮一般 ≤ 150x150
        if (area > 0 && area > 90000) score -= 300;         // 大容器（整条快门控制条）排后
        if (score > bestScore) { bestScore = score; best = v; }
    }
    // 若最优是个容器（非 UIControl 且面积大），在里面找小 UIControl 先触发
    if (best) {
        if (![best isKindOfClass:[UIControl class]]) {
            NSMutableArray<UIView *> *inner = [NSMutableArray array];
            LFWalkGatherShutters(best, inner);
            for (UIView *s in inner) {
                if ([s isKindOfClass:[UIControl class]] && s.bounds.size.width <= 160.0 && s.bounds.size.height <= 160.0) {
                    LFTriggerShutterView(s);
                    return;
                }
            }
        }
        if (LFTriggerShutterView(best)) return;
    }

    // 退路 1：对 vc 上的快门控件再试方法
    if (vcShutter && LFInvokeSelector(vcShutter, @[ @"handleTouchUpInside", @"handleTouchUp", @"takePicture", @"capturePhoto" ])) {
        LFLog(@"capture: invoked vcShutter method");
        return;
    }
    // 退路 2：让 viewfinder 自己拍
    if (LFInvokeSelector(gViewfinder, @[ @"capturePhoto", @"_capturePhoto", @"takePicture", @"_takePicture",
                                          @"captureStillImage", @"_captureStillImage",
                                          @"_handleShutterButtonTapped", @"handleShutterButtonTapped" ])) {
        LFLog(@"capture: invoked viewfinder fallback");
        return;
    }
    LFLog(@"capture: no shutter target found");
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
    [pv layoutIfNeeded];
    [pv animateIn];
    LFEnsurePreviewPipeline();
    LFLayoutStylePreview();
    LFLog(@"palette opened root=%@", NSStringFromClass([root class]));
    LFStartWarmupIfNeeded();
}

static void LFRestoreAfterPalette(void) {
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

static void LFDismissPalette(void) {
    if (!gPaletteOpen) return;
    id cfg = LFConfig();
    if (cfg) {
        ((void (*)(id, SEL))objc_msgSend)(cfg, sel_registerName("synchronize"));
    }
    gPaletteOpen = NO;
    LFPalette18View *pv = gPaletteView;
    gPaletteView = nil;
    if (!pv) {
        LFRestoreAfterPalette();
        return;
    }
    [pv animateOutWithCompletion:^{
        [pv removeFromSuperview];
        LFRestoreAfterPalette();
    }];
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

// 入口按钮与原生顶部按钮同行（实况等）：每次布局都按当前按钮位置重新对齐
static int gCollectBudget = 0;
static CGRect gEntryLastLogged = {{0, 0}, {0, 0}};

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

// 收集顶部区域里已有的原生按钮（实况 / 闪光灯 / 上滑箭头等），入口要避开它们
static void LFCollectTopControls(UIView *v, UIView *root, NSMutableArray<NSValue *> *out, CGFloat topLimit) {
    if (!v || gCollectBudget <= 0) return;
    gCollectBudget--;
    if (v != (UIView *)gEntryButton && v != (UIView *)gPaletteView) {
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
    CGSize rootSize = root.bounds.size;
    CGFloat W = rootSize.width;
    UIEdgeInsets insets = root.safeAreaInsets;
    CGFloat top = insets.top;
    if (top < 20.0) top = 20.0;
    CGFloat left = insets.left;
    CGFloat right = insets.right;

    // 收集顶部原生按钮，最靠右的那个就是实况（同心圆）按钮
    NSMutableArray<NSValue *> *avoid = [NSMutableArray array];
    gCollectBudget = 900;
    LFCollectTopControls(root, root, avoid, top + 100.0);
    CGRect anchor = CGRectNull;
    for (NSValue *val in avoid) {
        CGRect r = [val CGRectValue];
        if (CGRectIsNull(anchor) || CGRectGetMaxX(r) > CGRectGetMaxX(anchor)) anchor = r;
    }

    CGFloat y;
    CGFloat x;
    if (!CGRectIsNull(anchor)) {
        // 与实况按钮水平居中对齐，贴在其左侧（间隔 4pt）
        y = CGRectGetMidY(anchor) - side * 0.5;
        x = CGRectGetMinX(anchor) - 4.0 - side;
    } else {
        y = top + 2.0;
        x = W - right - 6.0 - side;
    }
    if (x < left + 4.0) x = left + 4.0;
    if (y < 0.0) y = 0.0;

    CGRect chosen = CGRectMake(x, y, side, side);
    for (int k = 0; k < 6; k++) {
        CGRect cand = CGRectMake(x - k * (side + 2.0), y, side, side);
        if (cand.origin.x < left + 4.0) break;
        BOOL hit = NO;
        for (NSValue *val in avoid) {
            CGRect r = [val CGRectValue];
            if (CGRectIntersectsRect(cand, CGRectInset(r, -3.0, -3.0))) { hit = YES; break; }
        }
        if (!hit) { chosen = cand; break; }
    }
    if (!CGRectEqualToRect(chosen, gEntryLastLogged)) {
        gEntryLastLogged = chosen;
        LFLog(@"entry frame: %.1f,%.1f anchor=%@ top=%.1f avoid=%lu",
              chosen.origin.x, chosen.origin.y,
              CGRectIsNull(anchor) ? @"none"
                  : [NSString stringWithFormat:@"%.1f,%.1f %.0fx%.0f",
                     CGRectGetMinX(anchor), CGRectGetMinY(anchor),
                     CGRectGetWidth(anchor), CGRectGetHeight(anchor)],
              top, (unsigned long)avoid.count);
    }
    return chosen;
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
    LFEnsurePaletteChrome();
    LFSetupEntryButton();
}

- (void)viewDidLayoutSubviews {
    %orig;
    LFLayoutStylePreview();
    if (gEntryButton) {
        LFLayoutEntryButton();
        if (!gPaletteOpen && gEntryButton.superview == self.view) {
            [self.view bringSubviewToFront:gEntryButton];
        }
    }
}

%end

// 注意：不 hook C27StylePreviewView——要让引擎自己的预览层保持可见


%hook C27CameraCoordinator

- (void)attachToViewfinder:(id)viewfinder {
    (void)viewfinder;
    %orig;
    LFHideDannyChromeOnly();
    dispatch_async(dispatch_get_main_queue(), ^{
        LFLayoutStylePreview();
    });
}

// 不再让引擎改写原生控件显隐（iOS 17 二级菜单错乱元凶之一），只处理它自己的 chrome 浮层
- (void)applyLegacyChromeVisibility {
    LFHideDannyChromeOnly();
}

- (void)bringNativeCoreControlsToFrontIfNeeded:(id)arg {
    (void)arg;
    LFHideDannyChromeOnly();
}

%end

// 相机把照片/HEIC 写盘前，把当前风格烘焙进 JPEG/HEIC 像素
%hook CAMPersistenceController

- (id)_writeJPEGToURL:(id)url withData:(id)data thumbnail:(id)thumbnail properties:(id)properties duringBurst:(BOOL)burst error:(id)error {
    LFLog(@"persist JPEG: url=%@ bytes=%lu", [url lastPathComponent], (unsigned long)([data isKindOfClass:[NSData class]] ? [(NSData *)data length] : 0));
    NSData *baked = LFMaybeRenderPhotoData(data);
    if (baked) data = baked;
    return %orig(url, data, thumbnail, properties, burst, error);
}

- (id)_writeDataToURL:(id)url withData:(id)data duringBurst:(BOOL)burst error:(id)error {
    LFLog(@"persist DATA: url=%@ bytes=%lu", [url lastPathComponent], (unsigned long)([data isKindOfClass:[NSData class]] ? [(NSData *)data length] : 0));
    NSData *baked = LFMaybeRenderPhotoData(data);
    if (baked) data = baked;
    return %orig(url, data, burst, error);
}

%end

%ctor {
    // 1) 加载自带的精简引擎  2) 覆盖引擎里会捣乱的方法  3) 立刻覆盖开关
    LFLoadEngineIfNeeded();
    LFInstallEngineOverrides();
    LFInstallConfigPatches();
    LFSchedulePreviewGuard();
    LFBakeGuardCheck();
}
