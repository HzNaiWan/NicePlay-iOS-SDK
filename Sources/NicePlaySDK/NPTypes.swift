import Foundation
#if canImport(NicePlayCore)
@_exported import NicePlayCore
#endif

/// 接入参数。baseURL、appId、appKey 在 NICEPLAY 后台“游戏列表”里查看。
public struct NicePlayOptions {
    /// NICEPLAY 服务地址，如 https://sdk.example.com
    public var baseURL: String
    public var appId: String
    /// 客户端密钥（appKey）。不要把服务端密钥 serverSecret 放进客户端。
    public var appKey: String

    /// Adjust 只使用本次初始化返回的后台配置。测试包设为 true，必须与后台环境一致。
    public var adjustSandbox = false

    /// 玩家所在地区（两位国家代码，如 "KR"），决定是否使用地区专用的条款页。不填时用设备的地区设置。
    public var region = ""

    /// 游戏语言（如 zh-Hant、ja-JP）。空值或暂不支持时按设备语言、英文顺序回退，不改变地区。
    public var language = ""

    /// 需要玩家明确选择才可启用可选功能的场景设为 true。
    public var requireExplicitConsent = false

    /// Google 登录用的 iOS 客户端 ID（Google Cloud 里类型为 iOS 的 OAuth 客户端）。
    /// 同一个值要加到 NICEPLAY 后台 Google 登录渠道的“客户端 ID”列表里，否则服务器会拒绝登录。
    public var googleClientID = ""

    /// 首次启动时是否直接以游客进入游戏（默认 true，适合休闲游戏：玩家不用先选登录方式，没网也能玩）。
    /// 设为 false 时，没有登录状态的玩家会先看到登录方式选择。
    public var autoGuestLogin = true

    /// 打开后控制台输出未脱敏的请求和响应，可能包含登录令牌和购买凭据。正式包必须为 false。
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
    public static let formatBanner = "banner"
    public static let formatAppOpen = "app_open"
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

    /// rewarded、interstitial、banner 或 app_open
    public let format: String
    public let event: String
    /// 展示时传的广告位名称；加载类事件为空串
    public let placement: String
}
