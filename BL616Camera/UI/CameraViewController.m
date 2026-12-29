#import "CameraViewController.h"
#import "GXBoardControlClient.h"
#import "GXBoardControlViewController.h"
#import "GXCameraPresetView.h"
#import "HBUDPClient.h"
#import "HBProtocol.h"
#import "JPEGRenderer.h"
#import "LocalNetworkPrivacy.h"

typedef NS_ENUM(NSUInteger, GXCameraPanel) {
    GXCameraPanelNone,
    GXCameraPanelStream,
    GXCameraPanelBoard,
};

@interface CameraViewController () <HBUDPClientDelegate>

@property (nonatomic, strong, nullable) LocalNetworkPrivacy *localNetworkPrivacy;

@end
@implementation CameraViewController {
    HBUDPClient *_client;
    BOOL _txActive;
    UITextField *_txHex;
    UIButton *_txToggle, *_previewStopTX;
    UILabel *_txHint;
    GXBoardControlViewController *_boardControlPage;
    JPEGRenderer *_renderer;
    GXCameraPresetView *_streamPreset, *_controlPreset;
    BOOL _controlConnected;
    UIButton *_connect, *_disconnect, *_start, *_stop;
    UIStackView *_previewControls;
    UIVisualEffectView *_controlsPanel;
    GXCameraPanel _visiblePanel;
    UILabel *_status;
    UIStackView *_statisticsPanel;
    UILabel *_statisticsCountdown;
    UITextView *_statisticsLog;
    UIButton *_copyStatistics, *_clearStatistics;
    NSMutableArray<NSString *> *_statisticsEntries;
    BOOL _statisticsVisible, _fragmentPaused;
    UISegmentedControl *_statisticsMode;
    UILabel *_fragmentSummary;
    UITextView *_fragmentLog;
    UIButton *_pauseFragments;
    NSUInteger _refreshToken;
    HBClientState _clientState;
    uint64_t _generation;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    
    //增加判断本地网络权限
    LocalNetworkPrivacy *privacy = [[LocalNetworkPrivacy alloc] init];
    self.localNetworkPrivacy = privacy;
    [privacy checkAccessState:^(__unused BOOL accessConfirmed) {
        NSLog(@"LocalNetworkPrivacy accessConfirmed %d",accessConfirmed);
    }];
    
    self.view.backgroundColor = UIColor.blackColor;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    UIImageView *preview = [[UIImageView alloc] init];
    preview.translatesAutoresizingMaskIntoConstraints = NO;
    preview.backgroundColor = UIColor.blackColor;
    preview.contentMode = UIViewContentModeScaleAspectFit;
    preview.accessibilityLabel = @"摄像头实时画面";
    preview.accessibilityIdentifier = @"cameraPreview";
    preview.userInteractionEnabled = YES;
    [self.view addSubview:preview];
    [NSLayoutConstraint activateConstraints:@[
        [preview.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [preview.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [preview.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [preview.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
    [preview addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controlsTapped)]];
    _renderer = [[JPEGRenderer alloc] initWithImageView:preview];

    _controlsPanel = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    _controlsPanel.translatesAutoresizingMaskIntoConstraints = NO;
    _controlsPanel.layer.cornerRadius = 18;
    _controlsPanel.clipsToBounds = YES;
    _controlsPanel.hidden = YES;
    _controlsPanel.accessibilityIdentifier = @"cameraControlsPanel";
    [self.view addSubview:_controlsPanel];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *panelWidth = [_controlsPanel.widthAnchor constraintEqualToConstant:480];
    panelWidth.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *panelBottom = [_controlsPanel.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8];
    panelBottom.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        panelWidth, panelBottom,
        [_controlsPanel.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-32],
        [_controlsPanel.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [_controlsPanel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [_controlsPanel.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-8]
    ]];
    UILabel *title = [self label:@"连接与图传" size:20];
    title.font = [UIFont boldSystemFontOfSize:20];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.configuration = [UIButtonConfiguration plainButtonConfiguration];
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.tintColor = UIColor.whiteColor;
    close.accessibilityLabel = @"收起控制面板";
    [close addTarget:self action:@selector(controlsTapped) forControlEvents:UIControlEventTouchUpInside];
    [close.widthAnchor constraintEqualToConstant:44].active = YES;
    // 从安装包读取，避免界面版本号与 Xcode 的实际构建配置不一致。
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    UILabel *appVersion = [self label:[NSString stringWithFormat:@"App V%@ (%@)", version, build] size:13];
    appVersion.textColor = UIColor.secondaryLabelColor;
    appVersion.textAlignment = NSTextAlignmentRight;
    appVersion.accessibilityIdentifier = @"appVersion";
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[title, appVersion, close]];
    header.spacing = 8;
    header.translatesAutoresizingMaskIntoConstraints = NO;
    header.alignment = UIStackViewAlignmentCenter;
    [_controlsPanel.contentView addSubview:header];
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [_controlsPanel.contentView addSubview:scroll];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical; stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:_controlsPanel.contentView.topAnchor constant:8],
        [header.leadingAnchor constraintEqualToAnchor:_controlsPanel.contentView.leadingAnchor constant:16],
        [header.trailingAnchor constraintEqualToAnchor:_controlsPanel.contentView.trailingAnchor constant:-8],
        [header.heightAnchor constraintEqualToConstant:44],
        [scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:4],
        [scroll.bottomAnchor constraintEqualToAnchor:_controlsPanel.contentView.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:_controlsPanel.contentView.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:_controlsPanel.contentView.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:4],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32]
    ]];
    NSArray<NSString *> *hosts = @[GXCameraHost, GXLegacyCameraHost];
    _streamPreset = [[GXCameraPresetView alloc] initWithHosts:hosts remotePort:8801 localPort:1235
                                                 identifier:@"streamPreset"];
    _controlPreset = [[GXCameraPresetView alloc] initWithHosts:hosts remotePort:GXBoardControlPort
                                                    localPort:GXBoardControlPort identifier:@"boardPreset"];
    // 原先可手输的地址和端口不再参与连接，第一次使用时默认选择加密组合。
    NSInteger saved = [NSUserDefaults.standardUserDefaults integerForKey:@"cameraPresetIndex"];
    _streamPreset.selectedIndex = _controlPreset.selectedIndex = saved;
    __weak CameraViewController *weakSelf = self;
    _streamPreset.selectionChanged = ^(NSInteger index) { [weakSelf selectCameraPreset:index]; };
    _controlPreset.selectionChanged = _streamPreset.selectionChanged;
    [stack addArrangedSubview:_streamPreset];
    _connect = [self button:@"连接 UDP" action:@selector(connectTapped)];
    _disconnect = [self button:@"断开 UDP" action:@selector(disconnectTapped)];
    _start = [self button:@"开启图传" action:@selector(startTapped)];
    _stop = [self button:@"关闭图传" action:@selector(stopTapped)];
    for (NSArray<UIButton *> *buttons in @[@[_connect, _disconnect], @[_start, _stop]]) {
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:buttons];
        row.distribution = UIStackViewDistributionFillEqually; row.spacing = 12;
        [stack addArrangedSubview:row];
    }
    _txHex = [[UITextField alloc] init];
    _txHex.borderStyle = UITextBorderStyleRoundedRect;
    _txHex.placeholder = @"串口 TX · HEX（1～62 字节）";
    _txHex.keyboardType = UIKeyboardTypeASCIICapable;
    _txHex.autocorrectionType = UITextAutocorrectionTypeNo;
    _txHex.clearButtonMode = UITextFieldViewModeWhileEditing;
    [_txHex setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    _txToggle = [self button:@"连续发送" action:@selector(toggleTX)];
    [_txToggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *txRow = [[UIStackView alloc] initWithArrangedSubviews:@[_txHex, _txToggle]];
    txRow.spacing = 8;
    [stack addArrangedSubview:txRow];
    _txHint = [self label:@"" size:14];
    [stack addArrangedSubview:_txHint];

    _status = [self label:@"未连接" size:15];
    _status.accessibilityIdentifier = @"connectionStatus";
    [stack addArrangedSubview:_status];

    UIButton *streamControls = [self overlayButton:@"连接与图传" icon:@"slider.horizontal.3"
                                            action:@selector(controlsTapped)];
    streamControls.accessibilityIdentifier = @"streamControls";
    UIButton *boardControl = [self overlayButton:@"摄像板控制" icon:@"gearshape"
                                          action:@selector(openBoardControl)];
    boardControl.accessibilityIdentifier = @"boardControl";
    UIButton *statistics = [self overlayButton:@"图传统计" icon:@"chart.bar"
                                        action:@selector(toggleStatistics)];
    statistics.accessibilityIdentifier = @"streamStatistics";
    _previewControls = [[UIStackView alloc] initWithArrangedSubviews:@[streamControls, boardControl, statistics]];
    _previewStopTX = [self overlayButton:@"停止 TX" icon:@"stop.fill" action:@selector(stopTX)];
    [_previewControls addArrangedSubview:_previewStopTX];
    _previewControls.spacing = 8;
    _previewControls.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_previewControls];
    [NSLayoutConstraint activateConstraints:@[
        [_previewControls.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [_previewControls.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:8],
        [_previewControls.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12]
    ]];
    [self setupStatisticsPanel];
    _client = [[HBUDPClient alloc] init];
    _client.delegate = self;
    [self updateControls:HBClientDisconnected];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(backgrounded:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(backgrounded:)
        name:UISceneDidEnterBackgroundNotification object:nil];
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    _client.delegate = nil;
    [_client closeWithoutStop];
    [_boardControlPage disconnectControl];
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
- (BOOL)shouldAutorotate { return YES; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return _visiblePanel == GXCameraPanelNone; }
- (void)controlsTapped {
    [self setVisiblePanel:_visiblePanel == GXCameraPanelNone ? GXCameraPanelStream : GXCameraPanelNone];
}
- (void)setVisiblePanel:(GXCameraPanel)panel {
    if (_visiblePanel == panel) return;
    [self hideKeyboard];
    _visiblePanel = panel;
    _controlsPanel.hidden = panel != GXCameraPanelStream;
    _previewControls.hidden = panel != GXCameraPanelNone;
    _statisticsPanel.hidden = !_statisticsVisible || panel != GXCameraPanelNone;
    [self updateFragmentRefresh];
    [_boardControlPage setPanelVisible:panel == GXCameraPanelBoard];
    [self setNeedsUpdateOfHomeIndicatorAutoHidden];
}
- (UILabel *)label:(NSString *)text size:(CGFloat)size {
    UILabel *label = [[UILabel alloc] init]; label.text = text; label.numberOfLines = 0;
    label.font = [UIFont systemFontOfSize:size]; return label;
}
- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *configuration = [UIButtonConfiguration filledButtonConfiguration];
    configuration.title = title;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(14, 8, 14, 8);
    button.configuration = configuration;
    if (action) [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}
- (UIButton *)overlayButton:(NSString *)title icon:(NSString *)icon action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *style = [UIButtonConfiguration filledButtonConfiguration];
    style.title = title;
    style.image = [UIImage systemImageNamed:icon];
    style.imagePadding = 6;
    style.baseForegroundColor = UIColor.whiteColor;
    style.baseBackgroundColor = [UIColor colorWithWhite:0.12 alpha:0.85];
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    button.configuration = style;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}
- (void)selectCameraPreset:(NSInteger)index {
    _streamPreset.selectedIndex = _controlPreset.selectedIndex = index;
    [NSUserDefaults.standardUserDefaults setInteger:index forKey:@"cameraPresetIndex"];
    [_boardControlPage clearDeviceResults];
    _status.text = @"未连接";
}

- (void)connectTapped {
    // 在异步绑定开始前就锁定两个选择器，防止快速点击切换地址。
    _clientState = HBClientConnecting;
    [self updateControls:_clientState];
    [_client connectToHost:_streamPreset.host remotePort:_streamPreset.remotePort localPort:_streamPreset.localPort];
}
- (void)disconnectTapped { [_client disconnect]; }
- (void)startTapped { [_client startVideo]; }
- (void)stopTapped { [_client stopVideo]; }
- (void)showTXActive:(BOOL)active {
    _txActive = active;
    _previewStopTX.hidden = !active;
    _txHex.enabled = !active;
    UIButtonConfiguration *style = _txToggle.configuration;
    style.title = active ? @"停止发送" : @"连续发送";
    style.baseBackgroundColor = active ? UIColor.systemRedColor : self.view.tintColor;
    _txToggle.configuration = style;
    _txHint.text = active ? @"串口 TX 已开启，每个图传 ACK 都会携带以上数据" :
        @"仅兼容 B ACK 固件。出图后可连续发送，收起面板仍会发送。";
}

- (void)stopTX {
    [_client setTXControlData:nil];
    [self showTXActive:NO];
}

- (void)toggleTX {
    [self hideKeyboard];
    if (_txActive) { [self stopTX]; return; }
    NSString *hex = [[_txHex.text componentsSeparatedByCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsJoinedByString:@""];
    if (!hex.length || hex.length % 2 || hex.length > 2 * HB_B_CONTROL_MAX_SIZE ||
        [hex rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"].invertedSet].location != NSNotFound) {
        _txHint.text = @"请输入 1～62 字节十六进制，每字节两位，空格可省略。";
        return;
    }
    uint8_t bytes[HB_B_CONTROL_MAX_SIZE];
    for (NSUInteger i = 0; i < hex.length; i += 2) {
        unsigned int value = 0;
        [[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(i, 2)]] scanHexInt:&value];
        bytes[i / 2] = (uint8_t)value;
    }
    if ([_client setTXControlData:[NSData dataWithBytes:bytes length:hex.length / 2]]) {
        [self showTXActive:YES];
    } else {
        _txHint.text = @"请等待图传出图后再发送。";
    }
}

- (void)hideKeyboard { [self.view endEditing:YES]; }

// 统计面板只覆盖画面右侧。收起或切换控制面板时，接收队列继续统计。
- (void)setupStatisticsPanel {
    _statisticsEntries = [NSMutableArray array];
    _statisticsCountdown = [self label:@"等待图传" size:14];
    _statisticsCountdown.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightSemibold];
    _statisticsCountdown.numberOfLines = 1;
    _statisticsCountdown.adjustsFontSizeToFitWidth = YES;
    _copyStatistics = [UIButton buttonWithType:UIButtonTypeSystem];
    [_copyStatistics setTitle:@"复制全部" forState:UIControlStateNormal];
    [_copyStatistics addTarget:self action:@selector(copyStatistics) forControlEvents:UIControlEventTouchUpInside];
    _clearStatistics = [UIButton buttonWithType:UIButtonTypeSystem];
    [_clearStatistics setTitle:@"清空" forState:UIControlStateNormal];
    [_clearStatistics addTarget:self action:@selector(clearStatistics) forControlEvents:UIControlEventTouchUpInside];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.accessibilityLabel = @"收起图传统计";
    [close addTarget:self action:@selector(toggleStatistics) forControlEvents:UIControlEventTouchUpInside];
    for (UIButton *button in @[_copyStatistics, _clearStatistics, close]) {
        button.tintColor = UIColor.systemTealColor;
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    }
    UIStackView *toolbar = [[UIStackView alloc] initWithArrangedSubviews:@[_copyStatistics, _clearStatistics, close]];
    toolbar.spacing = 6;
    [toolbar.heightAnchor constraintEqualToConstant:44].active = YES;
    _statisticsLog = [[UITextView alloc] init];
    _statisticsLog.accessibilityIdentifier = @"streamStatisticsLog";
    _statisticsLog.accessibilityLabel = @"图传统计记录";
    _statisticsLog.editable = NO;
    _statisticsLog.selectable = YES;
    _statisticsLog.backgroundColor = UIColor.clearColor;
    _statisticsLog.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular];
    _statisticsLog.textColor = UIColor.whiteColor;
    _statisticsLog.textContainerInset = UIEdgeInsetsMake(0, 0, 8, 0);
    _statisticsLog.textContainer.lineFragmentPadding = 0;
    _statisticsLog.indicatorStyle = UIScrollViewIndicatorStyleWhite;

    _statisticsMode = [[UISegmentedControl alloc] initWithItems:@[@"统计", @"分片日志"]];
    _statisticsMode.selectedSegmentIndex = 0;
    _statisticsMode.accessibilityIdentifier = @"streamDiagnosticsMode";
    [_statisticsMode addTarget:self action:@selector(changeStatisticsMode) forControlEvents:UIControlEventValueChanged];
    [toolbar insertArrangedSubview:_statisticsMode atIndex:0];
    _pauseFragments = [UIButton buttonWithType:UIButtonTypeSystem];
    [_pauseFragments setTitle:@"暂停" forState:UIControlStateNormal];
    _pauseFragments.tintColor = UIColor.systemTealColor;
    [_pauseFragments addTarget:self action:@selector(pauseFragments) forControlEvents:UIControlEventTouchUpInside];
    NSLayoutConstraint *pauseWidth = [_pauseFragments.widthAnchor constraintGreaterThanOrEqualToConstant:44];
    pauseWidth.priority = UILayoutPriorityDefaultHigh;
    pauseWidth.active = YES;
    [toolbar insertArrangedSubview:_pauseFragments atIndex:1];
    _fragmentSummary = [self label:@"" size:12];
    _fragmentSummary.textColor = UIColor.systemTealColor;
    _fragmentSummary.accessibilityIdentifier = @"fragmentSummary";
    _fragmentLog = [[UITextView alloc] init];
    _fragmentLog.editable = NO;
    _fragmentLog.selectable = YES;
    _fragmentLog.accessibilityIdentifier = @"fragmentLog";
    _fragmentLog.accessibilityLabel = @"图像分片与补片请求";
    _fragmentLog.backgroundColor = UIColor.clearColor;
    _fragmentLog.textColor = UIColor.whiteColor;
    _fragmentLog.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    _fragmentLog.textContainerInset = UIEdgeInsetsMake(4, 0, 4, 0);
    _fragmentLog.textContainer.lineFragmentPadding = 0;
    _fragmentLog.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    _statisticsPanel = [[UIStackView alloc] initWithArrangedSubviews:
        @[toolbar, _statisticsCountdown, _fragmentSummary, _statisticsLog, _fragmentLog]];
    _statisticsPanel.axis = UILayoutConstraintAxisVertical;
    _statisticsPanel.translatesAutoresizingMaskIntoConstraints = NO;
    _statisticsPanel.layoutMarginsRelativeArrangement = YES;
    _statisticsPanel.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(0, 12, 6, 10);
    _statisticsPanel.backgroundColor = [UIColor colorWithWhite:0.04 alpha:0.78];
    _statisticsPanel.layer.cornerRadius = 14;
    _statisticsPanel.hidden = YES;
    [self.view addSubview:_statisticsPanel];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *width = [_statisticsPanel.widthAnchor constraintEqualToConstant:460];
    width.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *height = [_statisticsPanel.heightAnchor constraintEqualToConstant:268];
    height.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [_statisticsPanel.topAnchor constraintEqualToAnchor:_previewControls.bottomAnchor constant:8],
        [_statisticsPanel.trailingAnchor constraintEqualToAnchor:_previewControls.trailingAnchor],
        width, [_statisticsPanel.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-24],
        [_statisticsPanel.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-8],
        height
    ]];
    [self clearStatistics];
    [self changeStatisticsMode];
}

