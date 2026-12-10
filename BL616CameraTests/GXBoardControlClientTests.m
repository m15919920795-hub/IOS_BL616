#import <XCTest/XCTest.h>
#import "GXBoardControlClient.h"
#import "GXBoardControlViewController.h"
@import CocoaAsyncSocket;

static NSData *GXTestByte(uint8_t value) {
    return [NSData dataWithBytes:&value length:1];
}

static NSData *GXTestASCII(NSString *text) {
    return [text dataUsingEncoding:NSASCIIStringEncoding];
}

static NSMutableData *GXTestFrame(uint8_t sequence, uint8_t command, NSData *payload) {
    uint8_t header[] = {0xcc, 0x5a, sequence, command, (uint8_t)(payload.length + 1)};
    NSMutableData *frame = [NSMutableData dataWithBytes:header length:sizeof(header)];
    [frame appendData:payload];
    uint8_t checksum = sequence ^ command ^ header[4];
    const uint8_t *bytes = payload.bytes;
    for (NSUInteger index = 0; index < payload.length; index++) {
        checksum ^= bytes[index];
    }
    [frame appendBytes:&checksum length:1];
    return frame;
}

static UIView *GXTestView(UIView *root, NSString *identifier) {
    if ([root.accessibilityIdentifier isEqualToString:identifier]) return root;
    for (UIView *child in root.subviews) {
        UIView *match = GXTestView(child, identifier);
        if (match) return match;
    }
    return nil;
}

@interface GXBoardControlClientTests : XCTestCase <GCDAsyncUdpSocketDelegate>
@property(nonatomic, strong) GXBoardControlClient *client;
@property(nonatomic, strong) GCDAsyncUdpSocket *server;
@property(nonatomic, strong) XCTestExpectation *received;
@property(nonatomic, strong) NSData *expectedPayload;
@property(nonatomic, strong) NSData *responsePayload;
@property(nonatomic) uint16_t clientPort;
@property(nonatomic) uint8_t expectedCommand;
@property(nonatomic) uint8_t sequence;
@property(nonatomic) NSUInteger receivedCopies;
@property(nonatomic) BOOL sendBadReplies;
@end

@implementation GXBoardControlClientTests
- (void)setUp {
    [super setUp];
    self.client = [[GXBoardControlClient alloc] init];
    self.server = [[GCDAsyncUdpSocket alloc] initWithDelegate:self delegateQueue:dispatch_get_main_queue()];
    [self.server setIPv6Enabled:NO];
    NSError *error = nil;
    XCTAssertTrue([self.server bindToPort:0 interface:@"127.0.0.1" error:&error], @"%@", error);
    XCTAssertTrue([self.server beginReceiving:&error], @"%@", error);
}

- (void)tearDown {
    [self.client cancel];
    self.server.delegate = nil;
    [self.server close];
    [super tearDown];
}

- (void)expectCommand:(uint8_t)command payload:(NSData *)payload response:(NSData *)response {
    self.received = [self expectationWithDescription:@"同一端口发出三份相同的查询或设置指令"];
    self.received.expectedFulfillmentCount = 3;
    self.received.assertForOverFulfill = YES;
    self.receivedCopies = 0;
    self.expectedCommand = command;
    self.expectedPayload = payload;
    self.responsePayload = response;
}

- (void)testSSIDPrefixSendsLiteralUTF8 {
    NSString *prefix = @"车车车车车车车车A-";
    [self expectCommand:0x02 payload:[prefix dataUsingEncoding:NSUTF8StringEncoding] response:GXTestByte(0)];
    XCTestExpectation *reply = [self expectationWithDescription:@"收到保存成功回复"];
    [self.client setSSIDPrefix:prefix host:@"127.0.0.1" port:self.server.localPort
                   completion:^(NSString *value, NSError *error) {
        XCTAssertNil(error);
        XCTAssertNil(value);
        [reply fulfill];
    }];
    [self waitForExpectations:@[self.received, reply] timeout:4];
}

- (void)testRejectsInvalidSSIDPrefixesLocally {
    unichar zero = 0;
    NSString *nullChar = [NSString stringWithCharacters:&zero length:1];
    for (NSString *prefix in @[@"", @"车车车车车车车车车", @"Car\n01", @"Car\r01", nullChar]) {
        __block BOOL called = NO;
        [self.client setSSIDPrefix:prefix host:@"127.0.0.1" port:self.server.localPort
                       completion:^(NSString *value, NSError *error) {
            XCTAssertNil(value);
            XCTAssertNotNil(error);
            called = YES;
        }];
        XCTAssertTrue(called);
    }
}

