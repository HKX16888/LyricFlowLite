#import "LFPreferences.h"
#import <notify.h>

NSString * const LFPreferencesDidChangeNotification = @"com.danny.lyricflowx/prefsDidChange";

/// 必须和 Root.plist 里每个 specifier 的 defaults 一致
static NSString * const kPrefsDomain = @"com.danny.lyricflowx";

static NSString * const kKeyEnabled            = @"enabled";
static NSString * const kKeyDisplayMode        = @"displayMode";
static NSString * const kKeyDepthBlur          = @"depthBlurEnabled";
static NSString * const kKeyKaraoke            = @"karaokeWordSweep";
static NSString * const kKeyShowTranslation    = @"showTranslation";
static NSString * const kKeyDuetRightAlign     = @"duetRightAlign";
static NSString * const kKeyTapLineToSeek      = @"tapLineToSeek";
static NSString * const kKeyLongPressOffset    = @"longPressOffsetEnabled";
static NSString * const kKeyFollowArtworkColor = @"followArtworkColor";
static NSString * const kKeyFontScale          = @"lyricFontScale";
static NSString * const kKeyVerticalOffset     = @"lyricVerticalOffset";
static NSString * const kKeyResumeDelay        = @"resumeDelaySeconds";
static NSString * const kKeyTouchBottom        = @"touchBottomPercent";
static NSString * const kKeyOpacity            = @"lyricOpacityPercent";
static NSString * const kKeyLineSpacing        = @"lyricLineSpacing";
static NSString * const kKeyOffsets            = @"offsets";

static void _prefsChanged(CFNotificationCenterRef center, void *observer,
                          CFStringRef name, const void *object, CFDictionaryRef userInfo);

@implementation LFPreferences {
    NSUserDefaults *_defaults;
}

+ (instancetype)shared {
    static LFPreferences *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[LFPreferences alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        // 用 initWithSuiteName 而不是 standardUserDefaults：
        // 设置面板（独立进程）写的是同一个 suite，这里才能读到。
        _defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsDomain];

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge void *)self,
                                        &_prefsChanged,
                                        (CFStringRef)LFPreferencesDidChangeNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorCoalesce);
    }
    return self;
}

static void _prefsChanged(CFNotificationCenterRef center, void *observer,
                          CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    LFPreferences *self = (__bridge LFPreferences *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onChange) self.onChange();
    });
}

#pragma mark - 读取偏好

- (BOOL)boolForKey:(NSString *)key defaultValue:(BOOL)def {
    @try {
        id v = [_defaults objectForKey:key];
        if (v == nil) return def;
        return [v boolValue];
    } @catch (__unused NSException *e) {
        return def;
    }
}

- (CGFloat)doubleForKey:(NSString *)key defaultValue:(CGFloat)def {
    @try {
        id v = [_defaults objectForKey:key];
        if (v == nil) return def;
        CGFloat d = (CGFloat)[v doubleValue];
        // NaN / Inf 会把字号、行高一路算成 NaN，最后让 CALayer 抛几何异常直接注销
        if (!isfinite(d)) return def;
        return d;
    } @catch (__unused NSException *e) {
        return def;
    }
}

- (BOOL)enabled { return [self boolForKey:kKeyEnabled defaultValue:YES]; }

- (NSInteger)displayMode {
    CGFloat v = [self doubleForKey:kKeyDisplayMode defaultValue:1];
    NSInteger m = (NSInteger)v;
    if (m < 1 || m > 3) m = 1;
    return m;
}

- (void)setDisplayModeValue:(NSInteger)mode {
    if (mode < 1) mode = 1;
    if (mode > 3) mode = 3;
    @try {
        [_defaults setInteger:mode forKey:kKeyDisplayMode];
        [_defaults synchronize];
    } @catch (__unused NSException *e) {}
    notify_post("com.danny.lyricflowx/prefsDidChange");
}

