#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface GXBoardControlViewController : UIViewController
- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port;
- (void)disconnectControl;
@end

NS_ASSUME_NONNULL_END
