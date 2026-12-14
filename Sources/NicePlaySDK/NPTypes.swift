import Foundation
#if canImport(NicePlayCore)
@_exported import NicePlayCore
#endif

/// 接入参数。baseURL、appId、appKey 在 NICEPLAY 后台“游戏列表”里查看。
public struct NicePlayOptions {
    /// NICEPLAY 服务地址，如 https://sdk.example.com
    public var baseURL: String
    public var appId: String
    /// 仅在明确知道旧版游戏使用的地址时填写。只迁移同一游戏同一服务的旧游客号。
    public var legacyStorageBaseUrl = ""
    /// 客户端密钥（appKey）。不要把服务端密钥 serverSecret 放进客户端。
    public var appKey: String

    /// Adjust 本地应用令牌。仅在初始化响应没有 adjust 字段时使用。
    public var adjustAppToken = ""
    /// 测试包填 true，Adjust 走沙盒环境，数据不计入正式报表。
    public var adjustSandbox = false
    /// 旧版购买令牌仅用于拦截普通事件误报。4.0 购买收入由云端配置。
    public var adjustPurchaseEventToken = ""

    /// SDK 内置事件要同时发给 Adjust 时，在这里填“事件名 → Adjust 事件令牌”。事件名见 `NPEvents`。
    /// 没填的事件只交给事件监听和 Firebase。禁止将购买令牌用于普通事件。
    public var adjustEventTokens: [String: String] = [:]
    /// 仅在服务端没有下发 adjust 策略时生效。
    public var adjustAttributionEnabled = false
    public var adjustDeepLinkHosts: [String] = []

    /// 玩家所在地区（两位国家代码，如 "KR"），决定是否使用地区专用的条款页。不填时用设备的地区设置。
    public var region = ""

    /// Google 登录用的 iOS 客户端 ID（Google Cloud 里类型为 iOS 的 OAuth 客户端）。
    /// 同一个值要加到 NICEPLAY 后台 Google 登录渠道的“客户端 ID”列表里，否则服务器会拒绝登录。
    public var googleClientID = ""

    /// 首次启动时是否直接以游客进入游戏（默认 true，适合休闲游戏：玩家不用先选登录方式，没网也能玩）。
    /// 设为 false 时，没有登录状态的玩家会先看到登录方式选择。
    public var autoGuestLogin = true

    /// 打开后输出调试日志。正式包必须为 false。
    public var debug = false

    public init(baseURL: String, appId: String, appKey: String) {
        self.baseURL = baseURL
        self.appId = appId
        self.appKey = appKey
    }
}

/// 绑定第三方账号的结果。
public struct NPBindOutcome {
    /// true 绑定成功；false 表示这个第三方账号已经属于另一个玩家，见 `conflictUserId`
    public let bound: Bool
    public let conflictUserId: String
    /// 冲突时，玩家选择“切换到已有账号”后传给 `switchAccount` 的凭据，5 分钟内有效
    public let switchTicket: String
}

/// 激励视频的结果。
public struct NPRewardResult {
    /// 玩家是否看完并应获得奖励。由游戏服发奖的游戏不要看这个值，把 `rewardId` 交给游戏服去领取。
    public let rewarded: Bool
    /// 这次观看的奖励单号，游戏服用它调 /sdk/server/v1/ad/reward/claim
    public let rewardId: String
    public let rewardItem: String
    public let rewardAmount: Int
}

/// 广告状态变化，交给 `NicePlay.ads.onAdEvent`。用来刷新“看广告”按钮、在广告期间暂停游戏和声音。
public struct NPAdEvent {
    public static let formatRewarded = "rewarded"
    public static let formatInterstitial = "interstitial"

    /// 广告加载好了，可以展示
    public static let loaded = "loaded"
    /// 这次加载失败，SDK 会自动重试
    public static let loadFailed = "load_failed"
    /// 广告已经盖住游戏画面，游戏应暂停并静音
    public static let shown = "shown"
    /// 广告展示失败，游戏画面没有被盖住
    public static let showFailed = "show_failed"
    /// 玩家看完了激励视频
    public static let rewarded = "rewarded"
    /// 广告关闭，游戏可以恢复
    public static let closed = "closed"

    /// `formatRewarded` 或 `formatInterstitial`
    public let format: String
    public let event: String
    /// 展示时传的广告位名称；加载类事件为空串
    public let placement: String
}
