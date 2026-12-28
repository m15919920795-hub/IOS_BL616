#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class GXCameraPresetView;

@interface GXBoardControlViewController : UIViewController
@property(nonatomic, copy, nullable) void (^closeHandler)(void);
@property(nonatomic, copy, nullable) void (^connectionChanged)(BOOL connected);
- (instancetype)initWithPresetView:(GXCameraPresetView *)presetView;
- (void)clearDeviceResults;
- (void)setPanelVisible:(BOOL)visible;
- (void)disconnectControl;
@end

NS_ASSUME_NONNULL_END