- (void)toggleStatistics {
    _statisticsVisible = !_statisticsVisible;
    _statisticsPanel.hidden = !_statisticsVisible;
    if (_statisticsVisible) [_statisticsLog setContentOffset:CGPointZero animated:NO];
    [self updateFragmentRefresh];
}

- (void)changeStatisticsMode {
    BOOL fragments = _statisticsMode.selectedSegmentIndex == 1;
    _statisticsLog.hidden = _statisticsCountdown.hidden = fragments;
    _pauseFragments.hidden = _fragmentSummary.hidden = _fragmentLog.hidden = !fragments;
    _copyStatistics.enabled = _clearStatistics.enabled = fragments || _statisticsEntries.count > 0;
    [self updateFragmentRefresh];
}

- (void)pauseFragments {
    _fragmentPaused = !_fragmentPaused;
    [_pauseFragments setTitle:_fragmentPaused ? @"继续" : @"暂停" forState:UIControlStateNormal];
    [self updateFragmentRefresh];
}

- (void)updateFragmentRefresh {
    NSUInteger token = ++_refreshToken;
    if (_statisticsPanel.hidden || _fragmentLog.hidden) return;
    [self refreshFragments:token];
}

// 实时仅排版最近的记录。暂停时取一次完整快照，收包和 ACK 不受影响。
- (void)refreshFragments:(NSUInteger)token {
    if (token != _refreshToken) return;
    __weak CameraViewController *weakSelf = self;
    [_client readFragmentLogWithLimit:(_fragmentPaused ? 0 : 60) completion:^(NSString *summary, NSString *log) {
        CameraViewController *strongSelf = weakSelf;
        if (!strongSelf || token != strongSelf->_refreshToken) return;
        strongSelf->_fragmentSummary.text = summary;
        strongSelf->_fragmentLog.text = log.length ? log : @"等待图像分片，分片号从 0 开始。";
        [strongSelf->_fragmentLog setContentOffset:CGPointZero animated:NO];
        if (!strongSelf->_fragmentPaused) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                [weakSelf refreshFragments:token];
            });
        }
    }];
}

