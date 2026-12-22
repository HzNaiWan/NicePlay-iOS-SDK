import Foundation
import ObjectiveC
import UIKit

/// 归因与数据上报。通过 `NicePlay.analytics` 使用。
///
/// 仅在在线玩家的对应偏好开启并通过系统隐私检查后，才向 Adjust 和 Firebase 转发事件。
@MainActor
public final class NPAnalytics {
    let runtime: NPAdjustRuntime
    private let firebase = NPFirebaseHost()
    private var choice: NPAnalyticsConsent
    private let preferencesStore: NPPreferenceStore
    private var staged: NPPrivacyPreferences?
    private var agreementVersion: Int?
    private var activePlayer: NPUser? {
        guard let user = NicePlay.preferenceUser, choice.matches(user.userId) else { return nil }
        return user
    }

    private var resolution: NPPreferenceResolution?

    private func permitted(_ purpose: NPDataPurpose) -> Bool {
        activePlayer != nil && resolution?.permits(purpose, policy: NicePlay.privacy.purposePolicy) == true
    }

    var firebaseConsent: Bool { permitted(.firebase) }
    var adjustConsent: Bool { permitted(.adjust) }
    var diagnosticsConsent: Bool { permitted(.diagnostics) }

    func explicit(_ purpose: NPDataPurpose) -> Bool {
        resolution?.explicit.contains(purpose) == true
    }

    var undecided: Set<NPDataPurpose> {
        guard activePlayer != nil, NicePlay.privacy.purposePolicy != nil else { return [] }
        var missing = resolution?.ask ?? []
        if NicePlay.ops.needsDecision { missing.insert(.ops) }
        return missing
    }
    var onConsentChanged: (() -> Void)?

    /// 兼容旧授权入口。在线时同步到当前玩家的 SDK 偏好，不修改运营统计。
    public func setConsent(firebase: Bool, adjust: Bool) {
        setConsent(firebase: firebase, adjust: adjust, diagnostics: false)
    }

    /// 三项均须独立授权。旧的双参数入口永远将诊断设为关闭。
    public func setConsent(firebase: Bool, adjust: Bool, diagnostics: Bool) {
        if NicePlay.currentUser == nil {
            // 兼容先设置再登录的游戏，不得据此覆盖已保存的玩家选择。
            choice.set(firebase: firebase, adjust: adjust, diagnostics: diagnostics)
            staged = NPPrivacyPreferences(firebase: firebase, adjust: adjust, diagnostics: diagnostics, ops: false)
            return
        }
        let value = NPPrivacyPreferences(firebase: firebase, adjust: adjust, diagnostics: diagnostics, ops: preferences.ops)
        if !save(value, explicitAnalytics: true) { NPLog.w("Unable to save analytics preferences") }
    }

    var preferences: NPPrivacyPreferences {
        guard activePlayer != nil else { return NPPrivacyPreferences(requireExplicitConsent: true) }
        return NPPrivacyPreferences(firebase: choice.firebase, adjust: choice.adjust, diagnostics: choice.diagnostics,
                                    ops: NicePlay.ops.selection)
    }

    func restorePreferences() {
        guard let user = activePlayer, let agreementVersion else { return }
        let state = preferencesStore.resolve(player: user.userId, version: agreementVersion,
                                             policy: NicePlay.privacy.purposePolicy, ops: NicePlay.ops.selection,
                                             staged: staged)
        if preferencesStore.hasRecord(player: user.userId) { staged = nil }
        resolution = state
        choice.set(firebase: state.value.firebase, adjust: state.value.adjust, diagnostics: state.value.diagnostics)
    }

