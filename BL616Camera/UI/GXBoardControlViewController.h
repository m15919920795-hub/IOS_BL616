#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface GXBoardControlViewController : UIViewController
@property(nonatomic, copy, nullable) void (^closeHandler)(void);
- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port;
- (void)setPanelVisible:(BOOL)visible;
- (void)disconnectControl;
@end

NS_ASSUME_NONNULL_END
