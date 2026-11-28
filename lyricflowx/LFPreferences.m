#import "LFPreferences.h"
#import <notify.h>

NSString * const LFPreferencesDidChangeNotification = @"com.danny.lyricflowlite/prefsDidChange";

static NSString * const kPrefsDomain = @"com.danny.lyricflowlite";
static NSString * const kKeyEnabled            = @"enabled";
static NSString * const kKeyLongPressOffset    = @"longPressOffsetEnabled";
static NSString * const kKeyShowTranslation    = @"showTranslation";
static NSString * const kKeyKaraoke            = @"karaokeEnabled";
static NSString * const kKeyFontSize           = @"fontSize";
static NSString * const kKeyOffsets            = @"offsets";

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
        _defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsDomain];
        // 监听偏好变化（设置面板修改后通过 CFNotificationCenter 通知）
        __weak typeof(self) weakSelf = self;
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge void *)weakSelf,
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
    if (self.onChange) self.onChange();
}

#pragma mark - 读取偏好

- (BOOL)enabled {
    id v = [_defaults objectForKey:kKeyEnabled];
    if (v == nil) return YES; // 默认开启
    return [v boolValue];
}

- (BOOL)longPressOffsetEnabled {
    id v = [_defaults objectForKey:kKeyLongPressOffset];
    if (v == nil) return YES; // 默认开启
    return [v boolValue];
}

- (BOOL)showTranslation {
    id v = [_defaults objectForKey:kKeyShowTranslation];
    if (v == nil) return YES;
    return [v boolValue];
}

- (BOOL)karaokeEnabled {
    id v = [_defaults objectForKey:kKeyKaraoke];
    if (v == nil) return YES;
    return [v boolValue];
}

- (CGFloat)fontSize {
    id v = [_defaults objectForKey:kKeyFontSize];
    if (v == nil) return 22.0;
    return [v doubleValue];
}

#pragma mark - 偏移量持久化（按曲目）

- (NSMutableDictionary *)offsetsMap {
    NSDictionary *m = [_defaults objectForKey:kKeyOffsets];
    return m ? [m mutableCopy] : [NSMutableDictionary dictionary];
}

- (NSTimeInterval)offsetForTrackKey:(NSString *)trackKey {
    if (!trackKey.length) return 0;
    NSNumber *n = [self offsetsMap][trackKey];
    return n ? [n doubleValue] : 0;
}

- (void)setOffset:(NSTimeInterval)offset forTrackKey:(NSString *)trackKey {
    if (!trackKey.length) return;
    NSMutableDictionary *m = [self offsetsMap];
    m[trackKey] = @(offset);
    [_defaults setObject:m forKey:kKeyOffsets];
}

@end
