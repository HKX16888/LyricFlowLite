#import "LFPRefCell.h"
#import <math.h>

@interface LFPRefCell () {
    LFPRefCellKind _kind;
    CGFloat _minValue;
    CGFloat _maxValue;
    NSString *_format;
}

@property (nonatomic, strong, readwrite) UILabel *titleLabel;
@property (nonatomic, strong, readwrite) UILabel *subtitleLabel;
@property (nonatomic, strong, readwrite) UILabel *valueLabel;

@property (nonatomic, strong) UIImageView *chevron;
@property (nonatomic, strong) UISwitch *toggle;
@property (nonatomic, strong) UISlider *slider;

@end

static const CGFloat kLFPadH      = 16.0;
static const CGFloat kLFToggleW   = 51.0;
static const CGFloat kLFToggleH   = 31.0;
static const CGFloat kLFChevronW  = 8.0;
static const CGFloat kLFChevronH  = 13.0;
static const CGFloat kLFTitleH    = 22.0;
static const CGFloat kLFSubtitleH = 17.0;

@implementation LFPRefCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    _kind = LFPRefCellKindLink;
    _format = @"";
    _minValue = 0.0;
    _maxValue = 1.0;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    _titleLabel.textColor = [UIColor labelColor];
    _titleLabel.numberOfLines = 1;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.contentView addSubview:_titleLabel];

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = [UIFont systemFontOfSize:13.0];
    _subtitleLabel.textColor = [UIColor secondaryLabelColor];
    _subtitleLabel.numberOfLines = 1;
    _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.contentView addSubview:_subtitleLabel];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = [UIFont systemFontOfSize:15.0];
    _valueLabel.textColor = [UIColor secondaryLabelColor];
    _valueLabel.textAlignment = NSTextAlignmentRight;
    _valueLabel.numberOfLines = 1;
    _valueLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.contentView addSubview:_valueLabel];

    // 箭头用 SF Symbol 自己画。不用 cell.accessoryType = DisclosureIndicator：
    // 那是系统自己排的位置，和「值 + 箭头」并排时对不齐，而且颜色改不了。
    _chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
    _chevron.tintColor = [UIColor tertiaryLabelColor];
    _chevron.contentMode = UIViewContentModeScaleAspectFit;
    _chevron.hidden = YES;
    [self.contentView addSubview:_chevron];

    _toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
    _toggle.onTintColor = [UIColor systemBlueColor];
    _toggle.hidden = YES;
    [_toggle addTarget:self action:@selector(lf_toggleChanged) forControlEvents:UIControlEventValueChanged];
    [self.contentView addSubview:_toggle];

    // continuous = NO：只在松手时回调一次。拖的过程中每帧都写偏好 + 发 Darwin 通知，
    // 等于每帧让 SpringBoard 重排一遍歌词，拖起来会明显发涩。
    _slider = [[UISlider alloc] initWithFrame:CGRectZero];
    _slider.continuous = NO;
    _slider.minimumValue = 0.0;
    _slider.maximumValue = 1.0;
    _slider.hidden = YES;
    [_slider addTarget:self action:@selector(lf_sliderChanged) forControlEvents:UIControlEventValueChanged];
    [self.contentView addSubview:_slider];

    self.selectionStyle = UITableViewCellSelectionStyleDefault;

    return self;
}

#pragma mark - 配置

- (void)configureKind:(LFPRefCellKind)kind
                title:(NSString *)title
             subtitle:(NSString *)subtitle
            valueText:(NSString *)valueText
                value:(id)value
                  min:(CGFloat)min
                 max:(CGFloat)max
               format:(NSString *)format {
    _kind = kind;
    _minValue = min;
    _maxValue = max;
    _format = format.length ? format : @"";

    self.titleLabel.text = title ?: @"";
    self.titleLabel.textAlignment = (kind == LFPRefCellKindButton) ? NSTextAlignmentCenter : NSTextAlignmentLeft;
    self.subtitleLabel.text = subtitle.length ? subtitle : nil;
    self.subtitleLabel.hidden = (subtitle.length == 0);

    self.toggle.hidden = (kind != LFPRefCellKindSwitch);
    self.slider.hidden = (kind != LFPRefCellKindSlider);
    self.chevron.hidden = (kind != LFPRefCellKindLink);

    if (kind == LFPRefCellKindSwitch) {
        CGFloat num = 0.0;
        if ([value isKindOfClass:[NSNumber class]]) num = [(NSNumber *)value floatValue];
        [self.toggle setOn:(num != 0.0) animated:NO];
        self.valueLabel.text = nil;
        self.valueLabel.hidden = YES;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.accessoryType = UITableViewCellAccessoryNone;
    } else if (kind == LFPRefCellKindSlider) {
        CGFloat num = 0.0;
        if ([value isKindOfClass:[NSNumber class]]) num = [(NSNumber *)value doubleValue];
        CGFloat span = (max - min);
        CGFloat norm = span > 0.0001 ? (num - min) / span : 0.0;
        self.slider.value = (float)MAX(0.0, MIN(1.0, norm));
        self.valueLabel.text = [self lf_textForValue:num];
        self.valueLabel.hidden = NO;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.accessoryType = UITableViewCellAccessoryNone;
    } else if (kind == LFPRefCellKindLink) {
        self.valueLabel.text = valueText.length ? valueText : nil;
        self.valueLabel.hidden = (valueText.length == 0);
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        self.accessoryType = UITableViewCellAccessoryNone;
    } else {
        self.valueLabel.text = valueText.length ? valueText : nil;
        self.valueLabel.hidden = (valueText.length == 0);
        self.titleLabel.textAlignment = NSTextAlignmentCenter;
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
    }

    [self setNeedsLayout];
}

