# NICEPLAY iOS SDK 0.3.4

适用于 iOS 15 及以上，使用 Swift 5 语言模式。源码包包含协议核心 NicePlayCore、游戏接入模块 NicePlaySDK 和示例应用。

## 从旧版升级

- 使用 `niceplay-ios-0.3.4-source.zip` 整体替换旧版引用，清理同一 SDK 的重复引用，重新编译宿主。不要把其他版本的二进制和此版源码混用。
- **有未绑定游客时先验证原地升级。** 新版按游戏和服务地址隔离数据。只有原地址明确、游戏编号与旧缓存匹配、旧游客标识有效且新分区还未创建游客时，才尝试一次性导入。第一次初始化之前设置 `options.legacyStorageBaseUrl` 为原服务地址。新装和历史环境未知时留空。
- 不导入旧登录令牌和授权记录。引导绑定用户使用原渠道重新登录。覆盖安装后比较游戏角色、区服、余额、存档及待发货订单。同一进程切换游戏或环境需重启。
- `NicePlay.initialize` 返回 `Bool`。检查返回值后再启动。若曾直接保存函数引用，检查引用类型。Firebase 与 Adjust 的本次运行授权默认关闭。旧版购买令牌只用于防止普通事件误报，购买收入改由后台配置。

## 编译与测试

在包含 Package.swift 的解压目录运行以下命令。示例应用默认使用占位配置，实际联调前替换 DemoConfig 和工程中对应的渠道参数。

```sh
NICEPLAY_CORE_ONLY=1 swift test --skip LiveServerTests
cd Demo
xcodegen generate
open NicePlayDemo.xcodeproj
```

AdMob 应用 ID 可选的修订包使用 Xcode 27.1 通过 65 项离线核心测试及 iOS、模拟器 arm64 核心模块编译。此前的 0.3.4 版本通过 SwiftPM 与 CocoaPods 独立示例工程 Release 编译和链接，覆盖 iOS arm64 与模拟器 arm64、x86_64。此前验证使用 Meta 18.1.1、Google Mobile Ads 13.13.0、UMP 3.1.0、Google Sign-In 8.0.0、TikTok 2.5.0、Adjust 5.8.2。修订包仍需在完整宿主中复测。实际解析版本可能随依赖更新而变化，应保留游戏自己的锁文件。

以上没有验证游戏的生产配置、签名、第三方账号回跳、商店付款、真机广告和 Adjust 报表。请在发布前使用游戏自己的测试配置复测。

## 接入步骤

### 1. 添加依赖和工程配置

Swift Package Manager 添加解压后的本地包 `niceplay-ios` 并选择产品 `NicePlaySDK`。使用 CocoaPods 时，指向包含 `NicePlaySDK.podspec` 的源码包根目录。在下面示例中将 target 和 SDK 路径替换成项目实际值。已有 post_install 时请合并设置。

```ruby
platform :ios, '15.0'
use_frameworks! :linkage => :static
target 'Game' do
  pod 'NicePlaySDK', :path => '../NicePlaySource'
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      version = config.build_settings['IPHONEOS_DEPLOYMENT_TARGET']
      if version && version.to_f < 15.0
        config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
      end
      config.build_settings['BUILD_LIBRARY_FOR_DISTRIBUTION'] = 'NO' if target.name.start_with?('TikTokOpen')
    end
  end
end
```

Info.plist 和工程能力（完整示例见 `Demo/project.yml`）：

| 功能 | 需要的配置 |
| --- | --- |
| Apple 登录 | 在工程的 Signing & Capabilities 里添加 Sign in with Apple |
| Google 登录 | URL Scheme：iOS 客户端 ID 倒过来写（`com.googleusercontent.apps.xxx`） |
| Facebook 登录 | `FacebookAppID`、`FacebookClientToken`、`FacebookDisplayName`；URL Scheme `fb` + 应用编号；`LSApplicationQueriesSchemes` 里加 `fbapi` |
| TikTok 登录 | `TikTokClientKey`；URL Scheme 填客户端 Key；`LSApplicationQueriesSchemes` 里加 `tiktokopensdk`、`snssdk1180`、`snssdk1233`；后台 TikTok 渠道的回调地址要是配置了通用链接的 https 地址 |
| 广告与 UMP | 将布尔项 `GADDelayAppMeasurementInit` 设为 `YES`，延迟自动测量。使用广告或 UMP 时再填 `GADApplicationIdentifier`，投放广告时按需设置 `SKAdNetworkItems` |
| “允许跟踪”询问 | `NSUserTrackingUsageDescription`（给玩家看的用途说明） |
| 崩溃收集 | 游戏工程自己集成 Firebase Crashlytics，仅在用户授权且满足启动和系统条件时转发 |

