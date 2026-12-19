# Koko（UIKit 重写）设计文档

> 状态：设计稿 v1，已评审（2026-12-19）
> 目标：用 **Swift + UIKit** 重写 Koko，并扩展成 FUJIFILM XApp 的完整替代品（不上架 App Store）。
>
> 已确认的决定：
> - Bundle ID：`sb.moe.koko`（widget extension 为 `sb.moe.koko.activity`）
> - Live Activity 按 §8 从零重写，不复用旧 Koko 的任何 Live Activity 代码
> - 仓库：本地 `~/Projects/Koko-UIKit`，推送到新的 GitHub 仓库

---

## 0. 范围

### 要做的
| # | 能力 | 通道 |
|---|---|---|
| F1 | 扫描、识别富士相机（Basic / Secure 两种 BLE 变体） | BLE |
| F2 | 配对：Basic（写 token）和 Secure（系统 bonding 后回 ack） | BLE |
| F3 | **实时 GPS 地理标记**（相机来要坐标，手机回答） | BLE |
| F4 | 时间同步 | BLE |
| F5 | 读设备信息：机身名、固件版本、镜头名和镜头固件 | BLE |
| F6 | BLE 遥控快门、半按对焦 | BLE |
| F7 | BLE → WiFi 切换：通过 BLE 读出 SSID 和密码，让相机开热点，手机自动加入 | BLE + WiFi |
| F8 | 浏览相机里的照片：双卡、缩略图、元数据 | WiFi PTP/IP |
| F9 | 下载照片和视频，存进系统相册或 Files；可选缩图；RAF+JPEG 存成同一个资源 | WiFi PTP/IP |
| F10 | 相机主动推送（相机菜单里"发送到智能手机"，即 MULTIPLE_TRANSFER） | WiFi PTP/IP |
| F11 | 旧式 WiFi 连接（相机菜单"无线通信"，不经过 BLE） | WiFi PTP/IP |
| F12 | 实时取景 + WiFi 遥控拍摄 + 读取和修改拍摄参数 | WiFi PTP/IP |
| F13 | PC AutoSave、无线联机拍摄（手机假装成电脑来收图） | 局域网 |
| F14 | Live Activity（锁屏卡片和灵动岛） | ActivityKit |

### 不做的
- 通过 BLE 备份 / 恢复机身设置
- USB 连接
- Sony、Canon 等其他品牌（Koko 原来的 Sony 和 Canon driver 不移植）
- 固件更新、活动记录 / 时间线、instax 打印、云服务（两个参考项目都没有这些）

---

## 1. 参考来源与分工

| 能力 | 主要参考 | 交叉核对 | 说明 |
|---|---|---|---|
| F1 / F2 配对 | **Koko**（已在 X-S20 真机验证） | furble、libfuji `bluetooth.c` | 三份是同一套协议（libfuji 来自 furble，Koko 也来自 furble） |
| F3 地理标记 | **Koko / furble** | — | libfuji 的 `update_geo_data` 是写死坐标的占位代码，不能参考 |
| F4 时间同步 | **libfuji** `device_callback` | — | 收到 NOT1 通知后，往 `e872b11f…/b9bfd37f…` 写 7 字节时间 |
| F5 设备信息 | **libfuji** `fill_props` | — | 2A00（名称）、2A26（固件版本）、`15ca59fe…`（镜头信息） |
| F6 快门 | furble / libfuji | — | 写 `{01 00}` 再写参数 `{02 00}` 按下、`{03 00}` 对焦、`{00 00}` 松开 |
| F7 BLE → WiFi | **libfuji** `fuji_bluetooth_connect_to_wifi` | — | 只有 libfuji 有 |
| F8–F13 | **libfuji + libpict（C，直接链接）** | — | 只有 libfuji 有 |
| F14 | Koko（只参考它踩过的坑） | — | 重新设计，见 §8 |

