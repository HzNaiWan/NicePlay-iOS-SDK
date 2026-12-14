import Foundation

/// 归因与数据上报。通过 `NicePlay.analytics` 使用。
///
/// 经游戏分别授权并通过系统隐私检查后，才向 Adjust 和 Firebase 转发事件。
@MainActor
public final class NPAnalytics {
    let runtime: NPAdjustRuntime
    private var firebaseEnabled = false
    private var choice: NPAnalyticsConsent
    var firebaseConsent: Bool { choice.firebase && choice.matches(NicePlay.currentUser?.userId) }
    var adjustConsent: Bool { choice.adjust && choice.matches(NicePlay.currentUser?.userId) }
    var onConsentChanged: (() -> Void)?

    /// 游戏获得对应的明确授权后调用。只在本次进程有效，退出、换玩家或协议升级后须重新传入。
    public func setConsent(firebase: Bool, adjust: Bool) {
        choice.set(firebase: firebase, adjust: adjust)
        onConsentChanged?()
    }

    func configure(agreementVersion: Int) {
        choice.configure(agreementVersion: agreementVersion)
    }

    func selectPlayer(_ player: String?) {
        if choice.selectPlayer(player) {
            // 先断开旧会话，再关闭转发。不能把切号当成旧账号的显式撤回。
            runtime.changeSession(user: nil, token: nil)
            onConsentChanged?()
        }
    }

    func apply(_ policy: NPStartupPolicy, userId: String?) {
        if firebaseEnabled != policy.firebase {
            if firebaseEnabled { setUserId(nil) }
            firebaseEnabled = policy.firebase
            if firebaseEnabled, let id = userId { setUserId(id) }
        }
        runtime.apply(policy)
    }

    /// SDK 内置事件（登录、角色、支付、广告等，事件名见 `NPEvents`）的通知。游戏可以转发给自己的数据平台。在主线程回调。
    public var onEvent: ((_ name: String, _ params: [String: String]) -> Void)?

    init(options: NicePlayOptions, api: NPAPI, store: NPStore, cachedPlayer: String?) {
        choice = NPAnalyticsConsent(cachedPlayer: cachedPlayer)
        runtime = NPAdjustRuntime(options: options, api: api, store: store)
    }

    /// 只有已授权且允许读取归因时才返回。撤回、切号后立即清空旧快照。
    public var attribution: [String: String] { runtime.attribution }
    public var adid: String? { attribution["adid"] }
    public var lastDeepLink: String? { runtime.lastDeepLink }
    public var onAttributionChanged: (([String: String]) -> Void)? {
        get { runtime.onAttribution }
        set { runtime.onAttribution = newValue }
    }
    public var onDeepLink: ((String, Bool) -> Void)? {
        get { runtime.onDeepLink }
        set { runtime.onDeepLink = newValue }
    }
    @discardableResult
    public func handleDeepLink(_ url: String) -> Bool { runtime.handle(url) }

    /// 记录一个内置事件：交给事件监听和 Firebase（游戏工程接了 Firebase Analytics 才有）；
    /// 仅将后台映射表中的非购买事件转发给 Adjust，各路共用参数白名单。
    func builtin(_ name: String, _ params: [String: String] = [:]) {
        NPLog.i("Event \(name)")
        let safe = NPAdjustPolicy.safeParameters(params)
        onEvent?(name, safe)
        if firebaseEnabled, NicePlay.privacy.policy(firebase: firebaseConsent, adjust: false).firebase, let type = NSClassFromString("FIRAnalytics") as? NSObject.Type {
            let selector = NSSelectorFromString("logEventWithName:parameters:")
            if type.responds(to: selector) {
                _ = (type as AnyObject).perform(selector, with: name, with: safe)
            }
        }
        runtime.builtin(name, params: safe)
    }

    public func trackEvent(_ eventToken: String, params: [String: String]? = nil) {
        runtime.track(eventToken, params: params ?? [:])
    }

    func trackPurchase(_ order: NPOrder) { runtime.purchase(order) }

    func trackAdRevenue(value: Double, currency: String, network: String?, adUnit: String, placement: String) {
        runtime.ad(value: value, currency: currency, network: network, unit: adUnit, placement: placement)
    }

    /// 把玩家 ID 带到崩溃报告里，方便按玩家排查。游戏工程里没有接 Firebase Crashlytics 时什么都不做。
    /// 通过运行时查找调用，SDK 本身不依赖 Firebase。
    func setUserId(_ userId: String?) {
        guard firebaseEnabled, userId == nil || firebaseConsent, let crashlytics = NPAnalytics.crashlytics() else { return }
        let selector = NSSelectorFromString("setUserID:")
        if crashlytics.responds(to: selector) { _ = crashlytics.perform(selector, with: userId ?? "") }
    }

    /// 记一条非致命错误到 Crashlytics。
    func recordNonFatal(code: String, message: String) {
        guard firebaseEnabled, firebaseConsent, let crashlytics = NPAnalytics.crashlytics() else { return }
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
