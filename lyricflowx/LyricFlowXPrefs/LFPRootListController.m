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
    notify_post("com.danny.lyricflowx/prefsDidChange");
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

/// 崩溃现场（黑匣子）。插件在关键阶段都会往 .lfx_trace.log 追加一行，
/// 崩在哪一步（取词 / 铺行 / 刷新）最后一行就停在那里。
/// 这里直接把最近一次启动的记录显示出来，截图即可，不必再靠回忆是哪首歌。
- (void)showTrace {
    NSString *path = @"/var/mobile/Library/Preferences/.lfx_trace.log";
    NSString *raw = [NSString stringWithContentsOfFile:path
                                              encoding:NSUTF8StringEncoding
                                                 error:NULL];
    NSString *msg;
    if (!raw.length) {
        msg = @"还没有记录。装上这一版后正常播一会儿再来查看；如果崩溃过，这里会显示崩溃前停在哪一步。";
    } else {
        NSArray *all = [raw componentsSeparatedByString:@"\n"];
        NSInteger start = 0;
        for (NSInteger i = (NSInteger)all.count - 1; i >= 0; i--) {
            if ([all[i] containsString:@"---- boot ----"]) { start = i; break; }
        }
        NSMutableArray *tail = [NSMutableArray array];
        for (NSInteger i = start; i < (NSInteger)all.count; i++) {
            if ([all[i] length]) [tail addObject:all[i]];
        }
        if (tail.count > 30) {
            tail = [[tail subarrayWithRange:NSMakeRange(tail.count - 30, 30)] mutableCopy];
        }
        msg = [tail componentsJoinedByString:@"\n"];
    }

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"上次崩溃现场"
                                                              message:msg
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleDefault handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"清空记录" style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *act) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

@end
