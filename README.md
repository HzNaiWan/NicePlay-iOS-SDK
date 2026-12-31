# NicePlay iOS SDK 接入文档

版本：0.3.15<br>
平台：iOS 15+  
语言：Swift 5+  
更新时间：2026-12-31

## 1. 接入前准备

请向 NicePlay 管理员获取 `appId` 和 `appKey`。

## 2. 集成方式

当前交付方式为 Swift Package Manager。

1. 打开 Xcode，选择 `File > Add Package Dependencies`。
2. 输入仓库地址：

```text
https://github.com/HzNaiWan/NicePlay-iOS-SDK.git
```

3. 版本规则选择 `Exact Version`，输入 `0.3.15`。如需自动更新，可选择 `Up to Next Major Version`。
4. 选择产品 `NicePlaySDK`，加入应用 Target。
5. 在需要使用的 Swift 文件中导入：

```swift
import NicePlaySDK
```

运行仓库中的 Demo 前，先在 `Demo/Sources/DemoApp.swift` 填写游戏参数，并在 Xcode 中配置 Bundle ID、签名及所用渠道的回调。若用 XcodeGen 重新生成工程，请同步修改 `Demo/project.yml`。

## 3. Info.plist 配置

### 3.1 隐私和广告

```xml
<!-- ATT 调用 requestTrackingAuthorization 时必填 -->
<key>NSUserTrackingUsageDescription</key>
<string>用于衡量广告带来的安装和购买效果</string>

<!-- AdMob / UMP 使用广告或 UMP 时必填 -->
<key>GADApplicationIdentifier</key>
<string>ca-app-pub-3940256099942544~1458002511</string>
<key>GADDelayAppMeasurementInit</key>
<true/>

<!-- 关闭第三方 SDK 的自动采集，由 NicePlay 根据授权状态控制 -->
<key>FIREBASE_ANALYTICS_COLLECTION_ENABLED</key>
<false/>
<key>FirebaseCrashlyticsCollectionEnabled</key>
<false/>
<key>GOOGLE_ANALYTICS_DEFAULT_ALLOW_ANALYTICS_STORAGE</key>
<false/>
<key>GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_STORAGE</key>
<false/>
<key>GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_USER_DATA</key>
<false/>
<key>GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_PERSONALIZATION_SIGNALS</key>
<false/>
<key>GOOGLE_ANALYTICS_IDFV_COLLECTION_ENABLED</key>
<false/>
<key>FirebaseAutomaticScreenReportingEnabled</key>
<false/>
<key>GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED</key>
<false/>
<key>FacebookAutoLogAppEventsEnabled</key>
<false/>
<key>FacebookAdvertiserIDCollectionEnabled</key>
<false/>
```

### 3.2 Apple 登录

在 Xcode 的 `Signing & Capabilities` 添加 `Sign in with Apple`

### 3.3 Facebook 登录

```xml
<key>FacebookAppID</key>
<string>YOUR_FACEBOOK_APP_ID</string>
<key>FacebookClientToken</key>
<string>YOUR_FACEBOOK_CLIENT_TOKEN</string>
<key>FacebookDisplayName</key>
<string>Your Game Name</string>
```

同时在 `LSApplicationQueriesSchemes` 中加入：

```xml
<key>LSApplicationQueriesSchemes</key>
<array>
    <string>fbapi</string>
    <string>fbauth2</string>
</array>
```

### 3.4 Google 登录

在 URL Types 中添加 Google OAuth 反向 Client ID。它通常形如：

```text
com.googleusercontent.apps.1234567890-xxxxxxxx
```

### 3.5 TikTok 登录

```xml
<key>TikTokClientKey</key>
<string>YOUR_TIKTOK_CLIENT_KEY</string>
<key>LSApplicationQueriesSchemes</key>
<array>
    <string>tiktokopensdk</string>
    <string>tiktoksharesdk</string>
    <string>snssdk1180</string>
    <string>snssdk1233</string>
</array>
```

在 URL Types 中加入与 `TikTokClientKey` 相同的 URL Scheme。

在 Signing & Capabilities 添加 Associated Domains，并加入：

```text
applinks:api.niceplay.net
```

确保 `https://api.niceplay.net/.well-known/apple-app-site-association` 已部署，并且回调路径和 App ID 匹配。

### 3.6 完整示例

```xml
<key>NSUserTrackingUsageDescription</key>
<string>用于衡量广告带来的安装和购买效果</string>
<key>GADApplicationIdentifier</key>
<string>YOUR_GAD_APPLICATION_IDENTIFIER</string>
<key>GADDelayAppMeasurementInit</key>
<true/>
<key>FacebookAppID</key>
<string>YOUR_FACEBOOK_APP_ID</string>
<key>FacebookClientToken</key>
<string>YOUR_FACEBOOK_CLIENT_TOKEN</string>
<key>FacebookDisplayName</key>
<string>Your Game Name</string>
<key>TikTokClientKey</key>
<string>YOUR_TIKTOK_CLIENT_KEY</string>
<key>LSApplicationQueriesSchemes</key>
<array>
    <string>fbapi</string>
    <string>fbauth2</string>
    <string>tiktokopensdk</string>
    <string>tiktoksharesdk</string>
    <string>snssdk1180</string>
    <string>snssdk1233</string>
</array>
```

