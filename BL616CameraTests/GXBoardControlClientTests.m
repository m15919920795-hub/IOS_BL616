#import <XCTest/XCTest.h>
#import "GXBoardControlClient.h"
@import CocoaAsyncSocket;

@interface GXBoardControlClientTests : XCTestCase <GCDAsyncSocketDelegate>
@property(nonatomic, strong) GXBoardControlClient *client;
@property(nonatomic, strong) GCDAsyncSocket *listener;
@property(nonatomic, strong) GCDAsyncSocket *peer;
@property(nonatomic, strong) XCTestExpectation *received;
@property(nonatomic, copy) NSString *expectedRequest;
@property(nonatomic, copy) NSArray<NSString *> *replyParts;
@end

@implementation GXBoardControlClientTests
- (void)setUp {
    [super setUp];
    self.client = [[GXBoardControlClient alloc] init];
    self.listener = [[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:dispatch_get_main_queue()];
    NSError *error = nil;
    XCTAssertTrue([self.listener acceptOnInterface:@"127.0.0.1" port:0 error:&error], @"%@", error);
}

- (void)tearDown {
    [self.client cancel];
    self.peer.delegate = nil;
    [self.peer disconnect];
    self.listener.delegate = nil;
    [self.listener disconnect];
    [super tearDown];
}

- (void)expectRequest:(NSString *)request withReplyParts:(NSArray<NSString *> *)parts {
    self.received = [self expectationWithDescription:@"摄像板收到完整指令"];
    self.expectedRequest = request;
    self.replyParts = parts;
}

- (void)testSSIDPrefixWithUTF8AndSplitReply {
    NSString *prefix = @"车车车车车车车车A";
    [self expectRequest:[NSString stringWithFormat:@"GX_C_Ssid==%@\n", prefix]
         withReplyParts:@[@"GX_A_Ssid==", @"OK\r", @"\n"]];
    XCTestExpectation *reply = [self expectationWithDescription:@"收到 SSID OK"];
    [self.client setSSIDPrefix:prefix host:@"127.0.0.1" port:self.listener.localPort
                   completion:^(NSString *line, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(line, @"GX_A_Ssid==OK");
        [reply fulfill];
    }];
    [self waitForExpectations:@[self.received, reply] timeout:4];
}

- (void)testRejectsInvalidSSIDPrefixesLocally {
    unichar zero = 0;
    NSString *nullChar = [NSString stringWithCharacters:&zero length:1];
    for (NSString *prefix in @[@"", @"车车车车车车车车车", @"Car\n01", @"Car\r01", nullChar]) {
        __block BOOL called = NO;
        [self.client setSSIDPrefix:prefix host:@"127.0.0.1" port:self.listener.localPort
                       completion:^(NSString *line, NSError *error) {
            XCTAssertNil(line);
            XCTAssertNotNil(error);
            called = YES;
        }];
        XCTAssertTrue(called);
    }
}

- (void)testRotate180AndThenRestoreZero {
    for (NSNumber *rotated in @[@YES, @NO]) {
        NSString *angle = rotated.boolValue ? @"180" : @"0";
        [self expectRequest:[NSString stringWithFormat:@"GX_C_Rotate==%@\n", angle]
             withReplyParts:@[@"GX_A_Rotate==OK\n"]];
        XCTestExpectation *reply = [self expectationWithDescription:@"收到方向设置 OK"];
        [self.client setRotated180:rotated.boolValue host:@"127.0.0.1" port:self.listener.localPort
                       completion:^(NSString *line, NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqualObjects(line, @"GX_A_Rotate==OK");
            [reply fulfill];
        }];
        [self waitForExpectations:@[self.received, reply] timeout:4];
    }
}

- (void)testDeliversBoardERR {
    [self expectRequest:@"GX_C_Rotate==180\n" withReplyParts:@[@"GX_A_Rotate==ERR\n"]];
    XCTestExpectation *reply = [self expectationWithDescription:@"收到设备 ERR"];
    [self.client setRotated180:YES host:@"127.0.0.1" port:self.listener.localPort
                   completion:^(NSString *line, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects(line, @"GX_A_Rotate==ERR");
        [reply fulfill];
    }];
    [self waitForExpectations:@[self.received, reply] timeout:4];
}

- (void)testRejectsReplyForDifferentCommand {
    [self expectRequest:@"GX_C_Rotate==0\n" withReplyParts:@[@"GX_A_Ssid==OK\n"]];
    XCTestExpectation *reply = [self expectationWithDescription:@"拒绝不匹配的回复"];
    [self.client setRotated180:NO host:@"127.0.0.1" port:self.listener.localPort
                   completion:^(NSString *line, NSError *error) {
        XCTAssertNil(line);
        XCTAssertNotNil(error);
        [reply fulfill];
    }];
    [self waitForExpectations:@[self.received, reply] timeout:4];
}

- (void)testRebootFinishesWithoutDeviceReply {
    [self expectRequest:@"GX_C_RebootUart\n" withReplyParts:@[]];
    XCTestExpectation *sent = [self expectationWithDescription:@"下载模式指令已发出"];
    [self.client rebootToUARTAtHost:@"127.0.0.1" port:self.listener.localPort
                        completion:^(NSString *line, NSError *error) {
        XCTAssertNil(line);
        XCTAssertNil(error);
        [sent fulfill];
    }];
    [self waitForExpectations:@[self.received, sent] timeout:4];
}

- (void)socket:(GCDAsyncSocket *)listener didAcceptNewSocket:(GCDAsyncSocket *)peer {
    (void)listener;
    self.peer = peer;
    peer.delegate = self;
    [peer readDataToData:GCDAsyncSocket.LFData withTimeout:2 maxLength:38 tag:0];
}

- (void)socket:(GCDAsyncSocket *)peer didReadData:(NSData *)data withTag:(long)tag {
    (void)tag;
    XCTAssertEqualObjects(data, [self.expectedRequest dataUsingEncoding:NSUTF8StringEncoding]);
    [self.received fulfill];
    for (NSUInteger index = 0; index < self.replyParts.count; index++) {
        NSData *part = [self.replyParts[index] dataUsingEncoding:NSUTF8StringEncoding];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)index * 40 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            [peer writeData:part withTimeout:2 tag:0];
        });
    }
}
@end
