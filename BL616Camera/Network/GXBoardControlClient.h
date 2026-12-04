#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT const uint16_t GXBoardControlPort;

// 设置指令返回设备的回复文本。下载模式指令发出后，reply 和 error 均为 nil。
typedef void (^GXBoardControlCompletion)(NSString * _Nullable reply, NSError * _Nullable error);

// 调用及完成回调均在主线程，每次使用一条独立的 TCP 连接。
@interface GXBoardControlClient : NSObject
- (void)setSSIDPrefix:(NSString *)prefix host:(NSString *)host port:(uint16_t)port
           completion:(GXBoardControlCompletion)completion;
- (void)setRotated180:(BOOL)rotated host:(NSString *)host port:(uint16_t)port
           completion:(GXBoardControlCompletion)completion;
- (void)rebootToUARTAtHost:(NSString *)host port:(uint16_t)port
                completion:(GXBoardControlCompletion)completion;
- (void)cancel;
@end

NS_ASSUME_NONNULL_END
