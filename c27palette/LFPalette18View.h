// LFPalette18View —— iOS 18 风格摄影风格调色盘界面（自绘）
// 顶部读数胶囊（色调/颜色/调色盘 + 重置）、圆角取景窗（底色/风格标签）、
// 风格横条、二维点阵调色板、调色盘强度滑杆、返回 + 原生快门。

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class LFPalette18View;

@protocol LFPalette18ViewDelegate <NSObject>
- (void)palette18:(LFPalette18View *)view
    didChangeCast:(NSString *)castName
             tone:(float)toneBias
            color:(float)colorBias
        intensity:(float)intensity
           commit:(BOOL)commit;
- (void)palette18DidRequestClose:(LFPalette18View *)view;
- (void)palette18DidRequestCapture:(LFPalette18View *)view;
@end

@interface LFPalette18StyleItem : NSObject
@property (nonatomic, copy) NSString *castName;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, assign) float defaultTone;
@property (nonatomic, assign) float defaultColor;
@property (nonatomic, assign) float defaultIntensity;
@property (nonatomic, assign) long defaultTexturePreset;
@property (nonatomic, assign) float defaultTextureIntensity;
@property (nonatomic, assign) float defaultTextureGrain;
@end

@interface LFPalette18View : UIView
@property (nonatomic, weak, nullable) id<LFPalette18ViewDelegate> delegate;
@property (nonatomic, readonly, nullable) LFPalette18StyleItem *currentStyle;

- (instancetype)initWithFrame:(CGRect)frame
                       styles:(NSArray<LFPalette18StyleItem *> *)styles
                  currentCast:(nullable NSString *)castName
                          tone:(float)tone
                         color:(float)color
                     intensity:(float)intensity;

// 打开动画（黑幕收拢到圆角取景窗 + 控件浮入）/ 关闭动画（黑幕铺开 + 控件淡出）
- (void)animateIn;
- (void)animateOutWithCompletion:(nullable void (^)(void))completion;
@end

NS_ASSUME_NONNULL_END
