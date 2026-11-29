#import <UIKit/UIKit.h>

/// 点中某一项后回传下标。
typedef void (^LFPChoicePickHandler)(NSInteger index);

/// 一个极简的原生列表页，用来代替 UIAlertController。
///
/// 之前这三行（排版 / 字体 / 粗细）是用 actionSheet 弹出来的，在设置进程里
/// 一点就闪退 —— 设置面板不是普通的 App，PSListController 上再套一层
/// UIAlertController 依赖的呈现路径很脆。这里改成「压一个新页面」：
/// 只用 UITableView，不碰 Preferences 的任何私有机制，点哪行都是标准
/// tableView:didSelectRowAtIndexPath:，崩不了。
@interface LFPChoiceListController : UIViewController <UITableViewDataSource, UITableViewDelegate>

- (instancetype)initWithTitle:(NSString *)title
                       titles:(NSArray<NSString *> *)titles
                 currentIndex:(NSInteger)currentIndex
                       onPick:(LFPChoicePickHandler)onPick;

@end


/// 纯文本展示页（崩溃现场那种长文本），同样不用 alert。
@interface LFPInfoController : UIViewController <UITextViewDelegate>

- (instancetype)initWithTitle:(NSString *)title
                         text:(NSString *)text
                  clearTitle:(NSString *)clearTitle
                  onClear:(void (^)(void))onClear;

@end
