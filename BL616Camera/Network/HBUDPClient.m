#import "HBUDPClient.h"
#import "HBProtocol.h"
@import CocoaAsyncSocket;
#import <arpa/inet.h>
#import <stdlib.h>

static uint64_t HBNow(void) { return (uint64_t)(NSProcessInfo.processInfo.systemUptime * 1000.0); }

static int HBCompareMilliseconds(const void *left, const void *right) {
    uint64_t a = *(const uint64_t *)left, b = *(const uint64_t *)right;
    return (a > b) - (a < b);
}

// 只在结算时排序，按最近秩取第 ceil(0.95 × N) 个样本。
static uint64_t HBP95Milliseconds(NSMutableData *samples) {
    NSUInteger count = samples.length / sizeof(uint64_t);
    if (!count) return 0;
    uint64_t *values = samples.mutableBytes;
    qsort(values, count, sizeof(*values), HBCompareMilliseconds);
    NSUInteger rank = (95 * count + 99) / 100;
    return values[rank - 1];
}

@interface HBUDPClient () <GCDAsyncUdpSocketDelegate> {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    GCDAsyncUdpSocket *_socket;
    NSData *_commandAddress;
    NSString *_deviceHost, *_lastSource, *_firstPacket;
    HBReceiver _receiver;
    HBClientState _state;
    uint64_t _generation, _startAt, _startDeadline, _lastStart, _stopUntil;
    uint64_t _lastFrame, _lastPublished, _lastDelivered;
    uint64_t _packets, _frames, _invalid, _dropped;
    uint64_t _datagrams, _receivedBytes, _startDatagrams;
    BOOL _seenFirstFragment;
    uint16_t _localPort;
    NSString *_detail;
    NSData *_pendingJPEG;
    uint64_t _pendingJPEGGeneration;
    BOOL _frameDeliveryScheduled;
    uint64_t _windowStart, _droppedAtStart;
    HBStreamReport _report;
    NSMutableData *_intervals, *_assemblyTimes;
}
@end

@implementation HBUDPClient
- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.guanxukeji.bl616.udp", DISPATCH_QUEUE_SERIAL);
        _detail = @"未连接";
        _intervals = [NSMutableData data];
        _assemblyTimes = [NSMutableData data];
    }
    return self;
}

- (void)dealloc {
    if (_timer) dispatch_source_cancel(_timer);
    [_socket setDelegate:nil];
    [_socket close];
    hb_receiver_reset(&_receiver);
}

- (void)publish:(NSString *)message {
    if (message) _detail = [message copy];
    uint64_t elapsed = _windowStart ? HBNow() - _windowStart : 0;
    uint64_t remaining = HBStatisticsWindowMs - MIN(elapsed, (uint64_t)HBStatisticsWindowMs);
    NSDictionary *status = @{@"state": @(_state), @"generation": @(_generation),
        @"statisticsSecondsLeft": @((remaining + 999) / 1000),
        @"detail": _detail ?: @"", @"localPort": @(_localPort), @"packets": @(_packets),
        @"frames": @(_frames), @"invalid": @(_invalid), @"dropped": @(_dropped + _receiver.dropped),
        @"datagrams": @(_datagrams), @"receivedBytes": @(_receivedBytes),
        @"lastSource": _lastSource ?: @"—", @"firstPacket": _firstPacket ?: @"—"};
    _lastPublished = HBNow();
    dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate client:self didUpdateStatus:status]; });
}

// 所有计数都在 UDP 串行队列内完成。主线程只接收已经结算的数值。
- (void)finishWindowWithDuration:(uint64_t)duration {
    _report.durationMs = duration;
    _report.dropped = _receiver.dropped - _droppedAtStart;
    _report.intervalP95Ms = HBP95Milliseconds(_intervals);
    _report.assemblyP95Ms = HBP95Milliseconds(_assemblyTimes);
    HBStreamReport snapshot = _report;
    dispatch_async(dispatch_get_main_queue(), ^{
        id<HBUDPClientDelegate> delegate = self.delegate;
        if ([delegate respondsToSelector:@selector(client:didCollectReport:)])
            [delegate client:self didCollectReport:snapshot];
    });
    _report = (HBStreamReport){0};
    _intervals.length = _assemblyTimes.length = 0;
    _droppedAtStart = _receiver.dropped;
}

- (void)advanceStatisticsAt:(uint64_t)now {
    // 固定窗口边界，避免定时器延迟累积。边界上收齐的帧属于下一段。
    while (_windowStart && now - _windowStart >= HBStatisticsWindowMs) {
        [self finishWindowWithDuration:HBStatisticsWindowMs];
        _windowStart += HBStatisticsWindowMs;
    }
}

