#import <XCTest/XCTest.h>
#import "CameraViewController.h"
#import "GXCameraPresetView.h"
#import "GXBoardControlClient.h"
#import "GXBoardControlViewController.h"
#import "HBUDPClient.h"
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

static NSString *GXTestLogEntry(NSString *summary, NSData *datagram) {
    NSMutableArray<NSString *> *hexBytes = [NSMutableArray arrayWithCapacity:datagram.length];
    const uint8_t *bytes = datagram.bytes;
    for (NSUInteger index = 0; index < datagram.length; index++) {
        [hexBytes addObject:[NSString stringWithFormat:@"%02X", (unsigned)bytes[index]]];
    }
    return [NSString stringWithFormat:@"%@\n%@", summary, [hexBytes componentsJoinedByString:@" "]];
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
@property(nonatomic, strong) GCDAsyncUdpSocket *vehicleSender;
@property(nonatomic, strong) NSData *vehicleTestAddress;
@property(nonatomic, strong) XCTestExpectation *vehicleSubscribed;
@property(nonatomic, strong) XCTestExpectation *txReceived;
@property(nonatomic, strong) NSData *txFrame;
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
    XCTAssertTrue([self.client connectToHost:@"127.0.0.1" remotePort:self.server.localPort localPort:0 error:&error],
                  @"%@", error);
}

- (void)tearDown {
    [self.client disconnect];
    self.client.vehicleRXHandler = nil;
    [self.vehicleSender close];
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

- (void)testVehicleTXUsesSingleDatagramWhileQueryInProgress {
    [self expectCommand:0x00 payload:GXTestByte(1) response:GXTestByte(0)];
    XCTestExpectation *reply = [self expectationWithDescription:@"查询回复"];
    [self.client queryRotationWithCompletion:^(NSString *value, NSData *data, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(value, @"0°");
        [reply fulfill];
    }];
    NSData *payload = [NSMutableData dataWithLength:128];
    self.txFrame = GXTestFrame(0, 0x99, payload);
    self.txReceived = [self expectationWithDescription:@"只收到一个 0x99 报文"];
    self.txReceived.assertForOverFulfill = YES;
    XCTestExpectation *sent = [self expectationWithDescription:@"不等待板端回复"];
    [self.client sendVehicleTX:payload completion:^(NSError *error) {
        XCTAssertNil(error);
        [sent fulfill];
    }];
    [self waitForExpectations:@[self.received, reply, self.txReceived, sent] timeout:4];
}

- (void)testRejectsInvalidVehicleTXLengthLocally {
    for (NSNumber *length in @[@0, @129]) {
        __block BOOL rejected = NO;
        [self.client sendVehicleTX:[NSMutableData dataWithLength:length.unsignedIntegerValue]
                        completion:^(NSError *error) {
            XCTAssertEqual(error.code, GXBoardControlInvalidTX);
            rejected = YES;
        }];
        XCTAssertTrue(rejected);
    }
}

- (void)testSSIDPrefixSendsLiteralUTF8 {
    NSString *prefix = @"车车车车车车车车A-";
    [self expectCommand:0x02 payload:[prefix dataUsingEncoding:NSUTF8StringEncoding] response:GXTestByte(0)];
    XCTestExpectation *reply = [self expectationWithDescription:@"收到保存成功回复"];
    [self.client setSSIDPrefix:prefix
                   completion:^(NSString *value, NSData *replyDatagram, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(replyDatagram, GXTestFrame(self.sequence, 0x02, GXTestByte(0)));
        XCTAssertNil(value);
        [reply fulfill];
    }];
    [self waitForExpectations:@[self.received, reply] timeout:4];
}

- (void)testQueriesSSIDPrefixAsUTF8 {
    self.sendBadReplies = YES;
    for (NSString *prefix in @[@"WLCAR_", @"FPV-Drone-", @"车车车车车车车车A-"]) {
        NSData *payload = [prefix dataUsingEncoding:NSUTF8StringEncoding];
        [self expectCommand:0xa2 payload:GXTestByte(1) response:payload];
        XCTestExpectation *reply = [self expectationWithDescription:@"获取保存的 Wi-Fi 前缀"];
        [self.client querySSIDPrefixWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqualObjects(value, prefix);
            XCTAssertEqualObjects(replyDatagram, GXTestFrame(self.sequence, 0xa2, payload));
            [reply fulfill];
        }];
        [self waitForExpectations:@[self.received, reply] timeout:4];
    }
}

