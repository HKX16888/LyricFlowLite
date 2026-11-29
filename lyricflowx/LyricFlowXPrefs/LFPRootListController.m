#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <notify.h>

static NSString * const kLFDomain = @"com.danny.lyricflowx";

static NSArray<NSString *> *LFDisplayModeTitles(void) {
    return @[@"居中景深模糊歌词", @"左对齐卡拉OK逐字+双语", @"ColorFlow 封面自适应"];
}

static NSArray<NSString *> *LFFontFamilyTitles(void) {
    // 顺序必须和 LFPreferences 里的 family 取值（0~4）一致
    return @[@"系统 SF Pro", @"苹方 PingFang", @"宋体 Songti", @"楷体 Kaiti", @"圆体 Yuanti"];
}

static NSArray<NSString *> *LFFontWeightTitles(void) {
    return @[@"细 Light", @"常规 Regular", @"中等 Medium", @"半粗 Semibold", @"粗 Bold"];
}

static NSArray<NSNumber *> *LFFontWeightValues(void) {
    // 必须和 LFPreferences 的默认值 / Root.plist 里的候选值一致
    return @[@300, @400, @500, @600, @700];
}

static NSUserDefaults *LFDefaults(void) {
    static NSUserDefaults *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [[NSUserDefaults alloc] initWithSuiteName:kLFDomain];
    });
    return d;
}

@interface LFPRootListController : PSListController
@end

/// PSListController 内部有 specifierAtIndexPath:，但不一定写进公开头文件。
/// 这里补一份声明，避免把它当成未知选择子。
@interface PSListController (LFSpecificerLookup)
- (PSSpecifier *)specifierAtIndexPath:(NSIndexPath *)indexPath;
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

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshChoiceLabels];
}

/// 兜底：不依赖 PL 的按钮派发，直接在「这一行被选中」时处理。
/// 之前这三行点了没任何反应，就是因为 action 派发没走到我们的方法；
/// 选中回调则是 PSListController 一定会调到的。
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = nil;
    if ([self respondsToSelector:@selector(specifierAtIndexPath:)]) {
        spec = [self specifierAtIndexPath:indexPath];
    }
    NSString *action = [spec propertyForKey:@"action"];
    if ([action isKindOfClass:[NSString class]]) {
        if ([action isEqualToString:@"pickDisplayMode"] ||
            [action isEqualToString:@"pickFontFamily"] ||
            [action isEqualToString:@"pickFontWeight"]) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            if ([action isEqualToString:@"pickDisplayMode"]) {
                [self pickDisplayMode:spec];
            } else if ([action isEqualToString:@"pickFontFamily"]) {
                [self pickFontFamily:spec];
            } else {
                [self pickFontWeight:spec];
            }
            return;
        }
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}

#pragma mark - 选择项（字体 / 粗细 / 排版）

/// 这三项在 plist 里是 PSButtonCell + action。
/// 早先用的是 PSListItemsCell + validValues/validTitles —— 那套在 PL 里只会渲染成
/// 一行普通文字（截图里那两行空白的「歌词字体 / 字体粗细」就是它），既没有箭头也没有
/// 跳转目标，点上去毫无反应。改成自己弹选择框，行为完全可控。
- (void)pickDisplayMode:(PSSpecifier *)spec {
    NSInteger cur = [self integerPreferenceForKey:@"displayMode" fallback:1];
    if (cur < 1 || cur > 3) cur = 1;
    [self presentChoicesWithTitle:@"歌词排版"
                           titles:LFDisplayModeTitles()
                     currentIndex:cur - 1
                         onSelect:^(NSInteger index) {
        [self setIntegerPreference:index + 1 forKey:@"displayMode"];
    }];
}

- (void)pickFontFamily:(PSSpecifier *)spec {
    NSInteger cur = [self integerPreferenceForKey:@"lyricFontFamily" fallback:0];
    if (cur < 0 || cur > 4) cur = 0;
    [self presentChoicesWithTitle:@"歌词字体"
                           titles:LFFontFamilyTitles()
                     currentIndex:cur
                         onSelect:^(NSInteger index) {
        [self setIntegerPreference:index forKey:@"lyricFontFamily"];
    }];
}

- (void)pickFontWeight:(PSSpecifier *)spec {
    NSInteger raw = [self integerPreferenceForKey:@"lyricFontWeight" fallback:600];
    NSArray<NSNumber *> *values = LFFontWeightValues();
    NSInteger idx = (NSInteger)[values indexOfObject:@(raw)];
    if (idx == (NSInteger)NSNotFound || idx < 0) idx = 3;
    [self presentChoicesWithTitle:@"字体粗细"
                           titles:LFFontWeightTitles()
                     currentIndex:idx
                         onSelect:^(NSInteger index) {
        [self setIntegerPreference:[values[index] integerValue] forKey:@"lyricFontWeight"];
    }];
}

