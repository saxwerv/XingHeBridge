# iPhone Bridge（SwiftUI）

**当前版本默认使用蓝牙。** App 启动会自动开启蓝牙保活；具体功能在右上角“…”→“功能中心”按需开启。下方的 relay 配置只用于旧版中转测试。

这是一个最小可编译的 SwiftUI App 工程：接收 relay 事件，用
`UNUserNotificationCenter` 发本地通知；点通知后从 `userInfo` 读 `targetURL`，
调用 `UIApplication.open` 并显示成功/失败。

## 工程结构

```
ios-bridge/
├─ XingheBridge.xcodeproj/project.pbxproj
├─ project.yml                    可选用 XcodeGen 再生成工程
├─ XingheBridge/
│  ├─ XingheBridgeApp.swift
│  ├─ AppDelegate.swift
│  ├─ ContentView.swift
│  ├─ AppSettings.swift
│  ├─ ModuleManager.swift          蓝牙保活底座 + 单功能互斥状态机
│  ├─ FeatureDetailView.swift      功能中心详情页
│  ├─ ConnectHuaweiView.swift      连接华为/二维码说明页
│  ├─ RelayClient.swift
│  ├─ RelayModels.swift
│  ├─ NotificationCoordinator.swift
│  ├─ PushRegistration.swift
│  ├─ Info.plist                   注册 xinghebridge URL Scheme
│  └─ Assets.xcassets
├─ XingheShareCore/                ContinuityRecord / SharedItem / 链接解析 / 文件缓存 / 队列
└─ XingheShareExtension/           系统分享面板 target（发送到华为）
```

## 用 Xcode 构建

1. 在 macOS 上打开 `XingheBridge.xcodeproj`。
2. 选中 target → Signing & Capabilities：
   - 选择自己的 Team；
   - 把 `PRODUCT_BUNDLE_IDENTIFIER` 从 `com.example.xinghebridge` 改成唯一值。
3. Deployment Target 为 iOS 16.0，选中 iPhone 运行。
4. 第一次运行允许“通知”和“本地网络”。

如果修改了 `project.yml`，可安装 XcodeGen 后：

```bash
cd ios-bridge
xcodegen generate
```

已有 `.xcodeproj` 不依赖 XcodeGen。

## 配置

App 内填：

| 字段 | 值 |
|---|---|
| Relay 地址 | `http://<电脑局域网IP>:8788`（不要带 `/notify`） |
| 开发 Token | relay 的 `RELAY_TOKEN` |
| Device ID | `iphone-demo`（与华为端一致） |

点“连接 Relay”后，状态应为“在线（WebSocket）”或“在线（HTTP 长轮询）”。
Token 为开发方便存 UserDefaults，生产应改用 Keychain。

## 功能中心与单功能模式

当前星河桥按“蓝牙保活常开 + 同一时间只运行一个功能”工作：

- App 冷启动只启动 `XingheBLE` 蓝牙保活，不自动恢复上次功能；
- 右上角“…”打开“星河桥控制中心”，在“功能中心”选择剪贴板、接续、文管、图库或 Siri；
- 未连接华为蓝牙时，所有功能页只展示说明和“去连接华为”，不能开启；
- 切换功能会先停止旧功能并等待 18081/18080 端口释放，再启动新功能；
- 18081 只按当前功能开放 `/v1/clipboard`、`/v1/continuity` 或 `/v1/fs` 路由；
- 18080 只在分布式图库开启时监听；
- 分享扩展在 App Group 可用时会读取“跨设备接续”是否开启，未开启不会静默发送；
- Siri App Intent 会读取“Siri 指令”是否开启，未开启会提示先到控制中心开启。

连接二维码升级为 v2：

```text
xhbr://connect?v=2&ip=<iPhone-IP>&fs=18081&gallery=18080&t=xhbr2026&id=iphone-demo
```

## 自测与华为端验收

### 不经过华为端

1. 填好配置，连接。
2. targetURL 填 `xinghebridge://open`。
3. 点“经 Relay 发送本机测试通知”。
4. 同意通知权限后应出现通知；点通知应看到“系统已接受并打开 xinghebridge://open”
   或“Bridge 已收到 URL 回调：xinghebridge://open”（两者任一都是成功信号）。

### 经过华为端

1. relay 已启动，Windows 防火墙允许 8788。
2. iPhone 和华为在同一局域网。
3. 华为 App → “跨设备通知 Demo” → 填同一个 relay 地址、Token、Device ID。
4. targetURL 保持 `xinghebridge://open`。
5. 点“发送通知到 iPhone”，iPhone 出现通知。
6. 点通知，bridge 打开并显示“系统已接受并打开 xinghebridge://open”
   （或收到 URL 回调）。

### 错误配置也能验收

