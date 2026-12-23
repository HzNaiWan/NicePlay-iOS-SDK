# NICEPLAY iOS SDK 0.3.12

## 客户端升级范围

**0.3.12** 由 SDK 按后台地区策略管理四项隐私偏好。先确认 `/sdk/client/v1/init` 返回 `purposePolicy`，服务端已支持 `/ops/default-consent`、带策略版本的运营票据和 `/log/startup`，再整体升级客户端。请把游戏设置中的入口接到 SDK 隐私偏好页，移除启动或登录时写入固定开关值的代码。首次初始化时传入游戏语言，留空跟随设备。

### 隐私偏好弹窗与地区语言

在线初始化、启动协议和登录完成后，SDK 只询问仍待选择的用途。首屏显示用途摘要，玩家点「全部允许」或「全部拒绝」一次即可完成，也可以点「按项选择」后保存。取消不提交。已拒绝、无需询问或被禁用的用途不随批量按钮改变。拒绝不影响登录、游戏和购买。不得用预填布尔值代替玩家操作。

隐私偏好弹窗和设置页使用当次有效 `purposePolicy.region`，由服务端识别，游戏无需传地区。CN 用简体中文，TW、HK、MO 用繁体中文，JP、KR、TH、VN、ID 分别用日语、韩语、泰语、越南语和印尼语。AE、BH、DZ、EG、IQ、JO、KW、LB、LY、MA、MR、OM、PS、QA、SA、SD、SY、TN、YE 使用阿拉伯语。SG、未适配和未知地区用英语。策略缺失或过期时暂停新授权。其余 SDK 界面仍优先使用游戏指定语言，其次是设备支持的语言，最后用英语。语言不会改变用途许可。

保留游戏设置中的 `try await NicePlay.privacy.showPreferences()` 入口供玩家随时调整。不要重复弹出游戏自绘授权框。广告同意表单与 iOS 跟踪授权各自生效，偏好已保存不能证明第三方已开始采集。升级时验证首次选择、按项撤回、重新启动、换号和跨地区重新初始化。

0.3.8 可继续现有初始化、登录和运营埋点联调。后台订单对账、留存分母和数据质量提示由服务端提供，不要求更换 SDK。

**SDK 最低版本为 0.3.9**。已在线核验、运营统计获准且地区策略仍有效的同一前台会话，在游戏可玩、日活规则开启时，即使票据过期且暂时断网，也能先在本机记录新一天的日活。重连后须重新核验账号、环境、授权和规则才能发送。冷启动未核验不采集。前台空闲且无待发事件时，按签发后约 4～5 分钟错开复查，有数据时按需取票。上传票据仍只在签发后 120 秒内有效。

**SDK 最低版本为 0.3.9**。关闭内嵌客服时，外部 HTTPS 帮助链接可以使用合规的章节锚点。无法发起打开时会尝试已配置的有效客服邮箱。两种方式均不可用时提示玩家。内嵌页仍需匹配允许域名和路径，不能使用查询参数或锚点。

**SDK 最低版本为 0.3.9**。iOS 增加 NicePlay 自有隐私清单。SwiftPM 或 CocoaPods 接入后，归档中应包含 NicePlay 自身的 `PrivacyInfo.xcprivacy`。它说明 SDK 的必需理由 API。请按游戏启用的登录、付费、广告、运营统计与归因功能，复核实际数据用途、跟踪域名和 Xcode 隐私报告。不要覆盖宿主清单。

## 四项隐私偏好与语言（当前源码）

SDK 的“隐私偏好”页提供 Firebase 基础统计、Adjust 广告归因、崩溃诊断和运营统计四个开关。后台按地区、用途分别配置 `DEFAULT_ON`、`ASK` 和 `OFF`。允许默认开启的用途按默认值展示，需要明确选择的用途在首次可用的在线登录后由 SDK 单独询问。玩家可以全部拒绝，不影响登录和购买，也可以从账号中心重新设置。游戏也可在自己的设置菜单直接打开同一页。接入时请移除每次登录自动调用旧授权接口的逻辑，以免覆盖玩家选择。

首次离线、没有完整策略或策略过期时，SDK 暂停可选采集，联网重新取得协议和策略后再评估。地区为 `UNKNOWN` 时禁止默认开启。临时暂停保留玩家此前的关闭记录，恢复时不会补录暂停期间的动作。语言和 `NicePlayOptions.region` 都不会改变服务端地区判断。