- (void)recordFrame:(const HBFrame *)frame at:(uint64_t)now {
    if (!_windowStart) {
        // 与 Windows 采集一致，首帧只用于确定起点。跨窗口保留上一帧完成时间。
        _windowStart = now;
        _droppedAtStart = _receiver.dropped;
        return;
    }
    uint64_t gap = now - _lastFrame;
    uint64_t assembly = now - frame->created_ms;
    [_intervals appendBytes:&gap length:sizeof(gap)];
    [_assemblyTimes appendBytes:&assembly length:sizeof(assembly)];
    _report.frames++;
    _report.jpegBytes += frame->info.frame_size;
    if (gap >= 45 && gap <= 55) _report.stableIntervals++;
    if (gap > 100) _report.longIntervals++;
}

- (void)resetReceiver {
    if (_windowStart) {
        uint64_t now = HBNow();
        [self advanceStatisticsAt:now];
        // 停止、断开或超时时保留最后一段，避免远距离断流丢失记录。
        if (now > _windowStart && (_report.frames || _receiver.dropped != _droppedAtStart || now - _windowStart >= 1000))
            [self finishWindowWithDuration:now - _windowStart];
        _windowStart = 0;
        _report = (HBStreamReport){0};
        _intervals.length = _assemblyTimes.length = 0;
    }
    _dropped += _receiver.dropped;
    hb_receiver_reset(&_receiver);
}

- (void)closeSocket {
    [_socket setDelegate:nil];
    [_socket close];
    _socket = nil;
    _commandAddress = nil;
    _deviceHost = nil;
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    [self resetReceiver];
    _pendingJPEG = nil;
    _localPort = 0;
}

- (void)fail:(NSString *)message {
    _generation++;
    [self closeSocket];
    _state = HBClientDisconnected;
    [self publish:message];
}

- (void)sendCommand:(BOOL)start {
    if (!_socket || _socket.isClosed || !_commandAddress) return;
    uint8_t bytes[4]; hb_write_command(bytes, start);
    [_socket sendData:[NSData dataWithBytes:bytes length:sizeof(bytes)] toAddress:_commandAddress
         withTimeout:1 tag:start ? 1 : 2];
}

- (void)connectToHost:(NSString *)host remotePort:(uint16_t)remotePort localPort:(uint16_t)localPort {
    NSString *address = [host stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    dispatch_async(_queue, ^{
        if (self->_state != HBClientDisconnected) return;
        struct in_addr ip;
        if (!remotePort || inet_pton(AF_INET, address.UTF8String, &ip) != 1 ||
            ip.s_addr == INADDR_ANY || (ntohl(ip.s_addr) >> 24) >= 224) {
            [self publish:@"请输入有效的设备 IPv4 地址和目标端口"];
            return;
        }
        self->_generation++;
        self->_packets = self->_frames = self->_invalid = self->_dropped = 0;
        self->_datagrams = self->_receivedBytes = 0;
        self->_lastSource = self->_firstPacket = nil;
        self->_deviceHost = [address copy];
        struct sockaddr_in endpoint = {0};
        endpoint.sin_len = sizeof(endpoint);
        endpoint.sin_family = AF_INET;
        endpoint.sin_port = htons(remotePort);
        endpoint.sin_addr = ip;
        self->_commandAddress = [NSData dataWithBytes:&endpoint length:sizeof(endpoint)];
        self->_state = HBClientConnecting;
        [self publish:@"正在绑定本地 UDP 端口…"];
        self->_socket = [[GCDAsyncUdpSocket alloc] initWithDelegate:self delegateQueue:self->_queue];
        [self->_socket setIPv6Enabled:NO];
        [self->_socket setMaxReceiveIPv4BufferSize:UINT16_MAX];
        NSError *error = nil;
        if (![self->_socket bindToPort:localPort error:&error]) {
            [self fail:[NSString stringWithFormat:@"无法监听本地端口 %u：%@。请先关闭 UDP 助手等占用此端口的应用",
                        (unsigned)localPort, error.localizedDescription ?: @"未知错误"]];
            return;
        }
        [self beginSession];
    });
}

// 只在图传期间高频检查补片期限，连接空闲时降低唤醒频率。
- (void)setVideoTimerActive:(BOOL)active {
    uint64_t interval = (active ? 3 : 20) * NSEC_PER_MSEC;
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, interval),
                              interval, active ? 0 : 2 * NSEC_PER_MSEC);
}