按游戏支持的渠道核对后台配置、应用标识、回调地址和签名。需要 Apple 登录时，在后台和工程里同时开启。

### 2. 初始化

```swift
import UIKit
import NicePlaySDK

func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    var options = NicePlayOptions(baseURL: "https://sdk.example.org", appId: "10001", appKey: "后台里的 appKey")
    options.googleClientID = "xxx.apps.googleusercontent.com"   // 同一个值要加到后台 Google 渠道的客户端 ID 列表
    options.adjustSandbox = true   // 仅测试包。正式包必须设为 false
    // 仅旧地址已确认的原地升级，在此设置 options.legacyStorageBaseUrl
    return NicePlay.initialize(options, application: application, launchOptions: launchOptions)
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

// 两个布尔值来自游戏分别获得的授权，未选择时传 false。
NicePlay.analytics.setConsent(firebase: firebaseGranted, adjust: adjustGranted)
do {
    try await NicePlay.start()          // 拉配置、隐私流程、初始化广告和归因
    let user = try await NicePlay.login()   // 自动登录；首次启动默认直接以游客进入
} catch let error as NPError {
    // error.isCancelled：玩家拒绝了隐私政策，停在启动界面，允许再次调用 start
}
```

- `start` 还在进行时就调 `login` 也可以：这次登录会等 `start` 成功后自动继续（`start` 失败则抛同样的错误）。
- `user.loginReason`（`NPLoginReason`）：`login` 首次登录、`auto` 自动登录、`switched` 换了玩家（游戏要按新玩家重新进服）、`resync` 离线游客补登录（不用重新进服）。绑定、解绑不再触发 `onLogin`，改为 `onBindingsChanged`。
- 检查 `user.offline`。离线游客的 `userId` 可能为空。首次离线时可使用 `NicePlay.guestId` 临时区分存档，补登录后核对原账号再同步。
- 游戏设置界面放一个“账号”按钮调 `NicePlay.showAccountCenter()`：界面上叫“通行证”，绑定和解绑第三方账号、切换账号、退出、注销、隐私设置、协议、客服都在里面。示例应用里的“界面预览”按钮可以用假数据查看每个界面。
- 想自己做界面：`NicePlay.login(with: NPAuthType.apple)`、`NicePlay.bind(_:)`、`NicePlay.switchAccount(switchTicket:)`、`NicePlay.unbind(_:)`、`NicePlay.logout()`、`NicePlay.deleteAccount()`、`NicePlay.cancelAccountDeletion()`。
- **注销冷静期**：后台“隐私合规”里配了冷静期天数时，`deleteAccount()` 返回的 `deleted` 为 false，账号在 `deleteAt` 才正式注销；玩家期内用 `login`、`showLogin` 重新登录，SDK 会问他是否保留账号。
- **角色上报**：创建角色、进入游戏、升级、退出时调 `try await NicePlay.reportRole(NPRoleEvent.enter, role: NPRole(roleId: "角色ID", roleName: "名字", serverId: "1", level: 12))`。角色显示在后台玩家详情里；之后下单没填角色时 SDK 自动补上。没网时先存本地，联网补报。

### 4. 支付

```swift
let products = try await NicePlay.pay.queryProducts()   // localizedPrice 为空的商品不要展示购买入口
let order = try await NicePlay.pay.purchase(NPPurchaseRequest(productCode: "coins_100", roleId: "角色ID", cpOrderId: "游戏侧订单号"))
```

- `purchase` 返回时订单已入账。有游戏服的游戏由 NICEPLAY 服务器通知游戏服发货，客户端只需要刷新界面；由客户端发货的游戏（`order.needClientDeliver`）发完道具后调 `NicePlay.pay.confirmDelivered(orderId:)`，启动时用 `pendingDeliveries()` 补发。
- 先核对有效的 Apple 订单绑定。客户端发货须按订单号防重，确认失败只重试确认。切号后不要把原玩家订单发给当前账号。已退款或凭据不符时停止发货。
- 断网、闪退造成的掉单由 SDK 自动补：登录后和回到前台时会把没处理完的交易重新提交。
- 抛出错误码 2205 表示付款待确认（例如“请求购买”等家长批准），批准后 SDK 会自动入账。
- 有去广告这类非消耗型商品时，提供“恢复购买”按钮：调 `NicePlay.pay.restorePurchases()`。是否已拥有用 `NicePlay.pay.hasEntitlement("no_ads")`。
- iOS 上没有 MyCard。