界面默认值与实际采集权限分开。登录前、离线游客、未接受必需协议时均不采集。广告和第三方采集须通过适用的 UMP 流程，运营统计按独立用途判断。ATT、Firebase 宿主配置和运营服务端确认仍须单独满足。需要玩家主动同意的地区或人群请在初始化前设 `options.requireExplicitConsent = true`，未选择的项目会保持关闭。默认值不会记作玩家点击同意。

## 运营统计

读取 `NicePlay.privacy.policyStatus` 可查看 `version`、`region`、`opsStatus`、`pending`。策略版本 0 表示没有有效在线策略。`policy_required` 表示策略缺失、待更新或须确认，`disabled` 表示用途或服务暂停，`incompatible` 表示服务端接口暂不兼容。遇到 `reconfirmation_required` 时，上次主动开启没有得到确认，保持停采并提示玩家重新选择。`grant_pending` 表示开启仍在同步，尚未生效。

在主线程读取 `NicePlay.ops.consentStatus`，查看当前玩家的选择及同步进度。未连接玩家会话时为 `unavailable`，没有选择记录时为 `unset`。默认开启或玩家同意后，状态从 `grant_pending` 变为 `granted`。撤回会立即停采并清除本地待发队列，`revoke_pending` 时请提示“本机已停止统计，等待平台确认”。只有 `revoked` 才能显示“平台已确认撤回”。断网时请保留本地数据，原玩家下次在线登录会优先同步。此期间重新同意会返回 false，等待确认撤回后再由玩家主动选择。不要每次登录自动授权。

登录后 SDK 通过 `/ops/default-consent` 核验新玩家的默认偏好或跨会话尚未确认的开启请求，已有撤回优先。服务端尚未支持此接口时保持等待，不回退到手动授权。只有玩家主动修改运营统计时才使用 `NicePlay.ops.setConsent(...)`，返回 true 表示本机已记录选择。以 `NicePlay.ops.status` 判断是否已取得规则。pending 时异步等候，ready 后再用 `await NicePlay.ops.report(...)` 记录本次会话的真实动作，disabled 时停止。不要阻塞游戏启动。可玩状态变化时调用 `NicePlay.ops.setPlayable(...)`。queued 仅表示已在本地排队。

棋盘加载完成且玩家能操作时记一次 `board_enter`，前台恢复后真正重进才生成新 `visitId`，关闭普通弹窗不计。只统计已解锁且能放置物品的空格。商品与价格同时可见才记 `offer_view`，同次展示滚动回来不重记。每件商品每次独立展示使用不同 `viewId`。示例的 `visit-` 和 `offer-` 前缀各占 6 位，原始编号最多 122 位。

普通退出登录和切号时，未上传的记录按原账号隔离。原玩家在同一游戏、环境、授权轮次重新取得票据后，SDK 才会重试仍获准且未超过 72 小时的记录。撤回或注销会清理队列。自定义事件在配置更新后仍须符合发生时与当前的规则。不要补报授权前或规则未就绪时的动作。

仅当 `order_closed` 已启用且选择客户端上报时才使用下例。未交付订单真正到期后报一次，材料已齐时显式传空的 `missingItems`，有缺口时按物品、等级与数量填写。由游戏服结算时，客户端不再重复上报。每次独立动作用不同的 `eventId`。

```swift
// 在主线程的异步订单失效回调中调用，使用本次动作及实际订单的编号。
if NicePlay.ops.status == "ready" {
    let status = await NicePlay.ops.report("order_closed", params: [
        "orderInstanceId": orderInstanceId, "reason": "expire",
        "missingItems": [[String: Any]]()
    ], boardId: "main", eventId: eventId)
    // queued 仅表示本机已入队。
}
```

适用于 iOS 15 及以上，使用 Swift 5 语言模式。源码包包含协议核心 NicePlayCore、游戏接入模块 NicePlaySDK 和示例应用。

## 首次安装