    func save(_ value: NPPrivacyPreferences, explicitAnalytics: Bool = false,
              asked: Set<NPDataPurpose>? = nil) -> Bool {
        guard let user = activePlayer, let agreementVersion else { return false }
        let before = preferences
        let policy = NicePlay.privacy.purposePolicy
        var fields = asked ?? Set(NPDataPurpose.allCases.filter { value[$0] != before[$0] }).union(undecided)
        if explicitAnalytics { fields = [.firebase, .adjust, .diagnostics] }
        // 暂停时仍接受用户关闭，不能借配置缺失或临时失败打开新的用途。
        let blocked = fields.filter { value[$0] && (policy?.rule($0) ?? .off) == .off }
        if !blocked.isEmpty && !explicitAnalytics { return false }
        fields.subtract(blocked)
        guard preferencesStore.saveDecisions(value, player: user.userId, version: agreementVersion,
                                              policy: policy, fields: fields, commitOps: {
            !fields.contains(.ops) || NicePlay.ops.setConsent(value.ops)
        }) else { return false }
        staged = nil
        if fields.contains(.adjust) && !value.adjust { runtime.rememberWithdrawal() }
        if fields.contains(.diagnostics) && !value.diagnostics { NicePlay.diagnosticsWithdrawn() }
        restorePreferences()
        onConsentChanged?()
        return true
    }

    func accountDeleted(playerId: String) {
        preferencesStore.delete(player: playerId)
        runtime.accountDeleted(playerId)
    }

    func prepareFirebase() -> Bool { firebase.prepare() }

    /// 宿主完成默认 FirebaseApp 配置后调用。未在本进程完成安全准备时拒绝开启。
    public func firebaseDidConfigure() {
        firebase.didConfigure()
        onConsentChanged?()
    }

    func suspendFirebase() { firebase.suspend() }

    func configure(agreementVersion: Int) {
        if let previous = self.agreementVersion, previous != agreementVersion { staged = nil }
        self.agreementVersion = agreementVersion
        resolution = nil
        choice.configure(agreementVersion: agreementVersion)
    }

    func selectPlayer(_ player: String?) {
        if choice.selectPlayer(player) {
            staged = nil
            resolution = nil
            // 先断开旧会话，再关闭转发。不能把切号当成旧账号的显式撤回。
            runtime.changeSession(user: nil, token: nil)
        }
        onConsentChanged?()
    }

    func apply(_ policy: NPStartupPolicy, userId: String?) {
        firebase.apply(policy, userId: userId)
        runtime.apply(policy)
    }

    /// 独立基础统计授权后，向宿主发送内置事件（不要求安装 Firebase）。业务回调不受影响。
    public var onEvent: ((_ name: String, _ params: [String: String]) -> Void)?

