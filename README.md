# NICEPLAY iOS SDK

给 iOS 游戏接入 NICEPLAY 的登录、支付、广告、隐私合规、归因和错误监控。Swift 编写，最低支持 iOS 15。Unity 通过后续的桥接层调用。

> **当前状态（0.3.2）**：已在 Mac 上用 Xcode 27.2 编译通过（2026-12-08）：`NicePlayCore` 的 35 个测试全过（其中 6 个联调用例在没给服务地址时跳过），`NicePlaySDK` 连同全部第三方依赖和示例应用，模拟器（Debug）和真机架构（Release）都能编译。示例应用能装进 iOS 27.2 模拟器并启动。**还没有用真实的 appId / appKey 跑过登录，第三方登录、内购、广告也没有在真机上点过。**

## 模块

| 模块 | 内容 | 依赖 |
| --- | --- | --- |
| `NicePlayCore` | 协议核心：请求签名、接口封装、登录状态与离线游客、广告策略、补单规则、错误上报队列 | 只依赖 Foundation，macOS 和 Linux 上都能编译和测试 |
| `NicePlaySDK` | 第三方登录、App Store 内购、AdMob、同意弹窗与“允许跟踪”询问、Adjust、自带界面 | iOS 15 及以上 |
| `Demo` | 示例应用，每个功能一个按钮 | |

## 编译与测试

```bash
# 只跑协议核心的测试。在 Mac 上要加 NICEPLAY_CORE_ONLY=1：swift test 是给 macOS 编译的，
# 而各渠道的 SDK 只有 iOS 版本，不加会报 "no library for this platform"。Linux 上加不加都一样。
NICEPLAY_CORE_ONLY=1 swift test

# 对着一个正在运行的 NICEPLAY 服务联调
NICEPLAY_CORE_ONLY=1 NP_BASE_URL=https://你的服务地址 NP_APP_ID=10001 NP_APP_KEY=xxx swift test

# 命令行编译示例应用（模拟器，不签名）
cd Demo && xcodegen && xcodebuild -project NicePlayDemo.xcodeproj -scheme NicePlayDemo -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build

# 示例应用（需要 Mac、Xcode 26.2 及以上）
brew install xcodegen
cd Demo && xcodegen && open NicePlayDemo.xcodeproj
```

示例应用的服务地址、appId、appKey 写在 `Demo/Sources/DemoApp.swift` 开头的 `DemoConfig` 里；各渠道要求写进 Info.plist 的值在 `Demo/project.yml` 里，都是占位值。

### 首次编译检查清单

2026-12-08 第一次真实编译的结果：

1. **依赖版本**（`Package.swift`）：版本下限和产品名都不用改。实际解析到的是 Google 移动广告 13.13.0、同意弹窗（UMP）3.1.0、Google 登录 8.0.0、Facebook 18.1.1、TikTok 2.5.0、Adjust 5.8.2。
2. **广告**（`NPAds.swift`）、**同意弹窗**（`NPPrivacy.swift`）、**Facebook 登录**、**Adjust**（`NPAnalytics.swift`）：接口写法都对，没有改代码。只有一条弃用警告：`paidEventHandler` 建议改用代理方法，目前仍可用。
3. **TikTok 登录**（`NPAuthProviders.swift`）：取消登录的错误码是 `.cancelled`，原来写成了 `.cancel`，已改。这是唯一一处编译错误。
4. **Swift 6 语言模式**：包按 Swift 5 语言模式编译，没有变。数据类型里有 `[String: Any]`，没有标成 `Sendable`，在 Swift 6 模式下会有并发相关的报错。

5. **CocoaPods**（`NicePlaySDK.podspec`）：依赖能解析，用 CocoaPods 1.x 接进一个空应用后模拟器编译通过。但 Xcode 27 最低只支持 iOS 15，而 Adjust、Google、TikTok 等几个第三方库自己声明的最低版本是 iOS 9 到 12，直接编译会报 `The iOS Simulator deployment target 'IPHONEOS_DEPLOYMENT_TARGET' is set to 12.0, but the range of supported deployment target versions is 15.0 to 27.2.x`（`pod lib lint` 也因此不过）。接入方的 Podfile 里要加一段，把它们统一抬到 15.0：

   ```ruby
   post_install do |installer|
     installer.pods_project.targets.each do |t|
       t.build_configurations.each do |c|
         c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0' if c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'].to_f < 15.0
       end
     end
   end
   ```

还没验证的：各渠道在真机上的实际行为（需要真实的渠道参数和开发者账号签名）。

## 接入步骤

### 1. 添加依赖和工程配置

Swift Package Manager：在 Xcode 里添加本地包 `niceplay-ios`，把 `NicePlaySDK` 加到游戏的目标里。CocoaPods：

```ruby
pod 'NicePlaySDK', :path => '仓库所在路径'
```

Info.plist 和工程能力（完整示例见 `Demo/project.yml`）：