- (void)testRejectsInvalidSSIDPrefixesLocally {
    unichar zero = 0;
    NSString *nullChar = [NSString stringWithCharacters:&zero length:1];
    for (NSString *prefix in @[@"", @"车车车车车车车车车", @"Car\n01", @"Car\r01", nullChar]) {
        __block BOOL called = NO;
        [self.client setSSIDPrefix:prefix
                       completion:^(NSString *value, NSData *replyDatagram, NSError *error) {
            XCTAssertNil(value);
            XCTAssertNil(replyDatagram);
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
        [self.client setRotated180:rotated.boolValue
                       completion:^(NSString *value, NSData *replyDatagram, NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqualObjects(replyDatagram, GXTestFrame(self.sequence, 0x01, GXTestByte(0)));
            XCTAssertNil(value);
            [reply fulfill];
        }];
        [self waitForExpectations:@[self.received, reply] timeout:4];
    }
}

- (void)testDeliversBoardRejection {
    [self expectCommand:0x01 payload:GXTestByte(1) response:GXTestByte(1)];
    XCTestExpectation *reply = [self expectationWithDescription:@"收到设置失败回复"];
    [self.client setRotated180:YES
                   completion:^(NSString *value, NSData *replyDatagram, NSError *error) {
        XCTAssertNil(value);
        XCTAssertEqualObjects(replyDatagram, GXTestFrame(self.sequence, 0x01, GXTestByte(1)));
        XCTAssertNotNil(error);
        [reply fulfill];
    }];
    [self waitForExpectations:@[self.received, reply] timeout:4];
}

- (void)testQueriesBothRotations {
    for (NSNumber *rotated in @[@NO, @YES]) {
        [self expectCommand:0x00 payload:GXTestByte(1) response:GXTestByte(rotated.boolValue ? 1 : 0)];
        XCTestExpectation *reply = [self expectationWithDescription:@"收到当前方向"];
        [self.client queryRotationWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqualObjects(replyDatagram, GXTestFrame(self.sequence, 0x00, GXTestByte(rotated.boolValue ? 1 : 0)));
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
    [self.client queryBuildDateWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(replyDatagram, GXTestFrame(self.sequence, 0x30, GXTestASCII(date)));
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
        [self.client queryClientFlagWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqualObjects(replyDatagram, GXTestFrame(self.sequence, 0x32, GXTestASCII(flag)));
            XCTAssertEqualObjects(value, flag);
            [reply fulfill];
        }];
        [self waitForExpectations:@[self.received, reply] timeout:4];
    }
}

- (void)testQueryTimesOutWithoutAReply {
    [self expectCommand:0x00 payload:GXTestByte(1) response:nil];
    XCTestExpectation *timedOut = [self expectationWithDescription:@"没有匹配回包时超时"];
    [self.client queryRotationWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *error) {
        XCTAssertNil(value);
        XCTAssertNil(replyDatagram);
        XCTAssertEqualObjects(error.localizedDescription, @"等待摄像板回复超时。");
        [timedOut fulfill];
    }];
    [self waitForExpectations:@[self.received, timedOut] timeout:8];
}

- (void)testRebootSendsOneTextDatagramAndCompletesWithoutReply {
    self.received = [self expectationWithDescription:@"收到带 LF 的下载模式指令"];
    self.received.assertForOverFulfill = YES;
    XCTestExpectation *sent = [self expectationWithDescription:@"下载模式指令已发出"];
    [self.client rebootToUARTWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *error) {
        XCTAssertNil(value);
        XCTAssertNil(replyDatagram);
        XCTAssertNil(error);
        [sent fulfill];
    }];
    [self waitForExpectations:@[self.received, sent] timeout:4];
}

- (void)expectClient:(GXBoardControlClient *)client toBindPort:(uint16_t)port {
    uint16_t serverPort = self.server.localPort;
    // CocoaAsyncSocket 由 dispatch source 的取消回调释放描述符。
    NSPredicate *bound = [NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) {
        (void)bindings;
        GXBoardControlClient *candidate = object;
        return candidate.isConnected ||
            [candidate connectToHost:@"127.0.0.1" remotePort:serverPort localPort:port error:NULL];
    }];
    XCTNSPredicateExpectation *ready = [[XCTNSPredicateExpectation alloc] initWithPredicate:bound object:client];
    [self waitForExpectations:@[ready] timeout:3];
    XCTAssertEqual(client.localPort, port);
}