**关于 libfuji 的使用方式**：libfuji 里和 BLE 相关的 `bluetooth.c`，以及模块胶水层 `module.c`，都绑死在 libpak 运行时上，不能单独拿出来用。因此：
- **BLE 部分全部用 Swift + CoreBluetooth 实现**，在 Koko 的引擎基础上扩展。`bluetooth.c` 只当协议文档看。
- **PTP/IP 部分保留 C**，直接编译 libfuji 的核心文件，再由 Swift 写宿主层，替代原来的 `module.c`。

---

## 2. 技术约束

| 项 | 决定 |
|---|---|
| 语言和 UI | Swift 6（strict concurrency）+ UIKit，纯代码布局，不用 storyboard |
| SwiftUI | **只在 Live Activity 的 widget extension 里用**（ActivityKit 只提供 SwiftUI 接口）。App 主体 0 行 SwiftUI |
| C 代码 | 只有 libfuji 核心和 libpict 子集，通过 SPM C target 引入 |
| 最低系统 | iOS 26.0（可以用 UIKit 的自动 Observation 追踪、Liquid Glass、`updateProperties()`） |
| 状态管理 | `@Observable`（Observation 框架）。不用 Combine，也不用 `ObservableObject` |
| 工程生成 | XcodeGen（`project.yml`），和你的 fubako 保持一致 |
| 分发 | 不上架，使用付费开发者账号签名（Hotspot 和 Multicast entitlement 需要付费账号） |
| 第三方依赖 | 无。只用系统框架，加上 vendored 的 libfuji / libpict |

---

## 3. 工程结构

```
Koko/
├── project.yml                      # XcodeGen
├── DESIGN.md
├── NOTICE                           # furble (MIT) / libfuji (MIT) / libpict (Apache-2.0)
├── App/                             # App target —— 纯 UIKit
│   ├── AppDelegate.swift            # 尽早启动 AppEnvironment（BLE 状态恢复需要）
│   ├── SceneDelegate.swift
│   ├── AppEnvironment.swift         # 依赖组装（composition root）
│   ├── Features/
│   │   ├── Home/                    # 相机首页：状态卡、功能入口
│   │   ├── Pairing/                 # 配对流程
│   │   ├── Gallery/                 # 相机相册（UICollectionView + diffable）
│   │   ├── Viewer/                  # 大图、视频预览
│   │   ├── Transfers/               # 传输队列
│   │   ├── Remote/                  # 实时取景、遥控、参数
│   │   ├── AutoSave/                # PC AutoSave、联机拍摄
│   │   └── Settings/                # 设置、日志、关于
│   ├── UIComponents/                # 通用 UIKit 组件（状态 pill、玻璃卡片……）
│   └── Resources/
├── KokoActivity/                    # Widget Extension —— 唯一使用 SwiftUI 的地方
│   └── GeotagLiveActivity.swift
└── Packages/
    ├── KokoShared/                  # App 和 extension 共用：ActivityAttributes、深链路由
    ├── FujiBLE/                     # CoreBluetooth 引擎 + 富士 GATT 协议（纯 Swift）
    ├── FujiPTP/
    │   ├── Sources/CFuji/           # vendored libfuji 核心 + libpict 子集 + koko_host.c
    │   └── Sources/FujiPTP/         # Swift 宿主层：PTPSession actor
    └── KokoCore/                    # 业务层：协调器、定位、WiFi、传输、存储、Live Activity
```

**依赖方向**（只能向下依赖）：

```
App (UIKit) ──► KokoCore ──► FujiBLE
   │               │    └──► FujiPTP ──► CFuji (C)
   │               └──► KokoShared
KokoActivity (SwiftUI) ──► KokoShared
```

- `FujiBLE` 和 `FujiPTP` 不依赖 UIKit，也不依赖彼此，都可以单独做单元测试。
- `KokoShared` 解决 Koko 原来"ActivityAttributes 要在两个 target 里各放一份、必须逐字节一致"的问题：现在只有一份定义，两个 target 都链接它。

---

## 4. 分层与并发模型

