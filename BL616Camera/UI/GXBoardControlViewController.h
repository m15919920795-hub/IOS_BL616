#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface GXBoardControlViewController : UIViewController
@property(nonatomic, copy, readonly) NSString *host;

- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port;
- (void)cancelPendingCommand;
@end

NS_ASSUME_NONNULL_END
