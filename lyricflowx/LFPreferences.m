#import "LFPreferences.h"

NSString * const LFPreferencesDidChangeNotification = @"com.danny.lyricflowx/reload";

static NSString * const kPrefsDomain = @"com.danny.lyricflowx";
static NSString * const kKeyEnabled             = @"enabled";
static NSString * const kKeyDisplayMode         = @"displayMode";
static NSString * const kKeyShowTranslation     = @"showTranslation";
static NSString * const kKeyKaraoke             = @"karaokeWordSweep";
static NSString * const kKeyDepthBlur           = @"depthBlurEnabled";
static NSString * const kKeyFollowArtworkColor  = @"followArtworkColor";
static NSString * const kKeyDuetRightAlign      = @"duetRightAlign";
static NSString * const kKeyTapLineToSeek       = @"tapLineToSeek";
static NSString * const kKeyLongPressOffset     = @"longPressOffsetEnabled";
static NSString * const kKeyFontScale           = @"lyricFontScale";
static NSString * const kKeyOffsets             = @"offsets";

static void LFPreferencesChangedCallback(CFNotificationCenterRef center, void *observer,
                                         CFStringRef name, const void *object,
                                         CFDictionaryRef userInfo) {
    LFPreferences *self = (__bridge LFPreferences *)observer;
    if (self.onChange) self.onChange();
}

@implementation LFPreferences

+ (instancetype)shared {
    static LFPreferences *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[LFPreferences alloc] init]; });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        // 用 CFPreferences 读取：跨进程改设置后能立刻拿到新值，不受 NSUserDefaults 缓存影响
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge void *)self,
                                        &LFPreferencesChangedCallback,
                                        (CFStringRef)LFPreferencesDidChangeNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorCoalesce);
    }
    return self;
}

- (nullable id)rawValueForKey:(NSString *)key {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    (__bridge CFStringRef)kPrefsDomain);
    return v ? (__bridge_transfer id)v : nil;
}

- (BOOL)boolForKey:(NSString *)key defaultValue:(BOOL)def {
    id v = [self rawValueForKey:key];
    return v ? [v boolValue] : def;
}

- (double)doubleForKey:(NSString *)key defaultValue:(double)def {
    id v = [self rawValueForKey:key];
    return v ? [v doubleValue] : def;
}

#pragma mark - 读取

- (BOOL)enabled {
    return [self boolForKey:kKeyEnabled defaultValue:YES];
}

- (NSInteger)displayMode {
    NSInteger m = (NSInteger)[self doubleForKey:kKeyDisplayMode defaultValue:1];
    if (m < 1 || m > 3) m = 1;
    return m;
}

- (BOOL)showTranslation {
    return [self boolForKey:kKeyShowTranslation defaultValue:YES];
}

- (BOOL)karaokeWordSweep {
    return [self boolForKey:kKeyKaraoke defaultValue:YES];
}

- (BOOL)depthBlurEnabled {
    return [self boolForKey:kKeyDepthBlur defaultValue:YES];
}

- (BOOL)followArtworkColor {
    // 默认关闭：封面取色=每次换歌换一个颜色，用起来像随机
    return [self boolForKey:kKeyFollowArtworkColor defaultValue:NO];
}

- (BOOL)duetRightAlign {
    return [self boolForKey:kKeyDuetRightAlign defaultValue:YES];
}

- (BOOL)tapLineToSeek {
    return [self boolForKey:kKeyTapLineToSeek defaultValue:YES];
}

- (BOOL)longPressOffsetEnabled {
    return [self boolForKey:kKeyLongPressOffset defaultValue:YES];
}

- (CGFloat)lyricFontScale {
    CGFloat s = [self doubleForKey:kKeyFontScale defaultValue:1.0];
    if (s < 0.8) s = 0.8;
    if (s > 1.4) s = 1.4;
    return s;
}

#pragma mark - 写入

- (void)setDisplayModeValue:(NSInteger)mode {
    if (mode < 1 || mode > 3) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)kKeyDisplayMode,
                             (__bridge CFPropertyListRef)@(mode),
                             (__bridge CFStringRef)kPrefsDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
}

#pragma mark - 偏移持久化（按曲目）

- (NSMutableDictionary *)offsetsMap {
    id v = [self rawValueForKey:kKeyOffsets];
    if ([v isKindOfClass:[NSDictionary class]]) return [v mutableCopy];
    return [NSMutableDictionary dictionary];
}

- (NSTimeInterval)offsetForTrackKey:(NSString *)trackKey {
    if (!trackKey.length) return 0;
    NSNumber *n = [self offsetsMap][trackKey];
    return n ? n.doubleValue : 0;
}

- (void)setOffset:(NSTimeInterval)offset forTrackKey:(NSString *)trackKey {
    if (!trackKey.length) return;
    NSMutableDictionary *m = [self offsetsMap];
    m[trackKey] = @(offset);
    CFPreferencesSetAppValue((__bridge CFStringRef)kKeyOffsets,
                             (__bridge CFPropertyListRef)m,
                             (__bridge CFStringRef)kPrefsDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
}

@end
