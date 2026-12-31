#import "HBUDPClient.h"
#import "HBProtocol.h"
@import CocoaAsyncSocket;
#import <arpa/inet.h>
#import <stdlib.h>

NSString * const GXCameraHost = @"192.168.32.1";
NSString * const GXLegacyCameraHost = @"192.168.169.1";

static uint64_t HBNow(void) { return (uint64_t)(NSProcessInfo.processInfo.systemUptime * 1000.0); }

static NSString *HBIndexList(const HBFrame *frame, BOOL received) {
    char indices[HB_INDEX_TEXT_SIZE];
    hb_fragment_ranges(indices, frame->bitmap, frame->info.count, received);
    return indices[0] ? [NSString stringWithUTF8String:indices] : @"—";
}

// 只在读日志或切到下一帧时生成记录。收齐后到达的重复片也归入同一帧。
static NSString *HBRepairLine(const HBFrame *f, uint64_t now, BOOL retiring) {
    BOOL complete = f->status == HB_ACK_COMPLETE;
    BOOL repeated = f->duplicate_original || f->duplicate_repair;
    if (complete && !f->partial_sent && !repeated && !f->repaired_parts && !f->query_count) return nil;
    if (!complete && !retiring && !f->partial_sent && now - f->created_ms < 20) return nil;

    NSString *state;
    if (complete) {
        if (f->repaired_parts) state = f->partial_sent ? @"补发收齐" : @"补尾收齐";
        else state = f->partial_sent ? @"原片收齐" : (repeated ? @"重复" : @"再次确认");
    } else if (retiring) {
        state = f->partial_sent ? @"丢帧·请求后未齐" : @"丢帧·未收尾片";
    } else {
        state = f->partial_sent ? @"等待补片" : @"等待尾片";
    }
    uint64_t end = complete ? f->completed_ms : now;
    NSMutableString *line = [NSMutableString stringWithFormat:@"#%llu [%@] %u/%u  %llu ms",
        (unsigned long long)f->info.sequence, state, f->received, f->info.count,
        (unsigned long long)(end - f->created_ms)];
    char indices[HB_INDEX_TEXT_SIZE];
    if (f->partial_sent) {
        hb_fragment_ranges(indices, f->first_request_bitmap, f->info.count, false);
        [line appendFormat:@"  请求[%s]", indices];
    }
    if (f->query_count) [line appendFormat:@"  状态查询%u次", f->query_count];
    if (f->tail_retry_count) [line appendFormat:@"  尾片重发%u次", f->tail_retry_count];
    if (f->repaired_parts) {
        hb_fragment_ranges(indices, f->repaired_bitmap, f->info.count, true);
        [line appendFormat:@"  补入[%s]", indices];
    } else if (f->partial_sent) {
        [line appendString:@"  补入0片"];
    }
    if (!complete) [line appendFormat:@"  缺[%@]", HBIndexList(f, NO)];
    if (repeated) {
        hb_fragment_ranges(indices, f->duplicate_bitmap, f->info.count, true);
        [line appendFormat:@"  重复[%s] 原片%u 补发%u", indices, f->duplicate_original, f->duplicate_repair];
    }
    return line;
}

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
    BOOL _usesBAcks;
    NSData *_txControlData;
    uint32_t _bControlSequence;
    HBClientState _state;
    uint64_t _generation, _startAt, _startDeadline, _lastStart, _stopUntil;
    uint64_t _lastFrame, _lastPublished, _lastDelivered;
    uint64_t _packets, _frames, _invalid, _dropped;
    uint64_t _datagrams, _receivedBytes, _startDatagrams;
    BOOL _seenFirstFragment, _waitingForFrame;
    NSMutableArray<NSString *> *_fragmentLines;
    uint64_t _traceStart;
    unsigned long long _directFrames, _recoveredFrames, _dropsAtTraceStart;
    unsigned long long _repairCompletions, _lostTails, _sequenceGaps;
    BOOL _usesRepairLog;
    long _partialSendTag, _completeSendTag;
    unsigned long long _completeSent, _completeFailed, _queryComplete, _queryPartial, _queryNoTail;
    unsigned long long _partialSent, _partialFailed, _partialRepeated;
    unsigned long long _directParts, _laterParts, _duplicates, _partialRequests;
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
        _fragmentLines = [NSMutableArray array];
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