| 功能 | 需要的配置 |
| --- | --- |
| Apple 登录 | 在工程的 Signing & Capabilities 里添加 Sign in with Apple |
| Google 登录 | URL Scheme：iOS 客户端 ID 倒过来写（`com.googleusercontent.apps.xxx`） |
| Facebook 登录 | `FacebookAppID`、`FacebookClientToken`、`FacebookDisplayName`；URL Scheme `fb` + 应用编号；`LSApplicationQueriesSchemes` 里加 `fbapi` |
| TikTok 登录 | `TikTokClientKey`；URL Scheme 填客户端 Key；`LSApplicationQueriesSchemes` 里加 `tiktokopensdk`、`snssdk1180`、`snssdk1233`；后台 TikTok 渠道的回调地址要是配置了通用链接的 https 地址 |
| 广告 | `GADApplicationIdentifier`（AdMob 应用 ID）；`SKAdNetworkItems`（Google 文档给的列表） |
| “允许跟踪”询问 | `NSUserTrackingUsageDescription`（给玩家看的用途说明） |
| 崩溃收集 | 游戏工程自己集成 Firebase Crashlytics，SDK 会自动把玩家 ID 带进崩溃报告 |

只要启用了任何第三方登录，App Store 审核要求同时提供 Apple 登录，请在后台把 Apple 渠道一起打开。

### 2. 初始化

```swift
import NicePlaySDK

func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    var options = NicePlayOptions(baseURL: "https://你的服务地址", appId: "10001", appKey: "后台里的 appKey")
    options.googleClientID = "xxx.apps.googleusercontent.com"   // 同一个值要加到后台 Google 渠道的客户端 ID 列表
    options.adjustAppToken = "Adjust 应用令牌"
    options.adjustPurchaseEventToken = "收入事件令牌"
    NicePlay.initialize(options, application: application, launchOptions: launchOptions)
    return true
}

// 第三方登录完成后跳回游戏
func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    NicePlay.application(app, open: url, options: options)
}
```

只放 `appKey`，不要把服务端密钥 `serverSecret` 放进客户端。

### 3. 启动与登录

```swift
NicePlay.onLogin = { user in /* 进入游戏；离线游客联网后会再通知一次，此时 userId 从空变成真实 ID */ }
NicePlay.onLogout = { /* 回到登录界面 */ }
NicePlay.onBindingsChanged = { user in /* 玩家没变，绑定或解除了第三方账号：刷新账号界面即可 */ }

do {
    try await NicePlay.start()          // 拉配置、隐私流程、初始化广告和归因
    let user = try await NicePlay.login()   // 自动登录；首次启动默认直接以游客进入
} catch let error as NPError {
    // error.isCancelled：玩家拒绝了隐私政策，停在启动界面，允许再次调用 start
}
```

- `start` 还在进行时就调 `login` 也可以：这次登录会等 `start` 成功后自动继续（`start` 失败则抛同样的错误）。
- `user.loginReason`（`NPLoginReason`）：`login` 首次登录、`auto` 自动登录、`switched` 换了玩家（游戏要按新玩家重新进服）、`resync` 离线游客补登录（不用重新进服）。绑定、解绑不再触发 `onLogin`，改为 `onBindingsChanged`。
- 没网时 `login` 返回离线游客（`user.offline` 为 true，`userId` 为空），游戏可以先用 `NicePlay.guestId` 作为本地存档的键。
- 游戏设置界面放一个“账号”按钮调 `NicePlay.showAccountCenter()`：界面上叫“通行证”，绑定和解绑第三方账号、切换账号、退出、注销、隐私设置、协议、客服都在里面。自带界面按 NICEPLAY 设计稿绘制，见 `docs/sdk-integration-guide.md` 的“自带界面”；示例应用里的“界面预览”按钮可以用假数据查看每个界面。
- 想自己做界面：`NicePlay.login(with: NPAuthType.apple)`、`NicePlay.bind(_:)`、`NicePlay.switchAccount(switchTicket:)`、`NicePlay.unbind(_:)`、`NicePlay.logout()`、`NicePlay.deleteAccount()`、`NicePlay.cancelAccountDeletion()`。
- **注销冷静期**：后台“隐私合规”里配了冷静期天数时，`deleteAccount()` 返回的 `deleted` 为 false，账号在 `deleteAt` 才正式注销；玩家期内用 `login`、`showLogin` 重新登录，SDK 会问他是否保留账号。
- **角色上报**：创建角色、进入游戏、升级、退出时调 `try await NicePlay.reportRole(NPRoleEvent.enter, role: NPRole(roleId: "角色ID", roleName: "名字", serverId: "1", level: 12))`。角色显示在后台玩家详情里；之后下单没填角色时 SDK 自动补上。没网时先存本地，联网补报。

### 4. 支付

```swift
let products = try await NicePlay.pay.queryProducts()   // localizedPrice 为空的商品不要展示购买入口
let order = try await NicePlay.pay.purchase(NPPurchaseRequest(productCode: "coins_100", roleId: "角色ID", cpOrderId: "游戏侧订单号"))
```

