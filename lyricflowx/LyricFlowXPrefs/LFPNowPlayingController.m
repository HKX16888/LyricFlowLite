#import "LFPNowPlayingController.h"
#import "../LFLyricFetcher.h"
#import "../LFLyricParser.h"
#import <notify.h>
#import <math.h>

static NSString * const kLFPLyricsChangedNote = @"com.danny.lyricflowx/lyricsChanged";

/// 前 80 行的预览文本（下面才实现，先声明，C 里函数必须先用后定义）
static NSString *LFPreviewText(LFLyricTrack *track);

#pragma mark - 键值行

/// 一行「小灰标题 + 下面一行值」。值允许折行 —— 歌名、来源这些长度完全不可控，
/// 用系统 Value1 那种右侧单行值一定会被截断。
@interface LFPDetailCell : UITableViewCell
@property (nonatomic, strong) UILabel *capLabel;
@property (nonatomic, strong) UILabel *valLabel;
+ (CGFloat)heightForValue:(NSString *)value width:(CGFloat)width;
@end

@implementation LFPDetailCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _capLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _capLabel.font = [UIFont systemFontOfSize:12.0];
        _capLabel.textColor = [UIColor secondaryLabelColor];
        [self.contentView addSubview:_capLabel];

        _valLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _valLabel.font = [UIFont systemFontOfSize:15.0];
        _valLabel.textColor = [UIColor labelColor];
        _valLabel.numberOfLines = 0;
        [self.contentView addSubview:_valLabel];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    _capLabel.frame = CGRectMake(16.0, 9.0, w - 32.0, 15.0);
    _valLabel.frame = CGRectMake(16.0, 26.0, w - 32.0, MAX(18.0, h - 34.0));
}

+ (CGFloat)heightForValue:(NSString *)value width:(CGFloat)width {
    CGFloat textW = MAX(60.0, width - 32.0);
    NSString *v = value.length ? value : @"—";
    CGRect r = [v boundingRectWithSize:CGSizeMake(textW, CGFLOAT_MAX)
                               options:NSStringDrawingUsesLineFragmentOrigin
                            attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:15.0]}
                               context:nil];
    CGFloat textH = MIN(MAX(ceil(r.size.height), 18.0), 72.0);
    return 9.0 + 15.0 + 2.0 + textH + 9.0;
}

@end

#pragma mark - 搜索头

@interface LFPManualSearchHeader : UIView <UITextFieldDelegate>
@property (nonatomic, strong) UITextField *field;
@property (nonatomic, copy) void (^onSearch)(NSString *query);
@end

@implementation LFPManualSearchHeader {
    UILabel *_title;
    UIView *_box;
    UIButton *_button;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _title = [[UILabel alloc] initWithFrame:CGRectZero];
        _title.font = [UIFont systemFontOfSize:13.0];
        _title.textColor = [UIColor secondaryLabelColor];
        _title.text = @"自己搜一份";
        [self addSubview:_title];

        _box = [[UIView alloc] initWithFrame:CGRectZero];
        _box.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        _box.layer.cornerRadius = 10.0;
        _box.layer.masksToBounds = YES;
        [self addSubview:_box];

        _field = [[UITextField alloc] initWithFrame:CGRectZero];
        _field.font = [UIFont systemFontOfSize:15.0];
        _field.placeholder = @"歌名 歌手，例如：晴天 周杰伦";
        _field.clearButtonMode = UITextFieldViewModeWhileEditing;
        _field.returnKeyType = UIReturnKeySearch;
        _field.delegate = self;
        _field.autocorrectionType = UITextAutocorrectionTypeNo;
        _field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        [_box addSubview:_field];

        _button = [UIButton buttonWithType:UIButtonTypeSystem];
        [_button setTitle:@"搜索" forState:UIControlStateNormal];
        _button.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
        [_button addTarget:self action:@selector(fire) forControlEvents:UIControlEventTouchUpInside];
        [_box addSubview:_button];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    _title.frame = CGRectMake(20.0, 2.0, w - 40.0, 18.0);
    _box.frame = CGRectMake(16.0, 22.0, w - 32.0, 40.0);
    CGFloat boxW = _box.bounds.size.width;
    _button.frame = CGRectMake(boxW - 62.0, 0.0, 52.0, 40.0);
    _field.frame = CGRectMake(12.0, 0.0, MAX(40.0, boxW - 12.0 - 66.0), 40.0);
}

