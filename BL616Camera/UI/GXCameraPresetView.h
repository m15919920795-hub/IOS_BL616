#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 两个面板共用同一组摄像板地址，各自固定设备端口和本地端口。
@interface GXCameraPresetView : UIStackView
@property(nonatomic, readonly) NSString *host;
@property(nonatomic, readonly) uint16_t remotePort;
@property(nonatomic, readonly) uint16_t localPort;
@property(nonatomic) NSInteger selectedIndex;
@property(nonatomic, copy, nullable) void (^selectionChanged)(NSInteger index);
- (instancetype)initWithHosts:(NSArray<NSString *> *)hosts
                   remotePort:(uint16_t)remotePort
                    localPort:(uint16_t)localPort
                   identifier:(NSString *)identifier;
- (void)setSelectionEnabled:(BOOL)enabled;
@end

NS_ASSUME_NONNULL_END