```
┌──────────────────────── @MainActor ────────────────────────┐
│ UIKit ViewControllers  ◄── 自动 Observation 追踪 ──  Stores    │
│                                                (@Observable) │
│ KokoCore: CameraCoordinator · TransferManager · LiveActivity  │
└───────────────┬────────────────────────────┬──────────────────┘
                │ async/await                │ async/await
   ┌────────────▼───────────┐   ┌────────────▼──────────────┐
   │ actor BLECentral        │   │ actor PTPSession           │
   │ 执行器 = 串行队列 "ble"  │   │ 执行器 = 串行队列 "ptp"     │
   │ CBCentralManager(queue:)│   │ 所有 libfuji / libpict 调用│
   └─────────────────────────┘   └────────────────────────────┘
```

- **BLECentral** 是一个 actor，它的执行器就是 `CBCentralManager` 用的那个 `DispatchSerialQueue`。CoreBluetooth 的回调本来就在这个队列上，可以直接 `assumeIsolated` 拿到 actor 隔离，**不需要跳到主线程**，也没有数据竞争。
- **PTPSession** 同样是一个 actor，执行器是专用串行队列。libpict 的调用是阻塞的（socket 加了 `SO_RCVTIMEO`），而且自带递归 mutex，所以**所有 C 调用都在这一个队列上执行**，Swift 层不需要再加锁。
- UI 层只读 `@MainActor @Observable` 的 Store。下层通过 `AsyncStream` 推送事件，协调器负责把事件更新到 Store。

---

## 5. FujiBLE（CoreBluetooth 引擎）

### 5.1 组件
| 类型 | 职责 |
|---|---|
| `BLECentral` (actor) | 管理 central 的生命周期、状态恢复（`restoreIdentifier`）、扫描、连接、**不设超时的长期 pending connect**（相机重新开机时由系统唤醒 App） |
| `FujiAdvertisement` | 解析厂商数据：company `0x04D8`；Basic 是 7 字节（type `0x02` 加 4 字节 token）；Secure 是 8 字节（5 字节 serial），广播服务为 `a9d2b304…` |
| `GATTClient` | **把 CoreBluetooth 的回调式 API 包装成 async/await**：`read`、`write(withResponse:)`、`subscribe`。按 characteristic 排队，每个操作都有超时。Koko 原来用回调链串联握手步骤，这一层就是用来替代它的 |
| `FujiHandshake` | 用显式状态机描述握手：Secure 为"读 STATUS 触发 bonding → 回 ack → 写身份 → 订阅 13 项 → 写同步间隔"；Basic 为"写 token → 写身份 → 订阅" |
| `FujiCameraLink` | 握手完成后的已连接对象，对外提供各项功能（见下） |

### 5.2 FujiCameraLink 提供的功能
| 功能 | 接口草案 | 协议要点 |
|---|---|---|
| 地理标记 | `geotagRequests: AsyncStream<Void>`、`sendGeotag(_ fix: GeoFix)` | 收到 `ad06c7b7…` 的 `{01 00}` 后，写 23 字节包到 `3b46ec2b…/0f36ec14…` |
| 时间同步 | `syncTime(_ date: Date)` | 收到 NOT1 的 `{02 00}` 后自动写一次。需要真机确认相机要的是本地时间还是 UTC（libfuji 写本地时间，地理标记包里用的是 UTC） |
| 设备信息 | `deviceInfo() async -> CameraInfo` | 2A00、2A26、镜头 characteristic |
| 快门 | `shutter(_ action: .press / .release / .focus)` | `6514eb81…/7fcf49c6…` |
| 准备 WiFi | `prepareWiFi() async throws -> WiFiCredentials` | ① 读 NOTX 里的 SSID（`bf6dc9cf…`）和密码（`e809256a…`）② 先发一次快门松开（XApp 也会这样做）③ 往 `600655e6…` 写 `{04 00}` ④ 读 NOT9，或监听 IND1 等到 `{01 00}`（热点就绪），失败时返回"相机忙，请切到拍摄界面" |

### 5.3 重连策略（沿用 Koko 已验证的做法）
- 配对后保存 `CBPeripheral.identifier`。启动时调用 `retrievePeripherals`，然后发起**不带超时的 connect**，iOS 会一直保持这个请求，相机进入范围时自动连上。
- 断开连接后立刻重新发起 connect（不轮询、不扫描），这样走走停停的旅行场景也不会耗电。
- 状态恢复：`willRestoreState` 拿回 peripheral。characteristic 不会被持久化，所以要重新发现服务并重新握手。

