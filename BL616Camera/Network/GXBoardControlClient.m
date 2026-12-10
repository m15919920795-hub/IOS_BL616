#import "GXBoardControlClient.h"
@import CocoaAsyncSocket;
#import <arpa/inet.h>
#import <stdlib.h>
#import <string.h>

const uint16_t GXBoardControlPort = 7080;
static const NSUInteger GXSSIDPrefixMaxBytes = 26;
static const NSUInteger GXControlMaxFrameBytes = 64;
static const NSUInteger GXControlFrameOverhead = 6;
static const NSUInteger GXControlPayloadOffset = 5;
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
    GXControlRebootUART = 0x100,
};

typedef NS_ENUM(NSInteger, GXBoardControlErrorCode) {
    GXBoardControlInvalidPrefix = 1,
    GXBoardControlInvalidAddress,
    GXBoardControlBusy,
    GXBoardControlRejected,
    GXBoardControlTimeout,
    GXBoardControlDisconnected,
};

static NSError *GXBoardControlError(GXBoardControlErrorCode code, NSString *description) {
    return [NSError errorWithDomain:@"com.guanxukeji.bl616.board-control"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static uint8_t GXControlChecksum(const uint8_t *bytes, NSUInteger length) {
    uint8_t result = 0;
    for (NSUInteger index = 2; index < length - 1; index++) {
        result ^= bytes[index];
    }
    return result;
}

static NSData *GXControlFrame(uint8_t sequence, GXControlCommand command, NSData *payload) {
    NSMutableData *frame = [NSMutableData dataWithLength:GXControlFrameOverhead + payload.length];
    uint8_t *bytes = frame.mutableBytes;
    bytes[0] = 0xcc;
    bytes[1] = 0x5a;
    bytes[2] = sequence;
    bytes[3] = (uint8_t)command;
    bytes[4] = (uint8_t)(payload.length + 1);
    memcpy(bytes + GXControlPayloadOffset, payload.bytes, payload.length);
    bytes[frame.length - 1] = GXControlChecksum(bytes, frame.length);
    return frame;
}

@interface GXBoardControlClient () <GCDAsyncUdpSocketDelegate>
@end

@implementation GXBoardControlClient {
    GCDAsyncUdpSocket *_socket;
    GXControlCommand _command;
    uint8_t _sequence;
    NSUInteger _sendFailures;
    GXBoardControlCompletion _completion;
}

- (void)dealloc {
    [_socket setDelegate:nil];
    [_socket close];
}

- (void)setSSIDPrefix:(NSString *)prefix host:(NSString *)host port:(uint16_t)port
           completion:(GXBoardControlCompletion)completion {
    NSData *bytes = [prefix dataUsingEncoding:NSUTF8StringEncoding];
    if (!bytes.length || bytes.length > GXSSIDPrefixMaxBytes ||
        memchr(bytes.bytes, '\0', bytes.length) ||
        memchr(bytes.bytes, '\r', bytes.length) ||
        memchr(bytes.bytes, '\n', bytes.length)) {
        completion(nil, GXBoardControlError(GXBoardControlInvalidPrefix,
                                           @"Wi-Fi 前缀须为 1–26 个 UTF-8 字节，且不能含换行或空字符。"));
        return;
    }
    [self sendCommand:GXControlSetWiFiName payload:bytes host:host port:port completion:completion];
}

- (void)setRotated180:(BOOL)rotated host:(NSString *)host port:(uint16_t)port
           completion:(GXBoardControlCompletion)completion {
    uint8_t direction = rotated ? 1 : 0;
    [self sendCommand:GXControlSetFlip payload:[NSData dataWithBytes:&direction length:1]
                 host:host port:port completion:completion];
}

- (void)queryRotationAtHost:(NSString *)host port:(uint16_t)port
                 completion:(GXBoardControlCompletion)completion {
    [self sendQuery:GXControlGetFlip host:host port:port completion:completion];
}

- (void)queryBuildDateAtHost:(NSString *)host port:(uint16_t)port
                  completion:(GXBoardControlCompletion)completion {
    [self sendQuery:GXControlGetBuildDate host:host port:port completion:completion];
}

- (void)queryClientFlagAtHost:(NSString *)host port:(uint16_t)port
                   completion:(GXBoardControlCompletion)completion {
    [self sendQuery:GXControlGetClientFlag host:host port:port completion:completion];
}

- (void)sendQuery:(GXControlCommand)command host:(NSString *)host port:(uint16_t)port
        completion:(GXBoardControlCompletion)completion {
    const uint8_t parameter = 1;
    [self sendCommand:command payload:[NSData dataWithBytes:&parameter length:1]
                 host:host port:port completion:completion];
}

- (void)rebootToUARTAtHost:(NSString *)host port:(uint16_t)port
                completion:(GXBoardControlCompletion)completion {
    NSData *request = [@"GX_C_RebootUart\n" dataUsingEncoding:NSASCIIStringEncoding];
    [self sendCommand:GXControlRebootUART payload:request host:host port:port completion:completion];
}

- (void)sendCommand:(GXControlCommand)command payload:(NSData *)payload
               host:(NSString *)host port:(uint16_t)port completion:(GXBoardControlCompletion)completion {
    if (_socket) {
        completion(nil, GXBoardControlError(GXBoardControlBusy, @"请等待上一条控制指令完成。"));
        return;
    }
    NSString *address = [host stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    struct sockaddr_in endpoint = {0};
    endpoint.sin_len = sizeof(endpoint);
    endpoint.sin_family = AF_INET;
    endpoint.sin_port = htons(port);
    if (!port || inet_pton(AF_INET, address.UTF8String, &endpoint.sin_addr) != 1 ||
        endpoint.sin_addr.s_addr == INADDR_ANY || (ntohl(endpoint.sin_addr.s_addr) >> 24) >= 224) {
        completion(nil, GXBoardControlError(GXBoardControlInvalidAddress, @"请输入有效的设备 IPv4 地址和端口。"));
        return;
    }

    _command = command;
    _sequence = (uint8_t)arc4random_uniform(256);
    _sendFailures = 0;
    _completion = [completion copy];
    _socket = [[GCDAsyncUdpSocket alloc] initWithDelegate:self delegateQueue:dispatch_get_main_queue()];
    [_socket setIPv6Enabled:NO];
    NSData *endpointData = [NSData dataWithBytes:&endpoint length:sizeof(endpoint)];
    BOOL reboot = command == GXControlRebootUART;
    NSError *error = nil;
    // 连接 UDP socket 只限定收发端点，回复必须来自摄像板的控制端口。
    if (![_socket connectToAddress:endpointData error:&error] ||
        (!reboot && ![_socket beginReceiving:&error])) {
        [self finishWithValue:nil error:error ?: GXBoardControlError(GXBoardControlDisconnected, @"无法建立 UDP 控制会话。")];
        return;
    }

    NSData *request = reboot ? payload : GXControlFrame(_sequence, command, payload);
    NSUInteger copies = reboot ? 1 : GXControlRequestCopies;
    // 每次操作的三份报文使用相同序号和源端口，板端据此识别重复设置。
    for (NSUInteger index = 0; index < copies; index++) {
        [_socket sendData:request withTimeout:GXControlSendTimeout tag:(long)index];
    }

    __weak GXBoardControlClient *weakSelf = self;
    __weak GCDAsyncUdpSocket *requestSocket = _socket;
    NSTimeInterval timeout = reboot ? GXControlSendTimeout : GXControlReplyTimeout;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GXBoardControlClient *strongSelf = weakSelf;
        GCDAsyncUdpSocket *socket = requestSocket;
        if (!strongSelf || !socket || socket != strongSelf->_socket) return;
        NSString *message = reboot ? @"发送下载指令超时。" : @"等待摄像板回复超时。";
        [strongSelf finishWithValue:nil error:GXBoardControlError(GXBoardControlTimeout, message)];
    });
}

- (void)cancel {
    GCDAsyncUdpSocket *socket = _socket;
    _socket = nil;
    _completion = nil;
    [socket setDelegate:nil];
    [socket close];
}

- (void)finishWithValue:(NSString * _Nullable)value error:(NSError * _Nullable)error {
    GXBoardControlCompletion completion = _completion;
    [self cancel];
    if (completion) completion(value, error);
}

- (void)udpSocket:(GCDAsyncUdpSocket *)socket didSendDataWithTag:(long)tag {
    (void)tag;
    if (socket == _socket && _command == GXControlRebootUART) {
        [self finishWithValue:nil error:nil];
    }
}

- (void)udpSocket:(GCDAsyncUdpSocket *)socket didNotSendDataWithTag:(long)tag
      dueToError:(NSError *)error {
    (void)tag;
    if (socket != _socket) return;
    if (_command == GXControlRebootUART || ++_sendFailures == GXControlRequestCopies) {
        [self finishWithValue:nil error:error ?: GXBoardControlError(GXBoardControlDisconnected, @"无法发送 UDP 控制指令。")];
    }
}

- (void)udpSocket:(GCDAsyncUdpSocket *)socket didReceiveData:(NSData *)data
      fromAddress:(NSData *)address withFilterContext:(id)filterContext {
    (void)address;
    (void)filterContext;
    if (socket != _socket || _command == GXControlRebootUART ||
        data.length <= GXControlFrameOverhead || data.length > GXControlMaxFrameBytes) return;

    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length - GXControlFrameOverhead;
    // 格式错误或属于其他命令的包丢弃，继续等待本次指令的回复。
    if (bytes[0] != 0xcc || bytes[1] != 0x5a || bytes[2] != _sequence ||
        bytes[3] != _command || bytes[4] != length + 1 ||
        bytes[data.length - 1] != GXControlChecksum(bytes, data.length)) return;

    const uint8_t *payload = bytes + GXControlPayloadOffset;
    if (_command == GXControlGetBuildDate || _command == GXControlGetClientFlag) {
        if (_command == GXControlGetBuildDate && length != GXControlBuildDateBytes) return;
        for (NSUInteger index = 0; index < length; index++) {
            if (payload[index] < 0x20 || payload[index] > 0x7e) return;
        }
        NSString *text = [[NSString alloc] initWithBytes:payload length:length encoding:NSASCIIStringEncoding];
        [self finishWithValue:text error:nil];
        return;
    }

    if (length != 1 || payload[0] > 1) return;
    if (_command == GXControlGetFlip) {
        [self finishWithValue:(payload[0] == 1 ? @"180°" : @"0°") error:nil];
    } else if (payload[0] == 0) {
        [self finishWithValue:nil error:nil];
    } else {
        [self finishWithValue:nil error:GXBoardControlError(GXBoardControlRejected, @"摄像板返回设置失败。")];
    }
}

- (void)udpSocketDidClose:(GCDAsyncUdpSocket *)socket withError:(NSError *)error {
    if (socket != _socket) return;
    [self finishWithValue:nil error:error ?: GXBoardControlError(GXBoardControlDisconnected, @"UDP 控制会话已关闭。")];
}
@end