- (void)beginSession {
    NSError *error = nil;
    if (![_socket beginReceiving:&error]) { [self fail:error.localizedDescription]; return; }
    _localPort = _socket.localPort;
    _state = HBClientReady;
    [self publish:@"UDP 会话就绪；尚未验证设备在线"];
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    [self setVideoTimerActive:NO];
    __weak HBUDPClient *weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf tick]; });
    dispatch_resume(_timer);
}

- (void)startVideo {
    dispatch_async(_queue, ^{
        if (self->_state != HBClientReady) return;
        self->_generation++;
        [self resetReceiver];
        self->_pendingJPEG = nil;
        self->_lastDelivered = 0;
        self->_seenFirstFragment = NO;
        self->_lastStart = 0;
        self->_startDatagrams = self->_datagrams;
        self->_firstPacket = nil;
        self->_startAt = HBNow() + 150;
        self->_startDeadline = self->_startAt + 5000;
        self->_state = HBClientStarting;
        [self setVideoTimerActive:YES];
        /* Clear an abandoned sender session before START; retain this source port. */
        [self sendCommand:NO];
        [self sendCommand:NO];
        [self publish:@"正在开启图传，等待第一帧…"];
    });
}

- (void)stopOnQueue:(NSString *)message {
    _generation++;
    _state = HBClientStopping;
    [self setVideoTimerActive:NO];
    [self sendCommand:NO]; [self sendCommand:NO]; [self sendCommand:NO];
    [self resetReceiver];
    _pendingJPEG = nil;
    _stopUntil = HBNow() + 200;
    [self publish:message];
}

- (void)stopVideo {
    dispatch_async(_queue, ^{
        if (self->_state == HBClientReady || self->_state == HBClientStarting || self->_state == HBClientStreaming)
            [self stopOnQueue:@"关闭图传请求已发送；协议没有 STOP 应答"];
    });
}

- (void)disconnect {
    dispatch_async(_queue, ^{
        if (self->_state == HBClientDisconnected || self->_state == HBClientDisconnecting) return;
        self->_generation++;
        if (self->_timer) { dispatch_source_cancel(self->_timer); self->_timer = nil; }
        [self resetReceiver];
        self->_pendingJPEG = nil;
        self->_state = HBClientDisconnecting;
        [self publish:@"正在关闭 UDP；已清理本地画面和队列"];
        if (self->_socket && !self->_socket.isClosed) {
            [self sendCommand:NO]; [self sendCommand:NO]; [self sendCommand:NO];
            [self->_socket closeAfterSending];
        } else {
            [self closeSocket];
            self->_state = HBClientDisconnected;
            [self publish:@"UDP 已断开"];
        }
    });
}

- (void)ackFrame:(HBFrame *)frame {
    uint8_t bytes[48 + HB_BITMAP_SIZE];
    size_t length = hb_write_ack(bytes, sizeof(bytes), frame->info.sequence, frame->status,
                                 frame->bitmap, frame->info.count);
    if (length) [_socket sendData:[NSData dataWithBytes:bytes length:length] toAddress:_commandAddress
                     withTimeout:0.3 tag:3];
}

- (void)sendDueAcksAt:(uint64_t)now {
    for (unsigned i = 0; i < HB_FRAME_SLOTS; i++) {
        HBFrame *frame = &_receiver.frames[i];
        if (hb_frame_take_ack(&_receiver, frame, now)) [self ackFrame:frame];
    }
}

- (void)deliverJPEG:(NSData *)jpeg {
    _pendingJPEG = jpeg;
    _pendingJPEGGeneration = _generation;
    if (_frameDeliveryScheduled) return;
    _frameDeliveryScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        __block NSData *latest = nil;
        __block uint64_t generation = 0;
        dispatch_sync(self->_queue, ^{
            latest = self->_pendingJPEG;
            generation = self->_pendingJPEGGeneration;
            self->_pendingJPEG = nil;
            self->_frameDeliveryScheduled = NO;
        });
        if (latest) [self.delegate client:self didReceiveJPEG:latest generation:generation];
    });
}

- (void)tick {
    uint64_t now = HBNow();
    if (_state == HBClientStarting) {
        if (now >= _startDeadline) {
            NSString *message = @"开启超时：未收到设备 UDP 数据，请检查设备 IP、本地网络权限和端口占用";
            if (_seenFirstFragment)
                message = @"开启超时：已收到有效分片，但未收齐完整图像";
            else if (_datagrams > _startDatagrams)
                message = @"开启超时：已收到 UDP 数据，但未识别为有效 HiBooster 分片，请查看首包";
            [self stopOnQueue:message];
            return;
        }
        if (!_seenFirstFragment && now >= _startAt && (!_lastStart || now - _lastStart >= 100)) {
            [self sendCommand:YES]; _lastStart = now;
        }
    }
    [self advanceStatisticsAt:now];
    if (_state == HBClientStreaming && now - _lastFrame > 3000) {
        [self stopOnQueue:@"图像已超时，已请求停止；可重新开启图传"];
        return;
    }
    if ((_state == HBClientStarting && _seenFirstFragment) || _state == HBClientStreaming) {
        [self sendDueAcksAt:now];
    }
    if (_state == HBClientStopping && now >= _stopUntil) {
        _state = HBClientReady;
        [self publish:nil];
    } else if (now - _lastPublished >= 1000) [self publish:nil];
}