// 日志与组帧在同一个 UDP 串行队列上读写。
- (void)trace:(NSString *)message {
    if (!_traceStart) return;
    uint64_t elapsed = HBNow() - _traceStart;
    NSString *line = [NSString stringWithFormat:@"+%llu ms  %@", (unsigned long long)elapsed, message];
    if (_fragmentLines.count == 1200) [_fragmentLines removeObjectAtIndex:0];
    [_fragmentLines addObject:line];
}

// GXR 只保留当前帧。切换前读取旧位图，避免 JPEG 槽位复用后丢失诊断信息。
- (void)finishRepairLogAt:(uint64_t)now closing:(BOOL)closing {
    for (unsigned i = 0; i < HB_FRAME_SLOTS; i++) {
        HBFrame *f = &_receiver.frames[i];
        if (!f->used || !f->info.single_repair) continue;
        if (f->status == HB_ACK_PARTIAL) {
            if (closing) continue; // 手动结束会话不算丢帧。
            if (!f->partial_sent) _lostTails++;
        }
        if (f->status == HB_ACK_COMPLETE && f->completed_ms < _traceStart) continue;
        NSString *line = HBRepairLine(f, now, YES);
        if (line) [self trace:line];
    }
}

- (void)traceAck:(HBFrame *)frame {
    unsigned long long seq = frame->info.sequence;
    if (!frame->used) return;
    if (frame->info.single_repair) {
        if (frame->repeating_ack) {
            if (frame->status == HB_ACK_PARTIAL) _partialRepeated++;
            return;
        }
        // 此处只累计 ACK 数据，当前帧的请求、结果和重复片合并成一条日志。
        if (frame->status == HB_ACK_PARTIAL) {
            _partialRequests++;
            if (_windowStart) _report.repairRequests++;
        } else if (frame->status == HB_ACK_COMPLETE) {
            if (frame->partial_sent || frame->repaired_parts) {
                _recoveredFrames++;
                if (frame->repaired_parts) _repairCompletions++;
            } else {
                _directFrames++;
            }
        }
        return;
    }
    if (frame->terminal_logged) {
        [self trace:[NSString stringWithFormat:@"#%llu 重发 %@", seq,
            frame->status == HB_ACK_COMPLETE ? @"COMPLETE" : @"DROP"]];
        return;
    }
    frame->terminal_logged = frame->status != HB_ACK_PARTIAL;
    // 正常收齐只更新汇总。ACK 已经提交，跳过逐帧日志和分片列表格式化。
    if (frame->status == HB_ACK_COMPLETE && !frame->partial_sent) {
        _directFrames++;
        return;
    }
    NSString *received = HBIndexList(frame, YES);
    if (frame->status == HB_ACK_PARTIAL) {
        _partialRequests++;
        [self trace:[NSString stringWithFormat:@"#%llu PARTIAL 首片后 %llu ms  已收 %@ (%u/%u)  请求 %@",
            seq, (unsigned long long)(HBNow() - frame->created_ms), received,
            frame->received, frame->info.count, HBIndexList(frame, NO)]];
    } else if (frame->status == HB_ACK_COMPLETE) {
        _recoveredFrames++;
        char indices[HB_INDEX_TEXT_SIZE];
        hb_fragment_ranges(indices, frame->first_request_bitmap, frame->info.count, false);
        NSString *result = [NSString stringWithFormat:@"请求后到达 %s", indices];
        [self trace:[NSString stringWithFormat:@"#%llu COMPLETE 已收 %@ (%u/%u)  %@  %llu ms", seq,
            received, frame->received, frame->info.count, result,
            (unsigned long long)(HBNow() - frame->created_ms)]];
    } else {
        [self trace:[NSString stringWithFormat:@"#%llu DROP %@  已收 %@  缺 %@", seq,
            frame->info.sequence < _receiver.newest_complete ? @"新帧已完成" : @"超时",
            received, HBIndexList(frame, NO)]];
    }
}

