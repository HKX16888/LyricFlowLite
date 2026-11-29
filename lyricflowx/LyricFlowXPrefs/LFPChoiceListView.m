#import "LFPChoiceListView.h"

#pragma mark - 选择列表

@implementation LFPChoiceListController {
    NSString *_listTitle;
    NSArray<NSString *> *_titles;
    NSInteger _current;
    LFPChoicePickHandler _onPick;
    UITableView *_table;
}

- (instancetype)initWithTitle:(NSString *)title
                       titles:(NSArray<NSString *> *)titles
                 currentIndex:(NSInteger)currentIndex
                       onPick:(LFPChoicePickHandler)onPick {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _listTitle = [title copy];
        _titles = [titles copy] ?: @[];
        _current = currentIndex;
        _onPick = [onPick copy];
        self.title = _listTitle;
    }
    return self;
}

- (void)loadView {
    UITableViewStyle style = UITableViewStyleInsetGrouped;   // 和「设置」一致的圆角分组样式
    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:style];
    tv.dataSource = self;
    tv.delegate = self;
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.rowHeight = 46.0;
    tv.backgroundColor = [UIColor systemGroupedBackgroundColor];
    if (@available(iOS 15.0, *)) {
        tv.sectionHeaderTopPadding = 0.0;
    }
    _table = tv;
    self.view = tv;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // 标题栏回退按钮的文字由上一层决定，这里不额外处理
    [_table reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_titles.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const kCellID = @"LFPChoiceCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:kCellID];
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.textLabel.minimumScaleFactor = 0.75;
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    }

    NSInteger row = indexPath.row;
    cell.textLabel.text = (row >= 0 && row < (NSInteger)_titles.count) ? _titles[row] : @"";
    cell.accessoryType = (row == _current) ? UITableViewCellAccessoryCheckmark
                                          : UITableViewCellAccessoryNone;
    cell.textLabel.textColor = (row == _current) ? [UIColor labelColor]
                                                : [UIColor secondaryLabelColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    NSInteger row = indexPath.row;
    if (row < 0 || row >= (NSInteger)_titles.count) return;

    _current = row;
    [tableView reloadData];

    // 先写偏好再返回：写的时候会顺带刷新上一层那行标题
    LFPChoicePickHandler handler = _onPick;
    if (handler) handler(row);

    if (self.navigationController.topViewController == self) {
        [self.navigationController popViewControllerAnimated:YES];
    }
}

@end


#pragma mark - 纯文本展示

@implementation LFPInfoController {
    NSString *_body;
    NSString *_clearTitle;
    void (^_onClear)(void);
    UITextView *_textView;
}

- (instancetype)initWithTitle:(NSString *)title
                         text:(NSString *)text
                   clearTitle:(NSString *)clearTitle
                      onClear:(void (^)(void))onClear {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        self.title = [title copy];
        _body = [text copy] ?: @"";
        _clearTitle = [clearTitle copy];
        _onClear = [onClear copy];
    }
    return self;
}

- (void)loadView {
    UIView *v = [[UIView alloc] initWithFrame:CGRectZero];
    v.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectZero];
    tv.editable = NO;
    tv.selectable = YES;
    tv.alwaysBounceVertical = YES;
    tv.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    tv.layer.cornerRadius = 12.0;
    tv.layer.masksToBounds = YES;
    tv.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
    tv.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    tv.textColor = [UIColor labelColor];
    tv.text = _body;
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [v addSubview:tv];
    _textView = tv;

    self.view = v;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // 上下留一点呼吸，左右各 16 —— 和「设置」里的卡片对齐
    _textView.frame = UIEdgeInsetsInsetRect(self.view.bounds, UIEdgeInsetsMake(14, 16, 14, 16));
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (_clearTitle.length && _onClear) {
        UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:_clearTitle
                                                                style:UIBarButtonItemStylePlain
                                                               target:self
                                                               action:@selector(handleClear:)];
        item.tintColor = [UIColor systemRedColor];
        self.navigationItem.rightBarButtonItem = item;
    }
}

- (void)handleClear:(id)sender {
    void (^clear)(void) = _onClear;
    if (clear) clear();
    _body = @"";
    _textView.text = @"已清空。";
    self.navigationItem.rightBarButtonItem = nil;
}

@end
