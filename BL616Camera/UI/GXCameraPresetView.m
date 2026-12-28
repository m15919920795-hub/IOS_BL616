#import "GXCameraPresetView.h"

@implementation GXCameraPresetView {
    NSArray<NSString *> *_hosts;
    UISegmentedControl *_selector;
    UILabel *_endpoint;
}

- (instancetype)initWithHosts:(NSArray<NSString *> *)hosts
                   remotePort:(uint16_t)remotePort
                    localPort:(uint16_t)localPort
                   identifier:(NSString *)identifier {
    NSParameterAssert(hosts.count == 2);
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _hosts = [hosts copy];
        _remotePort = remotePort;
        _localPort = localPort;
        self.axis = UILayoutConstraintAxisVertical;
        self.spacing = 6;
        _selector = [[UISegmentedControl alloc] initWithItems:@[@"GX_W3200加密", @"GX_W3200非加密"]];
        // 控制面板较窄，给字数较多的选项分配更多宽度。
        _selector.apportionsSegmentWidthsByContent = YES;
        _selector.accessibilityIdentifier = identifier;
        [_selector addTarget:self action:@selector(selectPreset) forControlEvents:UIControlEventValueChanged];
        [self addArrangedSubview:_selector];

        _endpoint = [[UILabel alloc] init];
        _endpoint.numberOfLines = 0;
        _endpoint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        _endpoint.adjustsFontForContentSizeCategory = YES;
        _endpoint.accessibilityIdentifier = [identifier stringByAppendingString:@"Endpoint"];
        [self addArrangedSubview:_endpoint];
        self.selectedIndex = 0;
    }
    return self;
}

- (NSInteger)selectedIndex { return _selector.selectedSegmentIndex; }
- (NSString *)host { return _hosts[self.selectedIndex]; }

- (void)setSelectedIndex:(NSInteger)index {
    _selector.selectedSegmentIndex = index == 1 ? 1 : 0;
    _endpoint.text = [NSString stringWithFormat:@"设备 IP  %@\n设备端口  %u     本地端口  %u",
                      self.host, (unsigned)_remotePort, (unsigned)_localPort];
}

- (void)selectPreset {
    self.selectedIndex = _selector.selectedSegmentIndex;
    if (self.selectionChanged) self.selectionChanged(self.selectedIndex);
}

- (void)setSelectionEnabled:(BOOL)enabled {
    _selector.enabled = enabled;
}
@end