- 统一使用同一版本的构建。内部编译使用仓库源码，对外交付采用 XCFramework 和配套的 SwiftPM 或 CocoaPods 清单。
- 游戏编号与服务地址共同隔离本地身份和缓存。游客可以试玩，默认须先绑定账号才能付款。即使游戏开放游客付款，也建议先绑定，降低重装或换机丢失账号的风险。
- 切换游戏或环境请重启进程，切号后核对角色、区服和权益。
- 检查 `NicePlay.initialize` 的返回值。四项偏好由 SDK 统一管理，具体接入见第 7 节。后台按平台发布应用令牌、事件映射与购买收入策略。

## 预编译包接入

将 `NicePlaySDK-0.3.12.zip` 解压到新目录，在根目录执行 `shasum -a 256 -c SHA256SUMS`。以下两种方式任选一种，使用同一解压目录内配套的依赖锁。

- SwiftPM 添加解压根目录的本地包，选择产品 `NicePlaySDK`。保留 `SPM/NicePlaySDK.xcframework`、`SPM/Package.resolved` 和 `Link/Dependencies.swift`。验证示例时在 `Demo` 目录执行 `xcodegen generate --spec project.yml`，打开生成的工程。
- CocoaPods 在宿主 target 下用 `pod 'NicePlaySDK', :path => '../NicePlayBinary'` 指向解压根目录。按 `Demo/Podfile.example` 合并静态链接和三方依赖设置。验证示例时在全新解压的 `Demo` 目录执行 `xcodegen generate --spec project.cocoapods.yml`、`cp Podfile.example Podfile` 和 `pod install`，打开生成的工作区。

## 源码编译与测试

以下步骤仅用于源码工程。在 `niceplay-ios` 子目录运行以下命令。示例应用默认使用占位配置，实际联调前替换 DemoConfig 和工程中对应的渠道参数。

```sh
NICEPLAY_CORE_ONLY=1 swift test --skip LiveServerTests
cd Demo
xcodegen generate
open NicePlayDemo.xcodeproj
```

SwiftPM 和 CocoaPods 请分别使用同包的框架和依赖锁。独立示例覆盖真机架构与模拟器构建。签名、渠道登录、实际购买、广告展示与归因收件仍需用游戏自己的设备和测试账号验证。

以上没有验证游戏的生产配置、签名、第三方账号回跳、商店付款、真机广告和 Adjust 报表。请在发布前使用游戏自己的测试配置复测。

## 接入步骤

### 1. 添加依赖和工程配置

使用预编译包时按上面的预编译包接入步骤操作。仅在选择源码包时，Swift Package Manager 添加解压后的本地包 `niceplay-ios` 并选择产品 `NicePlaySDK`，CocoaPods 指向包含 `NicePlaySDK.podspec` 的源码包根目录。在下面示例中将 target 和 SDK 路径替换成项目实际值。已有 post_install 时请合并设置。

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
    options.language = ""          // 有游戏语言时传其语言标签，如 "zh-Hant" 或 "ja-JP"
    // options.requireExplicitConsent = true  // 需要明示选择时启用
    return NicePlay.initialize(options, application: application, launchOptions: launchOptions)
}

// 第三方登录完成后跳回游戏
func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    NicePlay.application(app, open: url, options: options)
}
```

只放 `appKey`，不要把服务端密钥 `serverSecret` 放进客户端。

SDK 按游戏语言、设备首个支持的语言、英语的顺序选择文案。支持简体中文、繁体中文、英语、日语、韩语、阿拉伯语、印尼语、泰语和越南语。可传 BCP 47 标签，也接受下划线写法。中文优先识别 Hans 或 Hant，未指定文字时 TW、HK、MO 使用繁体。

游戏运行中切换语言时调用 `NicePlay.setLanguage("ja-JP")`，清空覆盖用 `NicePlay.setLanguage("")`。设置作用于之后打开的 SDK 界面、公告和请求头，初始化时请重新传入游戏保存的语言。系统和第三方表单由各自提供方处理。语言不改变 `region`、设备地区或适用的协议页。

### 3. 启动与登录

```swift
NicePlay.onLogin = { user in /* 进入游戏；离线游客联网后会再通知一次，此时 userId 从空变成真实 ID */ }
NicePlay.onLogout = { /* 回到登录界面 */ }
NicePlay.onBindingsChanged = { user in /* 玩家没变，绑定或解除了第三方账号：刷新账号界面即可 */ }