- (void)copyStatistics {
    if (!_fragmentLog.hidden) {
        if (_fragmentPaused) {
            UIPasteboard.generalPasteboard.string = [NSString stringWithFormat:@"%@\n%@", _fragmentSummary.text, _fragmentLog.text];
        } else {
            [_client readFragmentLogWithLimit:0 completion:^(NSString *summary, NSString *log) {
                UIPasteboard.generalPasteboard.string = [NSString stringWithFormat:@"%@\n%@", summary, log];
            }];
        }
        return;
    }
    if (_statisticsEntries.count) UIPasteboard.generalPasteboard.string = _statisticsLog.text;
}

- (void)clearStatistics {
    if (_statisticsMode.selectedSegmentIndex == 1) {
        [_client clearFragmentLog];
        [self updateFragmentRefresh];
        return;
    }
    [_statisticsEntries removeAllObjects];
    _copyStatistics.enabled = _clearStatistics.enabled = NO;
    _statisticsLog.text = @"出图后每 30 秒记录一次，最新记录在最上方。\n收起面板不影响统计。";
}

- (void)client:(HBUDPClient *)client didCollectReport:(HBStreamReport)report {
    if (client != _client || !report.durationMs) return;
    NSDateFormatter *clock = [[NSDateFormatter alloc] init];
    clock.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    clock.dateFormat = @"HH:mm:ss";
    NSString *duration = report.durationMs == HBStatisticsWindowMs ? @"30 秒" :
        [NSString stringWithFormat:@"末段 %.2f 秒", report.durationMs / 1000.0];
    NSMutableString *entry = [NSMutableString stringWithFormat:@"%@  ·  %@  ·  平均 %.2f FPS\n",
        [clock stringFromDate:NSDate.date], duration, report.frames * 1000.0 / report.durationMs];
    [entry appendFormat:@"完整 %llu 帧   丢帧 %llu   超过 100 ms  %llu 次\n",
        (unsigned long long)report.frames, (unsigned long long)report.dropped,
        (unsigned long long)report.longIntervals];
    if (report.frames) {
        [entry appendFormat:@"间隔稳定率 (45–55 ms)  %.2f%%\n帧间隔 P95  %llu ms   组帧 P95  %llu ms\n平均单帧  %.0f B",
            100.0 * report.stableIntervals / report.frames, (unsigned long long)report.intervalP95Ms,
            (unsigned long long)report.assemblyP95Ms, (double)report.jpegBytes / report.frames];
    } else {
        [entry appendString:@"本段未收齐图像，暂无间隔和大小数据"];
    }
    if (report.singleRepairFrames || report.repairRequests || report.sequenceGaps) {
        [entry appendFormat:@"\n补片请求 %llu 次   靠补发收齐 %llu 帧（补入 %llu 片）   整帧跳号 %llu",
            (unsigned long long)report.repairRequests, (unsigned long long)report.recoveredFrames,
            (unsigned long long)report.recoveredParts, (unsigned long long)report.sequenceGaps];
    }
    // 保留最近 120 段，避免长时间测试使文本和布局开销无限增长。
    [_statisticsEntries insertObject:entry atIndex:0];
    if (_statisticsEntries.count > 120) [_statisticsEntries removeLastObject];
    // 翻看旧记录时保留阅读位置，在顶部时跟随最新一段。
    CGFloat offset = _statisticsLog.contentOffset.y;
    CGFloat oldHeight = _statisticsLog.contentSize.height;
    _statisticsLog.text = [_statisticsEntries componentsJoinedByString:@"\n\n"];
    [_statisticsLog layoutIfNeeded];
    CGFloat newOffset = offset > 1 ? MAX(0, offset + _statisticsLog.contentSize.height - oldHeight) : 0;
    [_statisticsLog setContentOffset:CGPointMake(0, newOffset) animated:NO];
    _copyStatistics.enabled = _clearStatistics.enabled = YES;
}

