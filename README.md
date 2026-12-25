# NicePlay iOS SDK 接入文档

版本：0.3.12
平台：iOS 15+
语言：Swift 5+
更新时间：2026-12-25

## 1. 接入前准备

请向 NicePlay 管理员获取 `baseURL`、`appId` 和 `appKey`。
## 2. 集成方式

当前交付方式为 Swift Package Manager。

1. 打开 Xcode，选择 `File > Add Package Dependencies`。
2. 输入仓库地址：

```text
https://github.com/HzNaiWan/NicePlay-iOS-SDK.git
```

3. 版本规则选择 `Up to Next Major Version`，或选择允许的版本范围。
4. 选择产品 `NicePlaySDK`，加入应用 Target。
5. 在需要使用的 Swift 文件中导入：

```swift
import NicePlaySDK
```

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

## 3. 初始化

在应用启动时调用一次 `NicePlay.initialize`。建议放在 `AppDelegate.application(_:didFinishLaunchingWithOptions:)` 中。初始化成功后才能调用 `start` 和登录接口。

```swift
import UIKit
import NicePlaySDK

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        var options = NicePlayOptions(
            baseURL: "https://api.niceplay.net",
            appId: "替换为游戏编号",
            appKey: "替换为客户端密钥"
        )
        options.googleClientID = "YOUR_GOOGLE_CLIENT_ID"
        options.autoGuestLogin = false
        options.adjustSandbox = true // 正式包关闭
        options.debug = true         // 正式包关闭

        guard NicePlay.initialize(
            options,
            application: application,
            launchOptions: launchOptions
        ) else {
            return false
        }
        return true
    }
}
```

### 3.1 初始化参数

| 参数 | 类型 | 是否必填 | 默认值 | 说明 |
|---|---|---:|---|---|
| `baseURL` | `String` | 是 | 无 | NicePlay 服务地址 |
| `appId` | `String` | 是 | 无 | 游戏 App ID |
| `appKey` | `String` | 是 | 无 | 客户端密钥 |
| `googleClientID` | `String?` | 条件 | 空 | 使用 Google 登录时必填 |
| `language` | `String` | 否 | 空 | 语言代码，不传则跟随系统 |
| `region` | `String` | 否 | 空 | 两位国家或地区代码，例如 `CN`、`KR` |
| `autoGuestLogin` | `Bool` | 否 | `true` | 没有历史会话时是否直接游客登录 |
| `adjustSandbox` | `Bool` | 否 | `false` | Adjust 联调时开启，必须匹配后台环境 |
| `debug` | `Bool` | 否 | `false` | 输出调试日志，正式包关闭 |
| `requireExplicitConsent` | `Bool` | 否 | `false` | 是否要求玩家逐项选择数据用途 |

## 4. 初始化和登录

初始化和登录流程分为两步：先调用 `NicePlay.initialize`，再在首屏可见后调用 `start` 和 `login`。

```swift
final class LoginViewController: UIViewController {
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        NicePlay.onLogin = { [weak self] user in
            guard let self else { return }
            self.loginGameServer(
                userId: user.userId,
                token: user.token
            )
        }

        NicePlay.onLogout = { [weak self] in
            self?.showLoginPage()
        }

        NicePlay.onBindingsChanged = { [weak self] user in
            self?.refreshAccount(user)
        }

        Task { @MainActor in
            do {
                _ = try await NicePlay.start(from: self)
                _ = try await NicePlay.login(from: self)
            } catch {
                self.showRetryButton()
            }
        }
    }
}
```

### 4.1 `NicePlay.start`

```swift
let config: NPInitConfig = try await NicePlay.start(from: presenter)
```

`NicePlay.initialize` 每个进程调用一次，负责准备 SDK 基础配置。`start` 每次进入游戏时调用一次，负责拉取后台配置，处理必选协议和适用的 UMP 流程。`start` 返回 `NPInitConfig`，也可以通过 `NicePlay.initConfig` 读取最近配置。

网络不可用时，`start` 或登录接口会返回错误。游戏应停留在当前页面并提供重试入口。

### 4.2 `NicePlay.login`

```swift
let user: NPUser = try await NicePlay.login(from: presenter)
```

登录策略如下：

1. 有上一次会话时优先自动恢复。
2. 没有会话且 `autoGuestLogin == true` 时使用游客登录。
3. `autoGuestLogin == false` 时显示登录方式选择界面。

`NPUser` 常用字段：

| 字段 | 说明 |
|---|---|
| `userId` | NicePlay 用户 UID |
| `token` | 给游戏服务器校验的登录令牌 |
| `authType` | 登录方式，例如 `GUEST`、`APPLE`、`GOOGLE` |
| `newUser` | 是否首次创建账号 |
| `loginReason` | 登录原因，例如 `AUTO`、`LOGIN`、`SWITCH` |
| `deleteAt` | 注销冷静期时间，0 表示正常账号 |
| `binds` | 已绑定的第三方账号列表 |

