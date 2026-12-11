# IOS_BL616

全新 Objective-C / UIKit iOS 客户端，对接 BouffaloSDK 的
`examples/solution/solution_bl616/image_transmission` 示例。
使用 [CocoaAsyncSocket](https://github.com/robbiehanson/CocoaAsyncSocket) 的
`GCDAsyncUdpSocket`，通过 Swift Package Manager 固定依赖版本 **7.6.5**。

## 当前功能

- 仅支持左右横屏，视频按原始比例全屏显示，隐藏系统状态栏。
- 预览画面提供「连接与图传」和「摄像板控制」两个入口。轻点画面也可打开图传面板。摄像板控制居中叠在实时图像上，半透明面板约占横屏可用宽度的 80%。
- 开始出图后自动收起面板；图传超时或连接失败时自动展开，显示原因并保留启停操作。
- 连接 UDP：绑定本地端口，设置摄像板 IPv4 地址和目标端口，开始接收。
- 断开 UDP：发送 STOP，关闭 socket、释放端口并清除接收和显示队列。
- 开启图传：发送 START，重组 HiBooster JPEG 分片，发送接收位图和完成 ACK，实时显示图像。
- 关闭图传：发送 STOP，清除画面及分片，保留 UDP 会话，支持再次开启。
- 连接与图传面板显示连接状态，进入后台自动断开。

UDP 本身没有握手。界面“UDP 会话就绪”只说明本地 socket 已准备好；
收到完整图像才进入图传状态。STOP 没有设备应答，发送成功不能证明设备已经停止。

Wi-Fi 6 由手机、摄像板及无线网络协商，App 的 UDP 接口不能强制启用 802.11ax。
摄像板控制通过独立的 UDP 7080 socket 发送，播放期间也可操作。

## 使用方法

1. 在 Mac 上克隆仓库，用 **Xcode 15 或更新版本**打开 `BL616Camera.xcodeproj`。
2. 等待 SPM 下载 CocoaAsyncSocket，选择 `BL616Camera` scheme。
3. 在 Signing & Capabilities 中选择自己的 Team；需要时修改 Bundle Identifier。
4. 选择 iPhone 真机运行，最低 iOS 15.0；允许 App 访问“本地网络”。
5. 在系统 Wi-Fi 设置中连接摄像板所在网络，确保板端摄像头和 HiBooster sender 已运行。
6. App 自动横屏，点击「连接与图传」，填入设备 IP、设备端口、本地端口，点击“连接 UDP”，再点击“开启图传”。
7. 出图后面板自动收起；需要操作时轻点画面或「连接与图传」，点击“关闭图传”停止画面，或点击“断开 UDP”结束会话。

| 设置 | 初始值 | 说明 |
| --- | --- | --- |
| 设备 IP | `192.168.169.1` | 仅适用于板端已开启 SDK 默认 AP；STA 模式应填写串口日志中的实际地址 |
| 设备端口 | `8801` | 当前测试摄像板接收 START、STOP 和 ACK 的端口 |
| 本地端口 | `1235` | 手机监听图像的端口；START、STOP、ACK 也从此端口发送 |

当前默认值用于改端口摄像板测试，START 仍为四字节十六进制 `EF 00 04 00`。
更新安装后，已保存的旧设备端口 `8800` 和本地端口 `9000` 会各自迁移一次为 `8801` 和 `1235`；
其他自定义值保留，端口仍可在界面修改，本地端口填 `0` 可自动分配。
原 SDK 示例使用设备端口 `8800`，测试原板时可手动改回。
客户端绑定手机 `1235` 接收数据，只校验来源设备 IP，允许板端图像使用不同的发送源端口。
START、STOP、ACK 均从同一个手机 socket 发送到所填设备端口（当前默认 `8801`）。

SDK 示例不会自动创建 AP 或连接路由器，须先在板端完成网络配置。
手机发送 START 的源 IP 和源端口就是摄像板的图像发送目标，不能另开一个接收 socket。
如果本地网络权限曾被拒绝，请在 iOS 设置中允许后重新连接。

### 摄像板控制

从预览画面点「摄像板控制」打开半透明面板，左侧为设置和指令，右侧为 UDP 回包日志。填写设备 IP、设备端口和本地端口后点击「连接」，即可边看图边操作。收起面板时控制连接继续保留。设备端口和本地端口都默认 `7080`。本地端口填 `0` 可自动分配。控制页显示实际绑定的本地端口，地址和端口独立于图传设置。用固定本地端口时应避开图传已使用的端口。

UDP 就绪表示控制 socket 已建立，摄像板是否应答以回包为准。每次设置或查询从绑定的端口发送三份相同序号的报文，收到匹配回包后更新结果，日志逐条显示摘要和完整的十六进制原始回包。点「断开」释放控制端口。

- **修改 Wi-Fi 名称前缀**。在页面的文本框输入如 `GX-WiFi-` 的前缀，点「保存前缀」。摄像板把输入的前缀直接接上六位 MAC 后缀，下次正常启动生效。
- **获取 Wi-Fi 前缀**。V0.3.3 或更新的固件支持 `0xA2` 查询。结果栏显示已保存的前缀，日志同时保留原始十六进制回包。
- **方向 0° / 180°**。设置回复显示在回包日志里。点击「查询图像方向」可在结果栏查看当前方向。
- **查询图像方向、查询编译时间**。固件 V0.3.1 起可读取当前生效的方向和固件编译日期时间。
- **查询客户标志**。固件 V0.3.2 起可读取摄像板版本和固件版本，例如 `GX_W3200-V1.0_WL-V0.3.2`。
- **进入串口下载模式**。App 显示指令已发送，摄像板热点随重启断开。用串口烧录工具握手确认下载模式。
- **串口 RX**。使用 V0.4.0 或更新的固件，控制页面的设备端口和本地端口均设为 `7080`。开启开关后，控制页面显示小车串口的累计字节数和最近一包的十六进制预览。返回图传时保持接收，再打开控制页可查看累计结果。关闭开关可做同条件的图传对照。

### UDP 助手有数据、App 没有画面时

1. 先关闭 UDP 助手的监听，避免占用手机 `1235`；确认手机仍连接摄像板 Wi-Fi，并单独允许本 App 访问本地网络。
2. 在「连接与图传」面板核对设备 IP 和端口，点击「连接 UDP」，再点击「开启图传」。
3. 根据面板状态检查本地网络权限和板端图传服务。使用 UDP 助手排查前，先断开 App 的图传连接，释放手机监听端口。

接入已运行的摄像板时，首个有效帧序号可以大于 1，客户端不再要求从序号 1 开始。

## 代码结构

| 路径 | 职责 |
| --- | --- |
| `BL616Camera/Core/HBProtocol.c` | C 语言分片解析、边界检查、重组、ACK 编码 |
| `BL616Camera/Network/HBUDPClient.m` | 单 socket、串行状态机、启停指令和超时处理 |
| `BL616Camera/Video/JPEGRenderer.m` | 后台 ImageIO 解码，只保留最新待显示帧 |
| `BL616Camera/Network/GXBoardControlClient.m` | UDP 7080 控制指令、报文验证及超时处理 |
| `BL616Camera/UI/CameraViewController.m` | IP/端口输入、图传操作和实时预览 |
| `BL616Camera/UI/GXBoardControlViewController.m` | 摄像板控制页面、独立结果栏和 UDP 回包日志 |
| `docs/HIBOOSTER.md` | 当前 SDK 库对应的线上协议与兼容性边界 |
| `tests/test_protocol.c` | 可在 Linux/macOS 运行的协议测试 |
| `BL616CameraTests/UDPClientTests.m` | 模拟器 UDP 回环及 JPEG 解码测试 |
| `BL616CameraTests/GXBoardControlClientTests.m` | 摄像板控制指令和设置、查询回复测试 |

## 验证

Linux / WSL / macOS（需要 C 编译器和 Python 3）：

```bash
bash tools/test_core.sh
```

覆盖 START/STOP 和 ACK 字节、分片乱序和重复、完成后的重复 ACK、超时、
缓存上限、最大帧、错误长度和畸形数据，启用 AddressSanitizer / UndefinedBehaviorSanitizer。

Mac 上检查无签名编译：

```bash
bash tools/check_macos.sh
```

日常推送由 GitHub Actions 运行协议检查。App 的功能验收在 iPhone 真机上进行，拉取 `main` 后用 Xcode 安装运行。
需要模拟器时，可在 GitHub Actions 手动运行此工作流。
Xcode 工程由 `tools/generate_project.py` 生成；增删源文件后运行该脚本，提交生成结果。

AppIcon 使用黑白 Power Craze 车标，已配置 iPhone、iPad 和 App Store 所需尺寸。
资源位于 `BL616Camera/Resources/Assets.xcassets/AppIcon.appiconset`，由工程资源阶段编译。
更换图标时，安装 Pillow 后运行 `python3 tools/generate_app_icons.py /path/to/square-icon.png`，
并提交生成的 PNG 和 Contents.json；`python3 tools/generate_app_icons.py --check` 可校验尺寸与不透明格式。

这些测试使用协议夹具和回环模拟设备。与真实 BL616 的互通、帧率、延迟、弱信号表现及
Wi-Fi 6 链路仍需要真机联调；协议来自当前 SDK 库的实现核对，详见协议文档。
