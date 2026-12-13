#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#import <notify.h>
#import "LFPChoiceListView.h"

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

@implementation LFPRootListController {
    BOOL _labelsDirty;
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        // 载入后立刻把「当前值」写进 label —— 单元格是后面才创建的，
        // 第一次画出来就已经是新值，不需要 reload，也不会闪。
        // 包一层 @try：这一步出任何问题都不该让整个设置面板打不开。
        @try {
            [self applyChoiceLabels];
            _labelsDirty = NO;
        } @catch (__unused NSException *e) {
            NSLog(@"[LyricFlowX] prefs 初始化标题失败: %@", e);
        }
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
    [self applyChoiceLabels];
    [self refreshVisibleChoiceTitles];
    // 只在「值真的变了」时整表重画一次。
    // 3.6.6 在这里对每个 specifier 调 reloadSpecifier: —— 那是两件事同时踩雷：
    //   ① viewWillAppear 时表格还没建好，reload 一个不存在的行直接抛
    //      NSInternalInconsistencyException；
    //   ② 在遍历 [self specifiers] 的过程中让它重排，属于边枚举边改数组。
    // 结果就是「点进设置就闪退」。整表 reloadData 没有这两个问题。
    if (_labelsDirty) {
        _labelsDirty = NO;
        @try {
            if (self.isViewLoaded && self.table) [self.table reloadData];
        } @catch (__unused NSException *e) {
            NSLog(@"[LyricFlowX] prefs reload 失败: %@", e);
        }
        [self refreshVisibleChoiceTitles];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // 兜底再算一次（不重画）：某些系统版本上 viewWillAppear 时 plist 还没展开，
    // 值算不出来，下一帧补上。这里绝不 reload，避免又踩上面的坑。
    [self applyChoiceLabels];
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
            } else if ([action isEqualToString:@"pickFontWeight"]) {
                [self pickFontWeight:spec];
            }
            return;
        }
        if ([action isEqualToString:@"clearLyricCache"]) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            [self clearLyricCache];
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
    // 3.6.3 之前这里是 UIAlertController(actionSheet)：在设置进程里一点就闪退。
    // 现在改成在导航栈里压一个原生列表页 —— 不弹 modal、不碰 popover，
    // 点行就是普通的 tableView 回调，选完自动返回上一层。
    UINavigationController *nav = self.navigationController;
    if (!nav) return;
    // action 万一被连发两次（PL + didSelectRow 都触发），别叠两层
    if (nav.topViewController != self) return;

    LFPChoiceListController *list = [[LFPChoiceListController alloc] initWithTitle:title
                                                                           titles:titles
                                                                     currentIndex:currentIndex
                                                                           onPick:^(NSInteger index) {
        if (onSelect) onSelect(index);
    }];
    [nav pushViewController:list animated:YES];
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
    [self applyChoiceLabels];     // 写 name（行标题真正读的那个字段）
    [self refreshVisibleChoiceTitles];   // 顺手把可见行也改掉，返回时不会是旧值
}

/// 把「当前选中项」写回按钮标题，回到设置页一眼就能看出选的是什么。
/// 返回 nil 表示这一行不是选择项。
- (NSString *)choiceTitleForSpecifier:(PSSpecifier *)s {
    NSString *action = [s propertyForKey:@"action"];
    if (![action isKindOfClass:[NSString class]]) return nil;

    if ([action isEqualToString:@"pickDisplayMode"]) {
        NSInteger v = [self integerPreferenceForKey:@"displayMode" fallback:1];
        if (v < 1 || v > 3) v = 1;
        return [NSString stringWithFormat:@"歌词排版：%@", LFDisplayModeTitles()[v - 1]];
    }
    if ([action isEqualToString:@"pickFontFamily"]) {
        NSInteger v = [self integerPreferenceForKey:@"lyricFontFamily" fallback:0];
        if (v < 0 || v > 4) v = 0;
        return [NSString stringWithFormat:@"歌词字体：%@", LFFontFamilyTitles()[v]];
    }
    if ([action isEqualToString:@"pickFontWeight"]) {
        NSInteger raw = [self integerPreferenceForKey:@"lyricFontWeight" fallback:600];
        NSInteger idx = (NSInteger)[LFFontWeightValues() indexOfObject:@(raw)];
        if (idx == (NSInteger)NSNotFound || idx < 0) idx = 3;
        return [NSString stringWithFormat:@"字体粗细：%@", LFFontWeightTitles()[idx]];
    }
    return nil;
}