- `purchase` 返回时订单已入账。有游戏服的游戏由 NICEPLAY 服务器通知游戏服发货，客户端只需要刷新界面；由客户端发货的游戏（`order.needClientDeliver`）发完道具后调 `NicePlay.pay.confirmDelivered(orderId:)`，启动时用 `pendingDeliveries()` 补发。
- 断网、闪退造成的掉单由 SDK 自动补：登录后和回到前台时会把没处理完的交易重新提交。
- 抛出错误码 2205 表示付款待确认（例如“请求购买”等家长批准），批准后 SDK 会自动入账。
- 有去广告这类非消耗型商品时，App Store 审核要求提供“恢复购买”按钮：调 `NicePlay.pay.restorePurchases()`。是否已拥有用 `NicePlay.pay.hasEntitlement("no_ads")`。
- iOS 上没有 MyCard。

### 5. 广告

```swift
NicePlay.ads.setPassedLevel(level)      // 每过一关调一次，用于新手关卡保护

if NicePlay.ads.isRewardedReady {
    let result = try await NicePlay.ads.showRewarded(placement: "revive")
    // 游戏服发奖：把 result.rewardId 交给游戏服，由它调 /sdk/server/v1/ad/reward/claim
    // 客户端发奖：result.rewarded 为 true 时发；后台开了服务端校验时先调 confirmReward(rewardId:)
}

await NicePlay.ads.showInterstitial(placement: "level_end")   // 被策略拦下或没准备好时返回 false，不需要自己计时
```

什么时候能出广告（新手保护、间隔、每日上限、去广告）都在后台“广告配置”里设置。

### 6. 隐私

`start` 会按顺序处理：隐私政策同意、数据使用同意弹窗（按地区）、“允许跟踪”询问（后台“隐私配置”里开启）。游戏只需要：

- `NicePlay.privacy.isPrivacyOptionsRequired` 为 true 时，在设置界面提供“隐私设置”按钮，调 `NicePlay.privacy.showPrivacyOptions()`。用了账号中心的话，里面已经有。
- 隐私政策、用户协议、客服入口：`openPrivacyPolicy()`、`openTerms()`、`openSupport()`。
- 后台把协议版本号调高后，SDK 会在下次 `start` 时让玩家重新同意，游戏不用处理。
- 后台开了“韩国条款页”时，韩国地区的玩家看到逐项开关的条款页（地区取 `NicePlayOptions.region`，没填用设备地区）。推送两项的结果用 `NicePlay.privacy.pushConsent`、`nightPushConsent` 读取，游戏设置里的开关用 `setPushConsent(_:nightPushConsent:)` 修改。SDK 只记录和同步同意，发不发推送由游戏自己的推送服务按这个结果决定。

### 7. 其他

```swift
let notices = try await NicePlay.notices()                    // 公告，popup 为 true 的建议登录后自动弹
let gift = try await NicePlay.redeemGift(code: "ABCD1234")    // 仅客户端发道具的游戏用
NicePlay.analytics.trackEvent("Adjust 事件令牌")
NicePlay.analytics.onEvent = { name, params in }              // SDK 内置事件（np_login、np_enter_game 等），可转发给自己的数据平台
NicePlay.ads.onAdEvent = { event in }                         // 广告状态：shown 时暂停游戏和声音，closed 时恢复
NicePlay.openAppSettings()                                    // 打开系统里本应用的设置页
NicePlay.requestReview()                                      // 请玩家评分：系统评分窗口，是否弹出由系统决定
NicePlay.reportError(code: "LOAD_SAVE", message: "存档读取失败")   // 进后台“错误日志”，不要带令牌和个人信息
```

内置事件的完整列表、三端差异和提测前的验收清单见 `docs/sdk-integration-guide.md`。要把某个内置事件同时发给 Adjust，在 `NicePlayOptions.adjustEventTokens` 里填“事件名 → 令牌”。购买时没有页面参数也可以，需要指定弹窗所在页面时用 `NicePlay.pay.purchase(_:from:)`。

## 和 Android 的差异

| | Android | iOS |
| --- | --- | --- |
| 接口风格 | 回调 `NpCallback` | async/await |
| 第三方登录 | Google、Facebook、TikTok | Apple、Google、Facebook、TikTok |
| 卸载重装后的游客 | 变成新游客 | 还是原来的账号（标识存在钥匙串） |
| MyCard | 有（仅非商店包） | 没有 |
| “允许跟踪”询问 | 没有 | 有 |
| 评分 | 打开 Google Play 页面 | 系统评分窗口 |
| 韩国条款页 | 对话框加勾选框 | 单独一页加开关 |

## 错误码

`NPError.code` 大于 0 是服务器返回的错误码（见 `docs/sdk-api.md`），小于 0 是 SDK 本地的：

| 错误码 | 含义 |
| --- | --- |
| -1 | 网络问题（连不上、超时、服务器 5xx），可以稍后重试 |
| -2 | 玩家取消 |
| -3 | 没有先调用 `NicePlay.initialize` |
| -4 | 需要登录 |
| -5 | 第三方登录渠道报错，或后台没配置这个渠道 |
| -6 | App Store 内购不可用或报错 |
| -7 | 广告没准备好、被策略拦下或展示失败 |
| -8 | 服务器返回了看不懂的内容 |
| -9 | 同类操作正在进行中 |
| -10 | 调用时传的参数不对（如角色上报没有角色 ID） |
