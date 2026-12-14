import Foundation
import AdjustSdk

/// Adjust 可能从任意线程通知。回调入队前捕获会话代次，绝不自动打开外部 URL。
private final class NPAdjustDelegate: NSObject, AdjustDelegate {
    private let lock = NSLock()
    private var revision = 0
    weak var runtime: NPAdjustRuntime?
    func advance() { lock.lock(); revision += 1; lock.unlock() }
    func snapshot() -> Int { lock.lock(); defer { lock.unlock() }; return revision }

    func adjustAttributionChanged(_ attribution: ADJAttribution?) {
        let epoch = snapshot()
        Task { @MainActor [weak self] in
            guard let self, epoch == self.snapshot() else { return }
            // 不直接复用可能来自上一次登录的载荷，在当前授权范围重新读取。
            self.runtime?.refresh()
        }
    }

    func adjustDeferredDeeplinkReceived(_ deeplink: URL?) -> Bool {
        let epoch = snapshot()
        if let url = deeplink?.absoluteString {
            Task { @MainActor [weak self] in
                guard let self, epoch == self.snapshot() else { return }
                _ = self.runtime?.handle(url, deferred: true)
            }
        }
        return false
    }
}

@MainActor
final class NPAdjustRuntime {
    private let options: NicePlayOptions
    private let api: NPAPI
    private let orders: NPAdjustDedup
    private let delegate = NPAdjustDelegate()
    private var config: NPAdjustPolicy?
    private var remoteVersion: Int?
    private var allowDeferred = false
    private var startedToken: String?
    private var enabled = false
    private var session: String?
    private var player: String?
    private var identifier = ""
    private var labels = [String: String]()
    private var notified = [String: String]()
    private var lastLink: String?
    private var links = [String]()
    private var readGeneration = 0
    private var reportGeneration = 0
    private var pending: Task<Void, Never>?
    private var lastReport: Report?
    private var queuedReport: Report?
    private var revoke = false
    var onAttribution: (([String: String]) -> Void)?
    var onDeepLink: ((String, Bool) -> Void)?

    private struct Report: Equatable {
        let version: Int
        let consent: Bool
        let adid: String
        let fields: [String: String]
    }

    init(options: NicePlayOptions, api: NPAPI, store: NPStore) {
        self.options = options
        self.api = api
        self.orders = NPAdjustDedup(store: store)
        delegate.runtime = self
    }

    func configure(_ raw: [String: Any]) {
        let next = NPAdjustPolicy.resolve(raw: raw, sandbox: options.adjustSandbox, appToken: options.adjustAppToken,
                                          purchaseToken: options.adjustPurchaseEventToken, events: options.adjustEventTokens,
                                          attribution: options.adjustAttributionEnabled, hosts: options.adjustDeepLinkHosts)
        // 已关闭或配置异常也允许发送无 ADID 的撤回，旧版未托管则不请求此接口。
        let version = raw["adjust"].map { NPAdjustPolicy.positiveVersion(($0 as? [String: Any])?["version"]) ?? 0 }
        guard next != config || version != remoteVersion else { return }
        stop()
        remoteVersion = version
        config = next
    }

    func changeSession(user: String?, token: String?) {
        guard token == nil || token == api.client.token else { return }
        guard player != user || session != token else { return }
        if session != nil { allowDeferred = false }
        reset()
        player = user
        session = token
        if revoke { report(consent: false) } else if token != nil { refresh() }
    }

    private func reset() {
        delegate.advance()
        readGeneration += 1
        identifier = ""
        labels = [:]
        notified = [:]
        lastLink = nil
        // 不取消已发出的请求。撤回等待先前的传输结束，禁止旧响应晚于撤回。
        reportGeneration += 1
        queuedReport = nil
        lastReport = nil
    }

    private func stop() {
        allowDeferred = false
        if enabled { Adjust.disable() }
        enabled = false
        reset()
    }

