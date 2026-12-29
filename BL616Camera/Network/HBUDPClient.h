#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString * const GXCameraHost;
FOUNDATION_EXPORT NSString * const GXLegacyCameraHost;

typedef NS_ENUM(NSInteger, HBClientState) {
    HBClientDisconnected, HBClientConnecting, HBClientReady,
    HBClientStarting, HBClientStreaming, HBClientStopping, HBClientDisconnecting
};
// 以收齐 JPEG 的时间为准，统计与预览解码、屏幕刷新相互独立。
enum { HBStatisticsWindowMs = 30000 };
typedef struct {
    uint64_t durationMs, frames, dropped, jpegBytes;
    uint64_t singleRepairFrames, recoveredFrames, recoveredParts, repairRequests, sequenceGaps;
    uint64_t stableIntervals, longIntervals, intervalP95Ms, assemblyP95Ms;
} HBStreamReport;

@class HBUDPClient;
@protocol HBUDPClientDelegate <NSObject>
/* All delegate callbacks run on the main queue. */
- (void)client:(HBUDPClient *)client didUpdateStatus:(NSDictionary<NSString *, id> *)status;
- (void)client:(HBUDPClient *)client didReceiveJPEG:(NSData *)jpeg generation:(uint64_t)generation;
@optional
- (void)client:(HBUDPClient *)client didCollectReport:(HBStreamReport)report;
@end

@interface HBUDPClient : NSObject
@property(nonatomic, weak, nullable) id<HBUDPClientDelegate> delegate;
- (void)connectToHost:(NSString *)host remotePort:(uint16_t)remotePort localPort:(uint16_t)localPort;
- (void)disconnect;
- (void)closeWithoutStop;
// 面板按需拉取快照，避免在每个分片到达时刷新 UI。
- (void)readFragmentLogWithLimit:(NSUInteger)limit completion:(void (^)(NSString *summary, NSString *log))completion;
- (void)clearFragmentLog;
- (void)startVideo;
- (void)stopVideo;
// 图传中设置 1～62 字节，后续每个 ACK 重复携带。nil 停止，直到重开图传仍用 B ACK。
// YES 表示本地已接受，不代表设备确认。无效输入保持原值。
- (BOOL)setTXControlData:(nullable NSData *)data;
@end
NS_ASSUME_NONNULL_END