/// 把「当前选中项」写回每一行的 label。返回后由调用方决定要不要重画整表。
/// 注意：这里**只改 label**，不调 reloadSpecifier、不碰单元格 —— 上面那段注释说的
/// 两处崩溃都来自这两个动作。PSSpecifier 的 name 就是 label 的别名，
/// 所以改完 label，新创建的单元格天然带着新文字。
- (void)applyChoiceLabels {
    NSArray<PSSpecifier *> *all = _specifiers;
    if (!all.count) return;
    // 拿一份拷贝再遍历：setProperty 有可能会让 PL 重排自己的数组，
    // 直接对着 all 枚举就是「边枚举边改」，属于崩溃高发区。
    BOOL changed = NO;
    for (PSSpecifier *s in [all copy]) {
        NSString *label = [self choiceTitleForSpecifier:s];
        if (!label) continue;
        // 关键：PSLinkCell 的标题读的是 specifier.name，不是 properties 里的 label。
        // 之前只写了 @"label"，所以「值改了、行标题不变」——三个选择项全中。
        if (![label isEqualToString:s.name]) {
            s.name = label;
            [s setProperty:label forKey:@"label"];
            changed = YES;
        }
    }
    if (changed) _labelsDirty = YES;
}

/// 直接把当前可见的那几行标题改掉，不等 reloadData。
/// reloadData 走的是「回收 → 重建 → 读 name」，中间任何一步被系统插队都可能还是旧文字；
/// 这里多写一次 UILabel，返回设置页那一瞬间就已经是新值了。
- (void)refreshVisibleChoiceTitles {
    UITableView *tv = self.table;
    if (!tv) return;
    for (UITableViewCell *cell in tv.visibleCells) {
        if (![cell isKindOfClass:[PSTableCell class]]) continue;
        PSSpecifier *s = [(PSTableCell *)cell specifier];
        NSString *label = [self choiceTitleForSpecifier:s];
        if (!label) continue;
        @try {
            UILabel *t = [(PSTableCell *)cell titleLabel];
            if (t && ![t.text isEqualToString:label]) t.text = label;
        } @catch (__unused NSException *e) {
            NSLog(@"[LyricFlowX] prefs 改行标题失败: %@", e);
        }
    }
}

/// 清除本地歌词缓存。
/// 目录交给 SpringBoard 里的取词器写，设置进程只负责删文件 + 广播；
/// 内存里那份 NSCache 由 tweak 那边收到通知后自己清。
- (void)clearLyricCache {
    NSString *dir = @"/var/mobile/Library/Caches/LyricFlowLite";
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
    NSUInteger n = 0;
    for (NSString *name in names) {
        if ([fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:NULL]) n++;
    }
    notify_post("com.danny.lyricflowx/clearCache");

    NSString *text = [NSString stringWithFormat:
        @"已清除 %lu 个本地歌词缓存文件。\n\n下次切歌或开始播放时会重新匹配最新歌词；"
        @"已经缓存过的歌也会重新取一次。\n\n如果某首歌一直匹配错，先在「播放器适配」里"
        @"打开「优先使用播放器上报的歌词行」，让插件直接用播放器报上来的那句歌词，"
        @"不依赖歌词库。", (unsigned long)n];
    UINavigationController *nav = self.navigationController;
    if (!nav) return;
    LFPInfoController *info = [[LFPInfoController alloc] initWithTitle:@"清除歌词缓存"
                                                                 text:text
                                                           clearTitle:nil
                                                              onClear:nil];
    [nav pushViewController:info animated:YES];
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

    // 同样不用 alert：长文本塞进 alert 会被截断，压一页纯文本页更好读，也避开闪退路径
    UINavigationController *nav = self.navigationController;
    if (!nav) return;
    LFPInfoController *info = [[LFPInfoController alloc] initWithTitle:@"上次崩溃现场"
                                                                 text:msg
                                                           clearTitle:@"清空记录"
                                                              onClear:^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    }];
    [nav pushViewController:info animated:YES];
}

@end