- (void)readFragmentLogWithLimit:(NSUInteger)limit completion:(void (^)(NSString *, NSString *))completion {
    dispatch_async(_queue, ^{
        uint64_t expected = hb_expected_sequence(&self->_receiver);
        BOOL active = self->_state == HBClientStarting || self->_state == HBClientStreaming;
        NSString *target = !active ? @"未开启" : !expected ? @"等首帧" :
            [NSString stringWithFormat:@"待收 #%llu", (unsigned long long)expected];
        if (active && self->_waitingForFrame) target = [@"等待恢复 · " stringByAppendingString:target];
        unsigned long long drops = self->_dropped + self->_receiver.dropped - self->_dropsAtTraceStart;
        NSString *summary;
        if (self->_usesRepairLog) {
            summary = [NSString stringWithFormat:
                @"%@  直收 %llu  请求 %llu  补发收齐 %llu  原片收齐 %llu\n丢帧 %llu（无尾片 %llu）  跳号 %llu  重复 %llu 片\nPARTIAL  本机已发 %llu  失败 %llu  重复应答 %llu\nCOMPLETE  本机已发 %llu 包  失败 %llu 包\n查询回复  已齐 %llu  缺片 %llu（缺尾 %llu）",
                target, self->_directFrames, self->_partialRequests, self->_repairCompletions,
                self->_recoveredFrames - self->_repairCompletions, drops, self->_lostTails,
                self->_sequenceGaps, self->_duplicates, self->_partialSent, self->_partialFailed, self->_partialRepeated,
                self->_completeSent, self->_completeFailed, self->_queryComplete, self->_queryPartial, self->_queryNoTail];
        } else {
            summary = [NSString stringWithFormat:
                @"%@   直接收齐 %llu 帧   请求后收齐 %llu 帧   放弃 %llu 帧\n分片直接收 %llu   请求后收 %llu   重复 %llu   补片请求 %llu 次",
                target, self->_directFrames, self->_recoveredFrames, drops,
                self->_directParts, self->_laterParts, self->_duplicates, self->_partialRequests];
        }
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (unsigned i = 0; i < HB_FRAME_SLOTS; i++) {
            HBFrame *f = &self->_receiver.frames[i];
            if (f->used && f->info.single_repair) {
                if (f->status == HB_ACK_COMPLETE && f->completed_ms < self->_traceStart) continue;
                NSString *line = HBRepairLine(f, HBNow(), NO);
                if (line) [lines addObject:line];
            } else if (f->used && f->status == HB_ACK_PARTIAL)
                [lines addObject:[NSString stringWithFormat:@"#%llu 已收 %@ (%u/%u)  待收 %@",
                    (unsigned long long)f->info.sequence, HBIndexList(f, YES), f->received,
                    f->info.count, HBIndexList(f, NO)]];
        }
        for (NSString *line in [self->_fragmentLines reverseObjectEnumerator]) {
            if (limit && lines.count >= limit) break;
            [lines addObject:line];
        }
        NSArray<NSString *> *snapshot = [lines copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(summary, [snapshot componentsJoinedByString:@"\n"]);
        });
    });
}

- (void)resetFragmentLog {
    [_fragmentLines removeAllObjects];
    _directFrames = _recoveredFrames = _partialRequests = _duplicates = 0;
    _dropsAtTraceStart = _dropped + _receiver.dropped;
    _directParts = _laterParts = 0;
    _repairCompletions = _lostTails = _sequenceGaps = 0;
    _traceStart = HBNow();
    // START/STOP/普通 ACK 使用正数标签。清空日志后忽略上一轮迟到的发送回调。
    _partialSendTag = -(long)(_traceStart + 1) * 2;
    _completeSendTag = _partialSendTag - 1;
    _completeSent = _completeFailed = _queryComplete = _queryPartial = _queryNoTail = 0;
    _partialSent = _partialFailed = _partialRepeated = 0;
}