把 targetURL 改成占位的 `xinghe://home`，再点通知。因为星河真实 scheme 未核实，
bridge 很可能显示“iOS 不认识 xinghe: 这个 scheme”。这说明错误是可见且可定位的，
不会把“打开 App 失败”伪装成成功。

## 真实星河互联 URL 的替换步骤

1. 先从官方来源确认目标到底是 URL Scheme 还是 Universal Link，记录来源。
2. URL Scheme：在华为端填完整 `scheme://path`，发送并点通知；系统切换成功才算通过。
3. Universal Link：必须是 `https://`，且目标 App 的 Associated Domains 已配置并安装；
   先在 Safari 验证链接能拉起 App，再填到华为端。
4. 本 bridge 的 `xinghebridge` scheme 只是自测，绝不能当成星河 scheme。
5. 如果失败，看 App 内“通知点按结果”，不要只看 relay 返回。

## 本地接收与后台限制

`RelayClient` 同时实现：

- `URLSessionWebSocketTask` 实时接收；
- `GET /events` HTTP 长轮询兜底；
- 断线重连。

这两种都要求 App 进程仍在运行。进入后台后 iOS 会挂起 App；`UIBackgroundModes =
remote-notification` 不是“永久后台 socket”能力。App 回前台时会重新连接并拉取 relay
排队事件，可能出现迟到通知。

真实后台送达使用 APNs：

1. 在 Xcode 给 App 加 Push Notifications capability；
2. 使用真实 Apple Developer 签名；
3. 服务端保存 APNs Key/证书（**不要提交到仓库**）；
4. 由服务端发送包含 `aps.alert`、`eventId`、`targetURL` 的 push；
5. `AppDelegate` 的 `didReceiveRemoteNotification` 会把 payload 转成同一个通知处理路径。

本工程只实现 token 注册和 payload 扩展点。`POST /register-push` 只把 token 放 relay
内存，明确返回 `apns: not_configured`，不会假装已经发送推送。

## 剪贴板后台同步（实验）

`ClipboardSync.swift` 复用 BLE 心跳回调检测 `UIPasteboard.changeCount`，变化时尝试读取
文本并 POST 到 relay 的 `/clipboard/events`；成功后通过
`peripheralManager.updateValue` 发送 14 字节 `0x10` 事件帧（epoch + cursor）。
华为端收到通知后按 cursor 拉取并写入系统剪贴板。

直连模式下 `ClipboardEventStore` 保留最近 64 条事件，`GET /v1/clipboard`
一次最多返回 32 条（`limit` 可调到 64），华为按顺序写入。这样 iPhone 在前台
连续复制时，华为 2 秒轮询不会把中间事件覆盖掉；系统剪贴板最终仍是最后一条。
需要从本机 Shortcut 主动发布时，可调用：

```http
POST http://127.0.0.1:18081/v1/clipboard/publish?t=xhbr2026
Content-Type: application/json

{"text":"要发送的文本"}
```

发布接口会立即写入直连队列并发送 BLE 门铃，不做同文去重，适合连续测试。
它只把事件放到 iPhone 队列；华为仍需在链路可用时拉取并写入系统剪贴板。

设置页“剪贴板同步”可开启后台监听、填写华为 Device ID，并显示最近读取/上传结果。
正文不会写入日志，也不会超过 16 KB。

如果后台读取被系统拦截，可把 Shortcuts 的“打开 URL”指向
`xinghebridge://send-clipboard`，或在设置页点“立即发送当前剪贴板到华为”。
这条兜底路径保留一次显式动作，但不会伪装成后台静默同步成功。

**平台边界**：iOS 不会把其他 App 的剪贴板变化作为可靠的第三方后台事件。
这里依赖 BLE 心跳留下的短执行窗口和用户对粘贴权限的授权；首次读取可能弹
“允许粘贴”，系统拒绝时后台监听无法绕过。没有用户动作的静默读取在非越狱
设备上不是稳定 API，上架前必须按实际 iOS 版本重新验收。

2026-12-04 真机验证补充：前台复制可以完整走通
`changeCount → direct queue → BLE 0x10 → 华为 18081 拉取 → 系统剪贴板`。
把星河桥切到后台后再复制，`UIPasteboard.changeCount` 不更新；即使每 2 秒
直接读 `UIPasteboard.general.string`，拿到的也是进程启动时的旧缓存。
该“后台直读”实验已撤回，避免把旧文本重新发布到华为、覆盖当前剪贴板。
真实复制发生在其他 App 时，星河桥会进入后台；可交付的兜底是“复制后切回一次
星河桥”，让它在 BLE 心跳窗口内读取当前剪贴板，再去华为粘贴。这不是零点击
后台同步。build 49 起冷启动会主动检查一次剪贴板，并持久化已发布内容哈希，
相同内容不会重复发送；实测冷启动可立即产生直连队列事件，华为 App 打开后
会通过启动时的 `fetchNow()` 立即取走并写入系统剪贴板。