- (void)testRotate180AndThenRestoreZero {
    for (NSNumber *rotated in @[@YES, @NO]) {
        [self expectCommand:0x01 payload:GXTestByte(rotated.boolValue ? 1 : 0) response:GXTestByte(0)];
        XCTestExpectation *reply = [self expectationWithDescription:@"收到方向设置回复"];
        [self.client setRotated180:rotated.boolValue host:@"127.0.0.1" port:self.server.localPort
                       completion:^(NSString *value, NSError *error) {
            XCTAssertNil(error);
            XCTAssertNil(value);
            [reply fulfill];
        }];
        [self waitForExpectations:@[self.received, reply] timeout:4];
    }
}

- (void)testDeliversBoardRejection {
    [self expectCommand:0x01 payload:GXTestByte(1) response:GXTestByte(1)];
    XCTestExpectation *reply = [self expectationWithDescription:@"收到设置失败回复"];
    [self.client setRotated180:YES host:@"127.0.0.1" port:self.server.localPort
                   completion:^(NSString *value, NSError *error) {
        XCTAssertNil(value);
        XCTAssertNotNil(error);
        [reply fulfill];
    }];
    [self waitForExpectations:@[self.received, reply] timeout:4];
}

- (void)testQueriesBothRotations {
    for (NSNumber *rotated in @[@NO, @YES]) {
        [self expectCommand:0x00 payload:GXTestByte(1) response:GXTestByte(rotated.boolValue ? 1 : 0)];
        XCTestExpectation *reply = [self expectationWithDescription:@"收到当前方向"];
        [self.client queryRotationAtHost:@"127.0.0.1" port:self.server.localPort
                              completion:^(NSString *value, NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqualObjects(value, (rotated.boolValue ? @"180°" : @"0°"));
            [reply fulfill];
        }];
        [self waitForExpectations:@[self.received, reply] timeout:4];
    }
}

- (void)testQueriesBuildDateAndIgnoresUnmatchedReplies {
    NSString *date = @"May  8 2019 15:08:06";
    self.sendBadReplies = YES;
    [self expectCommand:0x30 payload:GXTestByte(1) response:GXTestASCII(date)];
    XCTestExpectation *reply = [self expectationWithDescription:@"收到编译时间并保留日期中的空格"];
    [self.client queryBuildDateAtHost:@"127.0.0.1" port:self.server.localPort
                           completion:^(NSString *value, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(value, date);
        [reply fulfill];
    }];
    [self waitForExpectations:@[self.received, reply] timeout:4];
}

- (void)testQueriesClientFlagsOfDifferentLengths {
    self.sendBadReplies = YES;
    for (NSString *flag in @[@"GX_W3200-V1.0_WL-V0.3.2", @"GX_W3200-V1.0_WL-V0.3.10"]) {
        [self expectCommand:0x32 payload:GXTestByte(1) response:GXTestASCII(flag)];
        XCTestExpectation *reply = [self expectationWithDescription:@"完整显示客户标志"];
        [self.client queryClientFlagAtHost:@"127.0.0.1" port:self.server.localPort
                                completion:^(NSString *value, NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqualObjects(value, flag);
            [reply fulfill];
        }];
        [self waitForExpectations:@[self.received, reply] timeout:4];
    }
}

- (void)testQueryTimesOutWithoutAReply {
    [self expectCommand:0x00 payload:GXTestByte(1) response:nil];
    XCTestExpectation *timedOut = [self expectationWithDescription:@"没有匹配回包时超时"];
    [self.client queryRotationAtHost:@"127.0.0.1" port:self.server.localPort
                          completion:^(NSString *value, NSError *error) {
        XCTAssertNil(value);
        XCTAssertEqualObjects(error.localizedDescription, @"等待摄像板回复超时。");
        [timedOut fulfill];
    }];
    [self waitForExpectations:@[self.received, timedOut] timeout:8];
}

- (void)testRebootSendsOneTextDatagramAndCompletesWithoutReply {
    self.received = [self expectationWithDescription:@"收到带 LF 的下载模式指令"];
    self.received.assertForOverFulfill = YES;
    XCTestExpectation *sent = [self expectationWithDescription:@"下载模式指令已发出"];
    [self.client rebootToUARTAtHost:@"127.0.0.1" port:self.server.localPort
                        completion:^(NSString *value, NSError *error) {
        XCTAssertNil(value);
        XCTAssertNil(error);
        [sent fulfill];
    }];
    [self waitForExpectations:@[self.received, sent] timeout:4];
}

