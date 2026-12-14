import Foundation
import AdjustSdk

/// 归因与数据上报。通过 `NicePlay.analytics` 使用。
///
/// 经游戏分别授权并通过系统隐私检查后，才向 Adjust 和 Firebase 转发事件。
@MainActor
public final class NPAnalytics {
    private let options: NicePlayOptions
    private var adjustStarted = false
    private var adjustEnabled = false
    private var firebaseEnabled = false
    private(set) var firebaseConsent = false
    private(set) var adjustConsent = false
    var onConsentChanged: (() -> Void)?

    /// 游戏获得对应的明确授权后调用。只在本次进程有效，可随时撤回，未授权期间的事件不会补发。
    public func setConsent(firebase: Bool, adjust: Bool) {
        firebaseConsent = firebase
        adjustConsent = adjust
        onConsentChanged?()
    }

    func apply(_ policy: NPStartupPolicy, userId: String?) {
        if firebaseEnabled != policy.firebase {
            if firebaseEnabled { setUserId(nil) }
            firebaseEnabled = policy.firebase
            if firebaseEnabled, let id = userId { setUserId(id) }
        }
        if adjustEnabled != policy.adjust {
            adjustEnabled = policy.adjust
            if adjustEnabled {
                if !adjustStarted { start() }
                if adjustStarted { Adjust.enable() }
            } else if adjustStarted {
                Adjust.disable()
            }
        }
        if policy.forwardTCF && adjustStarted { sendConsentToAdjust() }
    }

    /// SDK 内置事件（登录、角色、支付、广告等，事件名见 `NPEvents`）的通知。游戏可以转发给自己的数据平台。在主线程回调。
    public var onEvent: ((_ name: String, _ params: [String: String]) -> Void)?

    init(options: NicePlayOptions) {
        self.options = options
    }

    /// 记录一个内置事件：交给事件监听和 Firebase（游戏工程接了 Firebase Analytics 才有）；
    /// `NicePlayOptions.adjustEventTokens` 里配了令牌的再发给 Adjust。任何一路都不影响其他路，也不影响游戏。
    func builtin(_ name: String, _ params: [String: String] = [:]) {
        NPLog.i("Event \(name)")
        onEvent?(name, params)
        if firebaseEnabled, let type = NSClassFromString("FIRAnalytics") as? NSObject.Type {
            let selector = NSSelectorFromString("logEventWithName:parameters:")
            if type.responds(to: selector) {
                let trimmed = params.mapValues { String($0.prefix(100)) }
                _ = (type as AnyObject).perform(selector, with: name, with: trimmed)
            }
        }
        if let token = options.adjustEventTokens[name], !token.isEmpty { trackEvent(token, params: params) }
    }

    /// 启动 Adjust。要在同意弹窗和“允许跟踪”询问有了结果之后调用（SDK 内部会按这个顺序做），这样首次上报就带着玩家的选择。
    private func start() {
        guard !adjustStarted, !options.adjustAppToken.isEmpty else { return }
        let environment = options.adjustSandbox ? ADJEnvironmentSandbox : ADJEnvironmentProduction
        guard let config = ADJConfig(appToken: options.adjustAppToken, environment: environment) else {
            NPLog.w("Adjust config is invalid, attribution is disabled")
            return
        }
        config.logLevel = options.debug ? ADJLogLevel.verbose : ADJLogLevel.suppress
        Adjust.initSdk(config)
        adjustStarted = true
    }