- (void)clearFragmentLog {
    dispatch_async(_queue, ^{ [self resetFragmentLog]; });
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
    if (frame->info.single_repair) {
        _report.singleRepairFrames++;
        if (frame->repaired_parts) _report.recoveredFrames++;
        _report.recoveredParts += frame->repaired_parts;
    }
    if (gap >= 45 && gap <= 55) _report.stableIntervals++;
    if (gap > 100) _report.longIntervals++;
}

- (void)resetReceiver {
    _usesBAcks = NO;
    _txControlData = nil;
    _bControlSequence = 0;
    if (_windowStart) {
        uint64_t now = HBNow();
        [self advanceStatisticsAt:now];
        // 手动停止或断开时保留最后一段。
        if (now > _windowStart && (_report.frames || _receiver.dropped != _droppedAtStart || now - _windowStart >= 1000))
            [self finishWindowWithDuration:now - _windowStart];
        _windowStart = 0;
        _report = (HBStreamReport){0};
        _intervals.length = _assemblyTimes.length = 0;
    }
    if (_usesRepairLog) [self finishRepairLogAt:HBNow() closing:YES];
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
        self->_usesRepairLog = NO;
        [self resetFragmentLog];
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
        // 每次开启都按已绑定会话的设备地址设置，避免重新开流或切换摄像板后沿用旧状态。
        self->_receiver.restore_fragment_tail = [self->_deviceHost isEqualToString:GXCameraHost];
        self->_pendingJPEG = nil;
        self->_lastDelivered = 0;
        self->_seenFirstFragment = NO;
        self->_waitingForFrame = NO;
        self->_usesRepairLog = NO;
        [self resetFragmentLog];
        [self trace:@"开启图传，等待首帧（分片编号从 0 开始）"];
        self->_lastStart = 0;
        self->_startDatagrams = self->_datagrams;
        self->_firstPacket = nil;
        self->_startAt = HBNow() + 150;
        self->_startDeadline = self->_startAt + 5000;
        self->_state = HBClientStarting;
        [self setVideoTimerActive:YES];
        // 同一端口重新开启时，先清理板端旧会话。后续 START 重试不再发送 STOP。
        [self sendCommand:NO];
        [self sendCommand:NO];
        [self trace:@"已提交两次 STOP，等待 150 ms 后发送 START"];
        [self publish:@"正在开启图传，等待第一帧…"];
    });
}

