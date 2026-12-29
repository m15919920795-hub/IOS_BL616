#import "GXBoardControlClient.h"
#import "GXControlCodec.h"
@import CocoaAsyncSocket;
#import <arpa/inet.h>
#import <stdlib.h>
#import <string.h>

const uint16_t GXBoardControlPort = 7080;
static const uint16_t GXBoardVehicleUARTSourcePort = 7081;
static const NSTimeInterval GXBoardVehicleRXRenewalInterval = 2.0;
NSErrorDomain const GXBoardControlErrorDomain = @"com.guanxukeji.bl616.board-control";
static const NSUInteger GXSSIDPrefixMaxBytes = 26;
static const NSUInteger GXControlMaxFrameBytes = 64;
static const long GXVehicleTXTag = -1;
static const NSUInteger GXControlBuildDateBytes = 20;
static const NSUInteger GXControlRequestCopies = 3;
static const NSTimeInterval GXControlSendTimeout = 3.0;
static const NSTimeInterval GXControlReplyTimeout = 6.0;

typedef NS_ENUM(NSUInteger, GXControlCommand) {
    GXControlGetFlip = 0x00,
    GXControlSetFlip = 0x01,
    GXControlSetWiFiName = 0x02,
    GXControlGetBuildDate = 0x30,
    GXControlGetClientFlag = 0x32,
    GXControlGetWiFiName = 0xa2,
    GXControlRebootUART = 0x100,
};

