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

// 调用及完成回调均在主线程，同一控制会话复用已绑定的 UDP 端口。
@interface GXBoardControlClient : NSObject
@property(nonatomic, readonly, getter=isConnected) BOOL connected;
@property(nonatomic, readonly) uint16_t localPort;
@property(nonatomic, copy, nullable) void (^connectionErrorHandler)(NSError *error);

- (BOOL)connectToHost:(NSString *)host remotePort:(uint16_t)remotePort localPort:(uint16_t)localPort
               error:(NSError * _Nullable * _Nullable)error;
- (void)disconnect;
- (void)setSSIDPrefix:(NSString *)prefix completion:(GXBoardControlCompletion)completion;
- (void)setRotated180:(BOOL)rotated completion:(GXBoardControlCompletion)completion;
- (void)queryRotationWithCompletion:(GXBoardControlCompletion)completion;
- (void)queryBuildDateWithCompletion:(GXBoardControlCompletion)completion;
- (void)queryClientFlagWithCompletion:(GXBoardControlCompletion)completion;
- (void)rebootToUARTWithCompletion:(GXBoardControlCompletion)completion;
@end

NS_ASSUME_NONNULL_END