    /// 把同意弹窗（Google UMP）的结果按欧盟数字市场法的要求告诉 Adjust。
    /// UMP 把结果按 IAB TCF 的约定写在 UserDefaults 里，这里直接读。
    private func sendConsentToAdjust() {
        let defaults = UserDefaults.standard
        guard adjustStarted, defaults.object(forKey: "IABTCF_gdprApplies") != nil else { return }
        let applies = defaults.integer(forKey: "IABTCF_gdprApplies") == 1
        let purposes = Array(defaults.string(forKey: "IABTCF_PurposeConsents") ?? "")
        func granted(_ list: Int...) -> Bool { list.allSatisfy { $0 <= purposes.count && purposes[$0 - 1] == "1" } }
        guard let sharing = ADJThirdPartySharing(isEnabled: nil) else { return }
        sharing.addGranularOption("google_dma", key: "eea", value: applies ? "1" : "0")
        sharing.addGranularOption("google_dma", key: "ad_personalization", value: (!applies || granted(3, 4)) ? "1" : "0")
        sharing.addGranularOption("google_dma", key: "ad_user_data", value: (!applies || granted(1, 7)) ? "1" : "0")
        Adjust.trackThirdPartySharing(sharing)
    }

    /// 上报一个 Adjust 事件。`eventToken` 是 Adjust 后台里这个事件的令牌。
    public func trackEvent(_ eventToken: String, params: [String: String]? = nil) {
        guard adjustEnabled, adjustStarted, !eventToken.isEmpty, let event = ADJEvent(eventToken: eventToken) else { return }
        params?.forEach { event.addCallbackParameter($0.key, value: $0.value) }
        Adjust.trackEvent(event)
    }

    /// 支付成功后上报收入事件。金额用后台标价，订单号用来去重。沙盒订单不上报。
    func trackPurchase(_ order: NPOrder, _ product: NPProduct?) {
        guard adjustEnabled, adjustStarted, !options.adjustPurchaseEventToken.isEmpty, !order.sandbox,
              let event = ADJEvent(eventToken: options.adjustPurchaseEventToken) else { return }
        if let product = product, !product.currency.isEmpty { event.setRevenue(product.price, currency: product.currency) }
        event.setDeduplicationId(order.orderId)
        event.addCallbackParameter("product", value: order.productCode)
        Adjust.trackEvent(event)
    }

    /// 每次广告展示的收入，来自 AdMob 的付费事件。
    func trackAdRevenue(value: Double, currency: String, network: String?, adUnit: String, placement: String) {
        guard adjustEnabled, adjustStarted, let revenue = ADJAdRevenue(source: "admob_sdk") else { return }
        revenue.setRevenue(value, currency: currency)
        if let network = network, !network.isEmpty { revenue.setAdRevenueNetwork(network) }
        revenue.setAdRevenueUnit(adUnit)
        if !placement.isEmpty { revenue.setAdRevenuePlacement(placement) }
        Adjust.trackAdRevenue(revenue)
    }

    /// 把玩家 ID 带到崩溃报告里，方便按玩家排查。游戏工程里没有接 Firebase Crashlytics 时什么都不做。
    /// 通过运行时查找调用，SDK 本身不依赖 Firebase。
    func setUserId(_ userId: String?) {
        guard firebaseEnabled, let crashlytics = NPAnalytics.crashlytics() else { return }
        let selector = NSSelectorFromString("setUserID:")
        if crashlytics.responds(to: selector) { _ = crashlytics.perform(selector, with: userId ?? "") }
    }

    /// 记一条非致命错误到 Crashlytics。
    func recordNonFatal(code: String, message: String) {
        guard firebaseEnabled, let crashlytics = NPAnalytics.crashlytics() else { return }
        let selector = NSSelectorFromString("recordError:")
        let error = NSError(domain: "NicePlay." + code, code: 0, userInfo: [NSLocalizedDescriptionKey: message])
        if crashlytics.responds(to: selector) { _ = crashlytics.perform(selector, with: error) }
    }

    private static func crashlytics() -> NSObject? {
        guard let type = NSClassFromString("FIRCrashlytics") as? NSObject.Type else { return nil }
        let selector = NSSelectorFromString("crashlytics")
        guard type.responds(to: selector) else { return nil }
        return type.perform(selector)?.takeUnretainedValue() as? NSObject
    }
}