- (void)fire {
    NSString *q = [_field.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) return;
    [_field resignFirstResponder];
    if (self.onSearch) self.onSearch(q);
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self fire];
    return YES;
}

@end

#pragma mark - 歌词预览页

/// 预览一份歌词（前 80 行）。确认无误再点右上角换上 ——
/// 不用 UIAlertController：在设置进程里弹 alert / actionSheet 这条路径很脆，
/// 之前「选字体」就是在这里闪退的，所以凡是确认动作一律压新页面。
@interface LFPPreviewController : UIViewController
- (instancetype)initWithTitle:(NSString *)title
                         text:(NSString *)text
                    saveTitle:(NSString *)saveTitle
                       onSave:(void (^)(void))onSave;
@end

@implementation LFPPreviewController {
    NSString *_body;
    NSString *_saveTitle;
    void (^_onSave)(void);
    UITextView *_textView;
}

- (instancetype)initWithTitle:(NSString *)title text:(NSString *)text
                    saveTitle:(NSString *)saveTitle onSave:(void (^)(void))onSave {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        self.title = title;
        _body = [text copy] ?: @"";
        _saveTitle = [saveTitle copy];
        _onSave = [onSave copy];
    }
    return self;
}

- (void)loadView {
    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectZero];
    tv.editable = NO;
    tv.selectable = YES;
    tv.alwaysBounceVertical = YES;
    tv.backgroundColor = [UIColor systemGroupedBackgroundColor];
    tv.textContainerInset = UIEdgeInsetsMake(14, 16, 24, 16);
    tv.font = [UIFont systemFontOfSize:14.0];
    tv.textColor = [UIColor labelColor];
    tv.text = _body;
    self.view = tv;
    _textView = tv;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (_saveTitle.length && _onSave) {
        UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:_saveTitle
                                                                style:UIBarButtonItemStyleDone
                                                               target:self
                                                               action:@selector(handleSave:)];
        self.navigationItem.rightBarButtonItem = item;
    }
}

- (void)handleSave:(id)sender {
    void (^save)(void) = _onSave;
    _onSave = nil;
    self.navigationItem.rightBarButtonItem = nil;
    if (save) save();
    if (self.navigationController.topViewController == self) {
        [self.navigationController popViewControllerAnimated:YES];
    }
}

@end

#pragma mark - 主页面

typedef NS_ENUM(NSInteger, LFPSection) {
    LFPSectionCurrent = 0,
    LFPSectionActions,
    LFPSectionManual,
    LFPSectionOverrides,
};

@interface LFPNowPlayingController () <UITableViewDataSource, UITableViewDelegate>
@end

@implementation LFPNowPlayingController {
    UITableView *_table;
    NSDictionary *_record;
    NSDictionary<NSString *, NSDictionary *> *_overrides;
    NSArray<NSDictionary *> *_results;
    NSString *_status;        // 手动配对那一段的提示
    NSString *_actionStatus;  // 操作段的反馈
    BOOL _searching;
    LFPManualSearchHeader *_searchHeader;
}

- (instancetype)init {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        self.title = @"当前歌词";
    }
    return self;
}

- (void)loadView {
    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = 46.0;
    tv.backgroundColor = [UIColor systemGroupedBackgroundColor];
    if (@available(iOS 15.0, *)) {
        tv.sectionHeaderTopPadding = 0.0;
    }
    self.view = tv;
    _table = tv;

    // 下拉开刷新：插件在锁屏那边取词、写记录，这页只负责读；
    // 不刷新的话会一直显示「进页面那一刻」的那份。
    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(lf_pullRefresh) forControlEvents:UIControlEventValueChanged];
    tv.refreshControl = refresh;

    __weak typeof(self) weakSelf = self;
    _searchHeader = [[LFPManualSearchHeader alloc] initWithFrame:CGRectMake(0, 0, 320, 70)];
    _searchHeader.onSearch = ^(NSString *q) { [weakSelf lf_runSearch:q]; };
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lf_reloadData];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从预览页回来、或锁屏刚好切了歌：重新读一遍共享文件
    [self lf_reloadData];
}

