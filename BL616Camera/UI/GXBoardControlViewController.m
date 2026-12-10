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

@implementation GXBoardControlViewController {
    uint16_t _port;
    GXBoardControlClient *_client;
    NSMutableArray<UIButton *> *_buttons;
    NSMutableArray<UILabel *> *_results;
    UILabel *_pendingResult;
    UITextView *_replyLog;
    NSMutableArray<NSString *> *_replies;
}

- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _host = [host copy];
        _port = port;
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
    UIStackView *actions = [[UIStackView alloc] init];
    actions.axis = UILayoutConstraintAxisVertical;
    actions.spacing = 8;
    actions.translatesAutoresizingMaskIntoConstraints = NO;
    [actionScroll addSubview:actions];

    _buttons = [NSMutableArray arrayWithCapacity:GXBoardActionCount];
    _results = [NSMutableArray arrayWithCapacity:GXBoardActionCount];
    [self addAction:GXBoardActionSSID title:@"修改 Wi-Fi 前缀" identifier:@"boardSSID" toStack:actions];
    [self addAction:GXBoardActionSetZero title:@"设置方向 0°" identifier:@"boardSetZero" toStack:actions];
    [self addAction:GXBoardActionSetHalf title:@"设置方向 180°" identifier:@"boardSetHalf" toStack:actions];
    [self addAction:GXBoardActionQueryRotation title:@"查询图像方向" identifier:@"boardQueryRotation" toStack:actions];
    [self addAction:GXBoardActionQueryBuildDate title:@"查询编译时间" identifier:@"boardQueryBuildDate" toStack:actions];
    [self addAction:GXBoardActionQueryClientFlag title:@"查询客户标志" identifier:@"boardQueryClientFlag" toStack:actions];
    [self addAction:GXBoardActionReboot title:@"进入串口下载模式" identifier:@"boardReboot" toStack:actions];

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
    [NSLayoutConstraint activateConstraints:@[
        [page.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [page.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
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

- (void)addAction:(GXBoardAction)action title:(NSString *)title identifier:(NSString *)identifier
          toStack:(UIStackView *)stack {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *style = [UIButtonConfiguration tintedButtonConfiguration];
    style.title = title;
    style.titleLineBreakMode = NSLineBreakByWordWrapping;
    if (action == GXBoardActionReboot) style.baseForegroundColor = UIColor.systemRedColor;
    button.configuration = style;
    button.tag = action;
    button.accessibilityIdentifier = identifier;
    [button addTarget:self action:@selector(actionTapped:) forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

    UILabel *result = [[UILabel alloc] init];
    result.text = @"";
    result.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    result.adjustsFontForContentSizeCategory = YES;
    result.numberOfLines = 0;
    result.lineBreakMode = NSLineBreakByCharWrapping;
    result.accessibilityIdentifier = [identifier stringByAppendingString:@"Result"];
    result.accessibilityLabel = [title stringByAppendingString:@"结果"];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[button, result]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    [button.widthAnchor constraintEqualToAnchor:row.widthAnchor multiplier:0.51].active = YES;
    [stack addArrangedSubview:row];
    [_buttons addObject:button];
    [_results addObject:result];
}

- (void)closeTapped {
    [self cancelPendingCommand];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)cancelPendingCommand {
    if (!_pendingResult) return;
    [_client cancel];
    [self showResult:@"已取消"];
}

- (void)showResult:(NSString *)text {
    _pendingResult.text = text;
    _pendingResult.accessibilityValue = text;
    _pendingResult = nil;
    for (UIButton *button in _buttons) button.enabled = YES;
}

- (void)appendReply:(NSString *)summary {
    if (_replies.count == GXBoardReplyLogLimit) [_replies removeObjectAtIndex:0];
    [_replies addObject:summary];
    _replyLog.text = [_replies componentsJoinedByString:@"\n"];
    [_replyLog scrollRangeToVisible:NSMakeRange(_replyLog.text.length - 1, 1)];
}

// 查询回包直接提供结果，设置回包确认应用后显示对应的目标值。
- (GXBoardControlCompletion)beginAction:(GXBoardAction)action okValue:(NSString *)okValue
                               logLabel:(NSString *)logLabel {
    _pendingResult = _results[action];
    _pendingResult.text = action == GXBoardActionReboot ? @"正在发送…" : @"等待回包…";
    _pendingResult.accessibilityValue = _pendingResult.text;
    for (UIButton *button in _buttons) button.enabled = NO;

    __weak GXBoardControlViewController *weakSelf = self;
    return ^(NSString *value, NSError *error) {
        GXBoardControlViewController *page = weakSelf;
        if (!page) return;
        NSString *result = error ? error.localizedDescription : (value ?: okValue);
        [page showResult:result];
        BOOL rejected = [error.domain isEqualToString:GXBoardControlErrorDomain] &&
                        error.code == GXBoardControlRejected;
        if (logLabel && (!error || rejected)) {
            [page appendReply:[NSString stringWithFormat:@"%@ %@", logLabel, result]];
        }
    };
}

- (void)actionTapped:(UIButton *)sender {
    if (_pendingResult) return;
    switch ((GXBoardAction)sender.tag) {
        case GXBoardActionSSID:
            [self promptForSSIDPrefix];
            break;
        case GXBoardActionSetZero:
        case GXBoardActionSetHalf: {
            BOOL rotated = sender.tag == GXBoardActionSetHalf;
            NSString *direction = rotated ? @"180° 已保存" : @"0° 已保存";
            [_client setRotated180:rotated host:self.host port:_port completion:
                [self beginAction:(GXBoardAction)sender.tag okValue:direction logLabel:@"设置图像方向"]];
            break;
        }
        case GXBoardActionQueryRotation:
            [_client queryRotationAtHost:self.host port:_port completion:
                [self beginAction:GXBoardActionQueryRotation okValue:@"" logLabel:@"当前图像方向"]];
            break;
        case GXBoardActionQueryBuildDate:
            [_client queryBuildDateAtHost:self.host port:_port completion:
                [self beginAction:GXBoardActionQueryBuildDate okValue:@"" logLabel:@"固件编译时间"]];
            break;
        case GXBoardActionQueryClientFlag:
            [_client queryClientFlagAtHost:self.host port:_port completion:
                [self beginAction:GXBoardActionQueryClientFlag okValue:@"" logLabel:@"客户标志"]];
            break;
        case GXBoardActionReboot:
            [_client rebootToUARTAtHost:self.host port:_port completion:
                [self beginAction:GXBoardActionReboot okValue:@"指令已发送" logLabel:nil]];
            break;
        case GXBoardActionCount:
            break;
    }
}

- (void)promptForSSIDPrefix {
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"修改 Wi-Fi 名称前缀"
        message:@"填写 1–26 个 UTF-8 字节，所需分隔符请一并输入。摄像板拼接 MAC 后缀，下次正常启动时生效。"
        preferredStyle:UIAlertControllerStyleAlert];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"GX-WiFi-";
        field.accessibilityLabel = @"Wi-Fi 名称前缀";
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [prompt addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak GXBoardControlViewController *weakSelf = self;
    __weak UIAlertController *weakPrompt = prompt;
    [prompt addAction:[UIAlertAction actionWithTitle:@"保存前缀" style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
            [weakSelf saveSSIDPrefix:weakPrompt.textFields.firstObject.text ?: @""];
        }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)saveSSIDPrefix:(NSString *)prefix {
    [_client setSSIDPrefix:prefix host:self.host port:_port completion:
        [self beginAction:GXBoardActionSSID okValue:[@"已保存 " stringByAppendingString:prefix] logLabel:@"Wi-Fi 前缀"]];
}
@end