- (void)updateValueText:(NSString *)text {
    self.valueLabel.text = text.length ? text : nil;
    self.valueLabel.hidden = (text.length == 0);
    [self setNeedsLayout];
}

#pragma mark - 控件回调

- (void)lf_toggleChanged {
    BOOL on = self.toggle.isOn;
    if (self.onSwitchToggle) self.onSwitchToggle(on);
}

- (void)lf_sliderChanged {
    CGFloat span = (_maxValue - _minValue);
    CGFloat v = _minValue + span * self.slider.value;
    self.valueLabel.text = [self lf_textForValue:v];
    [self setNeedsLayout];
    if (self.onSliderCommit) self.onSliderCommit(v);
}

- (NSString *)lf_textForValue:(CGFloat)v {
    if ([_format isEqualToString:@"scale"]) {
        return [NSString stringWithFormat:@"%.2f×", v];
    }
    if ([_format isEqualToString:@"pt"]) {
        if (fabs(v) < 0.5) return @"0 pt";
        return [NSString stringWithFormat:@"%+.0f pt", v];
    }
    if ([_format isEqualToString:@"sec"]) {
        return [NSString stringWithFormat:@"%.1f s", v];
    }
    if ([_format isEqualToString:@"percent"]) {
        return [NSString stringWithFormat:@"%.0f%%", v];
    }
    return [NSString stringWithFormat:@"%.1f", v];
}

#pragma mark - 布局

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect bounds = self.contentView.bounds;
    CGFloat width = bounds.size.width;
    CGFloat height = bounds.size.height;
    if (width <= 0.0) return;

    BOOL hasSubtitle = !self.subtitleLabel.hidden;
    CGFloat right = width - kLFPadH;
    CGFloat titleRight = right;
    CGFloat valueRight = right;

    if (!self.toggle.hidden) {
        CGFloat x = right - kLFToggleW;
        self.toggle.frame = CGRectMake(x, floorf((height - kLFToggleH) / 2.0), kLFToggleW, kLFToggleH);
        titleRight = x - 10.0;
    }

    CGFloat titleY = hasSubtitle ? 12.0 : floorf((height - kLFTitleH) / 2.0);

    if (!self.chevron.hidden) {
        // 箭头和右侧的「当前值」都跟标题那一行的中线对齐 —— 两行高的行里
        // 放在整格中线会显得往下掉，截图里那种排法其实是贴着标题的。
        CGFloat y = titleY + floorf((kLFTitleH - kLFChevronH) / 2.0);
        self.chevron.frame = CGRectMake(right - kLFChevronW, y, kLFChevronW, kLFChevronH);
        valueRight = self.chevron.frame.origin.x - 8.0;
    }

    if (!self.valueLabel.hidden) {
        CGFloat maxValueW = floorf(width * 0.46);
        CGSize fit = [self.valueLabel sizeThatFits:CGSizeMake(maxValueW, 24.0)];
        CGFloat vw = MIN(ceil(fit.width) + 1.0, maxValueW);
        self.valueLabel.frame = CGRectMake(valueRight - vw, titleY, vw, kLFTitleH);
        titleRight = MIN(titleRight, self.valueLabel.frame.origin.x - 10.0);
    }

    CGFloat titleW = MAX(30.0, titleRight - kLFPadH);
    self.titleLabel.frame = CGRectMake(kLFPadH, titleY, titleW, kLFTitleH);

    if (hasSubtitle) {
        CGFloat subY = titleY + kLFTitleH + 1.0;
        CGFloat subW = MAX(30.0, titleRight - kLFPadH);
        self.subtitleLabel.frame = CGRectMake(kLFPadH, subY, subW, kLFSubtitleH);
    } else {
        self.subtitleLabel.frame = CGRectZero;
    }

    if (!self.slider.hidden) {
        CGFloat sliderY = (hasSubtitle ? (titleY + kLFTitleH + 1.0 + kLFSubtitleH) : (titleY + kLFTitleH)) + 8.0;
        self.slider.frame = CGRectMake(kLFPadH, sliderY, MAX(40.0, width - 2.0 * kLFPadH), 28.0);
    } else {
        self.slider.frame = CGRectZero;
    }
}

+ (CGFloat)heightForKind:(LFPRefCellKind)kind hasSubtitle:(BOOL)hasSubtitle {
    if (kind == LFPRefCellKindSlider) {
        return hasSubtitle ? 100.0 : 78.0;
    }
    if (kind == LFPRefCellKindButton) return 50.0;
    return hasSubtitle ? 68.0 : 52.0;
}

@end
