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

/// 插件会把「把系统带崩过」的单曲拉黑（只跳过那首歌的歌词，不影响其他歌）。
/// 万一误判（比如那次其实是别的原因崩的），点这里一次性清空，让它们重新走正常流程。
- (void)resetBlacklist {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = @"/var/mobile/Library/Preferences/.lfx_blacklist.plist";
    NSArray *list = [NSArray arrayWithContentsOfFile:path];
    NSString *msg;

    if (!list.count) {
        msg = @"当前没有被隔离的曲目。";
    } else {
        NSMutableString *m = [NSMutableString stringWithFormat:@"共 %lu 首：\n\n", (unsigned long)list.count];
        for (NSString *s in list) [m appendFormat:@"· %@\n", s];
        [m appendString:@"\n清空后这些歌会重新尝试加载歌词。"];
        msg = m;
    }

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"已隔离的曲目"
                                                              message:msg
                                                       preferredStyle:UIAlertControllerStyleAlert];
    if (list.count) {
        [a addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *act) {
            [fm removeItemAtPath:path error:NULL];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end
