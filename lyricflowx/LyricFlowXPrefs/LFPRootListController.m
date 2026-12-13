#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#import <notify.h>
#import "LFPChoiceListView.h"
#import "LFPRefCell.h"
#import "LFPNowPlayingController.h"
#import "../LFLyricFetcher.h"

static NSString * const kLFDomain = @"com.danny.lyricflowx";

#pragma mark - 选项文案

static NSArray<NSString *> *LFDisplayModeTitles(void) {
    return @[@"居中景深模糊歌词", @"左对齐卡拉OK逐字+双语", @"ColorFlow 封面自适应"];
}

/// 设置行右侧那列只放得下几个字，单独给一套短名字
static NSArray<NSString *> *LFDisplayModeShortTitles(void) {
    return @[@"居中景深", @"左对齐卡拉OK", @"ColorFlow"];
}

static NSArray<NSString *> *LFFontFamilyTitles(void) {
    // 顺序必须和 LFPreferences 里的 family 取值（0~4）一致
    return @[@"系统 SF Pro", @"苹方 PingFang", @"宋体 Songti", @"楷体 Kaiti", @"圆体 Yuanti"];
}

static NSArray<NSString *> *LFFontFamilyShortTitles(void) {
    return @[@"SF Pro", @"苹方", @"宋体", @"楷体", @"圆体"];
}

static NSArray<NSString *> *LFFontWeightTitles(void) {
    return @[@"细 Light", @"常规 Regular", @"中等 Medium", @"半粗 Semibold", @"粗 Bold"];
}

static NSArray<NSString *> *LFFontWeightShortTitles(void) {
    return @[@"细", @"常规", @"中等", @"半粗", @"粗"];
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

static NSString *LFStringFor(id s) {
    return [s isKindOfClass:[NSString class]] ? (NSString *)s : nil;
}

static CGFloat LFFloatFor(id v, CGFloat fallback) {
    return [v isKindOfClass:[NSNumber class]] ? (CGFloat)[(NSNumber *)v doubleValue] : fallback;
}

#pragma mark - 控制器

@interface LFPRootListController : PSListController
@end

/// PSListController 内部有 specifierAtIndexPath:，但不一定写进公开头文件。
/// 这里补一份声明，避免把它当成未知选择子。
@interface PSListController (LFSpecificerLookup)
- (PSSpecifier *)specifierAtIndexPath:(NSIndexPath *)indexPath;
@end

@implementation LFPRootListController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    // 顶栏标题跟 danny 那套面板一致，用插件名本身，不再重复「锁屏歌词」
    self.title = @"LyricFlowX";
    [self lf_installDoneButton];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self lf_installDoneButton];
    [self lf_layoutHeaderView];
    // 从「歌词排版 / 字体 / 粗细」选完回来，只改可见行的右侧数值，不 reloadData。
    // 3.6.6 在这里对每个 specifier 调 reloadSpecifier: —— viewWillAppear 时表格还没
    // 建好，reload 一个不存在的行会直接抛 NSInternalInconsistencyException，表现就是
    // 「点进设置就闪退」。改文字不碰行结构，安全。
    [self lf_refreshVisibleValues];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self lf_layoutHeaderView];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        // 行内容全部来自 Root.plist，这里只负责怎么画（见下面 cellForRow）
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    notify_post("com.danny.lyricflowx/prefsDidChange");
}

#pragma mark - 顶部标题（插件名 / 版本 / 版权）

/// danny 的面板在列表最上面压了一块大字标题。PSListController 的表格就是普通
/// UITableView，直接把 tableHeaderView 塞进去即可，不用动 specifier。
- (void)lf_layoutHeaderView {
    UITableView *tv = self.table;
    if (!tv) return;
    CGFloat width = tv.bounds.size.width;
    if (width <= 0.0) return;

    UIView *header = tv.tableHeaderView;
    if (header && fabs(header.frame.size.width - width) < 0.5) return;

    const CGFloat height = 126.0;
    UIView *view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    view.backgroundColor = [UIColor clearColor];

    UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(20.0, 2.0, width - 40.0, 41.0)];
    name.font = [UIFont systemFontOfSize:34.0 weight:UIFontWeightBold];
    name.textColor = [UIColor labelColor];
    name.text = @"LyricFlowX";
    [view addSubview:name];

    UILabel *version = [[UILabel alloc] initWithFrame:CGRectMake(20.0, 46.0, width - 40.0, 20.0)];
    version.font = [UIFont systemFontOfSize:15.0];
    version.textColor = [UIColor secondaryLabelColor];
    version.text = [self lf_versionString];
    [view addSubview:version];

    UILabel *copyright = [[UILabel alloc] initWithFrame:CGRectMake(20.0, 68.0, width - 40.0, 18.0)];
    copyright.font = [UIFont systemFontOfSize:13.0];
    copyright.textColor = [UIColor tertiaryLabelColor];
    copyright.text = @"2026 © 忘記也可以.";
    [view addSubview:copyright];

    tv.tableHeaderView = view;
}