---

## 6. FujiPTP（libfuji 保留 C）

### 6.1 CFuji target 编译哪些文件
| 来源 | 编译 | 排除 |
|---|---|---|
| libfuji `lib/` | `fuji.c` `data.c` `discovery.c` `exif.c` | `bluetooth.c` `module.c`（libpak 胶水）、`fuji_usb.c`（USB）、`cli.c` `jank.c` |
| libpict `src/` | `operations.c` `packet.c` `data.c` `lib.c` `transport.c` `ip.c` `liveview.c` `conv.c` `generic.c` `enums.c` `no_usb.c` | `libusb.c` `libwpd.c` `log.c` `cli.c` 以及 canon / nikon / ml 等其他厂商文件（如有引用就加 stub） |
| 新增 | `koko_host.c` | — |

- 不需要 `fp`：它只被 USB 的 RAW 转换功能用到。
- **vendoring 方式**：把源码拷到 `Packages/FujiPTP/Sources/CFuji/vendor/`，记录上游 commit。我们对 libfuji 的修改放在 `patches/`，有记录、可以回放。不用 git submodule，原因有二：libpict 的 submodule 地址是 SSH 形式的，SPM 也要求源码在包目录内。

### 6.2 koko_host.c（替代 module.c 的宿主层）
- 实现 `app.h` 的 9 个回调，加上 libpict 的 `ptp_verbose_log`、`ptp_error_log`、`ptp_panic`。可变参数用 `vsnprintf` 在 C 里格式化，再通过函数指针表交给 Swift。
- `PtpRuntime.userdata` 里放 `Unmanaged<PTPCallbacks>`，C 回调通过它找到对应的 Swift 对象。
- `set_extra_socket_settings` 里对 socket 设置 `setsockopt(IP_BOUND_IF)`，**强制走 WiFi 网卡**（网卡序号由 `NWPathMonitor(requiredInterfaceType: .wifi)` 加 `if_nametoindex` 得到）。这样相机热点没有互联网时，流量也不会被 iOS 分到蜂窝网络。
- `app_check_thread_cancel` 读取 Swift 设置的取消标志，用来实现下载取消。

### 6.3 PTPSession actor 接口草案
```swift
actor PTPSession {
    static func connect(mode: ConnectMode, interface: NetworkInterface, clientName: String) async throws -> PTPSession
    // ConnectMode: .xappFromBLE / .legacyWiFi / .localNetwork(DiscoveryResult)
    var cameraState: CameraState { get }            // FULL_ACCESS / REMOTE / MULTIPLE_TRANSFER / PC_AUTO_SAVE / TETHER …
    func storages() async throws -> [Storage]
    func switchStorage(_ id: Storage.ID) async throws
    func objects() async throws -> [ObjectHandle]
    func metadata(_ h: ObjectHandle) async throws -> ObjectInfo
    func thumbnail(_ h: ObjectHandle) async throws -> Data
    func download(_ h: ObjectHandle, to url: URL, resize: Bool) -> AsyncThrowingStream<Progress, Error>
    func events() -> AsyncStream<CameraEvent>       // 内部定时调 fuji_get_events，空闲时约 500 ms 一次
    func startLiveView() async throws -> AsyncStream<Data>  // JPEG 帧
    func stopLiveView() async throws
    func capture() async throws
    func properties() async throws -> [CameraProperty]
    func set(_ property: CameraProperty.Code, value: UInt32) async throws
    func close() async
}
```

### 6.4 libfuji 已知问题（需要打补丁或补实现）
| 问题 | 位置 | 处理 |
|---|---|---|
| 无线联机拍摄下载循环里用错了下标（`a->data[i]` 应为 `a->data[y]`） | `fuji_get_events` | 打补丁 |
| `app_queue_file_for_download` 不是真正的队列 | 原 `module.c` | 在 Swift 的 TransferManager 里实现真正的队列 |
| 联机拍摄下载时写死了 handle 1 | 原 `module.c` | 在宿主层重新实现 |
| **修改拍摄参数没有实现**（`fuji_ptp_set_liveview_setting` 直接返回 -1） | `fuji.c` | 用通用的 `ptp_set_prop_value` 实现，**哪些属性可写需要拿 X-S20 实测** |
| 遥控模式只跟踪 ISO、光圈、快门、胶片模拟这 4 个属性 | `fuji_get_events` | 扩展属性表 |