- (BOOL)depthBlurEnabled      { return [self boolForKey:kKeyDepthBlur defaultValue:YES]; }
- (BOOL)karaokeWordSweep      { return [self boolForKey:kKeyKaraoke defaultValue:YES]; }
- (BOOL)showTranslation       { return [self boolForKey:kKeyShowTranslation defaultValue:YES]; }
- (BOOL)duetRightAlign        { return [self boolForKey:kKeyDuetRightAlign defaultValue:YES]; }
- (BOOL)tapLineToSeek         { return [self boolForKey:kKeyTapLineToSeek defaultValue:YES]; }
- (BOOL)longPressOffsetEnabled{ return [self boolForKey:kKeyLongPressOffset defaultValue:YES]; }
// 默认关闭：早先「歌词颜色随机」就是这里一直默认开、按封面最鲜艳像素取色
- (BOOL)followArtworkColor    { return [self boolForKey:kKeyFollowArtworkColor defaultValue:NO]; }

- (CGFloat)lyricFontScale {
    CGFloat s = [self doubleForKey:kKeyFontScale defaultValue:1.0];
    if (s < 0.8) s = 0.8;
    if (s > 1.4) s = 1.4;
    return s;
}

- (CGFloat)fontSize {
    return 22.0 * [self lyricFontScale];
}

- (CGFloat)lyricVerticalOffset {
    CGFloat v = [self doubleForKey:kKeyVerticalOffset defaultValue:0];
    if (v < -200) v = -200;
    if (v > 200) v = 200;
    return v;
}

- (NSTimeInterval)resumeDelaySeconds {
    CGFloat v = [self doubleForKey:kKeyResumeDelay defaultValue:4.5];
    if (v < 0.5) v = 0.5;
    if (v > 15.0) v = 15.0;
    return (NSTimeInterval)v;
}

- (CGFloat)lyricOpacity {
    // 同样存整数百分比（20 ~ 100），滑块值标签才不会被截断
    CGFloat p = [self doubleForKey:kKeyOpacity defaultValue:100];
    if (p < 20) p = 20;
    if (p > 100) p = 100;
    return p / 100.0;
}

- (CGFloat)lyricLineSpacing {
    CGFloat v = [self doubleForKey:kKeyLineSpacing defaultValue:0];
    if (v < -10) v = -10;
    if (v > 20) v = 20;
    return v;
}

- (CGFloat)touchBottomRatio {
    // 存的是整数百分比（50 ~ 75），省得滑块值标签显示成 "0.63" 被截断
    CGFloat p = [self doubleForKey:kKeyTouchBottom defaultValue:63];
    if (p < 45) p = 45;
    if (p > 75) p = 75;
    return p / 100.0;
}

#pragma mark - 偏移量持久化（按曲目）

- (NSMutableDictionary *)offsetsMap {
    @try {
        NSDictionary *m = [_defaults objectForKey:kKeyOffsets];
        return [m isKindOfClass:[NSDictionary class]] ? [m mutableCopy] : [NSMutableDictionary dictionary];
    } @catch (__unused NSException *e) {
        return [NSMutableDictionary dictionary];
    }
}

- (NSTimeInterval)offsetForTrackKey:(NSString *)trackKey {
    if (!trackKey.length) return 0;
    @try {
        NSNumber *n = [self offsetsMap][trackKey];
        if (![n isKindOfClass:[NSNumber class]]) return 0;
        NSTimeInterval v = [n doubleValue];
        // 一个 NaN 偏移能让整首歌的时间轴全变成 NaN，进而是行高、contentSize、CALayer 几何全 NaN
        if (!isfinite(v)) return 0;
        if (v < -30.0) v = -30.0;
        if (v > 30.0) v = 30.0;
        return v;
    } @catch (__unused NSException *e) {
        return 0;
    }
}

- (void)setOffset:(NSTimeInterval)offset forTrackKey:(NSString *)trackKey {
    if (!trackKey.length) return;
    if (!isfinite(offset)) return;           // 绝不把 NaN 写进 plist
    if (offset < -30.0) offset = -30.0;
    if (offset > 30.0) offset = 30.0;
    @try {
        NSMutableDictionary *m = [self offsetsMap];
        m[trackKey] = @(offset);
        // 粗略裁剪：键超过 200 个就丢掉一部分，避免 plist 无限膨胀
        if (m.count > 200) {
            NSArray *keys = [m allKeys];
            for (NSUInteger i = 0; i + 200 < keys.count; i++) [m removeObjectForKey:keys[i]];
        }
        [_defaults setObject:m forKey:kKeyOffsets];
    } @catch (__unused NSException *e) {}
}

@end