- (NSString *)lf_versionString {
    NSString *v = [[NSBundle bundleForClass:[self class]] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![v isKindOfClass:[NSString class]] || !v.length) v = @"3.6.22";
    return [NSString stringWithFormat:@"v%@", v];
}

/// 右上角的 ✓：跟 danny 一样，点一下退回上一页。
/// 只在自己没有右侧按钮时才装，别把系统 / PL 自己的按钮顶掉。
- (void)lf_installDoneButton {
    if (!self.navigationController) return;
    if (self.navigationItem.rightBarButtonItem) return;

    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:@"checkmark.circle.fill"] forState:UIControlStateNormal];
    button.tintColor = [UIColor labelColor];
    button.frame = CGRectMake(0.0, 0.0, 30.0, 30.0);
    [button addTarget:self action:@selector(lf_doneTapped) forControlEvents:UIControlEventTouchUpInside];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:button];
}

- (void)lf_doneTapped {
    UINavigationController *nav = self.navigationController;
    if (nav.viewControllers.count > 1) {
        [nav popViewControllerAnimated:YES];
    } else if (nav) {
        [nav dismissViewControllerAnimated:YES completion:nil];
    }
}

#pragma mark - 表格

- (PSSpecifier *)lf_specifierAtIndexPath:(NSIndexPath *)indexPath {
    if ([self respondsToSelector:@selector(specifierAtIndexPath:)]) {
        @try {
            return [self specifierAtIndexPath:indexPath];
        } @catch (__unused NSException *e) {
            return nil;
        }
    }
    return nil;
}

- (LFPRefCellKind)lf_kindFromName:(NSString *)name {
    if ([name isEqualToString:@"switch"]) return LFPRefCellKindSwitch;
    if ([name isEqualToString:@"slider"]) return LFPRefCellKindSlider;
    if ([name isEqualToString:@"button"]) return LFPRefCellKindButton;
    return LFPRefCellKindLink;
}

- (NSString *)lf_cellKindName:(PSSpecifier *)spec {
    NSString *kind = LFStringFor([spec propertyForKey:@"lfKind"]);
    return kind.length ? kind : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self lf_specifierAtIndexPath:indexPath];
    NSString *kindName = spec ? [self lf_cellKindName:spec] : nil;
    if (!kindName) {
        // 分组标题这类行没有自己的 lfKind，交回 PSListController 按老规矩画
        return [super tableView:tableView cellForRowAtIndexPath:indexPath];
    }

    LFPRefCellKind kind = [self lf_kindFromName:kindName];
    NSString *subtitle = LFStringFor([spec propertyForKey:@"lfSubtitle"]);
    NSString *format = LFStringFor([spec propertyForKey:@"lfFormat"]);
    id value = nil;
    if (kind == LFPRefCellKindSwitch || kind == LFPRefCellKindSlider) {
        value = [self lf_valueForSpecifier:spec];
    }

    LFPRefCell *cell = [[LFPRefCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.specifier = spec;
    [cell configureKind:kind
                  title:spec.name
               subtitle:subtitle
              valueText:[self lf_valueTextForSpecifier:spec]
                  value:value
                    min:LFFloatFor([spec propertyForKey:@"min"], 0.0)
                    max:LFFloatFor([spec propertyForKey:@"max"], 1.0)
                 format:format];

    __weak typeof(self) weakSelf = self;
    if (kind == LFPRefCellKindSwitch) {
        cell.onSwitchToggle = ^(BOOL on) {
            [weakSelf lf_writeValue:@(on) specifier:spec];
        };
    } else if (kind == LFPRefCellKindSlider) {
        cell.onSliderCommit = ^(CGFloat v) {
            [weakSelf lf_writeValue:@(v) specifier:spec];
        };
    }
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self lf_specifierAtIndexPath:indexPath];
    NSString *kindName = spec ? [self lf_cellKindName:spec] : nil;
    if (!kindName) return 50.0;

    NSString *subtitle = LFStringFor([spec propertyForKey:@"lfSubtitle"]);
    return [LFPRefCell heightForKind:[self lf_kindFromName:kindName] hasSubtitle:(subtitle.length > 0)];
}

#pragma mark - 读写偏好

- (id)lf_valueForSpecifier:(PSSpecifier *)spec {
    NSString *key = LFStringFor([spec propertyForKey:@"key"]);
    id fallback = [spec propertyForKey:@"default"];
    if (!key.length) return fallback;
    id v = [LFDefaults() objectForKey:key];
    return v ?: fallback;
}

- (void)lf_writeValue:(id)value specifier:(PSSpecifier *)spec {
    // 两条路都写一遍：
    // ① setPreferenceValue:specifier: —— PSListController 自己那条，会把值落到
    //    specifier 上写的 defaults 域，并且我们重写的方法里还会广播 Darwin 通知；
    // ② 直接写同一个 suite —— 本进程的 NSUserDefaults 缓存跟着更新，
    //    下次重建单元格读回来才是刚拨的值（否则可能出现「拨了又跳回去」）。
    @try {
        [self setPreferenceValue:value specifier:spec];
    } @catch (__unused NSException *e) {
        NSLog(@"[LyricFlowX] prefs 写入失败: %@", e);
    }
    NSString *key = LFStringFor([spec propertyForKey:@"key"]);
    if (key.length) {
        NSUserDefaults *d = LFDefaults();
        [d setObject:value forKey:key];
        [d synchronize];
    }
}

