import Foundation

/// SDK 里所有失败都用这个错误表示。
///
/// `code` 大于 0 是服务器返回的错误码（见接口文档的错误码表），小于 0 是 SDK 本地的错误，见 `NPErrorCode`。
public struct NPError: Error, CustomStringConvertible, Equatable {
    public let code: Int
    public let message: String

    public init(_ code: Int, _ message: String) {
        self.code = code
        self.message = message
    }

    /// 是否网络原因（连不上、超时、服务器 5xx），这类失败可以稍后重试。
    public var isNetwork: Bool { code == NPErrorCode.network }

    /// 玩家自己取消的操作，不需要提示错误。
    public var isCancelled: Bool { code == NPErrorCode.cancelled }

    public var description: String { "NPError(code=\(code), message=\(message))" }
}

/// SDK 本地错误码（负数，和 Android SDK 一致）和需要特殊处理的服务器错误码。
public enum NPErrorCode {
    public static let network = -1
    public static let cancelled = -2
    public static let notInitialized = -3
    public static let notLoggedIn = -4
    /// 第三方登录渠道的 SDK 报错，或后台没配置这个渠道
    public static let provider = -5
    /// 商店（App Store）不可用或报错
    public static let store = -6
    /// 广告没有加载好、被策略拦下或展示失败
    public static let ad = -7
    /// 服务器返回了看不懂的内容
    public static let badResponse = -8
    /// 同类操作已经在进行中
    public static let busy = -9
    /// 调用时传的参数不对
    public static let badRequest = -10
    /// 服务端明确拒绝当前用途证据，等待重新取得在线策略。
    public static let purposePolicyChanged = -11

    public static let serverTimestamp = 2003
    public static let serverTokenInvalid = 2101
    public static let serverBanned = 2102
    public static let serverAccountDeleted = 2107
    /// 解除的是账号唯一的登录方式
    public static let serverLastAuth = 2112
    public static let serverPurchaseInvalid = 2204
    public static let serverPurchasePending = 2205
    public static let serverProductMismatch = 2206
    public static let serverStoreUnavailable = 2207
    public static let serverAlreadyOwned = 2208
    /// 订单状态或归属不符，展示服务器返回的具体原因
    public static let serverOrderStateInvalid = 2210
    /// 付款前需要先绑定账号
    public static let serverGuestPayDisabled = 2212
}