- (void)testConnectionUsesConfiguredPortAndReleasesItOnDisconnect {
    uint16_t port = self.client.localPort;
    XCTAssertNotEqual(port, 0);
    [self.client disconnect];
    XCTAssertFalse(self.client.isConnected);
    XCTAssertEqual(self.client.localPort, 0);

    [self expectClient:self.client toBindPort:port];
    if (!self.client.isConnected) return;

    uint8_t previousSequence = 0;
    for (NSUInteger index = 0; index < 2; index++) {
        [self expectCommand:0x00 payload:GXTestByte(1) response:GXTestByte((uint8_t)index)];
        XCTestExpectation *reply = [self expectationWithDescription:@"同一控制连接收到方向回复"];
        [self.client queryRotationWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *replyError) {
            XCTAssertNil(replyError);
            XCTAssertNotNil(replyDatagram);
            XCTAssertEqualObjects(value, (index == 0 ? @"0°" : @"180°"));
            [reply fulfill];
        }];
        [self waitForExpectations:@[self.received, reply] timeout:4];
        XCTAssertEqual(self.clientPort, port);
        XCTAssertTrue(self.client.isConnected);
        if (index > 0) XCTAssertNotEqual(previousSequence, self.sequence);
        previousSequence = self.sequence;
    }

    [self.client disconnect];
    GXBoardControlClient *probe = [[GXBoardControlClient alloc] init];
    [self expectClient:probe toBindPort:port];
    [probe disconnect];

    __block BOOL called = NO;
    [self.client queryRotationWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *replyError) {
        XCTAssertNil(value);
        XCTAssertNil(replyDatagram);
        XCTAssertEqual(replyError.code, GXBoardControlDisconnected);
        called = YES;
    }];
    XCTAssertTrue(called);
}

- (void)testRoutesVehicleRXBySourcePortBeforeParsingControlFrames {
    [self.client disconnect];
    [self expectClient:self.client toBindPort:GXBoardControlPort];
    if (!self.client.isConnected) return;

    self.vehicleSender = [[GCDAsyncUdpSocket alloc] initWithDelegate:self delegateQueue:dispatch_get_main_queue()];
    [self.vehicleSender setIPv6Enabled:NO];
    NSError *error = nil;
    XCTAssertTrue([self.vehicleSender bindToPort:7081 interface:@"127.0.0.1" error:&error], @"%@", error);
    if (error) return;

    self.vehicleSubscribed = [self expectationWithDescription:@"板端收到串口订阅"];
    XCTestExpectation *subscription = self.vehicleSubscribed;
    XCTestExpectation *receivedRaw = [self expectationWithDescription:@"串口字节从 7081 原样交付"];
    XCTestExpectation *receivedReply = [self expectationWithDescription:@"控制查询仅由实际控制回包完成"];
    [self expectCommand:0x00 payload:GXTestByte(1) response:GXTestByte(0)];
    __weak GXBoardControlClientTests *weakSelf = self;
    self.client.vehicleRXHandler = ^(NSData *data) {
        GXBoardControlClientTests *test = weakSelf;
        XCTAssertEqualObjects(data, GXTestFrame(test.sequence, 0x00, GXTestByte(1)));
        NSData *reply = GXTestFrame(test.sequence, 0x00, GXTestByte(0));
        [test.server sendData:reply toAddress:test.vehicleTestAddress withTimeout:1 tag:0];
        [receivedRaw fulfill];
    };

    self.client.vehicleRXEnabled = YES;
    XCTAssertTrue(self.client.isVehicleRXEnabled);
    [self.client queryRotationWithCompletion:^(NSString *value, NSData *replyDatagram, NSError *replyError) {
        XCTAssertNil(replyError);
        XCTAssertEqualObjects(value, @"0°");
        XCTAssertNotNil(replyDatagram);
        [receivedReply fulfill];
    }];
    [self waitForExpectations:@[subscription, self.received, receivedRaw, receivedReply] timeout:4];
}