- (void)lf_pullRefresh {
    [self lf_reloadData];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self->_table.refreshControl endRefreshing];
    });
}

#pragma mark - 数据

- (void)lf_reloadData {
    _record = [LFLyricFetcher nowPlayingRecord];
    _overrides = [LFLyricFetcher overrides] ?: @{};
    [_table reloadData];
}

- (NSString *)lf_currentKey {
    NSString *title = _record[@"title"];
    NSString *artist = _record[@"artist"];
    if (![title isKindOfClass:[NSString class]] || !title.length) return nil;
    return [LFLyricFetcher trackKeyForTitle:title
                                     artist:[artist isKindOfClass:[NSString class]] ? artist : @""];
}

- (BOOL)lf_currentIsManual {
    NSString *key = [self lf_currentKey];
    return key.length && _overrides[key] != nil;
}

- (BOOL)lf_hasOverrides {
    return _overrides.count > 0;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3 + ([self lf_hasOverrides] ? 1 : 0);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case LFPSectionCurrent:
            return _record.count ? 6 : 1;
        case LFPSectionActions:
            // 0 看完整歌词 / 1 重新取词 / 2 清手动配对（只有手动配对时才有）
            return [self lf_currentIsManual] ? 3 : 2;
        case LFPSectionManual:
            return _results.count ? (NSInteger)_results.count : 1;
        case LFPSectionOverrides:
            return (NSInteger)_overrides.count;
        default:
            return 0;
    }
}

- (NSString *)lf_durationText:(NSNumber *)sec {
    if (![sec isKindOfClass:[NSNumber class]] || sec.doubleValue < 1.0) return @"未知";
    NSInteger total = (NSInteger)lround(sec.doubleValue);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

- (NSString *)lf_sourceText {
    NSString *src = _record[@"source"];
    if (![src isKindOfClass:[NSString class]] || !src.length) return @"未知";
    return src;
}

- (NSString *)lf_matchedText {
    NSString *t = _record[@"sourceTitle"];
    NSString *a = _record[@"sourceArtist"];
    BOOL hasT = [t isKindOfClass:[NSString class]] && t.length;
    BOOL hasA = [a isKindOfClass:[NSString class]] && a.length;
    if (hasT && hasA) return [NSString stringWithFormat:@"%@ — %@", t, a];
    if (hasT) return t;
    if (hasA) return a;
    return @"（没有回报曲库信息）";
}

- (NSString *)lf_previewFooter {
    NSArray *prev = _record[@"preview"];
    if (![prev isKindOfClass:[NSArray class]] || !prev.count) return nil;
    NSMutableArray *keep = [NSMutableArray array];
    for (id s in prev) {
        if ([s isKindOfClass:[NSString class]] && [s length]) [keep addObject:s];
        if (keep.count >= 3) break;
    }
    if (!keep.count) return nil;
    return [NSString stringWithFormat:@"开头几句：%@", [keep componentsJoinedByString:@" / "]];
}

#pragma mark - 表格

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case LFPSectionCurrent:  return @"这首歌现在用的是哪份歌词";
        case LFPSectionActions:  return @"操作";
        case LFPSectionManual:   return nil;   // 这一段用自定义搜索头
        case LFPSectionOverrides: return @"已手动配对";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case LFPSectionCurrent:
            if (!_record.count) return @"插件还没上报过歌词。去锁屏放一首歌，再回来这里就有记录了。";
            return [self lf_previewFooter];
        case LFPSectionActions:
            return _actionStatus;
        case LFPSectionManual:
            if (!_record.count) return @"先放一首歌，再回来配对。";
            return _status.length ? _status : @"搜索后点一条试试，能先看前几十行，确认了再换。";
        case LFPSectionOverrides:
            return @"左滑可以删掉，删掉后这首歌回到自动匹配。";
        default:
            return nil;
    }
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (section != LFPSectionManual) return nil;
    return _searchHeader;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    if (section == LFPSectionManual) return 70.0;
    return 38.0;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == LFPSectionCurrent) {
        if (!_record.count) return 52.0;
        return [LFPDetailCell heightForValue:[self lf_valueForCurrentRow:indexPath.row]
                                       width:tableView.bounds.size.width - 40.0];
    }
    if (indexPath.section == LFPSectionManual && _results.count) return 56.0;
    return 46.0;
}