do {
    try await NicePlay.start()          // 拉配置、处理用户协议和必要的 UMP 流程，不主动申请 ATT
    let user = try await NicePlay.login()   // 自动登录；首次启动默认直接以游客进入
    // SDK 将在在线登录后恢复本机该玩家的偏好。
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

当前游戏的 `NicePlay.initConfig.privacy.guestPayEnabled` 只有在后台返回布尔值 `true` 时才开放在线游客新下单。字段缺失、类型错误或关闭时，游客须先绑定。未登录或离线的玩家不能靠开关付款。游戏切换配置后，重新调用 `NicePlay.start()` 获取最新配置。

下单时服务器会再次检查权限。即便缓存允许，服务端仍可能返回 `2212`（`NPErrorCode.serverGuestPayDisabled`）。SDK 会提示玩家绑定，游戏无需重复弹窗。绑定完成后由玩家重新发起购买。关闭游客付款不会阻断原账号已购订单的验单、恢复、补发或发货确认。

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

#### 商店无价和登录排障

`NicePlay.latestSupport` 提供本机内存中最近一次结果，30 分钟后失效。玩家点击“复制排障编号”时调用 `NicePlay.copySupportId()`，只复制 16 位编号。请客服同时记录发生时间、平台和 SDK 版本。没有诊断许可或网络时，编号仍可本机查看，服务端可能没有对应记录。

```swift
if let issue = NicePlay.latestSupport {
    // 在客服页展示编号、阶段、错误码和取价数。不要记录玩家或订单标识。
    let display = "\(issue.traceId)  \(issue.stage)  \(issue.code)  \(issue.priced)/\(issue.requested)"
    // 用 display 更新界面，retryable 为真时可提供重新查价入口。
}
```

`STORE_PRODUCTS` 表示商品接口阶段，`STORE_QUERY` 表示 StoreKit 查价，`STORE_PURCHASE` 表示商店购买结果。`MISSING_ID` 先查 App Store 商品映射，`NO_PRICE` 和 `PARTIAL` 核对商店商品可售状态、地区和当前包。`BILLING_` 后跟商店错误码。缺价时保留重试和客服入口，禁止用后台标价代替商店价格。游戏自绘购买按钮的启用逻辑由宿主负责。

### 5. 广告

**AdMob 应用 ID 可选。** 不接入广告或 UMP 时可以省略 `GADApplicationIdentifier`。应用 ID 应为 `ca-app-pub-` 加 16 位数字、`~` 和 10 位数字。请勿填入含 `/` 的广告单元 ID、未展开的变量或示例 ID。原生 SDK 校验最终宿主 Info.plist 中的值。后台配置应用 ID 时两者必须一致。应用 ID 缺失、空白或格式无效时不会启动 Mobile Ads 或请求 UMP，`NicePlay.privacy.canRequestAds` 和广告就绪状态保持为 false，登录和支付仍可使用。保留三方编译依赖，避免宿主其他插件提前启动广告。

后台要求 UMP 时，缺少应用 ID、当次更新失败或不允许请求广告时，广告、Firebase、Adjust 和诊断均暂停。运营统计仍按当前用途许可和服务端票据独立判断。可重新调用 `await NicePlay.privacy.requestConsent()`。后台未要求 UMP 时，无广告应用也可按各自的授权进行基础统计和诊断，Adjust 仍须获得 ATT 授权。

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

**纯免广告内购** 只在 `NicePlay.ads.canOfferRemoveAds` 为真时展示。在线登录并调用 `queryProducts()` 后，SDK 检查应用 ID、广告授权、至少一个有效的插屏、横幅或开屏广告位、当前玩家已获取且未持有的权益、唯一匹配的非消耗型商品和有效商店价格。切号、恢复购买、退款或配置变更后重新读取。已购玩家不会看到这些强制广告，仍可自行观看激励视频。只有激励广告时不显示纯免广告商品，保留恢复购买按钮。

#### 横幅与开屏

后台启用广告，并按需配置 `bannerUnitId`、`appOpenUnitId` 和 `appOpenIntervalSeconds`。两类广告沿用广告授权与去广告权益。广告位留空时对应功能关闭。以下调用分别放在游戏自己的页面或前台事件里，不能用广告完成作为登录条件。

```swift
let shown = await NicePlay.ads.showBanner(top: false) // true 放在顶部
NicePlay.ads.hideBanner()                          // 离开页面时调用

// 预加载与实际展示分开调用
let loaded = await NicePlay.ads.loadAppOpen()
let displayed = await NicePlay.ads.showAppOpen(placement: "lobby")
```

- 横幅同一时间只保留一个，重载会先关闭旧横幅。展示位置是 `top` 或 `bottom`。首次加载成功返回 true，失败或超时返回 false。宿主为横幅预留空间。
- 开屏仅在前台显式展示。未就绪、其他全屏广告正在展示、间隔未到时返回 false。展示并正常关闭后返回 true。每个前台周期最多成功一次，跨周期默认间隔 300 秒，0 表示只限制每个前台周期一次。加载超过四小时的素材不能再展示。
- 广告回调的 `format` 为 `banner` 或 `app_open`。收入由原生回调按授权和当前 Adjust 规则处理，游戏无需重复转发。仅全屏广告按需暂停游戏。

### 6. 隐私

`start` 先处理用户协议，再处理按地区配置的 UMP。之后即可进入游戏，无需等待 ATT。UMP 表单和 SDK 四项偏好分别提供入口。

- `NicePlay.privacy.isPrivacyOptionsRequired` 为 true 时，在设置界面提供“隐私设置”按钮，调 `await NicePlay.privacy.showPrivacyOptions()`。用了账号中心的话，里面已经有。
- `openPrivacyPolicy()` 和 `openTerms()` 打开隐私政策与用户协议。`NicePlay.privacy.openSupport()` 优先打开客服页，系统拒绝打开时尝试客服邮箱，两者都不可用时会提示玩家。返回 `true` 仅表示发起打开请求。`openWeb` 仅用于内置网页。
- 后台提高协议版本号后，SDK 在下次 `start` 时重新征求协议同意。已关闭的开关保持关闭，旧版同意不能替代新版明示选择。
- 后台开了“韩国条款页”时，韩国地区的玩家看到逐项开关的条款页（地区取 `NicePlayOptions.region`，没填用设备地区）。推送两项的结果用 `NicePlay.privacy.pushConsent`、`nightPushConsent` 读取，游戏设置里的开关用 `setPushConsent(_:nightPushConsent:)` 修改。SDK 只记录和同步同意，发不发推送由游戏自己的推送服务按这个结果决定。

### 7. 授权与 Adjust

SDK 按游戏编号、服务地址、玩家 ID 在本机保存偏好。退出、切号或重启后，该玩家再次在线登录会恢复原选择。正式注销会清除相应记录。开关值可用于展示设置，不能据此判断已开始采集。仅在线玩家可以保存。弹窗取消时保持原设置，切号、协议变化、远端撤回或保存失败时请重新读取。

```swift
// 从游戏设置进入与账号中心相同的 SDK 页面
try await NicePlay.privacy.showPreferences()

// 游戏使用自定义入口时，按玩家刚刚作出的选择更新
var preferences = NicePlay.privacy.preferences
preferences.adjust = false
try NicePlay.privacy.setPreferences(preferences)
```

诊断开关同时管理 NicePlay 的错误上报和详细日志。详细日志还需后台明确指定目标且授权未过期。仅在失败前已有有效诊断许可、地区明确且同一玩家的同版本许可仍有效时，SDK 才会在恢复后 10 分钟内通过 `/log/startup` 尝试发送一条最小化的初始化或登录错误。该记录只留在内存，包含排障编号、阶段、受控错误码、发生时间、用途版本与选择来源，请求中不携带玩家令牌和安装标识。首次离线时仅提供本地提示。关闭或切号时会清空本机待发队列，旧请求的响应不能恢复已清空的记录。该开关只控制 SDK 自身的行为，宿主自行启用的第三方自动采集仍由宿主管理。

旧版 `NicePlay.analytics.setConsent(firebase:adjust:diagnostics:)` 仍可提交前三项明确选择，兼容的两参入口始终关闭诊断。运营统计有独立的服务端确认状态。请勿在登录时重置开关或补传关闭期间的事件。

```swift
// 以下调用放在前台单独的用户操作中。不要接在启动或同意表单之后自动执行。
let allowed = await NicePlay.privacy.requestTrackingAuthorization()
```

ATT 只在协议与必要 UMP 完成、归因偏好已开启、本次在线配置有效、`attEnabled` 开启、已写有效用途说明且系统未决定时才弹。关闭 `attEnabled` 只关闭 NicePlay 的请求入口。已有宿主或 UMP 负责申请时只留一个入口。拒绝、受限、未决定均不启用普通 Adjust，不读取或绑定 ADID，不提交个人归因和收入。回前台会复核系统状态。正向绑定另传 `attAuthorized: true`、`purposeVersion` 与 `choiceSource`。暂停时只解除已有的服务端绑定，保留玩家偏好。撤回只提交选择和版本，离线失败后按原玩家重试。设备安装号仍通过签名请求头标识本机绑定。

#### 可选 Firebase 宿主集成

宿主自行集成 Firebase。优先使用不采集 IDFA 的依赖，关闭自动初始化的其他插件，核对自动事件、受众、关联导出与广告共享设置。每次冷启动都须遵循下列步骤。[Firebase 的采集开关](https://firebase.google.com/docs/analytics/configure-data-collection?platform=ios)和[同意设置](https://developers.google.com/tag-platform/security/guides/app-consent?platform=ios)会跨启动保留，不能只改 plist。

1. 检查最终应用 Info.plist。以下九项必须都是布尔 `false`，不能写成字符串。示例工程的 `Demo/project.yml` 已设置这些默认值，未打包 Firebase。

```text
FIREBASE_ANALYTICS_COLLECTION_ENABLED
FirebaseCrashlyticsCollectionEnabled
GOOGLE_ANALYTICS_DEFAULT_ALLOW_ANALYTICS_STORAGE
GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_STORAGE
GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_USER_DATA
GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_PERSONALIZATION_SIGNALS
GOOGLE_ANALYTICS_IDFV_COLLECTION_ENABLED
FirebaseAutomaticScreenReportingEnabled
GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED
```

2. `NicePlay.initialize` 成功后、任何 Firebase 默认应用配置前，主线程调用一次 `let prepared = NicePlay.prepareFirebaseForStartup()`。返回 `false` 时不要配置 Firebase，核对依赖、启动顺序和默认值。不要在接入前已启用的第三方自动采集上直接叠加本流程。
3. 完成 `start` 和在线登录。只有准备成功、当前玩家开启基础统计或诊断、适用的地区流程完成时，宿主才首次配置 Firebase 并立即通知 SDK。以下代码要求已导入 `FirebaseCore`。配置完成后 SDK 会按偏好变化更新采集状态。

```swift
let privacy = NicePlay.privacy!
if prepared && privacy.mayConfigureFirebase {
    FirebaseApp.configure()
    NicePlay.analytics.firebaseDidConfigure()
}
```

- 选择基础统计后，ATT 未授权也可启用分析存储。广告存储、广告用户数据和广告个性化始终拒绝。NicePlay 只向 Firebase 转发白名单事件，购买仅转发生命周期事件名，不传金额、订单、玩家或角色标识，不转发广告事件。升级仅附有效等级。宿主 `analytics.onEvent` 也需基础统计同意，可单独接收已过滤的内置事件，包括购买和广告，不要求安装 Firebase。登录、支付与发货业务回调独立。
- 仅在单独同意诊断、已在线登录且宿主集成符合要求时，才给 Crashlytics 设置当前账号标识。宿主调用 `reportError` 时附加一条不含原始消息的固定错误记录。撤回清除标识。SDK 不打开持久自动上传，不批量发送历史崩溃报告。宿主须按报告产生时的实际授权处理本地报告，核对迁移前的持久开关。参见 [Crashlytics 的选择性上报](https://firebase.google.com/docs/crashlytics/ios/customize-crash-reports)。

#### Adjust 和聚合归因

当前只允许授权后的 Adjust 管理 SKAdNetwork 转化值。关闭 Firebase 的 SKAdNetwork 自动注册，避免宿主重复更新。同一应用只配置一个更新方。未获 ATT 时不启动普通 Adjust，也不通过替代标识关联玩家。受限模式、独立聚合回传和 Apple Ads 数据须经供应商与真机验收后另行启用。

- 云端按平台和环境配置。启动响应缺少 `adjust`、云端禁用、配置无效或环境不一致时停止转发。
- `NicePlay.analytics.onAttributionChanged` 接收异步快照，`attribution` 与 `adid` 可用于读取当前值。未授权或尚未取得时可能为空。
- Universal Links 从 AppDelegate 或 SceneDelegate 转给 `NicePlay.analytics.handleDeepLink(url.absoluteString)`。只接收已登记的 HTTPS 域名。用 `onDeepLink` 接收链接和延迟标记，业务自行校验路由，不记录原始 URL。
- 购买收入只使用云端 CLIENT 或 S2S 的一条路径。CLIENT 校验订单状态、实付金额和币种、环境与付款时的配置版本。普通事件不可使用购买或首购令牌。

### 8. 悬浮入口、活动、客服与系统分享

`init.privacy` 中 `floatingEnabled`、`embeddedWebEnabled`、`shareEnabled`、`qrLoginEnabled` 默认均为 false。宿主在启动流程完成后显式调用这些能力。所有入口均在主线程调用。

```swift
NicePlay.features.setFloating(visible: true)    // 在线登录后显示，传 false 隐藏
NicePlay.features.openWeb(.activity)
NicePlay.privacy.openSupport()
let outcome = try await NicePlay.features.share(type: .link, value: "https://example.org/game", text: "Play")
```

悬浮按钮位于宿主根视图，可拖动到安全区内，点击打开账号中心。不会申请系统悬浮权限。退出登录、切换玩家或重新启动 SDK 时清理按钮。

活动页使用 `activityUrl`，客服使用 `supportUrl`。启用内嵌时，入口仅接受 `webAllowedHosts` 精确列出的 HTTPS 域名，不允许端口、账号、查询参数或片段。名单为空时不打开内嵌页。禁止跨源导航及新窗口，页面可通过顶层 `window.NicePlay.postMessage("close")` 关闭。页面顶部保留关闭按钮，导航超时后自动退出。内嵌网页不接收玩家身份或登录令牌。关闭内嵌功能时，客服保留独立的安全 HTTPS 外链或邮箱入口。隐私政策和用户协议不注入脚本。

分享图片或视频时，将宿主准备的普通文件放在 Documents 或 Library/Caches 下的 `niceplay-share/` 子目录，再以 `.image` 或 `.video` 传入绝对路径或本地文件 URL。Unity 可在 `Application.persistentDataPath` 或 `Application.temporaryCachePath` 下创建该子目录。文件上限 256 MiB。系统分享面板关闭后再清理文件。仅已完成的 AirDrop 返回 `SHARED`，其他已交给系统的结果返回 `HANDED_OFF`，玩家取消返回 `CANCELLED`。无效内容或系统错误会抛出异常。不能据此认定对方已经查看或授予奖励。

### 9. 扫码登录

1. 在待登录设备调用 `let ticket = try await NicePlay.qr.create()`，仅将 `ticket.qrText` 渲染为二维码，在 `ticket.expiresIn` 秒后隐藏。不要记录二维码原文或将它放入分享链接。新建、切号或重启后不能继续使用旧轮询凭据。
2. 已登录、已绑定第三方账号的设备可调用 `try await NicePlay.qr.pick()`，从系统选择器选取一张含单个二维码的图片。也可把宿主扫码器识别的原文传给 `try await NicePlay.qr.confirm(qrText: raw)`。两种方式均弹出本机确认，允许登录返回 true，主动拒绝返回 false，取消选图或识别失败抛错。SDK 不申请全相册或相机访问。
3. 待登录设备低频串行调用 `try await NicePlay.qr.poll()`。仅 `.pending` 继续等待，`.denied` 和 `.expired` 停止轮询，`.approved` 通过正常登录生命周期触发 `NicePlay.onLogin`。不要再主动调用一次登录。用户切换账号后重新核对统计选择与角色存档。

### 10. 其他

```swift
let notices = try await NicePlay.notices()                    // 公告，popup 为 true 的建议登录后自动弹
let gift = try await NicePlay.redeemGift(code: "ABCD1234")    // 仅客户端发道具的游戏用
NicePlay.analytics.trackEvent("Adjust 事件令牌")
NicePlay.analytics.onEvent = { name, params in }              // SDK 内置事件（np_login、np_enter_game 等），可转发给自己的数据平台
NicePlay.ads.onAdEvent = { event in }                         // 全屏广告 shown 时暂停游戏和声音，closed 时恢复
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