### 当前实现（2026-12-03）

relay 的 APNs 发送已经写好（`relay/apns.mjs`），配置 `.p8` 后 `/notify` 会同时发
可见 alert。iOS 侧对应改动：

- `XingheBridge.entitlements` 带 `aps-environment`，已在 `project.yml` 和
  `.xcodeproj` 里接上；
- `AppDelegate` 启动时调用 `registerForRemoteNotifications()`；
- 通知权限被允许后会自动注册并取 token，状态和完整 token 显示在设置页
  “APNs 推送”卡片里；
- 点通知时 `targetURL` 和 `url` 两个字段都能识别。

三个必须注意的点：

1. **免费个人团队不支持** Push Notifications，签名会失败或拿不到 token；需要付费账号，
   并在 App ID 上开启 capability。
2. 本地签名工具必须把 `XingheBridge.entitlements` 注入进去。`poki-setup sign` 没有
   entitlements 参数，需要 Sideloadly 的 entitlements 注入或自建签名步骤。
3. 只有**可见推送**能穿透上滑强杀；`content-available` 静默推送在 App 被杀后不送达。

## Info.plist 说明

- `CFBundleURLSchemes = xinghebridge`：让 `xinghebridge://open` 能回到本 App，用于自测。
- `NSLocalNetworkUsageDescription`：局域网 relay 权限说明。
- `NSAppTransportSecurity`：Demo 为 HTTP 局域网地址打开例外；生产改 HTTPS/WSS。
- `UIBackgroundModes = remote-notification`：为 APNs 扩展点预留，不保证本地 socket 后台存活。

## 跨设备接续 Share Extension

`XingheShareExtension`（分享面板名称“发送到华为”）接收 Safari 网页、
URL、文本和文件，解析 `bilibili.com/video/BV...` / `av...`、`b23.tv` 短链、`BV...`
及文本中的链接，生成 ContinuityRecord v1：

- `schemaVersion = 1`、UUID `id`、`appId` / `contentId` / `canonicalUrl` /
  `title` / `positionMs = null` / `sourceDeviceId` / `targetDeviceId` /
  `createdAt` / `expiresAt`（10 分钟）/ `nonce`。
- 标题只从公开页面 OpenGraph `og:title` 读取；不访问 B 站私有 API，不读
  Cookie、账号或播放进度，也不监听剪贴板。
- `b23.tv` 短链优先跟随一次公开重定向；失败则保留短链交给浏览器。
- Safari 进入 B 站 `d.bilibili.com/download_app.html?preUrl=...` 时，扩展先解出
  `preUrl` 中的原始视频地址；该包装地址会超过 relay 的 2048 字符上限。
- `targetDeviceId` 默认 `huawei-demo`，可在星河桥设置“跨设备接续”里修改，
  通过 App Group 共享给扩展。
- 同时生成 SharedItem v1：`id` 与 record 相同，`kind` 为
  `url | text | file`，`value` 保存 URL/文本/文件名，可选
  `title/mime/size/sourceApp/createdAt`。二进制不进入 JSON；≤ 8 MB 文件
  复制到 App Group 的 `Continuity/files/<record-id>/`。
- 普通文本中含 URL 时变成 `url` item；验证码文本保持 `text` item，只允许
  写入剪贴板，不自动填入第三方 App。

发送使用 relay 现有地址、Token 和 deviceId：

```http
POST /continuity/events
Authorization: Bearer <RELAY_TOKEN>
Content-Type: application/json

{
  "record": { "schemaVersion": 1, ... },
  "item": { "id": "<same-id>", "kind": "url", "value": "https://..." }
}
```

`text`/`file` item 的 record `appId` 分别是 `text`/`file`，`contentId` 与
`canonicalUrl` 为空字符串；relay 需要接受这两个空字段。不得伪造 URL。

只有 HTTP 2xx 且响应 `{ok:true}` 才显示“已发送”；失败会先写入 App Group
队列并显示“已排队”，星河桥启动/回前台时自动补发。局域网兜底：

```http
GET http://<iPhone-IP>:18081/v1/continuity/inbox?t=xhbr2026&after=0
```

返回 `{ok,epoch,events,nextCursor}`，`events` 为携带 `cursor` 的
ContinuityRecord 平铺字段，并带可选 `sharedItem`；relay 仍是主路径。

≤ 8 MB 的文件正文由 iPhone 局域网接口按 record id 取回：

```http
GET http://<iPhone-IP>:18081/v1/continuity/file?id=<record-id>&t=xhbr2026
```

接口只接受 UUID id，并从 App Group 的 continuity 文件目录读取，不接受任意
路径或文件名；响应带原始 MIME。大于 8 MB、未保存或 App Group 不可用时返回
404，正文请走 FileBridge。