---

## 7. KokoCore（业务层）

### 7.1 CameraCoordinator：连接状态机
每台已配对相机一个协调器，同一时间只有一台处于活动状态。BLE 和 WiFi 是两个相互独立、可以并存的子状态：

```
BLE:   idle → waiting(pending connect) → handshaking → ready ─┐
                    ▲                                         │ 断开
                    └─────────────────────────────────────────┘
WiFi:  off → preparing(BLE 让相机开热点) → joining(加入热点) → ptpConnecting → ready(mode)
              ▲ 用户进入相册或遥控                                │ 离开、出错、空闲超时
              └──────────────────────────────────────────────────┘
```
- 每次状态转移都写结构化日志（OSLog，外加 App 内 ring buffer，支持导出），方便排查真机问题。
- 地理标记只依赖 BLE ready。WiFi 会话进行中，BLE 保持连接并继续喂坐标。

### 7.2 GeotagService（从 Koko 的 LocationService 演进）
- 只在 BLE 处于 handshaking 或 ready 时运行定位（沿用 Koko 的省电策略）。
- **改进一**：Koko 刚连上时如果还没有定位结果，会直接跳过相机的第一次请求。新版用 `CLLocationManager.location` 里**足够新**的上次定位（比如 2 分钟内）先回答，再等新的定位。
- **改进二**：精度过滤，`horizontalAccuracy` 超过阈值时不发；同步间隔可以在设置里调。
- 坐标一律是 WGS-84（CoreLocation 原始输出），不做 GCJ-02 偏移。
- 用 `CLBackgroundActivitySession` 加 `allowsBackgroundLocationUpdates` 保持后台运行。

### 7.3 WiFiJoiner
- 用 `NEHotspotConfiguration(ssid:passphrase:isWEP:)` 加入热点，**`joinOnce = false`**。如果设为 `true`，App 一进后台系统就会断开热点，后台下载会中断。会话结束后调用 `removeConfiguration` 清理。
- 加入后用 `NEHotspotNetwork.fetchCurrent()` 确认 SSID，再等 `NWPathMonitor` 报告 WiFi 网卡可用，然后才开始 PTP 连接。
- 旧式 WiFi 模式（F11）：如果 SSID 前缀是 `FUJIFILM-` 且没有密码，直接加入；或者提示用户手动去设置里加入，再由 App 检测到。

### 7.4 TransferManager
- 真正的下载队列：可以排队、暂停、取消，App 重启后能恢复；同一时间只允许一个下载（PTP 是单通道）。
- **去重索引**：用相机 serial、文件名、拍摄时间和文件大小作为 key。用 SwiftData 存储（它不依赖 SwiftUI）。
- 存入系统相册：`PHAssetCreationRequest` 直接添加文件资源，**保留原始 EXIF，包括相机写进去的 GPS**。RAF 和同名 JPEG 合并成一个资源（RAW 作为 alternate photo）。也可以选择存到 Files（App 的 Documents 目录，开启文件共享）。
- 可选缩图下载（对应 libfuji 的 `compress_images_for_smartphone`）。

### 7.5 其他
- `CameraStore`：支持多台已配对相机，用 Codable JSON 存在 Application Support 目录。
- `Settings`：设备显示名、同步间隔、下载目标、是否缩图等。

---

## 8. Live Activity v2