    private var allowed: Bool {
        enabled && NicePlay.privacy.policy(firebase: false, adjust: NicePlay.analytics.adjustConsent).adjust
            && (session == nil || api.client.token == session)
    }

    func apply(_ policy: NPStartupPolicy, explicitlyDenied: Bool) {
        if !policy.adjust || config == nil {
            let withdrawn = enabled && NicePlay.privacy.started
            if enabled { stop() }
            if NicePlay.privacy.started && (explicitlyDenied || withdrawn) {
                revoke = true
                report(consent: false)
            }
            return
        }
        guard let config else { return }
        revoke = false
        if !enabled {
            // Adjust 进程内只有一个实例。切换应用令牌必须重启，禁止新配置发给旧应用。
            if let startedToken, startedToken != config.appToken { return }
            if startedToken == nil {
                let environment = config.sandbox ? ADJEnvironmentSandbox : ADJEnvironmentProduction
                guard let settings = ADJConfig(appToken: config.appToken, environment: environment, suppressLogLevel: true) else { return }
                allowDeferred = true
                settings.delegate = delegate
                settings.logLevel = ADJLogLevel.suppress
                Adjust.initSdk(settings)
                startedToken = config.appToken
            }
            Adjust.enable()
            enabled = true
        }
        if policy.forwardTCF { sendConsentToAdjust() }
        refresh()
    }

    var attribution: [String: String] {
        guard allowed, config?.attribution == true else { return [:] }
        var value = labels
        if !identifier.isEmpty { value["adid"] = identifier }
        return value
    }

    var lastDeepLink: String? { allowed ? lastLink : nil }

    func refresh() {
        guard allowed, let config, config.needsID else { return }
        readGeneration += 1
        let revision = readGeneration
        Adjust.adid { [weak self] id in
            Task { @MainActor in
                guard let self, self.allowed, revision == self.readGeneration,
                      let id, NPAdjustPolicy.validAdid(id) else { return }
                self.identifier = id.lowercased()
                self.publish()
            }
        }
        if config.attribution {
            Adjust.attribution { [weak self] data in
                guard let data else { return }
                let fields = NPAdjustPolicy.labels([
                    "network": data.network ?? "", "campaign": data.campaign ?? "", "adgroup": data.adgroup ?? "",
                    "creative": data.creative ?? "", "tracker": data.trackerToken ?? ""
                ])
                Task { @MainActor in
                    guard let self, self.allowed, revision == self.readGeneration else { return }
                    self.labels = fields
                    self.publish()
                }
            }
        }
        if !identifier.isEmpty { report(consent: true) }
    }

    private func publish() {
        let value = attribution
        if !value.isEmpty && value != notified {
            notified = value
            onAttribution?(value)
        }
        if !identifier.isEmpty && allowed { report(consent: true) }
    }

