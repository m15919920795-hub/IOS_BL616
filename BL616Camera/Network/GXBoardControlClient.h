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
    GXBoardControlInvalidTX,
};

// value 是查询值。replyDatagram 保留通过校验的设备回包，包括设置失败回包。
typedef void (^GXBoardControlCompletion)(NSString * _Nullable value, NSData * _Nullable replyDatagram,
                                        NSError * _Nullable error);

// 仅报告本机 UDP 发送结果，0x99 没有设备回包。
typedef void (^GXVehicleTXCompletion)(NSError * _Nullable error);

// 调用及完成回调均在主线程，同一控制会话复用已绑定的 UDP 端口。
@interface GXBoardControlClient : NSObject
@property(nonatomic, readonly, getter=isConnected) BOOL connected;
@property(nonatomic, readonly) uint16_t localPort;
@property(nonatomic, copy, nullable) void (^connectionErrorHandler)(NSError *error);
@property(nonatomic, readonly) BOOL canEnableVehicleRX;
@property(nonatomic, getter=isVehicleRXEnabled) BOOL vehicleRXEnabled;
// 按接收顺序交付每个 UDP 报文的原始 UART 字节，供界面或小车协议解析器处理。
@property(nonatomic, copy, nullable) void (^vehicleRXHandler)(NSData *data);

- (BOOL)connectToHost:(NSString *)host remotePort:(uint16_t)remotePort localPort:(uint16_t)localPort
               error:(NSError * _Nullable * _Nullable)error;
- (void)disconnect;
- (void)sendVehicleTX:(NSData *)payload completion:(GXVehicleTXCompletion)completion;
- (void)setSSIDPrefix:(NSString *)prefix completion:(GXBoardControlCompletion)completion;
- (void)querySSIDPrefixWithCompletion:(GXBoardControlCompletion)completion;
- (void)setRotated180:(BOOL)rotated completion:(GXBoardControlCompletion)completion;
- (void)queryRotationWithCompletion:(GXBoardControlCompletion)completion;
- (void)queryBuildDateWithCompletion:(GXBoardControlCompletion)completion;
- (void)queryClientFlagWithCompletion:(GXBoardControlCompletion)completion;
- (void)rebootToUARTWithCompletion:(GXBoardControlCompletion)completion;
@end

NS_ASSUME_NONNULL_END