- (void)testBoardControlOverlaysTheFullSizePreview {
    CameraViewController *camera = [[CameraViewController alloc] init];
    [camera loadViewIfNeeded];
    camera.view.frame = CGRectMake(0, 0, 844, 390);
    [camera.view layoutIfNeeded];
    UIImageView *preview = (UIImageView *)GXTestView(camera.view, @"cameraPreview");
    XCTAssertNotNil(preview);
    CGRect fullFrame = preview.frame;
    XCTAssertGreaterThan(CGRectGetWidth(fullFrame), 0);
    UIImage *image = [UIImage systemImageNamed:@"camera"];
    preview.image = image;

    [(UIButton *)GXTestView(camera.view, @"boardControl") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [camera.view layoutIfNeeded];
    UIView *panel = GXTestView(camera.view, @"boardControlPage");
    XCTAssertNotNil(panel);
    XCTAssertNil(camera.presentedViewController);
    XCTAssertFalse(panel.hidden);
    XCTAssertEqual(GXTestView(camera.view, @"cameraPreview"), preview);
    XCTAssertEqual(preview.image, image);
    XCTAssertTrue(CGRectEqualToRect(preview.frame, fullFrame));
    CGRect safeFrame = camera.view.safeAreaLayoutGuide.layoutFrame;
    XCTAssertEqualWithAccuracy(CGRectGetWidth(panel.frame), CGRectGetWidth(safeFrame) * 0.80, 1);
    XCTAssertEqualWithAccuracy(CGRectGetMidX(panel.frame), CGRectGetMidX(safeFrame), 1);
    XCTAssertGreaterThan([camera.view.subviews indexOfObject:panel], [camera.view.subviews indexOfObject:preview]);
    XCTAssertLessThan(CGColorGetAlpha(panel.backgroundColor.CGColor), 1);
    XCTAssertEqualWithAccuracy(panel.alpha, 1, 0.001);

    HBUDPClient *stream = [[HBUDPClient alloc] init];
    [(id<HBUDPClientDelegate>)camera client:stream didUpdateStatus:@{
        @"state": @(HBClientStreaming), @"detail": @"正在图传", @"generation": @0
    }];
    XCTAssertFalse(panel.hidden);

    [(UIButton *)GXTestView(panel, @"closeBoardControl") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [camera.view layoutIfNeeded];
    XCTAssertTrue(panel.hidden);
    XCTAssertTrue(CGRectEqualToRect(preview.frame, fullFrame));
    XCTAssertEqual(preview.image, image);
}

- (void)testCameraPresetsShareSelectionAndLockWhileStreaming {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *key = @"cameraPresetIndex";
    id saved = [defaults objectForKey:key];
    [self addTeardownBlock:^{
        if (saved) [defaults setObject:saved forKey:key];
        else [defaults removeObjectForKey:key];
    }];
    [defaults removeObjectForKey:key];
    CameraViewController *camera = [[CameraViewController alloc] init];
    [camera loadViewIfNeeded];
    UISegmentedControl *stream = (UISegmentedControl *)GXTestView(camera.view, @"streamPreset");
    UILabel *video = (UILabel *)GXTestView(camera.view, @"streamPresetEndpoint");
    XCTAssertEqual(stream.numberOfSegments, 2u);
    XCTAssertEqualObjects([stream titleForSegmentAtIndex:0], @"GX_W3200加密");
    XCTAssertEqualObjects([stream titleForSegmentAtIndex:1], @"GX_W3200非加密");
    UILabel *version = (UILabel *)GXTestView(camera.view, @"appVersion");
    XCTAssertEqualObjects(version.text, ([NSString stringWithFormat:@"App V%@ (%@)",
        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"]]));
    XCTAssertEqual(stream.selectedSegmentIndex, 0);
    XCTAssertTrue([video.text containsString:@"192.168.32.1"]);
    XCTAssertTrue([video.text containsString:@"8801"] && [video.text containsString:@"1235"]);
    stream.selectedSegmentIndex = 1;
    [stream sendActionsForControlEvents:UIControlEventValueChanged];
    [(UIButton *)GXTestView(camera.view, @"boardControl") sendActionsForControlEvents:UIControlEventTouchUpInside];
    UISegmentedControl *board = (UISegmentedControl *)GXTestView(camera.view, @"boardPreset");
    UILabel *control = (UILabel *)GXTestView(camera.view, @"boardPresetEndpoint");
    XCTAssertEqual(board.selectedSegmentIndex, 1);
    XCTAssertEqualObjects([board titleForSegmentAtIndex:0], @"GX_W3200加密");
    XCTAssertEqualObjects([board titleForSegmentAtIndex:1], @"GX_W3200非加密");
    XCTAssertTrue([control.text containsString:@"192.168.169.1"]);
    XCTAssertEqual([control.text componentsSeparatedByString:@"7080"].count, 3u);
    XCTAssertEqual([defaults integerForKey:key], 1);
    board.selectedSegmentIndex = 0;
    [board sendActionsForControlEvents:UIControlEventValueChanged];
    XCTAssertEqual(stream.selectedSegmentIndex, 0);
    XCTAssertTrue([video.text containsString:@"192.168.32.1"]);
    HBUDPClient *client = [[HBUDPClient alloc] init];
    [(id<HBUDPClientDelegate>)camera client:client didUpdateStatus:@{@"state": @(HBClientStreaming)}];
    XCTAssertFalse(board.enabled || stream.enabled);
    [(id<HBUDPClientDelegate>)camera client:client didUpdateStatus:@{@"state": @(HBClientDisconnected)}];
    XCTAssertTrue(board.enabled && stream.enabled);
}

- (void)testControlPageUsesInlinePrefixAndIndependentSessionWithReplyLog {
    GXCameraPresetView *preset = [[GXCameraPresetView alloc] initWithHosts:@[@"127.0.0.1", @"127.0.0.2"]
                                                               remotePort:self.server.localPort localPort:0
                                                               identifier:@"boardPreset"];
    GXBoardControlViewController *page = [[GXBoardControlViewController alloc] initWithPresetView:preset];
    page.connectionChanged = ^(BOOL connected) { [preset setSelectionEnabled:!connected]; };
    [page loadViewIfNeeded];

    for (NSString *identifier in @[@"boardSSID", @"boardQuerySSID", @"boardSetZero", @"boardSetHalf", @"boardQueryRotation",
                                   @"boardQueryBuildDate", @"boardQueryClientFlag", @"boardReboot"]) {
        XCTAssertTrue([GXTestView(page.view, identifier) isKindOfClass:UIButton.class]);
        UILabel *result = (UILabel *)GXTestView(page.view, [identifier stringByAppendingString:@"Result"]);
        if ([identifier isEqualToString:@"boardSetZero"] || [identifier isEqualToString:@"boardSetHalf"]) {
            XCTAssertNil(result);
        } else {
            XCTAssertEqualObjects(result.text, @"");
        }
        XCTAssertFalse(((UIButton *)GXTestView(page.view, identifier)).enabled);
    }
    UITextView *log = (UITextView *)GXTestView(page.view, @"boardReplyLog");
    XCTAssertEqualObjects(log.text, @"");
    UISegmentedControl *selector = (UISegmentedControl *)GXTestView(page.view, @"boardPreset");
    UIButton *connect = (UIButton *)GXTestView(page.view, @"boardConnect");
    UIButton *disconnect = (UIButton *)GXTestView(page.view, @"boardDisconnect");
    XCTAssertFalse(disconnect.enabled);
    [connect sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertFalse(selector.enabled);
    XCTAssertTrue(disconnect.enabled);

    NSString *prefix = @"GX-WiFi-";
    ((UITextField *)GXTestView(page.view, @"boardPrefixField")).text = prefix;
    [self expectCommand:0x02 payload:GXTestASCII(prefix) response:GXTestByte(0)];
    UILabel *prefixResult = (UILabel *)GXTestView(page.view, @"boardSSIDResult");
    XCTestExpectation *prefixShown = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text == %@", @"已保存 GX-WiFi-"] object:prefixResult];
    [(UIButton *)GXTestView(page.view, @"boardSSID") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, prefixShown] timeout:4];
    XCTAssertNil(page.presentedViewController);
    NSString *prefixLog = GXTestLogEntry(@"Wi-Fi 前缀 已保存 GX-WiFi-", GXTestFrame(self.sequence, 0x02, GXTestByte(0)));
    XCTAssertEqualObjects(log.text, prefixLog);

    [self expectCommand:0x01 payload:GXTestByte(1) response:GXTestByte(0)];
    NSString *setSummary = @"设置图像方向 180° 已保存";
    XCTestExpectation *setLogged = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text CONTAINS %@", setSummary] object:log];
    [(UIButton *)GXTestView(page.view, @"boardSetHalf") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, setLogged] timeout:4];
    NSString *setEntry = GXTestLogEntry(setSummary, GXTestFrame(self.sequence, 0x01, GXTestByte(0)));
    NSString *setLog = [NSString stringWithFormat:@"%@\n%@", prefixLog, setEntry];
    XCTAssertEqualObjects(log.text, setLog);

    [self expectCommand:0x00 payload:GXTestByte(1) response:GXTestByte(0)];
    UILabel *direction = (UILabel *)GXTestView(page.view, @"boardQueryRotationResult");
    XCTestExpectation *directionShown = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text == %@", @"0°"] object:direction];
    [(UIButton *)GXTestView(page.view, @"boardQueryRotation") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, directionShown] timeout:4];
    NSString *directionEntry = GXTestLogEntry(@"当前图像方向 0°", GXTestFrame(self.sequence, 0x00, GXTestByte(0)));
    NSString *directionLog = [NSString stringWithFormat:@"%@\n%@", setLog, directionEntry];
    XCTAssertEqualObjects(log.text, directionLog);

    NSString *savedPrefix = @"FPV-Drone-";
    [self expectCommand:0xa2 payload:GXTestByte(1) response:GXTestASCII(savedPrefix)];
    UILabel *currentPrefix = (UILabel *)GXTestView(page.view, @"boardQuerySSIDResult");
    XCTestExpectation *prefixQueried = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text == %@", savedPrefix] object:currentPrefix];
    [(UIButton *)GXTestView(page.view, @"boardQuerySSID") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, prefixQueried] timeout:4];
    XCTAssertEqualObjects(((UITextField *)GXTestView(page.view, @"boardPrefixField")).text, prefix);
    NSString *queryEntry = GXTestLogEntry(@"当前 Wi-Fi 前缀 FPV-Drone-", GXTestFrame(self.sequence, 0xa2, GXTestASCII(savedPrefix)));
    NSString *queryLog = [NSString stringWithFormat:@"%@\n%@", directionLog, queryEntry];
    XCTAssertEqualObjects(log.text, queryLog);

    NSString *flag = @"GX_W3200-V1.0_WL-V0.3.2";
    [self expectCommand:0x32 payload:GXTestByte(1) response:GXTestASCII(flag)];
    UILabel *flagResult = (UILabel *)GXTestView(page.view, @"boardQueryClientFlagResult");
    XCTestExpectation *flagShown = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text == %@", flag] object:flagResult];
    [(UIButton *)GXTestView(page.view, @"boardQueryClientFlag") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, flagShown] timeout:4];

    XCTAssertEqualObjects(direction.text, @"0°");
    XCTAssertEqualObjects(((UILabel *)GXTestView(page.view, @"boardQueryBuildDateResult")).text, @"");
    NSString *flagSummary = [@"客户标志 " stringByAppendingString:flag];
    NSString *flagEntry = GXTestLogEntry(flagSummary, GXTestFrame(self.sequence, 0x32, GXTestASCII(flag)));
    NSString *expectedLog = [NSString stringWithFormat:@"%@\n%@", queryLog, flagEntry];
    XCTAssertEqualObjects(log.text, expectedLog);

    self.expectedPayload = nil;
    self.received = [self expectationWithDescription:@"下载模式指令已发出"];
    UILabel *reboot = (UILabel *)GXTestView(page.view, @"boardRebootResult");
    XCTestExpectation *rebootShown = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithFormat:@"text == %@", @"指令已发送"] object:reboot];
    [(UIButton *)GXTestView(page.view, @"boardReboot") sendActionsForControlEvents:UIControlEventTouchUpInside];
    [self waitForExpectations:@[self.received, rebootShown] timeout:4];
    XCTAssertEqualObjects(log.text, expectedLog);
    [disconnect sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue(selector.enabled);
    XCTAssertTrue(connect.enabled);
    XCTAssertFalse(((UIButton *)GXTestView(page.view, @"boardQueryRotation")).enabled);
}