### 8.1 从 Koko 代码里看到的问题
1. **ActivityAttributes 重复定义**：两个 target 各有一份，必须逐字节一致，非常容易出错。
2. **显示的是旧数据**：Koko 在 `objectWillChange` 里刷新卡片，但这个回调在值**改变之前**触发，读到的是上一个状态。
3. **刷新太频繁**：每次定位更新、每次 BLE 状态变化都刷新一次，`syncCount` 每 10 秒变一次，ActivityKit 可能会限流，也费电。
4. **刷新顺序可能错乱**：每次刷新都新开一个 `Task`，多个 Task 的执行顺序没有保证，旧状态可能盖掉新状态。
5. **后台无法启动**：ActivityKit 只允许在前台调用 `Activity.request`。App 被 BLE 状态恢复在后台拉起时，请求会失败，卡片不会出现。
6. **用户手动关掉卡片后**，Koko 不知道，下次又会重新创建。
7. 只要配对过就一直显示卡片，即使相机根本没开机。

### 8.2 新设计
- **唯一的定义**放在 `KokoShared` 里。
- **ContentState 只放有语义的状态**：`phase`（geotagging / waiting / transferring / paused），`lastFixAt: Date`，`placeName`，`transfer: (done, total)?`。相机名称放在 attributes 里（创建后不变）。
- **"X 秒前"由 widget 自己显示**：用 `Text(lastFixAt, style: .relative)`，App 不需要为了这个每 10 秒推一次。
- **LiveActivityCoordinator**（@MainActor）：
  - 根据 App 状态算出"期望的卡片内容"，只在 `phase` 或地点名变化时才推送。传输进度按文件粒度推送，并且限流（至少间隔 N 秒）。
  - 所有更新通过**同一个 AsyncStream 串行消费**，保证顺序。
  - 生命周期：
    - 只在前台创建，而且只在相机真正连上时创建。
    - 启动时接管已存在的卡片。
    - 监听 `activityStateUpdates`，用户手动关掉后，直到下次在前台连上之前都不再重建。
    - 相机断开超过 X 分钟、被忘记、或用户暂停时结束卡片。
    - 系统 8 小时上限到了以后，下次 App 回到前台时重新创建。
  - 正确设置 `staleDate`：断开后过一段时间让系统把卡片变灰。
- 点击卡片通过 `widgetURL` 深链回 App 的对应页面（路由定义也在 `KokoShared` 里）。

---

## 9. App UI（UIKit）

| 页面 | 实现 |
|---|---|
| 首页 | `UICollectionView`（compositional layout）：相机卡片（BLE 和地理标记状态、电量、最后定位）加功能入口（相册、遥控、快门、AutoSave） |
| 配对 | 以 sheet 形式弹出：扫描列表 → 选择相机 → 显示握手进度 → 完成。Secure 需要系统配对弹窗，Basic 需要在相机上确认 |
| 相册 | `UICollectionView` + diffable data source；缩略图在 cell 出现时按需加载，滚出屏幕就取消；双卡切换；多选后下载 |
| 大图 | `UIPageViewController` + 可缩放的 `UIScrollView`；元数据面板 |
| 传输 | 下载队列列表和进度 |
| 遥控 | 实时取景显示在 `UIImageView`（JPEG 帧）上，叠加快门按钮和参数选择器（`UIMenu` 或自定义 picker） |
| AutoSave | 选择模式 → 等待相机 → 实时显示收到的照片 |
| 设置 | `UICollectionView` list layout：相机管理、地理标记、下载、日志导出、关于和开源许可 |

- **Observation**：iOS 26 的 UIKit 在 `viewWillLayoutSubviews` 和 `updateProperties()` 里读取 `@Observable` 属性时会自动追踪依赖，属性变了自动刷新，不需要 Combine，也不需要手动通知。
- 视觉风格：系统组件加 Liquid Glass（`UIGlassEffect`），支持深色模式、动态字体、VoiceOver。

---

## 10. 后台运行策略

| 场景 | App 靠什么保持运行 |
|---|---|
| 相机关机，等待它开机 | 不运行。系统保留 pending connect，相机开机时把 App 唤醒到后台 |
| BLE 已连接，持续地理标记 | `bluetooth-central` 后台模式，加上定位（`location` 后台模式和 `CLBackgroundActivitySession`） |
| 后台下载（WiFi） | 下载期间 BLE 保持连接、定位保持运行，所以 App 不会被挂起。这一点比 XApp 好：它的后台传输需要额外处理 |
| PC AutoSave、联机拍摄 | 只支持前台（需要监听 socket，后台无法保证） |