    init(options: NicePlayOptions, api: NPAPI, store: NPStore, cachedPlayer: String?) {
        preferencesStore = NPPreferenceStore(store: store, requireExplicitConsent: options.requireExplicitConsent)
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
        if NicePlay.privacy.policy(firebase: firebaseConsent, adjust: false).firebase {
            firebase.log(name, safe)
            onEvent?(name, safe)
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

    func recordNonFatal() {
        guard NicePlay.privacy.policy(firebase: false, adjust: false, diagnostics: diagnosticsConsent).diagnostics else { return }
        firebase.recordNonFatal()
    }
}

/// 可选宿主依赖。只接管主动调用 prepare 的宿主，不在未集成 Firebase 时加载或配置它。
@MainActor
private final class NPFirebaseHost {
    private var prepared = false
    private var ready = false
    private var enabled = false
    private var diagnosticID: String?
    private var crash: NSObject?
    private var analytics: NSObject.Type? { NSClassFromString("FIRAnalytics") as? NSObject.Type }
    private let collection = NSSelectorFromString("setAnalyticsCollectionEnabled:")
    private let consent = NSSelectorFromString("setConsent:")
    private let reset = NSSelectorFromString("resetAnalyticsData")

    private var configured: Bool {
        guard let app = NSClassFromString("FIRApp") as? NSObject.Type,
              app.responds(to: NSSelectorFromString("defaultApp")) else { return false }
        return app.perform(NSSelectorFromString("defaultApp")) != nil
    }

    /// Objective-C 的 BOOL 参数不是对象，不能直接用 perform(_:with:) 传 NSNumber。
    private func setCollection(_ value: Bool, _ type: NSObject.Type) {
        guard let method = class_getClassMethod(type, collection) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(type, collection, value)
    }

    private func setAnalytics(_ value: Bool, clear: Bool = false) {
        guard let type = analytics else { return }
        if !value { setCollection(false, type) }
        if clear && type.responds(to: reset) { _ = type.perform(reset) }
        guard type.responds(to: consent), type.responds(to: collection), type.responds(to: reset) else { return }
        _ = type.perform(consent, with: NPFirebasePolicy.consent(value))
        if value { setCollection(true, type) }
        enabled = value
    }

    func prepare() -> Bool {
        guard !ready else { return false }
        let beforeConfiguration = !configured
        // 两种偏好都会跨进程持久化，应在默认应用配置和任何自动事件之前重新拒绝。
        setAnalytics(false)
        prepared = beforeConfiguration && NSClassFromString("FIRApp") != nil &&
            NPFirebasePolicy.validDefaults(Bundle.main.infoDictionary ?? [:])
        if let type = analytics {
            prepared = prepared && type.responds(to: consent) && type.responds(to: collection) && type.responds(to: reset)
        }
        return prepared
    }

    func didConfigure() {
        guard prepared, !ready, configured else { return }
        setAnalytics(false, clear: true)
        ready = true
        guard let type = NSClassFromString("FIRCrashlytics") as? NSObject.Type,
              type.responds(to: NSSelectorFromString("crashlytics")),
              let instance = type.perform(NSSelectorFromString("crashlytics"))?.takeUnretainedValue() as? NSObject else { return }
        let setter = NSSelectorFromString("setCrashlyticsCollectionEnabled:")
        let getter = NSSelectorFromString("isCrashlyticsCollectionEnabled")
        guard let disable = class_getInstanceMethod(type, setter),
              let status = class_getInstanceMethod(type, getter) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        // Crashlytics 的全局开关跨启动保留。绝不自动开启、批量上传或重放旧报告。
        unsafeBitCast(method_getImplementation(disable), to: Setter.self)(instance, setter, false)
        if instance.responds(to: NSSelectorFromString("setUserID:")) {
            _ = instance.perform(NSSelectorFromString("setUserID:"), with: "")
        }
        guard !unsafeBitCast(method_getImplementation(status), to: Getter.self)(instance, getter) else { return }
        crash = instance
    }

    func apply(_ policy: NPStartupPolicy, userId: String?) {
        guard ready else { return }
        let active = UIApplication.shared.applicationState != .background
        let allowed = policy.firebase && active
        if enabled != allowed { setAnalytics(allowed, clear: !policy.firebase) }
        let id = active && policy.diagnostics ? userId.flatMap { $0.isEmpty ? nil : $0 } : nil
        if diagnosticID != id, let crash, crash.responds(to: NSSelectorFromString("setUserID:")) {
            _ = crash.perform(NSSelectorFromString("setUserID:"), with: id ?? "")
            diagnosticID = id
        }
    }

    func suspend() {
        guard ready else { return }
        if enabled { setAnalytics(false, clear: true) }
        if diagnosticID != nil { _ = crash?.perform(NSSelectorFromString("setUserID:"), with: "") }
        diagnosticID = nil
    }

    func log(_ name: String, _ params: [String: String]) {
        let selector = NSSelectorFromString("logEventWithName:parameters:")
        guard enabled, let type = analytics, type.responds(to: selector),
              let safe = NPFirebasePolicy.basicParameters(name, params) else { return }
        _ = type.perform(selector, with: name, with: safe)
    }

    func recordNonFatal() {
        let selector = NSSelectorFromString("recordError:")
        guard diagnosticID != nil, let crash, crash.responds(to: selector) else { return }
        // 不把宿主传入的任意消息、错误详情和业务参数发送给第三方。
        _ = crash.perform(selector, with: NSError(domain: "NicePlay.HostReported", code: 1))
    }
}
