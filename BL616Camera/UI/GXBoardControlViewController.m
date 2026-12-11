#import "GXBoardControlViewController.h"
#import "GXBoardControlClient.h"

typedef NS_ENUM(NSInteger, GXBoardAction) {
    GXBoardActionSSID,
    GXBoardActionSetZero,
    GXBoardActionSetHalf,
    GXBoardActionQueryRotation,
    GXBoardActionQueryBuildDate,
    GXBoardActionQueryClientFlag,
    GXBoardActionReboot,
    GXBoardActionCount,
};

static const NSUInteger GXBoardReplyLogLimit = 200;
static NSString * const GXBoardHostKey = @"boardControlHost";
static NSString * const GXBoardRemotePortKey = @"boardControlRemotePort";
static NSString * const GXBoardLocalPortKey = @"boardControlLocalPort";

@interface GXBoardControlViewController () <UITextFieldDelegate>
@end

@implementation GXBoardControlViewController {
    NSString *_defaultHost, *_replyHost;
    uint16_t _replyPort;
    uint16_t _defaultPort;
    GXBoardControlClient *_client;
    UITextField *_deviceIP, *_devicePort, *_localPort, *_prefixField;
    UIButton *_connect, *_disconnect;
    UILabel *_connectionStatus, *_operationStatus;
    NSMutableArray<UIButton *> *_buttons;
    NSMutableDictionary<NSNumber *, UILabel *> *_results;
    NSNumber *_activeAction;
    UITextView *_replyLog;
    NSMutableArray<NSString *> *_replies;
}

- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _defaultHost = [host copy];
        _defaultPort = port;
        _client = [[GXBoardControlClient alloc] init];
        _replies = [NSMutableArray array];
        self.modalPresentationStyle = UIModalPresentationFullScreen;
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    }
    return self;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    UIInterfaceOrientation current = self.presentingViewController.view.window.windowScene.interfaceOrientation;
    return current == UIInterfaceOrientationLandscapeLeft ? current : UIInterfaceOrientationLandscapeRight;
}
- (BOOL)prefersStatusBarHidden { return YES; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.accessibilityIdentifier = @"boardControlPage";

    UILabel *title = [[UILabel alloc] init];
    title.text = @"摄像板控制";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    title.adjustsFontForContentSizeCategory = YES;
    title.accessibilityTraits |= UIAccessibilityTraitHeader;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *closeStyle = [UIButtonConfiguration tintedButtonConfiguration];
    closeStyle.title = @"返回图传";
    close.configuration = closeStyle;
    close.accessibilityIdentifier = @"closeBoardControl";
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [close.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[title, close]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 16;

    UIScrollView *actionScroll = [[UIScrollView alloc] init];
    actionScroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    UIStackView *actions = [[UIStackView alloc] init];
    actions.axis = UILayoutConstraintAxisVertical;
    actions.spacing = 8;
    actions.translatesAutoresizingMaskIntoConstraints = NO;
    [actionScroll addSubview:actions];

    _buttons = [NSMutableArray arrayWithCapacity:GXBoardActionCount];
    _results = [NSMutableDictionary dictionary];
    [self addConnectionControlsToStack:actions];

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

    UIButton *zero = [self boardButtonWithTitle:@"设置方向 0°" identifier:@"boardSetZero" action:GXBoardActionSetZero];
    UIButton *half = [self boardButtonWithTitle:@"设置方向 180°" identifier:@"boardSetHalf" action:GXBoardActionSetHalf];
    [actions addArrangedSubview:[self pairWithFirst:zero second:half]];

    [self addAction:GXBoardActionQueryRotation title:@"查询图像方向" identifier:@"boardQueryRotation" toStack:actions];
    [self addAction:GXBoardActionQueryBuildDate title:@"查询编译时间" identifier:@"boardQueryBuildDate" toStack:actions];
    [self addAction:GXBoardActionQueryClientFlag title:@"查询客户标志" identifier:@"boardQueryClientFlag" toStack:actions];
    [self addAction:GXBoardActionReboot title:@"进入串口下载模式" identifier:@"boardReboot" toStack:actions];
    [self updateControls];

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
    _replyLog.backgroundColor = UIColor.secondarySystemBackgroundColor;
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
    [self.view addSubview:page];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *bottom = [page.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12];
    bottom.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        bottom,
        [page.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-8],
        [page.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [page.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [page.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [actionScroll.widthAnchor constraintEqualToAnchor:body.widthAnchor multiplier:0.54],
        [actions.topAnchor constraintEqualToAnchor:actionScroll.contentLayoutGuide.topAnchor],
        [actions.bottomAnchor constraintEqualToAnchor:actionScroll.contentLayoutGuide.bottomAnchor],
        [actions.leadingAnchor constraintEqualToAnchor:actionScroll.contentLayoutGuide.leadingAnchor],
        [actions.trailingAnchor constraintEqualToAnchor:actionScroll.contentLayoutGuide.trailingAnchor],
        [actions.widthAnchor constraintEqualToAnchor:actionScroll.frameLayoutGuide.widthAnchor]
    ]];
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

- (UIStackView *)labeledField:(UITextField *)field {
    UILabel *label = [self statusLabelWithText:field.accessibilityLabel];
    label.textColor = UIColor.secondaryLabelColor;
    UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:@[label, field]];
    column.axis = UILayoutConstraintAxisVertical;
    column.spacing = 3;
    return column;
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
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    _deviceIP = [self fieldWithText:([defaults stringForKey:GXBoardHostKey] ?: _defaultHost)
                             label:@"设备 IP" identifier:@"boardDeviceIP"];
    NSString *port = [NSString stringWithFormat:@"%u", (unsigned)_defaultPort];
    _devicePort = [self fieldWithText:([defaults stringForKey:GXBoardRemotePortKey] ?: port)
                               label:@"设备端口" identifier:@"boardDevicePort"];
    _localPort = [self fieldWithText:([defaults stringForKey:GXBoardLocalPortKey] ?: @"7080")
                              label:@"本地端口" identifier:@"boardLocalPort"];
    for (UITextField *field in @[_deviceIP, _devicePort, _localPort]) {
        field.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    }

    _connect = [self buttonWithTitle:@"连接" identifier:@"boardConnect" selector:@selector(connectTapped)];
    _disconnect = [self buttonWithTitle:@"断开" identifier:@"boardDisconnect" selector:@selector(disconnectControl)];
    _connectionStatus = [self statusLabelWithText:@"控制未连接"];
    _connectionStatus.accessibilityIdentifier = @"boardConnectionStatus";

    [stack addArrangedSubview:[self labeledField:_deviceIP]];
    [stack addArrangedSubview:[self pairWithFirst:[self labeledField:_devicePort] second:[self labeledField:_localPort]]];
    [stack addArrangedSubview:[self pairWithFirst:_connect second:_disconnect]];
    [stack addArrangedSubview:_connectionStatus];

    __weak GXBoardControlViewController *weakSelf = self;
    _client.connectionErrorHandler = ^(NSError *error) {
        [weakSelf showConnectionStatus:error.localizedDescription];
    };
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

- (BOOL)readPort:(NSString *)text allowZero:(BOOL)zero value:(uint16_t *)value {
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    if (!text.length || text.length > 5 || [text rangeOfCharacterFromSet:invalid].location != NSNotFound ||
        text.integerValue > UINT16_MAX || (!zero && text.integerValue == 0)) return NO;
    *value = (uint16_t)text.integerValue;
    return YES;
}

- (void)connectTapped {
    [self.view endEditing:YES];
    uint16_t remotePort, localPort;
    if (![self readPort:_devicePort.text allowZero:NO value:&remotePort] ||
        ![self readPort:_localPort.text allowZero:YES value:&localPort]) {
        [self showConnectionStatus:@"设备端口应为 1–65535，本地端口可填 0 自动分配。"];
        return;
    }

    NSString *host = [(_deviceIP.text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSError *error = nil;
    if (![_client connectToHost:host remotePort:remotePort localPort:localPort error:&error]) {
        [self showConnectionStatus:error.localizedDescription ?: @"无法建立 UDP 控制连接。"];
        return;
    }

    if (_replyHost && (![_replyHost isEqualToString:host] || _replyPort != remotePort)) {
        // 改为另一台设备时，清空上一个设备的回复和结果。
        [_replies removeAllObjects];
        _replyLog.text = @"";
        for (UILabel *result in _results.allValues) {
            result.text = @"";
            result.accessibilityValue = nil;
        }
    }
    _replyHost = host;
    _replyPort = remotePort;
    _operationStatus.hidden = YES;
    _deviceIP.text = host;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:host forKey:GXBoardHostKey];
    [defaults setObject:_devicePort.text forKey:GXBoardRemotePortKey];
    [defaults setObject:_localPort.text forKey:GXBoardLocalPortKey];
    [self showConnectionStatus:[NSString stringWithFormat:@"UDP 就绪 · 本地端口 %u", (unsigned)_client.localPort]];
}

- (void)closeTapped {
    [self.view endEditing:YES];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)disconnectControl {
    [_client disconnect];
    if (_activeAction) [self showResult:@"已取消"];
    [self showConnectionStatus:@"控制未连接"];
}

- (void)showConnectionStatus:(NSString *)text {
    _connectionStatus.text = text;
    [self updateControls];
}

- (void)updateControls {
    BOOL connected = _client.isConnected;
    _deviceIP.enabled = _devicePort.enabled = _localPort.enabled = _connect.enabled = !connected;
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
    const uint8_t *bytes = datagram.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:datagram.length * 3];
    for (NSUInteger index = 0; index < datagram.length; index++) {
        if (index > 0) [hex appendString:@" "];
        [hex appendFormat:@"%02X", (unsigned)bytes[index]];
    }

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
