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
    private var remoteVersion = 0
    private let withdrawals: NPAdjustWithdrawals
    private let binding: NPAdjustBinding
    private var retry: Task<Void, Never>?
    private var retryAttempt = 0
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
    private var revoke = true
    var onAttribution: (([String: String]) -> Void)?
    var onDeepLink: ((String, Bool) -> Void)?

    private struct Report: Equatable {
        let version: Int
        let consent: Bool
        let purposeVersion: Int?
        let choiceSource: String?
        let adid: String
        let fields: [String: String]
    }

    init(options: NicePlayOptions, api: NPAPI, store: NPStore) {
        self.options = options
        self.api = api
        self.orders = NPAdjustDedup(store: store)
        self.withdrawals = NPAdjustWithdrawals(store: store)
        self.binding = NPAdjustBinding(store: store)
        delegate.runtime = self
    }

    func configure(_ raw: [String: Any]) {
        let next = NPAdjustPolicy.resolve(raw: raw, sandbox: options.adjustSandbox)
        // 缺失、禁用或非法配置都不启动归因，撤回可用版本 0，且不包含任何设备标识。
        let version = NPAdjustPolicy.positiveVersion((raw["adjust"] as? [String: Any])?["version"]) ?? 0
        guard next != config || version != remoteVersion else { return }
        stop()
        remoteVersion = version
        config = next
    }

    private func pendingRemoval(_ player: String) -> Bool {
        withdrawals.pending(player) || binding.awaitingRemoval(player)
    }

    func accountDeleted(_ player: String) {
        binding.clear(player)
        withdrawals.acknowledge(player)
    }

    /// 新的有效地区策略下重新从 Adjust 获取，不复用过期报告的 ADID 快照。
    func purposeRefreshed() {
        lastReport = nil
    }

    func changeSession(user: String?, token: String?) {
        guard token == nil || token == api.client.token else { return }
        guard player != user || session != token else { return }
        if session != nil { allowDeferred = false }
        reset()
        player = user
        session = token
        if let user, revoke || pendingRemoval(user) { report(consent: false) }
        if !revoke && token != nil { refresh() }
    }

    /// 协议更新或主动撤回可能发生在本轮启动尚未拿到设备会话时。先保留待撤回标记，
    /// 由同一玩家下次有效会话补交。切号交给 changeSession，不能代替旧玩家发起撤回。
    func rememberWithdrawal() {
        guard let player, !player.isEmpty, session != nil, session == api.client.token else { return }
        withdrawals.mark(player)
        lastReport = nil
        revoke = true
    }

    private func reset() {
        retry?.cancel()
        retry = nil
        retryAttempt = 0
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

    /// 仅使用本次启动在线取得且可实际使用的配置，不因仅有缓存配置而请求 ATT。
    var hasTrackingPurpose: Bool {
        guard let config else { return false }
        return startedToken == nil || startedToken == config.appToken
    }

    func apply(_ policy: NPStartupPolicy) {
        if !policy.adjust || config == nil {
            if enabled { stop() }
            if NicePlay.privacy.started {
                revoke = true
                report(consent: false)
            }
            return
        }
        guard let config else { return }
        revoke = !config.reportToServer
        if let player, revoke || pendingRemoval(player) { report(consent: false) }
        if !enabled {
            // Adjust 进程内只有一个实例。切换应用令牌必须重启，禁止新配置发给旧应用。
            if let startedToken, startedToken != config.appToken {
                revoke = true
                report(consent: false)
                return
            }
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
        guard !consent || (config?.reportToServer == true && !revoke),
              NicePlay.privacy.started, let token = session, !token.isEmpty,
              let player, !player.isEmpty, token == api.client.token else { return }
        let purposeVersion = NicePlay.privacy.purposePolicy?.version
        if consent {
            guard purposeVersion != nil, !pendingRemoval(player) else { return }
        } else {
            guard withdrawals.pending(player) || binding.mayBeBound(player) else { return }
            binding.pause(player)
        }
        let source = NicePlay.analytics.explicit(.adjust) ? "EXPLICIT" : "DEFAULT"
        let item = Report(version: remoteVersion, consent: consent,
                          purposeVersion: consent ? purposeVersion : nil, choiceSource: consent ? source : nil,
                          adid: consent ? identifier : "",
                          fields: consent && config?.attribution == true ? labels : [:])
        if queuedReport == item || (queuedReport == nil && lastReport == item) { return }
        retry?.cancel()
        retry = nil
        lastReport = nil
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
                  self.api.client.token == token, !Task.isCancelled else { return }
            let authorized = consent && self.allowed && NicePlay.privacy.isTrackingAuthorized &&
                NicePlay.analytics.adjustConsent && !self.revoke && !self.pendingRemoval(player) &&
                NicePlay.privacy.purposePolicy?.version == item.purposeVersion &&
                (NicePlay.analytics.explicit(.adjust) ? "EXPLICIT" : "DEFAULT") == item.choiceSource
            if consent && !authorized {
                self.stop()
                self.revoke = true
                self.report(consent: false)
                return
            }
            if consent && !self.binding.begin(player) { return }
            do {
                try await self.api.reportAdjust(version: item.version, consent: item.consent, adid: item.adid,
                                                labels: item.fields, expectedToken: token, trackingAuthorized: authorized,
                                                purposeVersion: item.purposeVersion, choiceSource: item.choiceSource)
                guard self.reportGeneration == generation, self.session == token,
                      self.api.client.token == token, self.player == player else { return }
                self.lastReport = item
                self.retryAttempt = 0
                if !consent {
                    self.binding.clear(player)
                    self.withdrawals.acknowledge(player)
                    if !self.revoke && self.allowed { self.refresh() }
                }
            } catch let rejection as NPError where consent && rejection.code == NPErrorCode.purposePolicyChanged {
                guard self.reportGeneration == generation, self.session == token,
                      self.api.client.token == token, self.player == player else { return }
                // 只有明确拒绝才表示服务端已解绑。超时和格式错误仍按结果未知处理。
                self.binding.clear(player)
                self.stop()
                self.revoke = true
                NicePlay.purposePolicyRejected()
            } catch {
                guard !consent, self.reportGeneration == generation, self.session == token,
                      self.api.client.token == token, self.player == player else { return }
                // 离线时只重试无标识的撤回，切号或重新登录由 changeSession 按玩家恢复。
                let delay = NPAdjustWithdrawals.retryDelay(attempt: self.retryAttempt)
                self.retryAttempt += 1
                self.retry = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: delay) } catch { return }
                    guard let self, self.reportGeneration == generation, self.player == player,
                          self.session == token, self.pendingRemoval(player) else { return }
                    self.retry = nil
                    self.report(consent: false)
                }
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
        guard let flag = defaults.object(forKey: "IABTCF_gdprApplies") as? NSNumber,
              NPAdjustPolicy.boolean(flag) == nil, ["0", "1"].contains(flag.stringValue) else { return }
        let applies = flag.intValue == 1
        let purposes = Array(defaults.string(forKey: "IABTCF_PurposeConsents") ?? "")
        func granted(_ list: Int...) -> Bool { list.allSatisfy { $0 <= purposes.count && purposes[$0 - 1] == "1" } }
        guard let sharing = ADJThirdPartySharing(isEnabled: nil) else { return }
        sharing.addGranularOption("google_dma", key: "eea", value: applies ? "1" : "0")
        // 地区不适用并不等于玩家授予了广告用途。没有当前同意记录时绝不推断为已授权。
        sharing.addGranularOption("google_dma", key: "ad_personalization", value: (applies && granted(3, 4)) ? "1" : "0")
        sharing.addGranularOption("google_dma", key: "ad_user_data", value: (applies && granted(1, 7)) ? "1" : "0")
        Adjust.trackThirdPartySharing(sharing)
    }
}