- (NSString *)lf_valueForCurrentRow:(NSInteger)row {
    switch (row) {
        case 0: return _record[@"title"];
        case 1: return _record[@"artist"];
        case 2: return [self lf_durationText:_record[@"duration"]];
        case 3: return [self lf_sourceText];
        case 4: return [self lf_matchedText];
        case 5: {
            NSNumber *n = _record[@"lineCount"];
            return [n isKindOfClass:[NSNumber class]] ? [NSString stringWithFormat:@"%ld 行", (long)n.integerValue] : @"—";
        }
        default: return nil;
    }
}

- (NSString *)lf_captionForCurrentRow:(NSInteger)row {
    switch (row) {
        case 0: return @"歌名（播放器上报的）";
        case 1: return @"歌手";
        case 2: return @"时长";
        case 3: return @"歌词来源";
        case 4: return @"曲库里匹配到的";
        case 5: return @"歌词行数";
        default: return @"";
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger section = indexPath.section;

    if (section == LFPSectionCurrent) {
        if (!_record.count) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = @"还没有记录";
            cell.textLabel.font = [UIFont systemFontOfSize:15.0];
            cell.textLabel.textColor = [UIColor secondaryLabelColor];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        static NSString * const kDetailID = @"LFPDetailCell";
        LFPDetailCell *cell = [tableView dequeueReusableCellWithIdentifier:kDetailID];
        if (!cell) cell = [[LFPDetailCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:kDetailID];
        cell.capLabel.text = [self lf_captionForCurrentRow:indexPath.row];
        cell.valLabel.text = [self lf_valueForCurrentRow:indexPath.row] ?: @"—";
        [cell setNeedsLayout];
        return cell;
    }

    if (section == LFPSectionActions) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.font = [UIFont systemFontOfSize:16.0];
        if (indexPath.row == 0) {
            cell.textLabel.text = @"查看这份的完整歌词";
            cell.textLabel.textColor = [UIColor systemBlueColor];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"重新获取这首歌的歌词";
            cell.textLabel.textColor = [UIColor systemBlueColor];
        } else {
            cell.textLabel.text = @"清除这首歌的手动配对";
            cell.textLabel.textColor = [UIColor systemRedColor];
        }
        return cell;
    }

    if (section == LFPSectionManual) {
        if (!_results.count) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = _searching ? @"搜索中…" : (_record.count ? @"点上面的「搜索」开始" : @"无可配对的歌曲");
            cell.textLabel.font = [UIFont systemFontOfSize:15.0];
            cell.textLabel.textColor = [UIColor secondaryLabelColor];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        static NSString * const kResultID = @"LFPResultCell";
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kResultID];
        if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:kResultID];
        NSDictionary *c = _results[indexPath.row];
        NSString *title = c[@"title"];
        NSString *artist = c[@"artist"];
        NSString *source = c[@"source"];
        cell.textLabel.text = [title isKindOfClass:[NSString class]] ? title : @"";
        cell.textLabel.font = [UIFont systemFontOfSize:16.0];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@",
                                     [source isKindOfClass:[NSString class]] ? source : @"",
                                     [artist isKindOfClass:[NSString class]] && artist.length ? artist : @"未知歌手",
                                     [self lf_durationText:c[@"duration"]]];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12.0];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    static NSString * const kOverrideID = @"LFPOverrideCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kOverrideID];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:kOverrideID];
    NSArray *keys = [_overrides.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    NSString *key = (indexPath.row < (NSInteger)keys.count) ? keys[indexPath.row] : @"";
    NSDictionary *info = _overrides[key];
    cell.textLabel.text = key;
    cell.textLabel.font = [UIFont systemFontOfSize:16.0];
    cell.textLabel.textColor = [UIColor labelColor];
    NSString *from = info[@"from"];
    NSDictionary *saved = info[@"track"];
    NSArray *savedLines = [saved isKindOfClass:[NSDictionary class]] ? saved[@"lines"] : nil;
    NSUInteger lineCount = [savedLines isKindOfClass:[NSArray class]] ? savedLines.count : 0;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %lu 行",
                                 [from isKindOfClass:[NSString class]] && from.length ? from : @"手动",
                                 (unsigned long)lineCount];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12.0];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