在线登录后，游戏服务器应调用服务端接口验证 `userId` 和 `token`，验证通过后再加载存档和进服。不要只在客户端判断登录成功。

### 4.3 其他登录接口

```swift
// 显示 SDK 登录方式选择页
let user = try await NicePlay.showLogin(from: presenter)

// 游客登录。适用于自定义登录界面
let guest = try await NicePlay.loginGuest()

// 指定渠道登录
let appleUser = try await NicePlay.login(with: NPAuthType.apple, from: presenter)
```

可用渠道通常包括 `APPLE`、`GOOGLE`、`FACEBOOK` 和 `TIKTOK`，实际以后台下发配置为准。

## 5. 回调和账号管理

```swift
NicePlay.onLogin = { user in
    // 登录、自动恢复或切换账号后回调
}

NicePlay.onLogout = {
    // 回到游戏登录页，停止旧账号任务
}

NicePlay.onBindingsChanged = { user in
    // 绑定或解除绑定后刷新账号信息
}
```

常用账号接口：

```swift
NicePlay.showAccountCenter(from: presenter)
let result = try await NicePlay.bind(
    NPAuthType.apple,
    from: presenter
)
let user = try await NicePlay.switchAccount(
    switchTicket: switchTicket
)
let user = try await NicePlay.unbind(NPAuthType.apple)
try await NicePlay.logout()
let result = try await NicePlay.deleteAccount()
let user = try await NicePlay.cancelAccountDeletion()
```

用户中心已经包含绑定、切换账号、退出登录、注销账号和隐私入口。登录后再打开用户中心。

## 6. 系统回调

UIKit 工程在 `AppDelegate.application(_:open:options:)` 中转发：

```swift
func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
) -> Bool {
    if NicePlay.application(app, open: url, options: options) {
        return true
    }
    return false // 交给游戏自己的路由处理
}
```

SwiftUI 工程必须在 App 根视图上添加 `onOpenURL`：

```swift
@main
struct GameApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .onOpenURL { url in
                    _ = NicePlay.application(open: url)
                }
        }
    }
}
```

UIKit 工程使用 `AppDelegate`，SceneDelegate 工程使用 `scene(_:openURLContexts:)`。每个回调只转发一次。

## 7. 隐私、ATT 和 UMP

`NicePlay.start` 负责 NicePlay 协议和适用的 UMP 流程。ATT 是 iOS 系统授权，SDK 不会因为 `start` 自动弹出。游戏应在合适的前台场景单独请求：

```swift
let authorized = await NicePlay.privacy.requestTrackingAuthorization()
```

需要 ATT 时，`Info.plist` 必须有 `NSUserTrackingUsageDescription`。

隐私设置入口：

```swift
if NicePlay.privacy.isPrivacyOptionsRequired {
    await NicePlay.privacy.showPrivacyOptions(from: presenter)
}
```

协议和客服链接：

```swift
NicePlay.privacy.openPrivacyPolicy()
NicePlay.privacy.openTerms()
NicePlay.privacy.openSupport()
```

## 8. 角色上报

角色创建、进入区服、升级和退出时调用 `NicePlay.reportRole`，使用稳定的角色 ID 和真实区服编号。

```swift
let role = NPRole(
    roleId: "role_10001",
    roleName: "Warrior",
    serverId: "1",
    serverName: "S1",
    level: 12,
    vipLevel: 2
)

// 创建角色
try await NicePlay.reportRole(
    NPRoleEvent.create,
    role: role
)

// 进入游戏，每次进入都上报
try await NicePlay.reportRole(
    NPRoleEvent.enter,
    role: role
)

// 角色升级后更新等级再上报
var updatedRole = role
updatedRole.level = 13
try await NicePlay.reportRole(
    NPRoleEvent.levelUp,
    role: updatedRole
)

// 退出游戏或返回选角界面
try await NicePlay.reportRole(
    NPRoleEvent.exit,
    role: updatedRole
)
```

`roleId` 必填，最长 64 个字符。单服游戏可以省略 `serverId`。SDK 会记录最近一次角色信息，后续支付未传角色时可自动补充。

## 9. 支付

```swift
let products = try await NicePlay.pay.queryProducts()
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
let pending = try await NicePlay.pay.pendingDeliveries()
let delivered = try await NicePlay.pay.confirmDelivered(
    orderId: order.orderId
)
```

## 10. 广告

```swift
let result = try await NicePlay.ads.showRewarded(
    placement: "revive",
    from: presenter
)
let status = try await NicePlay.ads.confirmReward(
    rewardId: result.rewardId
)
let shown = await NicePlay.ads.showInterstitial(
    placement: "home",
    from: presenter
)
```

只有在 `confirmReward` 返回已验证状态后才发放奖励。广告和 UMP 需要按文档配置 `GADApplicationIdentifier` 等 `Info.plist` 项。