// PL 的 PSButtonCell 派发 action 的方式在不同系统版本上不一致：
// 有的带 specifier 参数调 `pickFontFamily:`，有的按无参调 `pickFontFamily`，
// 还有的干脆只走进 didSelectRow 而不碰 action（表现就是「点了一点反应都没有」）。
// 所以两种签名都实现一遍，再由下面的 didSelectRow 兜底。
- (void)pickDisplayMode { [self pickDisplayMode:nil]; }
- (void)pickFontFamily  { [self pickFontFamily:nil]; }
- (void)pickFontWeight  { [self pickFontWeight:nil]; }

- (void)presentChoicesWithTitle:(NSString *)title
                         titles:(NSArray<NSString *> *)titles
                   currentIndex:(NSInteger)currentIndex
                       onSelect:(void (^)(NSInteger index))onSelect {
    // action 万一被连发两次（PL + didSelectRow 都触发），别再叠一层选择框
    if (self.presentedViewController) return;
    if (!self.view.window) return;

    NSIndexPath *sel = self.tableView.indexPathForSelectedRow;
    if (sel) [self.tableView deselectRowAtIndexPath:sel animated:YES];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                              message:nil
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    [titles enumerateObjectsUsingBlock:^(NSString *t, NSUInteger i, BOOL *stop) {
        NSString *label = (i == (NSUInteger)currentIndex) ? [@"✓  " stringByAppendingString:t] : t;
        [ac addAction:[UIAlertAction actionWithTitle:label
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) {
            onSelect((NSInteger)i);
        }]];
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    // iPad / 横屏时 actionSheet 是 popover，必须给锚点，否则直接抛异常
    ac.popoverPresentationController.sourceView = self.view;
    ac.popoverPresentationController.sourceRect =
        CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    ac.popoverPresentationController.permittedArrowDirections = 0;

    [self presentViewController:ac animated:YES completion:nil];
}

- (NSInteger)integerPreferenceForKey:(NSString *)key fallback:(NSInteger)fallback {
    id v = [LFDefaults() objectForKey:key];
    if (![v isKindOfClass:[NSNumber class]]) return fallback;
    return [v integerValue];
}

- (void)setIntegerPreference:(NSInteger)value forKey:(NSString *)key {
    NSUserDefaults *d = LFDefaults();
    [d setInteger:value forKey:key];
    [d synchronize];
    notify_post("com.danny.lyricflowx/prefsDidChange");   // 立刻让 SpringBoard 里的 tweak 重排
    [self refreshChoiceLabels];
}

/// 把「当前选中项」写回按钮标题，回到设置页一眼就能看出选的是什么。
- (void)refreshChoiceLabels {
    for (PSSpecifier *s in [self specifiers]) {
        NSString *action = [s propertyForKey:@"action"];
        if (![action isKindOfClass:[NSString class]]) continue;

        NSString *label = nil;
        if ([action isEqualToString:@"pickDisplayMode"]) {
            NSInteger v = [self integerPreferenceForKey:@"displayMode" fallback:1];
            if (v < 1 || v > 3) v = 1;
            label = [NSString stringWithFormat:@"歌词排版：%@", LFDisplayModeTitles()[v - 1]];
        } else if ([action isEqualToString:@"pickFontFamily"]) {
            NSInteger v = [self integerPreferenceForKey:@"lyricFontFamily" fallback:0];
            if (v < 0 || v > 4) v = 0;
            label = [NSString stringWithFormat:@"歌词字体：%@", LFFontFamilyTitles()[v]];
        } else if ([action isEqualToString:@"pickFontWeight"]) {
            NSInteger raw = [self integerPreferenceForKey:@"lyricFontWeight" fallback:600];
            NSInteger idx = (NSInteger)[LFFontWeightValues() indexOfObject:@(raw)];
            if (idx == (NSInteger)NSNotFound || idx < 0) idx = 3;
            label = [NSString stringWithFormat:@"字体粗细：%@", LFFontWeightTitles()[idx]];
        } else {
            continue;
        }

        if ([label isEqualToString:[s propertyForKey:@"label"]]) continue;
        [s setProperty:label forKey:@"label"];
        [self reloadSpecifier:s];
    }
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