## 4. 初始化

```swift
var options = NicePlayOptions(
    appId: "YOUR_APP_ID",
    appKey: "YOUR_APP_KEY"
)
options.googleClientID = "YOUR_GOOGLE_CLIENT_ID"
options.autoGuestLogin = false
options.adjustSandbox = true  // 正式包关闭
options.debug = true          // 正式包关闭

let success = NicePlay.initialize(options)
// true 表示初始化成功，false 表示初始化失败
```

### 4.1 参数

| 参数 | 类型 | 是否必填 | 默认值 | 说明 |
|---|---|---:|---|---|
| `appId` | `String` | 是 | 无 | 游戏 App ID |
| `appKey` | `String` | 是 | 无 | 客户端密钥 |
| `googleClientID` | `String?` | 是 | 空 | 使用 Google 登录时必填 |
| `language` | `String` | 否 | 空 | 语言代码，不传则跟随系统 |
| `region` | `String` | 否 | 空 | 两位国家或地区代码，例如 `CN`、`KR` |
| `autoGuestLogin` | `Bool` | 否 | `true` | 没有历史会话时是否直接游客登录 |
| `adjustSandbox` | `Bool` | 否 | `false` | Adjust 联调时开启，必须匹配后台环境 |
| `debug` | `Bool` | 否 | `false` | 输出调试日志，正式包关闭 |
| `requireExplicitConsent` | `Bool` | 否 | `false` | 是否要求玩家逐项选择数据用途 |

### 4.2 获取初始化状态

```swift
let ready = NicePlay.isReady
let errorCode = NicePlay.initializationErrorCode
```

`isReady` 返回初始化是否成功完成。`initializationErrorCode` 返回初始化错误码，成功或尚未失败时为 `nil`。

## 5. 登录

### 5.1 NPUser

登录成功后返回 `NPUser`，常用字段如下。

| 字段 | 类型 | 说明 |
|---|---|---|
| `userId` | `String` | NicePlay 用户 UID |
| `token` | `String` | 交给游戏服务器验证的登录令牌 |
| `expireAt` | `Int64` | 登录令牌过期时间，毫秒时间戳 |
| `authType` | `String` | 本次登录方式，例如 `GUEST`、`APPLE`、`GOOGLE`、`FACEBOOK`、`TIKTOK` |
| `newUser` | `Bool` | 是否首次创建账号 |
| `isGuest` | `Bool` | 是否为游客账号，根据绑定列表计算 |
| `loginReason` | `String` | 登录原因，例如 `AUTO`、`LOGIN`、`SWITCH` |
| `deleteAt` | `Int64` | 注销冷静期结束时间，0 表示正常账号 |
| `isDeletionPending` | `Bool` | 是否处于注销冷静期，等价于 `deleteAt > 0` |
| `binds` | `[NPBind]` / `Array` | 已绑定账号列表，每项包含 `authType`、`nickname`、`avatar` |

在线登录后，游戏服务器必须验证 `userId` 和 `token`，验证通过后再加载存档和进入游戏。

### 5.2 常规登录

```swift
let user = try await NicePlay.login(from: presenter)
// user.userId 是 NicePlay 用户 UID
// user.token 交给游戏服务器验证
```

返回 `NPUser`。初始化失败或登录失败时抛出 `NPError`。

登录策略如下：有历史会话时优先恢复。没有会话且 `autoGuestLogin == true` 时使用游客登录，否则显示登录方式选择界面。

### 5.3 选择登录方式

```swift
let user = try await NicePlay.showLogin(from: presenter)
```

参数为可选页面控制器，返回 `NPUser`。

### 5.4 游客登录

```swift
let user = try await NicePlay.loginGuest()
```

无参数，返回 `NPUser`。

### 5.5 指定渠道登录

```swift
let user = try await NicePlay.login(with: NPAuthType.apple, from: presenter)
```

参数为登录渠道和页面控制器，返回 `NPUser`。常用渠道包括 Apple、Google、Facebook 和 TikTok。

### 5.6 登录回调（可选）

`login()` 已经直接返回 `NPUser`，只使用主动登录时不需要设置此回调。该回调适合统一处理自动恢复登录、切换账号和其他登录入口。

```swift
NicePlay.onLogin = { user in
    // 登录、自动恢复或切换账号后回调
}
```

### 5.7 第三方登录回调

第三方登录完成后，需要将回调 URL 转发给 SDK。

UIKit 项目在 `AppDelegate` 中调用：

```swift
func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
) -> Bool {
    NicePlay.application(app, open: url, options: options)
}
```

SwiftUI 项目在 App 根视图中调用：

```swift
.onOpenURL { url in
    _ = NicePlay.application(open: url)
}
```

如果未转发回调 URL，Google、Facebook 或 TikTok 登录可能无法完成。