    /// 同一会话串行写，避免较慢的归因读数晚于撤回落库。每次发送再检查原会话。
    private func report(consent: Bool) {
        guard let version = remoteVersion, !consent || config?.reportToServer == true,
              NicePlay.privacy.started, let token = session, !token.isEmpty,
              let player, !player.isEmpty, token == api.client.token else { return }
        let item = Report(version: version, consent: consent, adid: consent ? identifier : "",
                          fields: consent && config?.attribution == true ? labels : [:])
        if queuedReport == item || (queuedReport == nil && lastReport == item) { return }
        queuedReport = item
        reportGeneration += 1
        let generation = reportGeneration
        let previous = pending
        pending = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.reportGeneration == generation else { return }
            defer {
                if self.reportGeneration == generation {
                    self.queuedReport = nil
                    self.pending = nil
                }
            }
            guard self.session == token, self.player == player, self.queuedReport == item,
                  self.api.client.token == token, !Task.isCancelled, !consent || self.allowed else { return }
            do {
                try await self.api.reportAdjust(version: item.version, consent: item.consent, adid: item.adid,
                                                labels: item.fields, expectedToken: token)
                if self.reportGeneration == generation && self.session == token { self.lastReport = item }
            } catch {
                // 不记录原始错误、归因载荷或玩家标识，前台恢复或重新登录时可重试。
            }
        }
    }

    @discardableResult
    func handle(_ text: String, deferred: Bool = false) -> Bool {
        guard allowed, !deferred || allowDeferred, let url = config?.deepLink(text), let link = ADJDeeplink(deeplink: url) else { return false }
        let key = NPSigner.sha256Hex(Data(url.absoluteString.utf8))
        guard !links.contains(key) else { return false }
        links = Array((links + [key]).suffix(64))
        if !deferred { Adjust.processDeeplink(link) }
        lastLink = url.absoluteString
        onDeepLink?(url.absoluteString, deferred)
        return true
    }

    func builtin(_ name: String, params: [String: String]) {
        guard name != NPEvents.purchaseSuccess, name != NPAdjustPolicy.firstPurchase,
              let token = config?.tokens[name] else { return }
        track(token, params: params)
    }

    func track(_ token: String, params: [String: String]) {
        guard allowed, config?.allowsEvent(token) == true, let event = ADJEvent(eventToken: token) else { return }
        NPAdjustPolicy.safeParameters(params).forEach { event.addCallbackParameter($0.key, value: $0.value) }
        Adjust.trackEvent(event)
    }

    func purchase(_ order: NPOrder) {
        guard allowed, let purchase = config?.purchaseEvent(order), let event = ADJEvent(eventToken: purchase.token),
              orders.claim(order.orderId) else { return }
        event.setRevenue(purchase.amount, currency: purchase.currency)
        event.setDeduplicationId(order.orderId)
        NPAdjustPolicy.safeParameters(["product": order.productCode]).forEach { event.addCallbackParameter($0.key, value: $0.value) }
        Adjust.trackEvent(event)
    }

    func ad(value: Double, currency: String, network: String?, unit: String, placement: String) {
        guard allowed, config?.adRevenue == true, value.isFinite, value >= 0,
              currency.range(of: "^[A-Z]{3}$", options: .regularExpression) != nil,
              let revenue = ADJAdRevenue(source: "admob_sdk") else { return }
        revenue.setRevenue(value, currency: currency)
        let safe = NPAdjustPolicy.labels(["network": network ?? "", "creative": placement])
        if let name = safe["network"] { revenue.setAdRevenueNetwork(name) }
        if unit.range(of: "^[A-Za-z0-9._/-]{1,128}$", options: .regularExpression) != nil {
            revenue.setAdRevenueUnit(unit)
        }
        if let name = safe["creative"] { revenue.setAdRevenuePlacement(name) }
        Adjust.trackAdRevenue(revenue)
    }

    /// 把同意弹窗（Google UMP）的结果按欧盟数字市场法的要求告诉 Adjust。
    /// UMP 把结果按 IAB TCF 的约定写在 UserDefaults 里，这里直接读。
    private func sendConsentToAdjust() {
        let defaults = UserDefaults.standard
        guard allowed, defaults.object(forKey: "IABTCF_gdprApplies") != nil else { return }
        let applies = defaults.integer(forKey: "IABTCF_gdprApplies") == 1
        let purposes = Array(defaults.string(forKey: "IABTCF_PurposeConsents") ?? "")
        func granted(_ list: Int...) -> Bool { list.allSatisfy { $0 <= purposes.count && purposes[$0 - 1] == "1" } }
        guard let sharing = ADJThirdPartySharing(isEnabled: nil) else { return }
        sharing.addGranularOption("google_dma", key: "eea", value: applies ? "1" : "0")
        sharing.addGranularOption("google_dma", key: "ad_personalization", value: (!applies || granted(3, 4)) ? "1" : "0")
        sharing.addGranularOption("google_dma", key: "ad_user_data", value: (!applies || granted(1, 7)) ? "1" : "0")
        Adjust.trackThirdPartySharing(sharing)
    }
}