- (void)openBoardControl {
    if (!_boardControlPage) {
        _boardControlPage = [[GXBoardControlViewController alloc] initWithPresetView:_controlPreset];
        __weak CameraViewController *weakSelf = self;
        _boardControlPage.connectionChanged = ^(BOOL connected) {
            [weakSelf controlConnectionChanged:connected];
        };
        _boardControlPage.closeHandler = ^{
            [weakSelf setVisiblePanel:GXCameraPanelNone];
        };

        [self addChildViewController:_boardControlPage];
        UIView *panel = _boardControlPage.view;
        panel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:panel];

        UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
        NSLayoutConstraint *bottom = [panel.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8];
        bottom.priority = UILayoutPriorityDefaultHigh;
        // 控制面板覆盖在原有预览上，打开和收起时画面保持全屏布局。
        [NSLayoutConstraint activateConstraints:@[
            bottom,
            [panel.widthAnchor constraintEqualToAnchor:safe.widthAnchor multiplier:0.80],
            [panel.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
            [panel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
            [panel.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-8]
        ]];
        [_boardControlPage didMoveToParentViewController:self];
    }
    [self setVisiblePanel:GXCameraPanelBoard];
}

- (void)backgrounded:(NSNotification *)notification {
    (void)notification;
    [_client closeWithoutStop];
    [_boardControlPage disconnectControl];
}

- (void)controlConnectionChanged:(BOOL)connected {
    _controlConnected = connected;
    [self updateControls:_clientState];
}

- (void)updateControls:(HBClientState)state {
    BOOL editable = state == HBClientDisconnected;
    // 两个 UDP 会话独立建立，任一会话占用地址时禁止切换摄像板。
    BOOL canSwitch = editable && !_controlConnected;
    [_streamPreset setSelectionEnabled:canSwitch];
    [_controlPreset setSelectionEnabled:canSwitch];
    _connect.enabled = editable;
    _disconnect.enabled = !editable && state != HBClientDisconnecting;
    _txToggle.enabled = state == HBClientStreaming;
    if (!_txToggle.enabled) [self showTXActive:NO];
    _start.enabled = state == HBClientReady;
    _stop.enabled = state == HBClientReady || state == HBClientStarting || state == HBClientStreaming;
}
- (void)client:(HBUDPClient *)client didUpdateStatus:(NSDictionary<NSString *,id> *)status {
    (void)client;
    uint64_t generation = [status[@"generation"] unsignedLongLongValue];
    if (generation != _generation) {
        _generation = generation;
        [_renderer resetForGeneration:generation];
        if ([status[@"state"] integerValue] == HBClientStarting && _fragmentPaused) [self pauseFragments];
    }
    HBClientState previousState = _clientState;
    _clientState = [status[@"state"] integerValue];
    [self updateControls:_clientState];
    _status.text = status[@"detail"];
    _statisticsCountdown.text = _clientState == HBClientStreaming ?
        [NSString stringWithFormat:@"%@ 秒后刷新", status[@"statisticsSecondsLeft"]] :
        (_clientState == HBClientStarting ? @"等待首帧" : @"图传未开启");
    if (_clientState == HBClientStreaming && previousState != HBClientStreaming) {
        if (_visiblePanel == GXCameraPanelStream) [self setVisiblePanel:GXCameraPanelNone];
    } else if ((_clientState == HBClientDisconnected && previousState != HBClientDisconnected) ||
               (_clientState == HBClientStopping &&
                (previousState == HBClientStarting || previousState == HBClientStreaming))) {
        [self setVisiblePanel:GXCameraPanelStream];
    }
}
- (void)client:(HBUDPClient *)client didReceiveJPEG:(NSData *)jpeg generation:(uint64_t)generation {
    (void)client; [_renderer submitJPEG:jpeg generation:generation];
}
@end
