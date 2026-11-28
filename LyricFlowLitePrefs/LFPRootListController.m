#import <Preferences/PSListController.h>
#import <notify.h>

@interface LFPRootListController : PSListController
@end

@implementation LFPRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

// 设置变化后通过 Darwin 通知 SpringBoard 里的 tweak
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    notify_post("com.danny.lyricflowlite/prefsDidChange");
}

@end