- (void)udpSocket:(GCDAsyncUdpSocket *)socket didReceiveData:(NSData *)data
      fromAddress:(NSData *)address withFilterContext:(id)filterContext {
    (void)filterContext;
    if (self.txFrame && data.length >= 4 && ((const uint8_t *)data.bytes)[3] == 0x99) {
        XCTAssertEqualObjects(data, self.txFrame);
        XCTAssertEqual([GCDAsyncUdpSocket portFromAddress:address], self.client.localPort);
        [self.txReceived fulfill];
        return;
    }
    if (self.vehicleSender && [data isEqualToData:GXTestASCII(@"GX_C_UartRx==1\n")]) {
        [self.vehicleSubscribed fulfill];
        self.vehicleSubscribed = nil;
        return;
    }
    if (self.vehicleSender && [data isEqualToData:GXTestASCII(@"GX_C_UartRx==0\n")]) return;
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

    if (self.vehicleSender) {
        self.vehicleTestAddress = address;
        NSData *raw = GXTestFrame(self.sequence, self.expectedCommand, GXTestByte(1));
        [self.vehicleSender sendData:raw toAddress:address withTimeout:1 tag:0];
        return;
    }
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
        if (self.expectedCommand == 0xa2) {
            NSArray<NSData *> *invalidPrefixes = @[GXTestByte(0x80), GXTestByte(0), GXTestASCII(@"abcdefghijklmnopqrstuvwxyz-")];
            for (NSData *prefix in invalidPrefixes) {
                [socket sendData:GXTestFrame(self.sequence, 0xa2, prefix) toAddress:address withTimeout:1 tag:0];
            }
        }
    }

    NSData *reply = GXTestFrame(self.sequence, self.expectedCommand, self.responsePayload);
    [socket sendData:reply toAddress:address withTimeout:1 tag:0];
}
@end