## 6. 登出

```swift
await NicePlay.logout()
```

无参数，无返回值。

登出完成后可通过 `NicePlay.onLogout` 接收回调：

```swift
NicePlay.onLogout = {
    // 清理游戏当前账号数据并返回登录页
}
```

## 7. 切换账号

```swift
let user = try await NicePlay.switchAccount()
```

返回 `NPUser`。失败时抛出 `NPError`。

切换账号策略如下：先登出当前账号并触发 `NicePlay.onLogout`，再打开登录方式选择页。登录成功后返回新的 `NPUser`，并触发 `NicePlay.onLogin`。

切换账号和登出的区别：登出只退出当前账号，切换账号会退出当前账号后立即打开登录方式选择页。

## 8. 用户中心

用户中心用于管理当前账号，包括查看 UID、绑定账号、解除绑定、登出、注销账号和隐私设置。

```swift
NicePlay.showAccountCenter(from: presenter)
```

参数为可选页面控制器，无返回值。用户中心只能在已登录状态下打开。

## 9. 角色上报

### 9.1 NPRole

角色上报使用 `NPRole`，常用字段如下。

| 字段 | 类型 | 说明 |
|---|---|---|
| `roleId` | `String` | 角色 ID，必填 |
| `roleName` | `String?` | 角色名称 |
| `serverId` | `String?` | 服务器 ID，单服游戏可留空 |
| `serverName` | `String?` | 服务器名称 |
| `level` | `Int?` | 角色等级 |
| `vipLevel` | `Int?` | VIP 等级 |

角色进入游戏、升级或切换服务器时，调用角色上报接口同步角色信息。

```swift
let role = NPRole(
    roleId: "role_10001",
    roleName: "Warrior",
    serverId: "server_1",
    serverName: "一区",
    level: 10,
    vipLevel: 2
)

try await NicePlay.reportRole("ENTER", role: role)
```

参数为事件名称和角色对象。事件名称例如 `ENTER`、`LEVEL_UP`、`EXIT`，角色对象为 `NPRole`。

## 10. 支付

### 10.1 查询商品

```swift
let products = try await NicePlay.pay.queryProducts()
```

返回 `[NPProduct]`，包含商品编号、名称、价格、币种和已购买状态。如果游戏已经固定商品编号，可以直接调用 `purchase`，无需调用 `queryProducts`。

### 10.2 发起支付

```swift
let request = NPPurchaseRequest(
    productCode: "product_id",
    serverId: 1,
    roleId: "role_10001",
    cpOrderId: "order_10001"
)

let order = try await NicePlay.pay.purchase(
    request,
    from: presenter
)
```

参数：

- `productCode`：商品编号，必填。请与 App Store 商品 ID 保持一致，方便 SDK 识别同一商品的未完成交易。
- `serverId`：服务器编号
- `roleId`：角色 ID
- `cpOrderId`：游戏服订单号

返回 `NPOrder`。从 0.3.15 起，`purchase` 成功返回表示 NicePlay 服务端已受理交易。服务端会异步验单，请保存 `orderId`，等待游戏服务器确认到账后刷新道具或权益。

若 StoreKit 中存在同一商品的未完成交易，SDK 会优先处理原交易，本次不会创建新订单。

### 10.2.1 NPOrder

| 字段 | 类型 | 说明 |
|---|---|---|
| `orderId` | `String` | NicePlay 订单号 |
| `productCode` | `String` | 商品编号 |
| `productType` | `Int` | 商品类型 |
| `payChannel` | `String` | 支付渠道 |
| `status` | `Int` | 订单状态。异步受理时可能为 0，表示尚无数值状态。1 待支付，2 已支付，3 已关闭，4 已退款 |
| `deliveryMode` | `Int` | 发货模式 |
| `deliveryStatus` | `Int` | 发货状态 |
| `needClientDeliver` | `Bool` | 是否需要客户端发货 |
| `sandbox` | `Bool` | 是否为沙盒订单 |
| `paidAmount` | `Double?` | 支付金额 |
| `paidCurrency` | `String` | 支付币种 |
| `cpOrderId` | `String` | 游戏服订单号 |
| `extra` | `String` | 扩展信息 |
| `isPaid` | `Bool` | 是否已支付，等价于 `status == 2` |

### 10.3 恢复购买

```swift
let orders = try await NicePlay.pay.restorePurchases()
let recovered = try await NicePlay.pay.recoverPurchases()
```

返回 `[NPOrder]`。`restorePurchases` 恢复 App Store 交易，`recoverPurchases` 重新校验历史订单。

### 10.4 查询待处理订单

```swift
let pending = try await NicePlay.pay.pendingDeliveries()
```

返回待处理的 `[NPOrder]`。应用初始化完成或登录成功后可以调用，用于处理未完成的客户端发货订单。

### 10.5 确认发货

```swift
let order = try await NicePlay.pay.confirmDelivered(
    orderId: orderId
)
```

参数 `orderId` 为订单编号，返回已确认的 `NPOrder`。只有客户端完成发货后才调用此接口。