#pragma mark - 点击

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSInteger section = indexPath.section;

    if (section == LFPSectionActions) {
        if (indexPath.row == 0) [self lf_showCurrentLyrics];
        else if (indexPath.row == 1) [self lf_refetchCurrent];
        else [self lf_removeCurrentOverride];
        return;
    }

    if (section == LFPSectionManual && _results.count) {
        NSDictionary *c = _results[indexPath.row];
        [self lf_openCandidate:c];
        return;
    }

    if (section == LFPSectionOverrides) {
        NSArray *keys = [_overrides.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        if (indexPath.row >= (NSInteger)keys.count) return;
        NSDictionary *info = _overrides[keys[indexPath.row]];
        LFLyricTrack *track = [LFLyricFetcher trackFromDictionary:info[@"track"]];
        if (!track) return;
        NSString *from = info[@"from"];
        LFPPreviewController *p = [[LFPPreviewController alloc]
                                   initWithTitle:(from.length ? from : @"手动配对")
                                            text:LFPreviewText(track)
                                       saveTitle:nil
                                          onSave:nil];
        [self.navigationController pushViewController:p animated:YES];
    }
}

/// 把当前这份完整读出来看（手动配对的那份优先，其次磁盘缓存，都没有才联网）。
/// 只读预览，不带「用这份」——这里的语义是「核对」，不是「替换」。
- (void)lf_showCurrentLyrics {
    NSString *title = _record[@"title"];
    NSString *artist = _record[@"artist"];
    if (![title isKindOfClass:[NSString class]] || !title.length) return;

    _actionStatus = @"正在读这份歌词…";
    [_table reloadData];

    __weak typeof(self) weakSelf = self;
    [[LFLyricFetcher shared] fetchLyricsForTitle:title
                                          artist:[artist isKindOfClass:[NSString class]] ? artist : @""
                                        duration:0
                                      completion:^(LFLyricTrack *track, NSError *error) {
        typeof(self) s = weakSelf;
        if (!s) return;
        if (!track.lines.count) {
            s->_actionStatus = @"这份读不出来，可能还没缓存，回锁屏播几秒再来。";
            [s->_table reloadData];
            return;
        }
        s->_actionStatus = nil;
        LFPPreviewController *p = [[LFPPreviewController alloc] initWithTitle:@"当前这份歌词"
                                                                        text:LFPreviewText(track)
                                                                   saveTitle:nil
                                                                      onSave:nil];
        [s.navigationController pushViewController:p animated:YES];
        [s->_table reloadData];
    }];
}

- (void)lf_refetchCurrent {
    NSString *title = _record[@"title"];
    NSString *artist = _record[@"artist"];
    if (![title isKindOfClass:[NSString class]] || !title.length) return;
    // 只有「自动匹配」才删缓存；手动配对那份不能删 —— 用户亲手挑的，
    // 删了它反而变成「重新匹配又配错」。要清手动配对用下面那一行。
    if (![self lf_currentIsManual]) {
        [[LFLyricFetcher shared] removeCacheForTitle:title
                                              artist:[artist isKindOfClass:[NSString class]] ? artist : @""];
    }
    [LFLyricFetcher clearMemoryCache];
    notify_post(kLFPLyricsChangedNote.UTF8String);
    _actionStatus = @"已经叫插件重新取词了，回锁屏看几秒再回来，来源会更新。";
    [_table reloadData];
}

- (void)lf_removeCurrentOverride {
    NSString *key = [self lf_currentKey];
    if (!key.length) return;
    [LFLyricFetcher removeOverrideForTrackKey:key];
    notify_post(kLFPLyricsChangedNote.UTF8String);
    _actionStatus = @"手动配对已删掉，这首歌回到自动匹配。";
    [self lf_reloadData];
}

