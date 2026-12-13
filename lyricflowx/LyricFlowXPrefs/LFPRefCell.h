#import <UIKit/UIKit.h>
#import <Preferences/PSSpecifier.h>

/// 设置面板里的一行。
///
/// 为什么自己画单元格：系统自带的那几种 PSSwitchCell / PSLinkCell 只有一行标题，
/// 想加「副标题」就得去碰 Preferences 的私有 cell（PSSubtitleXxxCell 在不同系统版本
/// 上名字还不一样，找不到就整页打不开）。这里只用 UIKit 公开的东西重画一遍：
/// 标题 + 灰色副标题 + 右侧开关 / 当前值 + 箭头 / 滑块，观感对齐 danny 那套面板，
/// 又不依赖任何私有 cell 类 —— 顶多某个控件不显示，不会让设置页崩掉。
typedef NS_ENUM(NSInteger, LFPRefCellKind) {
    LFPRefCellKindSwitch = 0,   ///< 标题 + 副标题 + 右侧开关
    LFPRefCellKindLink,         ///< 标题 + 副标题 + 右侧「当前值 ›」
    LFPRefCellKindSlider,       ///< 标题 + 副标题 + 下面一条滑块（右上角显示数值）
    LFPRefCellKindButton,       ///< 只有标题，居中（备用）
};

@interface LFPRefCell : UITableViewCell

/// 保留一份 specifier，PSListController 万一要按行回查也能对得上。
@property (nonatomic, strong) PSSpecifier *specifier;

@property (nonatomic, strong, readonly) UILabel *titleLabel;
@property (nonatomic, strong, readonly) UILabel *subtitleLabel;
@property (nonatomic, strong, readonly) UILabel *valueLabel;

/// 开关被拨动（YES/NO）
@property (nonatomic, copy) void (^onSwitchToggle)(BOOL on);
/// 滑块松手（0~1 的原始位置由 cell 自己换算成 min~max 再回调）
@property (nonatomic, copy) void (^onSliderCommit)(CGFloat value);

- (void)configureKind:(LFPRefCellKind)kind
                title:(NSString *)title
             subtitle:(NSString *)subtitle
            valueText:(NSString *)valueText
                value:(id)value
                  min:(CGFloat)min
                 max:(CGFloat)max
               format:(NSString *)format;

/// 只改右侧那行字（选完字体 / 粗细 / 排版回来时用，不重建单元格）
- (void)updateValueText:(NSString *)text;

/// 行高。没有副标题的行会矮一些。
+ (CGFloat)heightForKind:(LFPRefCellKind)kind hasSubtitle:(BOOL)hasSubtitle;

@end