- (void)udpSocket:(GCDAsyncUdpSocket *)sock didReceiveData:(NSData *)data
      fromAddress:(NSData *)address withFilterContext:(id)filterContext {
    (void)filterContext;
    if (sock != _socket || _state == HBClientDisconnected || _state == HBClientDisconnecting) return;
    // Accept the configured camera IP even when images use a different source port.
    if (![[GCDAsyncUdpSocket hostFromAddress:address] isEqualToString:_deviceHost]) return;
    _datagrams++;
    _receivedBytes += data.length;
    _lastSource = [NSString stringWithFormat:@"%@:%u", _deviceHost,
                   (unsigned)[GCDAsyncUdpSocket portFromAddress:address]];
    if (!_firstPacket) {
        NSMutableString *header = [NSMutableString string];
        const uint8_t *bytes = data.bytes;
        for (NSUInteger i = 0; i < MIN(data.length, (NSUInteger)64); i++)
            [header appendFormat:@"%@%02X", i ? @" " : @"", (unsigned)bytes[i]];
        _firstPacket = [NSString stringWithFormat:@"%lu 字节 / %@", (unsigned long)data.length, header];
    }
    if ((_state != HBClientStarting && _state != HBClientStreaming) ||
        (_state == HBClientStarting && !_lastStart)) return;
    HBFragment fragment;
    if (!hb_parse_fragment(data.bytes, data.length, &fragment)) { _invalid++; return; }
    _seenFirstFragment = YES;
    _packets++;
    HBFrame *frame = NULL;
    uint64_t now = HBNow();
    [self advanceStatisticsAt:now];
    HBResult result = hb_receiver_feed(&_receiver, data.bytes, data.length, now, &frame);
    if (_receiver.evicted.sequence) {
        HBFrame evicted = {0}; evicted.info = _receiver.evicted; evicted.status = HB_ACK_DROP;
        [self ackFrame:&evicted];
    }
    if (result == HB_OLD || result == HB_NO_MEMORY) {
        HBFrame dropped = {0}; dropped.info = fragment; dropped.status = HB_ACK_DROP;
        [self ackFrame:&dropped];
        if (result == HB_NO_MEMORY) _dropped++;
        return;
    }
    if (result == HB_INVALID) { _invalid++; return; }
    if (hb_frame_take_ack(&_receiver, frame, now)) [self ackFrame:frame];
    if (result != HB_COMPLETE) return;
    [self sendDueAcksAt:now];
    if (fragment.sequence <= _lastDelivered) { hb_frame_release_payload(frame); return; }
    _lastDelivered = fragment.sequence;
    [self recordFrame:frame at:now];
    _lastFrame = now;
    _frames++;
    NSData *jpeg = [NSData dataWithBytes:frame->bytes length:frame->info.frame_size];
    hb_frame_release_payload(frame);
    if (_state != HBClientStreaming) {
        _state = HBClientStreaming;
        [self publish:@"已收到完整 JPEG，图传进行中"];
    }
    [self deliverJPEG:jpeg];
}

- (void)udpSocket:(GCDAsyncUdpSocket *)sock didNotSendDataWithTag:(long)tag dueToError:(NSError *)error {
    if (sock != _socket) return;
    if (_state == HBClientDisconnecting) { [self closeSocket]; _state = HBClientDisconnected; [self publish:@"UDP 已关闭；STOP 未确认送达"];
    } else [self fail:[NSString stringWithFormat:@"UDP 发送失败（%ld）：%@", tag, error.localizedDescription ?: @"未知错误"]];
}
- (void)udpSocketDidClose:(GCDAsyncUdpSocket *)sock withError:(NSError *)error {
    if (sock != _socket) return;
    BOOL requested = _state == HBClientDisconnecting;
    [self fail:requested ? @"UDP 已断开；设备停止情况需以板端为准" :
        [NSString stringWithFormat:@"UDP 已关闭：%@", error.localizedDescription ?: @"连接终止"]];
}
@end