/// 选择项右侧只显示「当前值」，行标题固定不动 —— 这样标题不会变长变短，
/// 一整列看起来是齐的（3.6.20 的做法是把值拼进标题，字多了会挤成一团）。
- (NSString *)lf_valueTextForSpecifier:(PSSpecifier *)s {
    NSString *action = LFStringFor([s propertyForKey:@"action"]);
    if (!action.length) return nil;

    if ([action isEqualToString:@"pickDisplayMode"]) {
        NSInteger v = [self integerPreferenceForKey:@"displayMode" fallback:1];
        if (v < 1 || v > 3) v = 1;
        return LFDisplayModeShortTitles()[v - 1];
    }
    if ([action isEqualToString:@"pickFontFamily"]) {
        NSInteger v = [self integerPreferenceForKey:@"lyricFontFamily" fallback:0];
        if (v < 0 || v > 4) v = 0;
        return LFFontFamilyShortTitles()[v];
    }
    if ([action isEqualToString:@"showMatchedLyrics"]) {
        // 锁屏插件每次取词完会把「这份是哪来的」写进共享文件，这里直接读，
        // 所以显示的就是锁屏上真正在用的那份，不是重新猜出来的。
        NSDictionary *rec = [LFLyricFetcher nowPlayingRecord];
        NSString *src = [rec[@"source"] isKindOfClass:[NSString class]] ? rec[@"source"] : nil;
        return src.length ? src : @"未匹配";
    }
    if ([action isEqualToString:@"pickFontWeight"]) {
        NSInteger raw = [self integerPreferenceForKey:@"lyricFontWeight" fallback:600];
        NSInteger idx = (NSInteger)[LFFontWeightValues() indexOfObject:@(raw)];
        if (idx == (NSInteger)NSNotFound || idx < 0) idx = 3;
        return LFFontWeightShortTitles()[idx];
    }
    return nil;
}

- (void)lf_refreshVisibleValues {
    UITableView *tv = self.table;
    if (!tv) return;
    @try {
        for (UITableViewCell *cell in [tv.visibleCells copy]) {
            if (![cell isKindOfClass:[LFPRefCell class]]) continue;
            LFPRefCell *refCell = (LFPRefCell *)cell;
            NSString *text = [self lf_valueTextForSpecifier:refCell.specifier];
            if (text) [refCell updateValueText:text];
        }
    } @catch (__unused NSException *e) {
        NSLog(@"[LyricFlowX] prefs 刷新数值失败: %@", e);
    }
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
    [self lf_refreshVisibleValues];
}

#pragma mark - 点击处理

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self lf_specifierAtIndexPath:indexPath];
    NSString *action = LFStringFor([spec propertyForKey:@"action"]);
    if (action.length) {
        BOOL handled = YES;
        if ([action isEqualToString:@"pickDisplayMode"]) {
            [self pickDisplayMode:spec];
        } else if ([action isEqualToString:@"pickFontFamily"]) {
            [self pickFontFamily:spec];
        } else if ([action isEqualToString:@"pickFontWeight"]) {
            [self pickFontWeight:spec];
        } else if ([action isEqualToString:@"showTrace"]) {
            [self showTrace];
        } else if ([action isEqualToString:@"showMatchedLyrics"]) {
            [self showMatchedLyrics];
        } else {
            handled = NO;
        }
        if (handled) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            return;
        }
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}

#pragma mark - 选择项（字体 / 粗细 / 排版）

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

// PL 的 action 派发方式在不同系统版本上不一致（带 specifier / 不带 / 根本不派发），
// 所以两种签名都实现一遍，再由上面的 didSelectRow 兜底。
- (void)pickDisplayMode { [self pickDisplayMode:nil]; }
- (void)pickFontFamily  { [self pickFontFamily:nil]; }
- (void)pickFontWeight  { [self pickFontWeight:nil]; }

- (void)presentChoicesWithTitle:(NSString *)title
                         titles:(NSArray<NSString *> *)titles
                   currentIndex:(NSInteger)currentIndex
                       onSelect:(void (^)(NSInteger index))onSelect {
    // 3.6.3 之前这里是 UIAlertController(actionSheet)：在设置进程里一点就闪退。
    // 现在改成在导航栈里压一个原生列表页 —— 不弹 modal、不碰 popover。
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

#pragma mark - 当前歌词 / 手动配对

- (void)showMatchedLyrics {
    UINavigationController *nav = self.navigationController;
    if (!nav) return;
    if (nav.topViewController != self) return;   // action 被连发两次时别叠两层
    LFPNowPlayingController *page = [[LFPNowPlayingController alloc] init];
    [nav pushViewController:page animated:YES];
}

- (void)showMatchedLyrics:(PSSpecifier *)spec { [self showMatchedLyrics]; }

#pragma mark - 崩溃现场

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
