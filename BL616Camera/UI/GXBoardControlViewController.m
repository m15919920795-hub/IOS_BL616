#import "GXBoardControlViewController.h"
#import "GXBoardControlClient.h"
#import "GXControlCodec.h"
#import "GXCameraPresetView.h"

typedef NS_ENUM(NSInteger, GXBoardAction) {
    GXBoardActionSSID,
    GXBoardActionQuerySSID,
    GXBoardActionSetZero,
    GXBoardActionSetHalf,
    GXBoardActionQueryRotation,
    GXBoardActionQueryBuildDate,
    GXBoardActionQueryClientFlag,
    GXBoardActionReboot,
    GXBoardActionCount,
};

static const NSUInteger GXBoardReplyLogLimit = 200;
static const NSTimeInterval GXVehicleTXInterval = 0.070;
static const NSUInteger GXBoardVehicleRXPreviewBytes = 48;
static const NSTimeInterval GXBoardVehicleRXDisplayInterval = 0.25;

static NSString *GXBoardHex(NSData *data, NSUInteger limit) {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = MIN(data.length, limit);
    NSMutableString *hex = [NSMutableString stringWithCapacity:length * 3];
    for (NSUInteger index = 0; index < length; index++) {
        if (index > 0) [hex appendString:@" "];
        [hex appendFormat:@"%02X", (unsigned)bytes[index]];
    }
    if (length < data.length) [hex appendString:@" …"];
    return hex;
}

@interface GXBoardControlViewController () <UITextFieldDelegate>
@end

@implementation GXBoardControlViewController {
    GXCameraPresetView *_preset;
    GXBoardControlClient *_client;
    UITextField *_prefixField;
    UIButton *_connect, *_disconnect;
    UILabel *_connectionStatus, *_operationStatus;
    NSMutableArray<UIButton *> *_buttons;
    NSMutableDictionary<NSNumber *, UILabel *> *_results;
    NSNumber *_activeAction;
    UITextView *_replyLog;
    NSMutableArray<NSString *> *_replies;
    UITextField *_vehicleTXField;
    UIButton *_vehicleTXOnce, *_vehicleTXToggle;
    UILabel *_vehicleTXStatus;
    NSTimer *_vehicleTXTimer;
    BOOL _vehicleTXPending;
    NSUInteger _vehicleTXCount;
    UISwitch *_vehicleRXSwitch;
    UILabel *_vehicleRXStatus;
    NSData *_latestVehicleRX;
    NSUInteger _vehicleRXBytes;
    NSTimeInterval _vehicleRXDisplayedAt;
}

- (instancetype)initWithPresetView:(GXCameraPresetView *)presetView {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _preset = presetView;
        _client = [[GXBoardControlClient alloc] init];
        _replies = [NSMutableArray array];
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    }
    return self;
}

- (void)dealloc {
    [_vehicleTXTimer invalidate];
}

