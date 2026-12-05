#import "GXBoardControlClient.h"
@import CocoaAsyncSocket;
#import <arpa/inet.h>
#import <string.h>

const uint16_t GXBoardControlPort = 7788;
static const NSUInteger GXSSIDPrefixMaxBytes = 25;
static const NSUInteger GXControlReplyMaxBytes = 32;
static const NSTimeInterval GXControlConnectTimeout = 3.0;
static const NSTimeInterval GXControlReplyTimeout = 6.0;

typedef NS_ENUM(NSInteger, GXBoardControlErrorCode) {
    GXBoardControlInvalidPrefix = 1,
    GXBoardControlInvalidAddress,
    GXBoardControlBusy,
    GXBoardControlInvalidReply,
    GXBoardControlDisconnected,
};

static NSError *GXBoardControlError(GXBoardControlErrorCode code, NSString *description) {
    return [NSError errorWithDomain:@"com.guanxukeji.bl616.board-control"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

@interface GXBoardControlClient () <GCDAsyncSocketDelegate>
@end

@implementation GXBoardControlClient {
    GCDAsyncSocket *_socket;
    NSData *_request;
    NSString *_replyPrefix;
    GXBoardControlCompletion _completion;
}

- (void)dealloc {
    [_socket setDelegate:nil];
    [_socket disconnect];
}

- (void)setSSIDPrefix:(NSString *)prefix host:(NSString *)host port:(uint16_t)port
           completion:(GXBoardControlCompletion)completion {
    NSData *bytes = [prefix dataUsingEncoding:NSUTF8StringEncoding];
    if (!bytes.length || bytes.length > GXSSIDPrefixMaxBytes ||
        memchr(bytes.bytes, '\0', bytes.length) ||
        memchr(bytes.bytes, '\r', bytes.length) ||
        memchr(bytes.bytes, '\n', bytes.length)) {
        completion(nil, GXBoardControlError(GXBoardControlInvalidPrefix,
                                           @"Wi-Fi 前缀须为 1–25 个 UTF-8 字节，且不能含换行或空字符。"));
        return;
    }
    [self sendCommand:[@"GX_C_Ssid==" stringByAppendingString:prefix] replyPrefix:@"GX_A_Ssid=="
                 host:host port:port completion:completion];
}

- (void)setRotated180:(BOOL)rotated host:(NSString *)host port:(uint16_t)port
           completion:(GXBoardControlCompletion)completion {
    [self sendCommand:(rotated ? @"GX_C_Rotate==180" : @"GX_C_Rotate==0") replyPrefix:@"GX_A_Rotate=="
                 host:host port:port completion:completion];
}

- (void)rebootToUARTAtHost:(NSString *)host port:(uint16_t)port
                completion:(GXBoardControlCompletion)completion {
    [self sendCommand:@"GX_C_RebootUart" replyPrefix:nil host:host port:port completion:completion];
}

- (void)sendCommand:(NSString *)command replyPrefix:(NSString * _Nullable)replyPrefix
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
        completion(nil, GXBoardControlError(GXBoardControlInvalidAddress, @"请输入有效的设备 IPv4 地址。"));
        return;
    }

    _request = [[command stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    _replyPrefix = [replyPrefix copy];
    _completion = [completion copy];
    _socket = [[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:dispatch_get_main_queue()];
    NSData *endpointData = [NSData dataWithBytes:&endpoint length:sizeof(endpoint)];
    NSError *error = nil;
    if (![_socket connectToAddress:endpointData withTimeout:GXControlConnectTimeout error:&error]) {
        [self finishWithReply:nil error:error ?: GXBoardControlError(GXBoardControlDisconnected, @"控制连接未建立。")];
    }
}

- (void)cancel {
    GCDAsyncSocket *socket = _socket;
    _socket = nil;
    _request = nil;
    _replyPrefix = nil;
    _completion = nil;
    [socket setDelegate:nil];
    [socket disconnect];
}

- (void)finishWithReply:(NSString * _Nullable)reply error:(NSError * _Nullable)error {
    GXBoardControlCompletion completion = _completion;
    [self cancel];
    if (completion) completion(reply, error);
}

- (void)socket:(GCDAsyncSocket *)socket didConnectToHost:(NSString *)host port:(uint16_t)port {
    (void)host;
    (void)port;
    if (socket != _socket) return;
    [socket writeData:_request withTimeout:GXControlConnectTimeout tag:0];
    if (_replyPrefix) {
        // 逐行接收，兼容回复分段到达。超长行由 socket 直接报错。
        [socket readDataToData:GCDAsyncSocket.LFData withTimeout:GXControlReplyTimeout
                    maxLength:GXControlReplyMaxBytes tag:0];
    }
}

- (void)socket:(GCDAsyncSocket *)socket didWriteDataWithTag:(long)tag {
    (void)tag;
    // 下载模式会断开 Wi-Fi，发完指令就结束连接。
    if (socket == _socket && !_replyPrefix) [self finishWithReply:nil error:nil];
}

- (void)socket:(GCDAsyncSocket *)socket didReadData:(NSData *)data withTag:(long)tag {
    (void)tag;
    if (socket != _socket || !_replyPrefix) return;
    NSString *reply = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if ([reply hasSuffix:@"\r\n"]) {
        reply = [reply substringToIndex:reply.length - 2];
    } else if ([reply hasSuffix:@"\n"]) {
        reply = [reply substringToIndex:reply.length - 1];
    }
    if ([reply isEqualToString:[_replyPrefix stringByAppendingString:@"OK"]] ||
        [reply isEqualToString:[_replyPrefix stringByAppendingString:@"ERR"]]) {
        [self finishWithReply:reply error:nil];
        return;
    }
    [self finishWithReply:nil error:GXBoardControlError(GXBoardControlInvalidReply, @"摄像板回复与指令不匹配。")];
}

- (void)socketDidDisconnect:(GCDAsyncSocket *)socket withError:(NSError *)error {
    if (socket != _socket) return;
    [self finishWithReply:nil error:error ?: GXBoardControlError(GXBoardControlDisconnected, @"摄像板提前断开了控制连接。")];
}
@end