华为打开直连记录后确认：

```http
POST http://<iPhone-IP>:18081/v1/continuity/ack?t=xhbr2026
Content-Type: application/json

{"deviceId":"huawei-demo","epoch":123,"eventId":"<record.id>"}
```

成功返回 `{ok:true,eventId,epoch,alreadyAcked,nextCursor}`，并从直连
inbox 与待补发队列中删除该记录。重复 ACK 是幂等的（`alreadyAcked:true`）；
`epoch` 与当前 store 不一致时返回 HTTP 409，不会误删新 epoch 的记录。
直连记录的 `eventId` 就是 ContinuityRecord 的 `id`。

### App Group 与签名

两个 target 都需要同一个 App Group（见 `XingheBridge.entitlements` 与
`XingheShareExtension/XingheShareExtension.entitlements`）。当前 Poki
侧载签名会注入免费团队已有的
`group.nz.zheha.poki.33M6VVVWZ5`；代码也保留
`group.com.example.xinghebridge` 作为其他团队的候选，并只使用运行时可访问
的那个容器。

- 已验证：build 52 带 Share Extension 安装成功，主 App entitlement 读到
  `group.nz.zheha.poki.33M6VVVWZ5`。
- 如果签名 profile 不携带任一候选组，扩展会回退到自己的容器；这时仍可在
  分享面板内单独填写 relay 地址/Token 走在线发送，但主机 App 无法替它补发
  队列。分享面板会明确显示“已排队”，不会伪报成功。

换句话说：App Group 不可用只影响“共享配置 + 主机补发队列”，不会阻断
扩展内的在线 relay 发送；但文件正文也不会进共享目录，只能发元数据并走
FileBridge。分享面板会明确显示“已排队”而不是成功。

真机验收：

1. Safari 分享网页 → “发送到华为”，状态应依次为“正在发送”→成功/排队/错误。
2. B 站 App 分享视频文本（含 `b23.tv` 或 `BV...`）重复一次；relay 应按
   record `id` 幂等，UI 不应在 2xx 前显示成功。
   浏览器视频页出现 `download_app.html?preUrl=` 时也必须先归一化，不得把包装页发送给华为。
3. 断网分享一次，确认显示排队；回到星河桥后设置页“跨设备接续”可看到
   待补发数量，联网后自动/手动补发。
4. 华为端按 relay inbox 或局域网 `/v1/continuity/inbox` 拉取并打开。
5. 分享一个 ≤ 8 MB PDF/图片，确认局域网 `/v1/continuity/file` 能按 id 取回；
   再分享一个 > 8 MB 文件，确认 UI 明确提示“仅元数据，正文走 FileBridge”。

## Siri / App Intents（实验）

`XingheBridgeApp.swift` 内置了四个 App Intent：

| Intent | Siri 短语示例 | 行为 |
|---|---|---|
| `FindHuaweiIntent` | “用星河桥找我的华为” | 发 `ring`，让华为振动并显示提示 |
| `NavigateHomeIntent` | “用星河桥让华为导航回家” | 发 `navigate`，目的地“家” |
| `NavigateHuaweiIntent` | “用星河桥在华为打开地图” | 发 `navigate`，目的地由 Siri 追问 |
| `SetHuaweiClipboardIntent` | “用星河桥把文字发到华为” | 发 `clipboard.set` |

配置复用设置页已有的 relay 地址、Token、`deviceId` 和
`continuityTargetDeviceId`（默认 `huawei-demo`）。App Intent 调：

```http
POST /agent/command?wait=12
Authorization: Bearer <RELAY_TOKEN>
```

`AppShortcutsProvider` 需要 iOS 16.4+；当前工程 deployment target 是 16.0，
只有 16.4 及以上系统会注册 Siri 短语。真机编译必须在 macOS Xcode 完成；
Windows 上只能跑 `check-ios-sources.mjs` 静态检查。

当前已验证的是 relay + BLELive 执行端：华为真机 `ring` 能振动并弹出
“iPhone 正在找你”，`navigate` 能打开 Petal Maps 搜到目的地，
`clipboard.set` 返回成功。华为端系统通知权限在这台设备上申请失败，因此
BLELive 先用振动 + 应用内 toast 兜底；系统通知需要继续在目标机型上 probe。

## 静态检查

Windows 无 `xcodebuild`，可运行：

```powershell
node D:\IOSHarmonyLink\work\app\scripts\check-ios-sources.mjs
```

它检查 Swift 括号/字符串闭合、Xcode target 是否包含全部源码、Info.plist 注册项和
验收文档关键内容。**真正编译必须在 macOS Xcode 完成。**



<!-- ci-trigger-20261215-modify-delete -->