- (void)loadView {
    UIView *panel = [[UIView alloc] init];
    // 透明度只应用在面板背景，避免降低文字和按钮的对比度。
    panel.opaque = NO;
    panel.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.72];
    panel.layer.cornerRadius = 18;
    panel.clipsToBounds = YES;
    panel.accessibilityIdentifier = @"boardControlPage";
    self.view = panel;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    UIView *content = self.view;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"摄像板控制";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    title.adjustsFontForContentSizeCategory = YES;
    title.accessibilityTraits |= UIAccessibilityTraitHeader;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *closeStyle = [UIButtonConfiguration plainButtonConfiguration];
    closeStyle.image = [UIImage systemImageNamed:@"xmark"];
    close.configuration = closeStyle;
    close.tintColor = UIColor.whiteColor;
    close.accessibilityIdentifier = @"closeBoardControl";
    close.accessibilityLabel = @"收起摄像板控制";
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [close.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [close.widthAnchor constraintEqualToConstant:44].active = YES;

    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[title, close]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 16;

    UIScrollView *actionScroll = [[UIScrollView alloc] init];
    actionScroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    actionScroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    UIStackView *actions = [[UIStackView alloc] init];
    actions.axis = UILayoutConstraintAxisVertical;
    actions.spacing = 8;
    actions.translatesAutoresizingMaskIntoConstraints = NO;
    [actionScroll addSubview:actions];

    _buttons = [NSMutableArray arrayWithCapacity:GXBoardActionCount];
    _results = [NSMutableDictionary dictionary];
    [self addConnectionControlsToStack:actions];

    UIButton *zero = [self boardButtonWithTitle:@"设置方向 0°" identifier:@"boardSetZero" action:GXBoardActionSetZero];
    UIButton *half = [self boardButtonWithTitle:@"设置方向 180°" identifier:@"boardSetHalf" action:GXBoardActionSetHalf];
    [actions addArrangedSubview:[self pairWithFirst:zero second:half]];
    [self addAction:GXBoardActionQueryRotation title:@"查询图像方向" identifier:@"boardQueryRotation" toStack:actions];

    _operationStatus = [self statusLabelWithText:@""];
    _operationStatus.hidden = YES;
    [actions addArrangedSubview:_operationStatus];

    _prefixField = [self fieldWithText:@"" label:@"Wi-Fi 前缀" identifier:@"boardPrefixField"];
    _prefixField.placeholder = @"Wi-Fi 前缀，如 GX-WiFi-";
    UIButton *savePrefix = [self boardButtonWithTitle:@"保存前缀" identifier:@"boardSSID" action:GXBoardActionSSID];
    [savePrefix setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *ssid = [[UIStackView alloc] initWithArrangedSubviews:@[_prefixField, savePrefix]];
    ssid.alignment = UIStackViewAlignmentCenter;
    ssid.spacing = 8;
    [actions addArrangedSubview:ssid];
    UILabel *prefixResult = [self resultForAction:GXBoardActionSSID title:@"Wi-Fi 前缀" identifier:@"boardSSID"];
    [actions addArrangedSubview:prefixResult];

    [self addAction:GXBoardActionQuerySSID title:@"获取 Wi-Fi 前缀" identifier:@"boardQuerySSID" toStack:actions];
    [self addVehicleTXControlsToStack:actions];
    [self addVehicleRXControlsToStack:actions];
    [self addAction:GXBoardActionQueryBuildDate title:@"查询编译时间" identifier:@"boardQueryBuildDate" toStack:actions];
    [self addAction:GXBoardActionQueryClientFlag title:@"查询客户标志" identifier:@"boardQueryClientFlag" toStack:actions];
    [self addAction:GXBoardActionReboot title:@"进入串口下载模式" identifier:@"boardReboot" toStack:actions];
    [self updateControls];
    [self updateVehicleRXStatus];

    UILabel *logTitle = [[UILabel alloc] init];
    logTitle.text = @"UDP 回包日志";
    logTitle.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    logTitle.adjustsFontForContentSizeCategory = YES;
    logTitle.accessibilityTraits |= UIAccessibilityTraitHeader;

    _replyLog = [[UITextView alloc] init];
    _replyLog.accessibilityIdentifier = @"boardReplyLog";
    _replyLog.accessibilityLabel = @"UDP 回包日志";
    _replyLog.editable = NO;
    _replyLog.text = @"";
    _replyLog.opaque = NO;
    _replyLog.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.28];
    _replyLog.layer.cornerRadius = 12;
    _replyLog.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
    _replyLog.font = [UIFontMetrics.defaultMetrics scaledFontForFont:[UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular]];
    _replyLog.adjustsFontForContentSizeCategory = YES;

    UIStackView *log = [[UIStackView alloc] initWithArrangedSubviews:@[logTitle, _replyLog]];
    log.axis = UILayoutConstraintAxisVertical;
    log.spacing = 8;

    UIStackView *body = [[UIStackView alloc] initWithArrangedSubviews:@[actionScroll, log]];
    body.spacing = 16;

    UIStackView *page = [[UIStackView alloc] initWithArrangedSubviews:@[header, body]];
    page.axis = UILayoutConstraintAxisVertical;
    page.spacing = 8;
    page.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:page];

    [NSLayoutConstraint activateConstraints:@[
        [page.topAnchor constraintEqualToAnchor:content.topAnchor constant:8],
        [page.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8],
        [page.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [page.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [actionScroll.widthAnchor constraintEqualToAnchor:body.widthAnchor multiplier:0.58],
        [actions.topAnchor constraintEqualToAnchor:actionScroll.contentLayoutGuide.topAnchor],
        [actions.bottomAnchor constraintEqualToAnchor:actionScroll.contentLayoutGuide.bottomAnchor],
        [actions.leadingAnchor constraintEqualToAnchor:actionScroll.contentLayoutGuide.leadingAnchor],
        [actions.trailingAnchor constraintEqualToAnchor:actionScroll.contentLayoutGuide.trailingAnchor],
        [actions.widthAnchor constraintEqualToAnchor:actionScroll.frameLayoutGuide.widthAnchor]
    ]];
}

- (void)setPanelVisible:(BOOL)visible {
    self.view.hidden = !visible;
    if (visible) [self updateVehicleRXStatus];
    else [self stopVehicleTX];
}

- (UILabel *)statusLabelWithText:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    label.adjustsFontForContentSizeCategory = YES;
    label.numberOfLines = 0;
    label.lineBreakMode = NSLineBreakByCharWrapping;
    return label;
}