- (void)stopOnQueue:(NSString *)message {
    _generation++;
    [self trace:@"手动关闭图传，发送 STOP"];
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

// 退到后台或页面销毁只释放本地资源，不发送 STOP。
- (void)closeWithoutStop {
    dispatch_async(_queue, ^{
        if (self->_state == HBClientDisconnected || self->_state == HBClientDisconnecting) return;
        self->_generation++;
        [self trace:@"本地关闭 UDP"];
        [self closeSocket];
        self->_state = HBClientDisconnected;
        [self publish:@"UDP 已关闭"];
    });
}

- (void)disconnect {
    dispatch_async(_queue, ^{
        if (self->_state == HBClientDisconnected || self->_state == HBClientDisconnecting) return;
        self->_generation++;
        if (self->_timer) { dispatch_source_cancel(self->_timer); self->_timer = nil; }
        [self resetReceiver];
        self->_pendingJPEG = nil;
        [self trace:@"手动断开 UDP，发送 STOP"];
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

- (BOOL)setTXControlData:(NSData *)data {
    if (data && (!data.length || data.length > HB_B_CONTROL_MAX_SIZE)) return NO;
    NSData *payload = [data copy];
    __block BOOL accepted = YES;
    dispatch_sync(_queue, ^{
        if (payload && self->_state != HBClientStreaming) {
            accepted = NO;
            return;
        }
        if (payload) self->_usesBAcks = YES;
        if (!payload && self->_txControlData) {
            // A single control sequence update marks the end of control.
            self->_bControlSequence++;
        }
        self->_txControlData = payload;
    });
    return accepted;
}

- (void)ackFrame:(HBFrame *)frame {
    uint8_t bytes[HB_ACK_MAX_SIZE];
    size_t length;
    if (_usesBAcks) {
        HBAckControl control = {
            .bytes = _txControlData.bytes,
            .length = _txControlData.length,
            .sequence = _bControlSequence + (_txControlData ? 1u : 0u),
        };
        length = hb_write_b_ack(bytes, sizeof(bytes), frame, &control);
        if (length) _bControlSequence = control.sequence;
    } else {
        length = hb_write_ack(bytes, sizeof(bytes), frame->info.sequence, frame->status,
                              frame->bitmap, frame->info.count);
    }
    if (!length) return;
    long tag = 3;
    if (frame->info.single_repair) {
        tag = frame->status == HB_ACK_PARTIAL ? _partialSendTag : _completeSendTag;
        if (frame->reply_query_id) {
            hb_mark_query_reply(bytes, length, frame->reply_query_id);
            if (frame->status == HB_ACK_COMPLETE) {
                _queryComplete++;
            } else {
                _queryPartial++;
                uint32_t tail = frame->info.count - 1;
                if (!(frame->bitmap[tail / 8] & (1u << (tail % 8)))) _queryNoTail++;
            }
        }
    }
    // 复用同一份报文，保证两次发送的帧号、查询编号和车控序号一致。
    NSData *packet = [NSData dataWithBytes:bytes length:length];
    unsigned copies = hb_ack_datagram_count(frame);
    for (unsigned i = 0; i < copies; ++i) {
        [_socket sendData:packet toAddress:_commandAddress withTimeout:0.3 tag:tag];
    }
    [self traceAck:frame];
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
        if (now >= _startDeadline && !_waitingForFrame) {
            NSString *message = @"开启超时：未收到设备 UDP 数据，请检查设备 IP、本地网络权限和端口占用";
            if (_seenFirstFragment)
                message = @"开启超时：已收到有效分片，但未收齐完整图像";
            else if (_datagrams > _startDatagrams)
                message = @"开启超时：收到 UDP 数据，但没有有效图像分片";
            _waitingForFrame = YES;
            [self trace:message];
            [self publish:[message stringByAppendingString:@"。继续监听，可手动关闭后再开启"]];
        }
        if (!_waitingForFrame && !_seenFirstFragment && now >= _startAt && (!_lastStart || now - _lastStart >= 100)) {
            [self sendCommand:YES]; _lastStart = now;
        }
    }
    [self advanceStatisticsAt:now];
    // 弱网时保留最后一帧、分片缓存和 ACK 定时器，等待用户操作或图像恢复。
    if (_state == HBClientStreaming && !_waitingForFrame && now - _lastFrame > 3000) {
        _waitingForFrame = YES;
        NSString *warning = @"3 秒未收齐新帧，继续接收，可手动关闭后再开启";
        [self trace:warning];
        [self publish:warning];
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
    if (!fragment.status_query) _packets++;
    HBFrame *frame = NULL;
    uint64_t now = HBNow();
    [self advanceStatisticsAt:now];
    uint64_t expected = fragment.single_repair ? 0 : hb_expected_sequence(&_receiver);
    uint64_t previousSequence = _receiver.newest_fragment;
    if (fragment.single_repair) {
        _usesRepairLog = YES;
        if (previousSequence && fragment.sequence > previousSequence) {
            [self finishRepairLogAt:now closing:NO];
        }
    }
    HBResult result = hb_receiver_feed(&_receiver, data.bytes, data.length, now, &frame);
    if (result == HB_STORED || result == HB_COMPLETE) {
        if (fragment.single_repair && previousSequence && fragment.sequence > previousSequence &&
            fragment.sequence - previousSequence > 1) {
            uint64_t skipped = fragment.sequence - previousSequence - 1;
            _sequenceGaps += skipped;
            if (_windowStart) _report.sequenceGaps += skipped;
            [self trace:[NSString stringWithFormat:@"[跳号] #%llu → #%llu  未见 %llu 帧",
                (unsigned long long)previousSequence, (unsigned long long)fragment.sequence,
                (unsigned long long)skipped]];
        }
        if (frame->partial_sent) _laterParts++;
        else _directParts++;
        // 只在实际帧号偏离预期时记录首片，避免正常图传持续刷屏。
        if (frame->received == 1 && expected && fragment.sequence != expected) {
            [self trace:[NSString stringWithFormat:@"待收 #%llu  收到 #%llu 首片 %u  共 %u 片",
                (unsigned long long)expected, (unsigned long long)fragment.sequence, fragment.index, fragment.count]];
        }
    } else if (result == HB_DUPLICATE) {
        BOOL late = frame->status == HB_ACK_DROP && !(frame->bitmap[fragment.index / 8] & (1u << (fragment.index % 8)));
        if (!late) _duplicates++;
        if (!fragment.single_repair) {
            [self trace:[NSString stringWithFormat:@"#%llu %@ %u", (unsigned long long)fragment.sequence,
                late ? @"放弃后迟到" : @"重复片", fragment.index]];
        }
    }
    if (_receiver.evicted.sequence && !_receiver.evicted.single_repair) {
        HBFrame evicted = {0}; evicted.info = _receiver.evicted; evicted.status = HB_ACK_DROP;
        [self ackFrame:&evicted];
        [self trace:[NSString stringWithFormat:@"#%llu DROP 缓存淘汰", (unsigned long long)evicted.info.sequence]];
    }
    if (result == HB_OLD || result == HB_NO_MEMORY) {
        HBFrame dropped = {0}; dropped.info = fragment; dropped.status = HB_ACK_DROP;
        if (fragment.single_repair) {
            if (result == HB_NO_MEMORY) {
                _dropped++;
                [self trace:[NSString stringWithFormat:@"#%llu [内存不足] 无法分配图像缓存",
                    (unsigned long long)fragment.sequence]];
            }
            return;
        }
        [self ackFrame:&dropped];
        [self trace:[NSString stringWithFormat:@"#%llu DROP %@ 片 %u", (unsigned long long)fragment.sequence,
            result == HB_OLD ? @"迟到旧帧" : @"内存不足", fragment.index]];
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
    if (_waitingForFrame) {
        _waitingForFrame = NO;
        [self trace:@"已恢复完整图像"];
        if (_state == HBClientStreaming) [self publish:@"已恢复完整图像，图传进行中"];
    }
    if (_state != HBClientStreaming) {
        _state = HBClientStreaming;
        [self publish:@"已收到完整 JPEG，图传进行中"];
    }
    [self deliverJPEG:jpeg];
}

- (void)udpSocket:(GCDAsyncUdpSocket *)sock didSendDataWithTag:(long)tag {
    // 本机 UDP 发送成功，板端是否收到还需对照 hb_sender_status。
    if (sock != _socket) return;
    if (tag == _partialSendTag) _partialSent++;
    if (tag == _completeSendTag) _completeSent++;
}

- (void)udpSocket:(GCDAsyncUdpSocket *)sock didNotSendDataWithTag:(long)tag dueToError:(NSError *)error {
    if (sock != _socket) return;
    // 同一帧可以再次确认。单个 ACK 发送失败时保留已收分片和套接字。
    if (tag == _completeSendTag) {
        _completeFailed++;
        [self trace:[NSString stringWithFormat:@"[COMPLETE 发送失败] %@", error.localizedDescription]];
        return;
    }
    if (tag < 0) {
        if (tag == _partialSendTag) {
            _partialFailed++;
            [self trace:[NSString stringWithFormat:@"[PARTIAL 发送失败] %@", error.localizedDescription]];
        }
        return;
    }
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