static NSError *GXBoardControlError(GXBoardControlErrorCode code, NSString *description) {
    return [NSError errorWithDomain:GXBoardControlErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static BOOL GXControlValidSSIDPrefix(const void *bytes, NSUInteger length) {
    return length > 0 && length <= GXSSIDPrefixMaxBytes &&
        !memchr(bytes, '\0', length) && !memchr(bytes, '\r', length) && !memchr(bytes, '\n', length);
}

static NSData *GXControlFrame(uint8_t sequence, uint8_t command, NSData *payload) {
    NSMutableData *frame = [NSMutableData dataWithLength:GXControlFrameOverhead + payload.length];
    size_t length = GXControlEncodeFrame(frame.mutableBytes, frame.length, sequence, command,
                                         payload.bytes, payload.length);
    return length ? frame : nil;
}

@interface GXBoardControlClient () <GCDAsyncUdpSocketDelegate>
@end

@implementation GXBoardControlClient {
    GCDAsyncUdpSocket *_socket;
    NSData *_commandAddress;
    struct sockaddr_in _board;
    NSTimer *_vehicleRXTimer;
    GXControlCommand _command;
    uint8_t _sequence;
    NSTimeInterval _sequenceAvailableAt[UINT8_MAX + 1];
    NSUInteger _requestID;
    NSUInteger _sendFailures;
    GXBoardControlCompletion _completion;
    GXVehicleTXCompletion _txCompletion;
}

- (void)dealloc {
    [_vehicleRXTimer invalidate];
    [_socket setDelegate:nil];
    [_socket close];
}

- (BOOL)isConnected {
    return _socket != nil;
}

- (uint16_t)localPort {
    return _socket.localPort;
}

- (BOOL)connectToHost:(NSString *)host remotePort:(uint16_t)remotePort localPort:(uint16_t)localPort
               error:(NSError **)error {
    if (_socket) {
        if (error) *error = GXBoardControlError(GXBoardControlBusy, @"请先断开当前控制连接。");
        return NO;
    }

    NSString *address = [host stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    struct sockaddr_in endpoint = {0};
    endpoint.sin_len = sizeof(endpoint);
    endpoint.sin_family = AF_INET;
    endpoint.sin_port = htons(remotePort);
    if (!remotePort || inet_pton(AF_INET, address.UTF8String, &endpoint.sin_addr) != 1 ||
        endpoint.sin_addr.s_addr == INADDR_ANY || (ntohl(endpoint.sin_addr.s_addr) >> 24) >= 224) {
        if (error) *error = GXBoardControlError(GXBoardControlInvalidAddress, @"请输入有效的设备 IPv4 地址和端口。");
        return NO;
    }

    GCDAsyncUdpSocket *socket = [[GCDAsyncUdpSocket alloc] initWithDelegate:self
                                                             delegateQueue:dispatch_get_main_queue()];
    [socket setIPv6Enabled:NO];
    // 同一个本地端口接收板端控制回复和串口上报，收到报文后按地址与源端口分流。
    NSError *reason = nil;
    if (![socket bindToPort:localPort error:&reason] || ![socket beginReceiving:&reason]) {
        if (error) *error = reason ?: GXBoardControlError(GXBoardControlDisconnected, @"无法建立 UDP 控制连接。");
        [socket setDelegate:nil];
        [socket close];
        return NO;
    }
    _board = endpoint;
    _commandAddress = [NSData dataWithBytes:&endpoint length:sizeof(endpoint)];
    _socket = socket;
    return YES;
}

- (BOOL)canEnableVehicleRX {
    return _socket.localPort == GXBoardControlPort && ntohs(_board.sin_port) != GXBoardVehicleUARTSourcePort;
}

- (BOOL)isVehicleRXEnabled {
    return _vehicleRXTimer != nil;
}

- (void)sendVehicleRXMode:(BOOL)enabled {
    NSString *command = enabled ? @"GX_C_UartRx==1\n" : @"GX_C_UartRx==0\n";
    [_socket sendData:[command dataUsingEncoding:NSASCIIStringEncoding] toAddress:_commandAddress
          withTimeout:GXControlSendTimeout tag:0];
}

- (void)setVehicleRXEnabled:(BOOL)enabled {
    if (enabled == self.isVehicleRXEnabled || (enabled && !self.canEnableVehicleRX)) return;
    if (enabled) {
        __weak GXBoardControlClient *weakSelf = self;
        _vehicleRXTimer = [NSTimer timerWithTimeInterval:GXBoardVehicleRXRenewalInterval repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            [weakSelf sendVehicleRXMode:YES];
        }];
        [[NSRunLoop mainRunLoop] addTimer:_vehicleRXTimer forMode:NSRunLoopCommonModes];
    } else {
        [_vehicleRXTimer invalidate];
        _vehicleRXTimer = nil;
    }
    [self sendVehicleRXMode:enabled];
}

- (void)disconnect {
    self.vehicleRXEnabled = NO;
    GCDAsyncUdpSocket *socket = _socket;
    _socket = nil;
    _completion = nil;
    _txCompletion = nil;
    [socket setDelegate:nil];
    [socket close];
}

- (void)sendVehicleTX:(NSData *)payload completion:(GXVehicleTXCompletion)completion {
    if (!_socket) {
        completion(GXBoardControlError(GXBoardControlDisconnected, @"请先连接摄像板控制。"));
        return;
    }
    if (!payload.length || payload.length > GXVehicleTXMaxBytes) {
        completion(GXBoardControlError(GXBoardControlInvalidTX, @"请输入 1～128 字节 HEX 数据。"));
        return;
    }
    if (_txCompletion) {
        completion(GXBoardControlError(GXBoardControlBusy, @"上一包 TX 还在发送中。"));
        return;
    }
    // 独立于查询和设置的三包重发机制，等待本机发送完成期间不堆积旧的控制数据。
    _txCompletion = [completion copy];
    NSData *frame = GXControlFrame(0, GXControlVehicleTX, payload);
    [_socket sendData:frame toAddress:_commandAddress withTimeout:GXControlSendTimeout tag:GXVehicleTXTag];
}

- (void)finishVehicleTX:(NSError *)error {
    GXVehicleTXCompletion completion = _txCompletion;
    _txCompletion = nil;
    if (completion) completion(error);
}

- (void)setSSIDPrefix:(NSString *)prefix completion:(GXBoardControlCompletion)completion {
    NSData *bytes = [prefix dataUsingEncoding:NSUTF8StringEncoding];
    if (!GXControlValidSSIDPrefix(bytes.bytes, bytes.length)) {
        completion(nil, nil, GXBoardControlError(GXBoardControlInvalidPrefix,
                                           @"Wi-Fi 前缀须为 1–26 个 UTF-8 字节，且不能含换行或空字符。"));
        return;
    }
    [self sendCommand:GXControlSetWiFiName payload:bytes completion:completion];
}

- (void)querySSIDPrefixWithCompletion:(GXBoardControlCompletion)completion {
    [self sendQuery:GXControlGetWiFiName completion:completion];
}

- (void)setRotated180:(BOOL)rotated completion:(GXBoardControlCompletion)completion {
    uint8_t direction = rotated ? 1 : 0;
    [self sendCommand:GXControlSetFlip payload:[NSData dataWithBytes:&direction length:1] completion:completion];
}

- (void)queryRotationWithCompletion:(GXBoardControlCompletion)completion {
    [self sendQuery:GXControlGetFlip completion:completion];
}

- (void)queryBuildDateWithCompletion:(GXBoardControlCompletion)completion {
    [self sendQuery:GXControlGetBuildDate completion:completion];
}

- (void)queryClientFlagWithCompletion:(GXBoardControlCompletion)completion {
    [self sendQuery:GXControlGetClientFlag completion:completion];
}

- (void)sendQuery:(GXControlCommand)command completion:(GXBoardControlCompletion)completion {
    const uint8_t parameter = 1;
    [self sendCommand:command payload:[NSData dataWithBytes:&parameter length:1] completion:completion];
}

- (void)rebootToUARTWithCompletion:(GXBoardControlCompletion)completion {
    NSData *request = [@"GX_C_RebootUart\n" dataUsingEncoding:NSASCIIStringEncoding];
    [self sendCommand:GXControlRebootUART payload:request completion:completion];
}

- (BOOL)reserveSequence {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    uint8_t candidate = (uint8_t)arc4random_uniform(UINT8_MAX + 1);
    // 复用本地端口后，短时间内的迟到回复和板端去重都需要用不同序号区分。
    for (NSUInteger offset = 0; offset <= UINT8_MAX; offset++, candidate++) {
        if (_sequenceAvailableAt[candidate] <= now) {
            _sequence = candidate;
            _sequenceAvailableAt[candidate] = now + GXControlReplyTimeout;
            return YES;
        }
    }
    return NO;
}

- (void)sendCommand:(GXControlCommand)command payload:(NSData *)payload completion:(GXBoardControlCompletion)completion {
    if (!_socket) {
        completion(nil, nil, GXBoardControlError(GXBoardControlDisconnected, @"请先连接摄像板控制。"));
        return;
    }
    if (_completion) {
        completion(nil, nil, GXBoardControlError(GXBoardControlBusy, @"请等待上一条控制指令完成。"));
        return;
    }
    BOOL reboot = command == GXControlRebootUART;
    if (!reboot && ![self reserveSequence]) {
        completion(nil, nil, GXBoardControlError(GXBoardControlBusy, @"指令发送过快，请稍后重试。"));
        return;
    }

    _command = command;
    _sendFailures = 0;
    _completion = [completion copy];
    NSUInteger requestID = ++_requestID;
    NSData *request = reboot ? payload : GXControlFrame(_sequence, (uint8_t)command, payload);
    NSUInteger copies = reboot ? 1 : GXControlRequestCopies;
    // 同一操作的三份报文使用相同序号，从控制连接绑定的端口发出。
    for (NSUInteger index = 0; index < copies; index++) {
        [_socket sendData:request toAddress:_commandAddress withTimeout:GXControlSendTimeout tag:(long)requestID];
    }

    __weak GXBoardControlClient *weakSelf = self;
    NSTimeInterval timeout = reboot ? GXControlSendTimeout : GXControlReplyTimeout;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GXBoardControlClient *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf->_completion || requestID != strongSelf->_requestID) return;
        NSString *message = reboot ? @"发送下载指令超时。" : @"等待摄像板回复超时。";
        [strongSelf finishWithValue:nil replyDatagram:nil error:GXBoardControlError(GXBoardControlTimeout, message)];
    });
}

