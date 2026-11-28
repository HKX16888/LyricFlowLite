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

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    notify_post("com.danny.lyricflowx/reload");
}

/// 插件连续两次启动异常时会写 .lfx_disabled 把自己彻底停用。
/// 这里提供一个按钮，把那两个标记文件删掉，插件下次 respring 就会重新加载。
- (void)resetWatchdog {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *mark     = @"/var/mobile/Library/Preferences/.lfx_booting";
    NSString *disabled = @"/var/mobile/Library/Preferences/.lfx_disabled";

    BOOL hadMark     = [fm fileExistsAtPath:mark];
    BOOL hadDisabled = [fm fileExistsAtPath:disabled];
    [fm removeItemAtPath:mark error:NULL];
    [fm removeItemAtPath:disabled error:NULL];

    NSString *msg;
    if (hadDisabled) {
        msg = @"已解除。注销（respring）后插件会重新加载。";
    } else if (hadMark) {
        msg = @"已清除残留的启动标记。注销后插件会重新加载。";
    } else {
        msg = @"当前没有被停用，插件本来就是正常加载状态。";
    }

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"崩溃保护"
                                                              message:msg
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end