- (void)lf_runSearch:(NSString *)query {
    if (!_record.count) return;
    _searching = YES;
    _results = @[];
    _status = [NSString stringWithFormat:@"正在搜「%@」…", query];
    [_table reloadData];

    __weak typeof(self) weakSelf = self;
    [[LFLyricFetcher shared] searchCandidatesForTitle:query artist:@""
                                           completion:^(NSArray<NSDictionary *> *candidates) {
        typeof(self) s = weakSelf;
        if (!s) return;
        s->_searching = NO;
        s->_results = candidates ?: @[];
        s->_status = s->_results.count ? nil : @"三个源都没搜到，换个关键词再试。";
        [s->_table reloadData];
    }];
}

- (void)lf_openCandidate:(NSDictionary *)candidate {
    NSString *title = candidate[@"title"];
    _status = [NSString stringWithFormat:@"正在取「%@」的歌词…", [title isKindOfClass:[NSString class]] ? title : @""];
    [_table reloadData];

    __weak typeof(self) weakSelf = self;
    [[LFLyricFetcher shared] fetchTrackForCandidate:candidate completion:^(LFLyricTrack *track, NSError *error) {
        typeof(self) s = weakSelf;
        if (!s) return;
        if (!track.lines.count) {
            s->_status = @"这份取不到歌词，换一条试试。";
            [s->_table reloadData];
            return;
        }
        s->_status = nil;
        NSString *from = track.sourceName.length ? track.sourceName : @"手动配对";
        LFPPreviewController *p = [[LFPPreviewController alloc]
                                   initWithTitle:[NSString stringWithFormat:@"预览 · %@", from]
                                            text:LFPreviewText(track)
                                       saveTitle:@"用这份"
                                          onSave:^{
            [s lf_commitOverride:track from:from];
        }];
        [s.navigationController pushViewController:p animated:YES];
        [s->_table reloadData];
    }];
}

- (void)lf_commitOverride:(LFLyricTrack *)track from:(NSString *)from {
    NSString *title = _record[@"title"];
    NSString *artist = _record[@"artist"];
    if (![title isKindOfClass:[NSString class]] || !title.length) return;
    NSString *a = [artist isKindOfClass:[NSString class]] ? artist : @"";
    NSString *key = [LFLyricFetcher trackKeyForTitle:title artist:a];

    BOOL ok = [LFLyricFetcher saveOverrideTrack:track from:from forTrackKey:key title:title artist:a];
    if (ok) {
        notify_post(kLFPLyricsChangedNote.UTF8String);
        _actionStatus = [NSString stringWithFormat:@"已换上「%@」那份，锁屏会重铺一次。", from];
        _status = @"配好了。回锁屏看一眼，不对再换。";
    } else {
        _actionStatus = @"写入失败：检查插件目录权限。";
    }
    [self lf_reloadData];
}

#pragma mark - 左滑删除

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != LFPSectionOverrides) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                      title:@"删除"
                                                                    handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
        typeof(self) s = weakSelf;
        if (!s) { done(NO); return; }
        NSArray *keys = [s->_overrides.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        if (indexPath.row < (NSInteger)keys.count) {
            [LFLyricFetcher removeOverrideForTrackKey:keys[indexPath.row]];
            notify_post(kLFPLyricsChangedNote.UTF8String);
        }
        [s lf_reloadData];
        done(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del]];
}

@end

#pragma mark - 预览文本

static NSString *LFPreviewText(LFLyricTrack *track) {
    if (![track isKindOfClass:[LFLyricTrack class]] || !track.lines.count) return @"（没有歌词）";
    NSMutableString *s = [NSMutableString string];
    NSInteger i = 0;
    for (LFLyricLine *line in track.lines) {
        if (![line isKindOfClass:[LFLyricLine class]] || !line.text.length) continue;
        NSInteger total = (NSInteger)line.time;
        [s appendFormat:@"%02ld:%02ld  %@", (long)(total / 60), (long)(total % 60), line.text];
        if (line.translation.length) [s appendFormat:@"\n        %@", line.translation];
        [s appendString:@"\n"];
        if (++i >= 150) { [s appendString:@"……\n（只显示前 150 行）"]; break; }
    }
    return s.length ? s : @"（没有歌词）";
}