### 5. 广告

**AdMob 应用 ID 可选。** 不接入广告或 UMP 时可以省略 `GADApplicationIdentifier`。应用 ID 应为 `ca-app-pub-` 加 16 位数字、`~` 和 10 位数字。请勿填入含 `/` 的广告单元 ID、未展开的变量或示例 ID。原生 SDK 只检查宿主 Info.plist 中的值，后台下发不能替代。应用 ID 缺失、空白或格式无效时不会启动 Mobile Ads 或请求 UMP，`NicePlay.privacy.canRequestAds` 和广告就绪状态保持为 false，登录和支付仍可使用。保留三方编译依赖，避免宿主其他插件提前启动广告。

后台要求 UMP 时，缺少应用 ID、当次更新失败或未获许可均会关闭广告、Firebase 和 Adjust。请按实际隐私要求配置 UMP。未要求 UMP 时，Firebase 与 Adjust 仍需各自授权并通过 ATT。测试时分别用无 ID、空白 ID、有效测试 ID 冷启动，核对未授权与撤回后的状态，检查只有测试 ID 和授权条件均满足时才请求测试广告。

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

`start` 会按顺序处理：隐私政策同意、数据使用同意弹窗（按地区）、“允许跟踪”询问（后台“隐私配置”里开启）。这些状态与单独的分析授权共同决定是否可转发数据。

- `NicePlay.privacy.isPrivacyOptionsRequired` 为 true 时，在设置界面提供“隐私设置”按钮，调 `await NicePlay.privacy.showPrivacyOptions()`。用了账号中心的话，里面已经有。
- 隐私政策、用户协议、客服入口：`openPrivacyPolicy()`、`openTerms()`、`openSupport()`。
- 后台把协议版本号调高后，SDK 会在下次 `start` 时让玩家重新同意，游戏不用处理。
- 后台开了“韩国条款页”时，韩国地区的玩家看到逐项开关的条款页（地区取 `NicePlayOptions.region`，没填用设备地区）。推送两项的结果用 `NicePlay.privacy.pushConsent`、`nightPushConsent` 读取，游戏设置里的开关用 `setPushConsent(_:nightPushConsent:)` 修改。SDK 只记录和同步同意，发不发推送由游戏自己的推送服务按这个结果决定。

### 7. 授权与 Adjust

每次启动分别读取 Firebase 和 Adjust 的真实授权并设置。改变选择时再次调用 `NicePlay.analytics.setConsent(firebase:adjust:)`，同时传两个当前值。ATT 需要已授权。启用 UMP 时，本次更新须成功且允许请求。不要让其他插件提前启动同一服务或重复记录事件。

- 云端按平台和环境配置。仅当启动响应没有 `adjust` 字段时才使用本地应用令牌和普通事件映射。云端禁用、配置无效或环境不一致时停止转发。
- `NicePlay.analytics.onAttributionChanged` 接收异步快照，`attribution` 与 `adid` 可用于读取当前值。未授权或尚未取得时可能为空。
- Universal Links 从 AppDelegate 或 SceneDelegate 转给 `NicePlay.analytics.handleDeepLink(url.absoluteString)`。只接收已登记的 HTTPS 域名。用 `onDeepLink` 接收链接和延迟标记，业务自行校验路由，不记录原始 URL。
- 购买收入只使用云端 CLIENT 或 S2S 的一条路径。CLIENT 校验订单状态、实付金额和币种、环境与付款时的配置版本。普通事件不可使用购买或首购令牌。

### 8. 其他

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

游戏转发内置事件前应检查对应授权。购买时需要指定弹窗所在页面时用 `NicePlay.pay.purchase(_:from:)`。

## 和 Android 的差异

| | Android | iOS |
| --- | --- | --- |
| 接口风格 | 回调 `NpCallback` | async/await |
| 第三方登录 | Google、Facebook、TikTok | Apple、Google、Facebook、TikTok |
| 游客标识 | 保存在应用数据中 | 保存在钥匙串中。卸载重装后不能保证恢复，请提前绑定 |
| MyCard | 有（仅非商店包） | 没有 |
| “允许跟踪”询问 | 没有 | 有 |
| 评分 | 打开 Google Play 页面 | 系统评分窗口 |
| 韩国条款页 | 对话框加勾选框 | 单独一页加开关 |

## 错误码

`NPError.code` 大于 0 是服务器返回的错误码，小于 0 是 SDK 本地的：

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