- (void)testControlPageHasSeparateResultsAndLogsConfirmedReplies {
    GXBoardControlViewController *page =
        [[GXBoardControlViewController alloc] initWithHost:@"127.0.0.1" port:self.server.localPort];
    [page loadViewIfNeeded];

    for (NSString *identifier in @[@"boardSSID", @"boardSetZero", @"boardSetHalf", @"boardQueryRotation",
                                   @"boardQueryBuildDate", @"boardQueryClientFlag", @"boardReboot"]) {
        XCTAssertTrue([GXTestView(page.view, identifier) isKindOfClass:UIButton.class]);
        UILabel *result = (UILabel *)GXTestView(page.view, [identifier stringByAppendingString:@"Result"]);
        XCTAssertEqualObjects(result.text, @"");
    }
    UITextView *log = (UITextView *)GXTestView(page.view, @"boardReplyLog");
    XCTAssertEqualObjects(log.text, @"");

    [self expectCommand:0x00 payload:GXTestByte(1) response:GXTestByte(0)];
    UILabel *direction = (UILabel *)GXTestView(page.view, @"boardQueryRotationResult");
    XCTestExpectation *directionShown = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text == %@", @"0°"] object:direction];
    [(UIButton *)GXTestView(page.view, @"boardQueryRotation") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, directionShown] timeout:4];
    XCTAssertEqualObjects(log.text, @"当前图像方向 0°");

    NSString *flag = @"GX_W3200-V1.0_WL-V0.3.2";
    [self expectCommand:0x32 payload:GXTestByte(1) response:GXTestASCII(flag)];
    UILabel *flagResult = (UILabel *)GXTestView(page.view, @"boardQueryClientFlagResult");
    XCTestExpectation *flagShown = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text == %@", flag] object:flagResult];
    [(UIButton *)GXTestView(page.view, @"boardQueryClientFlag") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, flagShown] timeout:4];

    XCTAssertEqualObjects(direction.text, @"0°");
    XCTAssertEqualObjects(((UILabel *)GXTestView(page.view, @"boardQueryBuildDateResult")).text, @"");
    NSString *expectedLog = [@"当前图像方向 0°\n客户标志 " stringByAppendingString:flag];
    XCTAssertEqualObjects(log.text, expectedLog);

    self.expectedPayload = nil;
    self.received = [self expectationWithDescription:@"下载模式指令已发出"];
    UILabel *reboot = (UILabel *)GXTestView(page.view, @"boardRebootResult");
    XCTestExpectation *rebootShown = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text == %@", @"指令已发送"] object:reboot];
    [(UIButton *)GXTestView(page.view, @"boardReboot") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, rebootShown] timeout:4];
    XCTAssertEqualObjects(log.text, expectedLog);
}

- (void)udpSocket:(GCDAsyncUdpSocket *)socket didReceiveData:(NSData *)data
      fromAddress:(NSData *)address withFilterContext:(id)filterContext {
    (void)filterContext;
    if (!self.expectedPayload) {
        XCTAssertEqualObjects(data, GXTestASCII(@"GX_C_RebootUart\n"));
        [self.received fulfill];
        return;
    }
    if (data.length < 6) {
        XCTFail(@"指令长度错误");
        return;
    }

    const uint8_t *bytes = data.bytes;
    uint16_t port = [GCDAsyncUdpSocket portFromAddress:address];
    if (self.receivedCopies == 0) {
        self.sequence = bytes[2];
        self.clientPort = port;
    }
    XCTAssertEqual(port, self.clientPort);
    XCTAssertEqualObjects(data, GXTestFrame(self.sequence, self.expectedCommand, self.expectedPayload));
    self.receivedCopies++;
    [self.received fulfill];
    if (self.receivedCopies != 3 || !self.responsePayload) return;

    if (self.sendBadReplies) {
        NSMutableData *wrong = [self.responsePayload mutableCopy];
        ((uint8_t *)wrong.mutableBytes)[0] ^= 1;
        NSData *wrongType = GXTestFrame(self.sequence, 0x05, wrong);
        [socket sendData:wrongType toAddress:address withTimeout:1 tag:0];
        NSData *wrongSequence = GXTestFrame(self.sequence ^ 1, self.expectedCommand, wrong);
        [socket sendData:wrongSequence toAddress:address withTimeout:1 tag:0];
        NSMutableData *wrongChecksum = GXTestFrame(self.sequence, self.expectedCommand, wrong);
        ((uint8_t *)wrongChecksum.mutableBytes)[wrongChecksum.length - 1] ^= 1;
        [socket sendData:wrongChecksum toAddress:address withTimeout:1 tag:0];
        NSMutableData *wrongLength = GXTestFrame(self.sequence, self.expectedCommand, wrong);
        ((uint8_t *)wrongLength.mutableBytes)[4] ^= 1;
        ((uint8_t *)wrongLength.mutableBytes)[wrongLength.length - 1] ^= 1;
        [socket sendData:wrongLength toAddress:address withTimeout:1 tag:0];
    }

    NSData *reply = GXTestFrame(self.sequence, self.expectedCommand, self.responsePayload);
    [socket sendData:reply toAddress:address withTimeout:1 tag:0];
}
@end
