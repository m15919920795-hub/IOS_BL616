#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT const uint16_t GXBoardControlPort;
FOUNDATION_EXPORT NSErrorDomain const GXBoardControlErrorDomain;

typedef NS_ERROR_ENUM(GXBoardControlErrorDomain, GXBoardControlErrorCode) {
    GXBoardControlInvalidPrefix = 1,
    GXBoardControlInvalidAddress,
    GXBoardControlBusy,
    GXBoardControlRejected,
    GXBoardControlTimeout,
    GXBoardControlDisconnected,
};

// 查询成功时 value 为方向或文本，设置成功和下载指令发出时 value 为 nil。
typedef void (^GXBoardControlCompletion)(NSString * _Nullable value, NSError * _Nullable error);

// 调用及完成回调均在主线程，每次操作使用独立的 UDP socket。
@interface GXBoardControlClient : NSObject
- (void)setSSIDPrefix:(NSString *)prefix host:(NSString *)host port:(uint16_t)port
           completion:(GXBoardControlCompletion)completion;
- (void)setRotated180:(BOOL)rotated host:(NSString *)host port:(uint16_t)port
           completion:(GXBoardControlCompletion)completion;
- (void)queryRotationAtHost:(NSString *)host port:(uint16_t)port
                 completion:(GXBoardControlCompletion)completion;
- (void)queryBuildDateAtHost:(NSString *)host port:(uint16_t)port
                  completion:(GXBoardControlCompletion)completion;
- (void)queryClientFlagAtHost:(NSString *)host port:(uint16_t)port
                   completion:(GXBoardControlCompletion)completion;
- (void)rebootToUARTAtHost:(NSString *)host port:(uint16_t)port
                completion:(GXBoardControlCompletion)completion;
- (void)cancel;
@end

NS_ASSUME_NONNULL_END