- (void)finishWithValue:(NSString * _Nullable)value replyDatagram:(NSData * _Nullable)replyDatagram
                  error:(NSError * _Nullable)error {
    GXBoardControlCompletion completion = _completion;
    _completion = nil;
    if (completion) completion(value, replyDatagram, error);
}

- (void)udpSocket:(GCDAsyncUdpSocket *)socket didSendDataWithTag:(long)tag {
    if (socket == _socket && tag == GXVehicleTXTag) {
        [self finishVehicleTX:nil];
        return;
    }
    if (socket == _socket && _completion && tag == (long)_requestID && _command == GXControlRebootUART) {
        [self finishWithValue:nil replyDatagram:nil error:nil];
    }
}

- (void)udpSocket:(GCDAsyncUdpSocket *)socket didNotSendDataWithTag:(long)tag
      dueToError:(NSError *)error {
    if (socket == _socket && tag == GXVehicleTXTag) {
        [self finishVehicleTX:error ?: GXBoardControlError(GXBoardControlDisconnected, @"UDP TX 发送失败。")];
        return;
    }
    if (socket != _socket || !_completion || tag != (long)_requestID) return;
    if (_command == GXControlRebootUART || ++_sendFailures == GXControlRequestCopies) {
        [self finishWithValue:nil replyDatagram:nil error:error ?: GXBoardControlError(GXBoardControlDisconnected, @"无法发送 UDP 控制指令。")];
    }
}