- (UITextField *)fieldWithText:(NSString *)text label:(NSString *)label identifier:(NSString *)identifier {
    UITextField *field = [[UITextField alloc] init];
    field.text = text;
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.accessibilityLabel = label;
    field.accessibilityIdentifier = identifier;
    field.delegate = self;
    field.returnKeyType = UIReturnKeyDone;
    return field;
}

- (BOOL)textFieldShouldReturn:(UITextField *)field {
    [field resignFirstResponder];
    return YES;
}

- (UIStackView *)pairWithFirst:(UIView *)first second:(UIView *)second {
    UIStackView *pair = [[UIStackView alloc] initWithArrangedSubviews:@[first, second]];
    pair.distribution = UIStackViewDistributionFillEqually;
    pair.spacing = 8;
    return pair;
}

- (UIButton *)buttonWithTitle:(NSString *)title identifier:(NSString *)identifier selector:(SEL)selector {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *style = [UIButtonConfiguration tintedButtonConfiguration];
    style.title = title;
    style.titleLineBreakMode = NSLineBreakByWordWrapping;
    button.configuration = style;
    button.accessibilityIdentifier = identifier;
    [button addTarget:self action:selector forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    return button;
}

- (void)addConnectionControlsToStack:(UIStackView *)stack {
    [stack addArrangedSubview:_preset];
    _connect = [self buttonWithTitle:@"连接" identifier:@"boardConnect" selector:@selector(connectTapped)];
    _disconnect = [self buttonWithTitle:@"断开" identifier:@"boardDisconnect" selector:@selector(disconnectControl)];
    _connectionStatus = [self statusLabelWithText:@"控制未连接"];
    _connectionStatus.accessibilityIdentifier = @"boardConnectionStatus";

    [stack addArrangedSubview:_connect];

    UIStackView *statusRow = [[UIStackView alloc] initWithArrangedSubviews:@[_connectionStatus, _disconnect]];
    statusRow.alignment = UIStackViewAlignmentCenter;
    statusRow.spacing = 8;
    [_disconnect setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_disconnect setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [stack addArrangedSubview:statusRow];

    __weak GXBoardControlViewController *weakSelf = self;
    _client.connectionErrorHandler = ^(NSError *error) {
        [weakSelf showConnectionStatus:error.localizedDescription];
    };
}

- (void)addVehicleTXControlsToStack:(UIStackView *)stack {
    UILabel *title = [self statusLabelWithText:@"串口 TX · UDP 7080 · 1～128 字节"];
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    [stack addArrangedSubview:title];

    _vehicleTXField = [self fieldWithText:@"11 22 33 44 55" label:@"串口 TX 十六进制数据" identifier:@"boardTXHex"];
    _vehicleTXField.placeholder = @"只填串口数据，自动添加协议头和校验";
    _vehicleTXField.keyboardType = UIKeyboardTypeASCIICapable;
    _vehicleTXField.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightRegular];
    _vehicleTXField.clearButtonMode = UITextFieldViewModeWhileEditing;
    [_vehicleTXField setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [stack addArrangedSubview:_vehicleTXField];

    _vehicleTXOnce = [self buttonWithTitle:@"发送一次" identifier:@"boardTXOnce" selector:@selector(sendVehicleTXOnce)];
    _vehicleTXToggle = [self buttonWithTitle:@"连发 70 ms" identifier:@"boardTXToggle" selector:@selector(toggleVehicleTX)];
    [stack addArrangedSubview:[self pairWithFirst:_vehicleTXOnce second:_vehicleTXToggle]];
    _vehicleTXStatus = [self statusLabelWithText:@"自动添加 CC 5A 00 99 和校验，设备无回包"];
    _vehicleTXStatus.accessibilityIdentifier = @"boardTXStatus";
    [stack addArrangedSubview:_vehicleTXStatus];
}

- (void)updateVehicleTXControls {
    BOOL sending = _vehicleTXTimer != nil;
    BOOL ready = _client.isConnected && !_vehicleTXPending;
    _vehicleTXField.enabled = !sending && !_vehicleTXPending;
    _vehicleTXOnce.enabled = ready && !sending;
    _vehicleTXToggle.enabled = sending || ready;
    UIButtonConfiguration *style = _vehicleTXToggle.configuration;
    style.title = sending ? @"停止连发" : @"连发 70 ms";
    style.baseForegroundColor = sending ? UIColor.systemRedColor : self.view.tintColor;
    _vehicleTXToggle.configuration = style;
}

- (void)stopVehicleTX {
    if (!_vehicleTXTimer) return;
    [_vehicleTXTimer invalidate];
    _vehicleTXTimer = nil;
    _vehicleTXStatus.text = [NSString stringWithFormat:@"已停止 · 本机已发 %lu 包", (unsigned long)_vehicleTXCount];
    [self updateVehicleTXControls];
}

- (void)sendVehicleTXPayload:(NSData *)payload {
    // 上一包还在排队时跳过当前时刻，不补发过期数据。
    if (_vehicleTXPending || !_client.isConnected) return;
    _vehicleTXPending = YES;
    if (!_vehicleTXTimer) [self updateVehicleTXControls];
    __weak GXBoardControlViewController *weakSelf = self;
    [_client sendVehicleTX:payload completion:^(NSError *error) {
        GXBoardControlViewController *page = weakSelf;
        if (!page) return;
        page->_vehicleTXPending = NO;
        if (error) {
            [page stopVehicleTX];
            page->_vehicleTXStatus.text = error.localizedDescription;
        } else {
            page->_vehicleTXCount++;
            page->_vehicleTXStatus.text = [NSString stringWithFormat:@"本机已发 %lu 包 · 每包 %lu 字节 · 无回包",
                (unsigned long)page->_vehicleTXCount, (unsigned long)payload.length];
        }
        if (!page->_vehicleTXTimer) [page updateVehicleTXControls];
    }];
}

- (void)startVehicleTXRepeating:(BOOL)repeating {
    [self.view endEditing:YES];
    if (!_client.isConnected || _vehicleTXPending || _vehicleTXTimer) return;
    NSData *hex = [_vehicleTXField.text dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t bytes[GXVehicleTXMaxBytes];
    size_t length = GXVehicleTXParseHex(hex.bytes, hex.length, bytes);
    if (!length) {
        _vehicleTXStatus.text = @"请输入 1～128 字节 HEX，每字节两位，可用空格分隔。";
        return;
    }
    NSData *payload = [NSData dataWithBytes:bytes length:length];
    _vehicleTXCount = 0;
    if (repeating) {
        __weak GXBoardControlViewController *weakSelf = self;
        _vehicleTXTimer = [NSTimer timerWithTimeInterval:GXVehicleTXInterval repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            [weakSelf sendVehicleTXPayload:payload];
        }];
        [NSRunLoop.mainRunLoop addTimer:_vehicleTXTimer forMode:NSRunLoopCommonModes];
        [self updateVehicleTXControls];
    }
    [self sendVehicleTXPayload:payload];
}

- (void)sendVehicleTXOnce {
    [self startVehicleTXRepeating:NO];
}

- (void)toggleVehicleTX {
    if (_vehicleTXTimer) [self stopVehicleTX];
    else [self startVehicleTXRepeating:YES];
}

- (void)addVehicleRXControlsToStack:(UIStackView *)stack {
    UILabel *label = [self statusLabelWithText:@"串口 RX"];
    _vehicleRXSwitch = [[UISwitch alloc] init];
    _vehicleRXSwitch.accessibilityIdentifier = @"boardVehicleRXSwitch";
    _vehicleRXSwitch.accessibilityLabel = label.text;
    [_vehicleRXSwitch addTarget:self action:@selector(vehicleRXToggled) forControlEvents:UIControlEventValueChanged];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, _vehicleRXSwitch]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8;
    [stack addArrangedSubview:row];

    _vehicleRXStatus = [self statusLabelWithText:@""];
    _vehicleRXStatus.accessibilityIdentifier = @"boardVehicleRXStatus";
    [stack addArrangedSubview:_vehicleRXStatus];

    __weak GXBoardControlViewController *weakSelf = self;
    _client.vehicleRXHandler = ^(NSData *data) {
        [weakSelf receiveVehicleRX:data];
    };
}

- (void)vehicleRXToggled {
    _client.vehicleRXEnabled = _vehicleRXSwitch.isOn;
    _vehicleRXBytes = 0;
    _latestVehicleRX = nil;
    _vehicleRXDisplayedAt = 0;
    [self updateVehicleRXStatus];
}

- (void)receiveVehicleRX:(NSData *)data {
    _vehicleRXBytes += data.length;
    _latestVehicleRX = data;
    // 返回预览后仍然接收，隐藏的控制页只累计字节数和最近一包。
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (self.viewIfLoaded.window && !self.view.hidden && now - _vehicleRXDisplayedAt >= GXBoardVehicleRXDisplayInterval) {
        [self updateVehicleRXStatus];
    }
}

- (void)updateVehicleRXStatus {
    _vehicleRXSwitch.enabled = _client.canEnableVehicleRX;
    _vehicleRXSwitch.on = _client.isVehicleRXEnabled;
    if (!_vehicleRXSwitch.enabled) {
        _vehicleRXStatus.text = _client.isConnected ? @"串口 RX 使用本地端口 7080" : @"";
    } else if (!_vehicleRXSwitch.isOn) {
        _vehicleRXStatus.text = @"";
    } else if (!_latestVehicleRX) {
        _vehicleRXStatus.text = @"等待小车串口数据";
    } else {
        _vehicleRXStatus.text = [NSString stringWithFormat:@"累计 %lu 字节 · 最近 %lu 字节\n%@",
            (unsigned long)_vehicleRXBytes, (unsigned long)_latestVehicleRX.length,
            GXBoardHex(_latestVehicleRX, GXBoardVehicleRXPreviewBytes)];
        _vehicleRXDisplayedAt = NSProcessInfo.processInfo.systemUptime;
    }
    _vehicleRXStatus.hidden = _vehicleRXStatus.text.length == 0;
}

- (UIButton *)boardButtonWithTitle:(NSString *)title identifier:(NSString *)identifier action:(GXBoardAction)action {
    UIButton *button = [self buttonWithTitle:title identifier:identifier selector:@selector(actionTapped:)];
    if (action == GXBoardActionReboot) {
        UIButtonConfiguration *style = button.configuration;
        style.baseForegroundColor = UIColor.systemRedColor;
        button.configuration = style;
    }
    button.tag = action;
    [_buttons addObject:button];
    return button;
}

- (UILabel *)resultForAction:(GXBoardAction)action title:(NSString *)title identifier:(NSString *)identifier {
    UILabel *result = [self statusLabelWithText:@""];
    result.accessibilityIdentifier = [identifier stringByAppendingString:@"Result"];
    result.accessibilityLabel = [title stringByAppendingString:@"结果"];
    _results[@(action)] = result;
    return result;
}

- (void)addAction:(GXBoardAction)action title:(NSString *)title identifier:(NSString *)identifier
          toStack:(UIStackView *)stack {
    UIButton *button = [self boardButtonWithTitle:title identifier:identifier action:action];
    UILabel *result = [self resultForAction:action title:title identifier:identifier];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[button, result]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    [button.widthAnchor constraintEqualToAnchor:row.widthAnchor multiplier:0.51].active = YES;
    [stack addArrangedSubview:row];
}

- (void)clearDeviceResults {
    // 切换组合后不再显示上一台设备的查询结果、串口数据和待写入前缀。
    [_replies removeAllObjects];
    _replyLog.text = @"";
    _prefixField.text = @"";
    [self stopVehicleTX];
    _vehicleTXField.text = @"11 22 33 44 55";
    _vehicleTXStatus.text = @"自动添加 CC 5A 00 99 和校验，设备无回包";
    _operationStatus.hidden = YES;
    for (UILabel *result in _results.allValues) {
        result.text = @"";
        result.accessibilityValue = nil;
    }
    _vehicleRXBytes = 0;
    _latestVehicleRX = nil;
    _vehicleRXDisplayedAt = 0;
    _connectionStatus.text = @"控制未连接";
    [self updateVehicleRXStatus];
}

- (void)connectTapped {
    [self.view endEditing:YES];
    NSError *error = nil;
    if (![_client connectToHost:_preset.host remotePort:_preset.remotePort localPort:_preset.localPort error:&error]) {
        [self showConnectionStatus:error.localizedDescription ?: @"无法建立 UDP 控制连接。"];
        return;
    }
    _operationStatus.hidden = YES;
    [self showConnectionStatus:[NSString stringWithFormat:@"UDP 就绪 · 本地端口 %u", (unsigned)_client.localPort]];
}

- (void)closeTapped {
    if (self.closeHandler) self.closeHandler();
}

- (void)disconnectControl {
    [_client disconnect];
    if (_activeAction) [self showResult:@"已取消"];
    [self showConnectionStatus:@"控制未连接"];
}

- (void)showConnectionStatus:(NSString *)text {
    _connectionStatus.text = text;
    if (self.connectionChanged) self.connectionChanged(_client.isConnected);
    [self updateControls];
    [self updateVehicleRXStatus];
}

- (void)updateControls {
    BOOL connected = _client.isConnected;
    if (!connected) {
        _vehicleTXPending = NO;
        [self stopVehicleTX];
    }
    [self updateVehicleTXControls];
    _connect.enabled = !connected;
    _connect.hidden = connected;
    _disconnect.hidden = !connected;
    _disconnect.enabled = connected;
    BOOL canSend = connected && !_activeAction;
    _prefixField.enabled = canSend;
    for (UIButton *button in _buttons) button.enabled = canSend;
}

- (void)showResult:(NSString *)text {
    UILabel *result = _results[_activeAction];
    result.text = text;
    result.accessibilityValue = text;
    _activeAction = nil;
    [self updateControls];
}

- (void)appendReply:(NSString *)summary datagram:(NSData *)datagram {
    // 直接使用校验过的接收缓冲区，保留帧头、序号、长度以及原校验码。
    NSString *hex = GXBoardHex(datagram, datagram.length);

    if (_replies.count == GXBoardReplyLogLimit) [_replies removeObjectAtIndex:0];
    [_replies addObject:[NSString stringWithFormat:@"%@\n%@", summary, hex]];
    _replyLog.text = [_replies componentsJoinedByString:@"\n"];
    [_replyLog scrollRangeToVisible:NSMakeRange(_replyLog.text.length - 1, 1)];
}

// 查询回包直接提供结果，设置回包确认应用后显示对应的目标值。
- (GXBoardControlCompletion)beginAction:(GXBoardAction)action okValue:(NSString *)okValue
                               logLabel:(NSString *)logLabel {
    _activeAction = @(action);
    UILabel *result = _results[_activeAction];
    result.text = action == GXBoardActionReboot ? @"正在发送…" : @"等待回包…";
    result.accessibilityValue = result.text;
    _operationStatus.hidden = YES;
    [self updateControls];

    __weak GXBoardControlViewController *weakSelf = self;
    return ^(NSString *value, NSData *replyDatagram, NSError *error) {
        GXBoardControlViewController *page = weakSelf;
        if (!page) return;
        NSString *result = error ? error.localizedDescription : (value ?: okValue);
        [page showResult:result];
        if (logLabel && replyDatagram) {
            NSString *summary = [NSString stringWithFormat:@"%@ %@", logLabel, result];
            [page appendReply:summary datagram:replyDatagram];
        } else if (error && !page->_results[@(action)]) {
            page->_operationStatus.text = result;
            page->_operationStatus.hidden = NO;
        }
    };
}

- (void)actionTapped:(UIButton *)sender {
    if (!_client.isConnected || _activeAction) return;
    [self.view endEditing:YES];
    switch ((GXBoardAction)sender.tag) {
        case GXBoardActionSSID:
            [self saveSSIDPrefix:_prefixField.text ?: @""];
            break;
        case GXBoardActionQuerySSID:
            [_client querySSIDPrefixWithCompletion:
                [self beginAction:GXBoardActionQuerySSID okValue:@"" logLabel:@"当前 Wi-Fi 前缀"]];
            break;
        case GXBoardActionSetZero:
        case GXBoardActionSetHalf: {
            BOOL rotated = sender.tag == GXBoardActionSetHalf;
            NSString *direction = rotated ? @"180° 已保存" : @"0° 已保存";
            [_client setRotated180:rotated completion:
                [self beginAction:(GXBoardAction)sender.tag okValue:direction logLabel:@"设置图像方向"]];
            break;
        }
        case GXBoardActionQueryRotation:
            [_client queryRotationWithCompletion:
                [self beginAction:GXBoardActionQueryRotation okValue:@"" logLabel:@"当前图像方向"]];
            break;
        case GXBoardActionQueryBuildDate:
            [_client queryBuildDateWithCompletion:
                [self beginAction:GXBoardActionQueryBuildDate okValue:@"" logLabel:@"固件编译时间"]];
            break;
        case GXBoardActionQueryClientFlag:
            [_client queryClientFlagWithCompletion:
                [self beginAction:GXBoardActionQueryClientFlag okValue:@"" logLabel:@"客户标志"]];
            break;
        case GXBoardActionReboot:
            [_client rebootToUARTWithCompletion:
                [self beginAction:GXBoardActionReboot okValue:@"指令已发送" logLabel:nil]];
            break;
        case GXBoardActionCount:
            break;
    }
}

- (void)saveSSIDPrefix:(NSString *)prefix {
    [_client setSSIDPrefix:prefix completion:
        [self beginAction:GXBoardActionSSID okValue:[@"已保存 " stringByAppendingString:prefix] logLabel:@"Wi-Fi 前缀"]];
}
@end