---

## 11. 权限、Entitlements、Info.plist

| 项 | 用途 | 备注 |
|---|---|---|
| `NSBluetoothAlwaysUsageDescription` | BLE | |
| `NSLocationWhenInUse` / `AlwaysAndWhenInUse` | 地理标记 | 需要"始终"权限才能在后台喂坐标 |
| `NSLocalNetworkUsageDescription` | 连接 192.168.0.1、AutoSave | |
| `NSPhotoLibraryAddUsageDescription` | 存入系统相册 | |
| `NSSupportsLiveActivities` | Live Activity | |
| `UIBackgroundModes`: `bluetooth-central`, `location` | 后台运行 | 和 XApp 一样 |
| `com.apple.developer.networking.HotspotConfiguration` | 加入相机热点 | XApp 也有 |
| `com.apple.developer.networking.wifi-info` | 读取当前 SSID | XApp 也有 |
| `com.apple.developer.networking.multicast` | **只有 F13 需要**（UDP 广播、SSDP 发现） | **要向 Apple 申请**。没批下来的话，F13 做不了，其他功能不受影响 |

---

## 12. 测试策略

| 层级 | 内容 |
|---|---|
| 单元测试 | 地理标记包和时间包的编码、广播数据解析、握手状态机（用模拟 peripheral）、连接状态机转移、去重 key |
| 集成测试 | **用 petabyt/vcam 在 Mac 上模拟富士相机**，模拟器里的 App 直接连它，测相册、下载、取景、事件。开发 PTP 部分时不需要每次都用真机。vcam 是否支持我们需要的机型和模式，要先验证 |
| 真机测试 | X-S20（Secure 固件）为主；最好再找一台 Basic 固件的旧机型。测试清单覆盖 F1–F13 |

---

## 13. 里程碑与验收标准

| 阶段 | 内容 | 验收标准 |
|---|---|---|
| **M0 骨架** | XcodeGen 工程、4 个 package、CFuji 能编译、vcam 测试环境、日志系统 | 模拟器能运行；CFuji 能连上 vcam 完成握手 |
| **M1 BLE** | F1–F6，多相机存储，后台策略，Live Activity v2 | 真机配对 X-S20；锁屏放一夜，相机开机后自动连上；拍的照片都有 GPS；时间同步正确 |
| **M2 传图** | F7–F9：BLE 切 WiFi、相册、下载队列、存入相册 | 不碰相机菜单，从 App 里直接浏览和下载；后台下载 50 张不中断；RAF+JPEG 合并成一个资源 |
| **M3 推送** | F10–F11 | 在相机菜单里选"发送到智能手机"后，App 能收到；旧式 WiFi 模式能连上 |
| **M4 遥控** | F12：取景、拍摄、参数读写 | 取景流畅（目标 ≥ 15 fps）；ISO、光圈、快门、胶片模拟能读也能改 |
| **M5 局域网** | F13 | 拿到 multicast entitlement 以后：PC AutoSave 和联机拍摄能收到照片 |

---

## 14. 风险与待验证项
1. **修改拍摄参数**：libfuji 没有实现，哪些属性可写需要拿 X-S20 实测。
2. **Multicast entitlement** 需要 Apple 审批，结果和时间都不确定，只影响 M5。
3. **时间同步**：相机要的是本地时间还是 UTC，需要真机确认。
4. **相机的"配对目标"冲突**：同一部手机上如果还装着 XApp，它们共用系统层面的 bonding。相机的注册设备列表可能需要处理。
5. **vcam 的覆盖范围**：如果它不支持某个模式，那部分只能在真机上开发。
6. **libfuji 本身还是 WIP**：要预留修 bug 的时间。修补丁时**不引入从 XApp 反编译得到的内容**，保持 libfuji 黑盒逆向的来源干净。

---

## 15. 开源许可
- furble（MIT）：Koko 的 BLE 协议常量和流程来源于它。
- libfuji（MIT）、libpict（Apache-2.0）：vendored 源码保留原有版权声明，修改的地方在 `NOTICE` 里说明。
- App 的设置页里加一个"开源许可"页面。
