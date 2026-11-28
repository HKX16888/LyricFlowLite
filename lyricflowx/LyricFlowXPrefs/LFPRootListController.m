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

/// 插件运行期连续崩溃两次会写 .lfx_disabled 把自己彻底停用。
/// 这里把心跳文件（崩溃计数）和停用标记一起删掉，插件下次 respring 就会重新加载。
- (void)resetWatchdog {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *alive    = @"/var/mobile/Library/Preferences/.lfx_alive";
    NSString *oldMark  = @"/var/mobile/Library/Preferences/.lfx_booting";
    NSString *disabled = @"/var/mobile/Library/Preferences/.lfx_disabled";

    BOOL hadAlive    = [fm fileExistsAtPath:alive];
    BOOL hadDisabled = [fm fileExistsAtPath:disabled];
    [fm removeItemAtPath:alive error:NULL];
    [fm removeItemAtPath:oldMark error:NULL];
    [fm removeItemAtPath:disabled error:NULL];

    NSString *msg;
    if (hadDisabled) {
        msg = @"已解除。注销（respring）后插件会重新加载。";
    } else if (hadAlive) {
        msg = @"已清除崩溃计数。注销后插件会重新加载。";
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
    NSString *inflight = @"/var/mobile/Library/Preferences/.lfx_inflight";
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
            [fm removeItemAtPath:inflight error:NULL];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end