- (void)udpSocket:(GCDAsyncUdpSocket *)socket didReceiveData:(NSData *)data
      fromAddress:(NSData *)address withFilterContext:(id)filterContext {
    (void)filterContext;
    if (socket != _socket || address.length < sizeof(struct sockaddr_in)) return;

    struct sockaddr_in source;
    memcpy(&source, address.bytes, sizeof(source));
    if (source.sin_family != AF_INET || source.sin_addr.s_addr != _board.sin_addr.s_addr) return;
    if (source.sin_port != _board.sin_port) {
        if (self.isVehicleRXEnabled && ntohs(source.sin_port) == GXBoardVehicleUARTSourcePort && data.length > 0) {
            if (self.vehicleRXHandler) self.vehicleRXHandler(data);
        }
        return;
    }
    if (!_completion || _command == GXControlRebootUART ||
        data.length <= GXControlFrameOverhead || data.length > GXControlMaxFrameBytes) return;

    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length - GXControlFrameOverhead;
    // 格式错误或属于其他命令的包丢弃，继续等待本次指令的回复。
    if (bytes[0] != 0xcc || bytes[1] != 0x5a || bytes[2] != _sequence ||
        bytes[3] != _command || bytes[4] != length + 1 ||
        bytes[data.length - 1] != GXControlChecksum(bytes, data.length)) return;

    const uint8_t *payload = bytes + GXControlPayloadOffset;
    if (_command == GXControlGetWiFiName) {
        // 前缀按 UTF-8 字节数解析，保留板端存储的下划线等分隔字符。
        if (!GXControlValidSSIDPrefix(payload, length)) return;
        NSString *prefix = [[NSString alloc] initWithBytes:payload length:length encoding:NSUTF8StringEncoding];
        if (prefix) [self finishWithValue:prefix replyDatagram:data error:nil];
        return;
    }
    if (_command == GXControlGetBuildDate || _command == GXControlGetClientFlag) {
        if (_command == GXControlGetBuildDate && length != GXControlBuildDateBytes) return;
        for (NSUInteger index = 0; index < length; index++) {
            if (payload[index] < 0x20 || payload[index] > 0x7e) return;
        }
        NSString *text = [[NSString alloc] initWithBytes:payload length:length encoding:NSASCIIStringEncoding];
        [self finishWithValue:text replyDatagram:data error:nil];
        return;
    }

    if (length != 1 || payload[0] > 1) return;
    if (_command == GXControlGetFlip) {
        [self finishWithValue:(payload[0] == 1 ? @"180°" : @"0°") replyDatagram:data error:nil];
    } else if (payload[0] == 0) {
        [self finishWithValue:nil replyDatagram:data error:nil];
    } else {
        [self finishWithValue:nil replyDatagram:data error:GXBoardControlError(GXBoardControlRejected, @"摄像板返回设置失败。")];
    }
}

- (void)udpSocketDidClose:(GCDAsyncUdpSocket *)socket withError:(NSError *)error {
    if (socket != _socket) return;
    _socket = nil;
    self.vehicleRXEnabled = NO;
    NSError *reason = error ?: GXBoardControlError(GXBoardControlDisconnected, @"UDP 控制会话已关闭。");
    [self finishVehicleTX:reason];
    [self finishWithValue:nil replyDatagram:nil error:reason];
    if (self.connectionErrorHandler) self.connectionErrorHandler(reason);
}
@end
