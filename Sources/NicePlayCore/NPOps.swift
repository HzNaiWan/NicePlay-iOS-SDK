import Foundation
import CoreFoundation

/// 独立的产品运营统计。仅在线玩家且服务端确认许可并签发票据后才开始采集。
@MainActor
public final class NPOps {
    private struct Scope: Codable, Equatable {
        let environment: String
        let version: Int64
        let epoch: Int64
        let events: Set<String>
    }

    private struct Policy: Codable {
        var granted = false
        var pending = false
        // nil 表示未选择，false 仅用于默认开启，true 表示主动选择或必须保留的撤回。
        var decided: Bool?
        var agreement = 0
        var rules: Scope?
        var file = UUID()
        var day: Int64?
        var choiceSource: String?
        var choiceVersion: Int?
        var choiceTime: Int64?
        var reconfirm: Bool?
    }

    private struct Ticket {
        let expires: Int64
        let issued: Int64
        let received: Int64
        let target: String
        let bearer: String
        // Distribute idle policy checks without changing the signed ticket expiration.
        let idleDelay = Int64.random(in: 240_000...300_000)
    }

    private let client: NPClient
    private let store: NPStore
    private let journal: NPOpsJournal
    private let privacy: () -> Bool
    private let allowsCollection: () -> Bool
    private let agreementVersion: () -> Int
    private let upload: NPTransport
    private let automatic: Bool
    private var owner = ""
    private var token = ""
    private var key = ""
    private var revision: UInt64 = 0
    private var policy = Policy()
    // 跨会话恢复的待确认授权可能已被另一台设备撤回，不可重放老的显式授权。
    private var verifyRestoredGrant = false
    public var onReconfirmationRequired: (() -> Void)?
    public var onPolicyStale: (() -> Void)?
    private var ticket: Ticket?
    private var verified = false
    private var remoteDisabled = false
    private var pauseReason: String?
    private var purposePolicy: NPPurposePolicy?
    private var explicitOnly = false

    private var rule: NPPurposePolicy.Rule {
        let value = purposePolicy?.rule(.ops) ?? .off
        return explicitOnly && value == .defaultOn ? .ask : value
    }

    private var explicitForCurrentPolicy: Bool {
        policy.decided == true && policy.choiceSource == "EXPLICIT" &&
            policy.agreement == agreementVersion() && policy.choiceVersion == purposePolicy?.version
    }

    private var permitsGrant: Bool {
        rule == .defaultOn || (rule == .ask && explicitForCurrentPolicy)
    }

    /// 临时暂停保留玩家选择。策略变更时旧票据不能用于新地区或新授权状态。
    public func applyPurposePolicy(_ next: NPPurposePolicy?) {
        let changed = next?.version != purposePolicy?.version || next?.region != purposePolicy?.region ||
            next?.rule(.ops) != purposePolicy?.rule(.ops)
        purposePolicy = next
        guard changed else { return }
        revision &+= 1
        verified = false
        ticket = nil
        if policy.granted {
            if policy.pending && policy.decided != false { verifyRestoredGrant = true }
            if !permitsGrant {
                discard()
                persist()
            }
            if pauseReason == "policy_required" {
                retryAt = 0
                remoteDisabled = false
                pauseReason = nil
            }
        }
        schedule()
    }
    private var foreground = false
    private var playable = false
    private var worker: Task<Void, Never>?
    private var running = false
    private var pendingWrites = 0
    private var added = 0
    /// 停采、上报方变化或队列版本不合法而跳过的事件总数。
    public private(set) var droppedOnConfigChange = 0
    private var failures = 0
    private var retryAt: Int64 = 0
    private var flushAt: Int64?

    public init(client: NPClient, store: NPStore, directory: URL? = nil,
                upload: NPTransport = NPURLSessionTransport(rejectRedirects: true),
                automatic: Bool = true, agreementVersion: @escaping () -> Int = { 1 },
                allowsCollection: @escaping () -> Bool = { true }, privacy: @escaping () -> Bool) {
        self.client = client
        self.store = store
        self.upload = upload
        self.automatic = automatic
        self.privacy = privacy
        self.allowsCollection = allowsCollection
        self.agreementVersion = agreementVersion
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        journal = NPOpsJournal(directory: directory ?? cache.appendingPathComponent("niceplay.ops", isDirectory: true))
    }

    deinit { worker?.cancel() }

    // 本地时间可略早于授权完成时间。首次事件最早只能发生在本次签发之后。
    private var eventNow: Int64 {
        let now = client.serverNow()
        guard let ticket else { return now }
        return ticket.issued + max(0, now - ticket.received)
    }
    private var loggedIn: Bool { !owner.isEmpty && !token.isEmpty && client.token == token }
    public func matches(playerId: String, token: String) -> Bool {
        loggedIn && owner == playerId && self.token == token
    }

    private var authorized: Bool { loggedIn && privacy() && allowsCollection() && permitsGrant && policy.granted && !policy.pending && policy.agreement == agreementVersion() }
    private func active(_ version: UInt64) -> Bool { revision == version && authorized }

    @discardableResult
    private func persist() -> Bool {
        guard !key.isEmpty, let data = try? JSONEncoder().encode(policy) else { return false }
        let encoded = String(decoding: data, as: UTF8.self)
        store.set(key, encoded)
        return store.string(key) == encoded
    }

    private func discard() {
        journal.remove(policy.file)
        policy.file = UUID()
        policy.rules = nil
        policy.day = nil
        ticket = nil
        verified = false
        flushAt = nil
        added = 0
    }

    private func identity(_ address: String, player: String) -> String {
        let scope = [client.config.appId, address, player].joined(separator: "\n")
        return "np.ops." + NPSigner.sha256Hex(Data(scope.utf8))
    }

    /// 注销必须移除该玩家的队列和本地选择，即使回调到达时已切回其他会话。
    public func accountDeleted(playerId: String) {
        guard !playerId.isEmpty else { return }
        if owner == playerId { session(playerId: nil, token: nil) }
        var origin = client.config.baseURL
        while origin.hasSuffix("/") { origin.removeLast() }
        for address in Set([client.config.baseURL, origin, origin + "/"]) {
            let oldKey = identity(address, player: playerId)
            if let data = store.string(oldKey),
               let saved = try? JSONDecoder().decode(Policy.self, from: Data(data.utf8)) {
                journal.remove(saved.file)
            }
            store.set(oldKey, nil)
        }
    }

    /// 由 SDK 在会话提交、离线、切号、退出时调用。令牌不进入持久存储。
    public func session(playerId: String?, token login: String?) {
        let id = playerId ?? ""
        let next = login ?? ""
        if !id.isEmpty && (next.isEmpty || next != client.token) { return }
        if owner == id && token == next { return }
        remoteDisabled = false
        pauseReason = nil
        revision &+= 1
        // 退出只分离队列。仅原玩家重登并重新核对环境和授权轮次后可续传。
        if id != owner { playable = false }
        verified = false
        flushAt = nil
        added = 0
        ticket = nil
        failures = 0
        retryAt = 0
        owner = id
        token = next
        policy = Policy()
        verifyRestoredGrant = false
        key = ""
        worker?.cancel()
        worker = nil
        guard loggedIn else { return }
        var origin = client.config.baseURL
        while origin.hasSuffix("/") { origin.removeLast() }
        func load(_ name: String) -> Policy? {
            guard let data = store.string(name) else { return nil }
            return try? JSONDecoder().decode(Policy.self, from: Data(data.utf8))
        }
        key = identity(origin, player: owner)
        if let previous = load(key) {
            policy = previous
            verifyRestoredGrant = policy.granted && policy.pending && policy.decided != false
            if policy.choiceSource == nil && (policy.granted || policy.decided != nil) {
                policy.choiceSource = "MIGRATED"
            }
            if policy.rules != nil { flushAt = 0 }
        } else if store.string(key) != nil {
            // 不能把损坏的撤回记录当作新玩家。
            policy.decided = true
        }
        // 旧构建按原始地址保存。只接续待撤回，不从带尾斜线的旧记录恢复授权。
        for alias in Set([client.config.baseURL, origin + "/"]) where alias != origin {
            let oldKey = identity(alias, player: owner)
            guard let old = load(oldKey), old.pending && !old.granted else { continue }
            discard()
            policy = Policy(granted: false, pending: true, decided: true, agreement: agreementVersion())
            playable = false
            persist()
            store.set(oldKey, nil)
        }
        privacyChanged()
        schedule()
    }

    public func privacyChanged() {
        guard loggedIn, policy.granted else { return }
        if policy.agreement != agreementVersion() {
            // 新协议不能复用旧授权，旧的撤回不经过本分支。
            revision &+= 1
            discard()
            policy.granted = false
            policy.pending = false
            policy.decided = nil
            policy.choiceSource = nil
            verifyRestoredGrant = false
            persist()
        }
    }

    /// 严格模式或地区切换只暂停默认授权，不替玩家发出撤回。
    public func applyPreferenceDefaults(requireExplicitConsent: Bool) {
        if explicitOnly != requireExplicitConsent {
            explicitOnly = requireExplicitConsent
            if loggedIn && policy.granted && !permitsGrant {
                revision &+= 1
                discard()
                persist()
            }
        }
        guard loggedIn, privacy() else { return }
        if rule == .defaultOn && !policy.granted && !policy.pending &&
            policy.decided != true && policy.reconfirm != true {
            _ = changeConsent(true, automaticGrant: true)
        }
        schedule()
    }

    public var needsDecision: Bool {
        guard loggedIn, rule != .off else { return false }
        if policy.reconfirm == true { return true }
        if !policy.granted && (policy.decided == true || policy.pending) { return false }
        return rule == .ask && (!policy.granted || !explicitForCurrentPolicy)
    }

    /// 选择与实际生效分开。已停采的历史手动选择仍可撤回。
    public var selection: Bool {
        loggedIn && policy.granted && (permitsGrant || (rule == .off && policy.choiceSource == "EXPLICIT"))
    }

    /// true 仅表示该选择已在本机记录。服务端确认授权并下发配置前不会开始采集。
    @discardableResult
    public func setConsent(_ granted: Bool) -> Bool {
        changeConsent(granted, automaticGrant: false)
    }

    private func changeConsent(_ granted: Bool, automaticGrant: Bool) -> Bool {
        guard loggedIn, !granted || (privacy() && rule != .off) else { return false }
        // 退出、切号或重试都不能让旧授权覆盖尚未同步的撤回。确认撤回后需玩家重新选择。
        if policy.pending && !policy.granted {
            schedule()
            return !granted
        }
        if granted && policy.granted && policy.agreement == agreementVersion() &&
            (automaticGrant || (explicitForCurrentPolicy && !verifyRestoredGrant)) {
            schedule()
            return true
        }
        let previous = policy
        revision &+= 1
        discard()
        if !granted { playable = false }
        policy.granted = granted
        policy.decided = !automaticGrant
        policy.choiceSource = granted ? (automaticGrant ? "DEFAULT" : "EXPLICIT") : "WITHDRAWN"
        policy.choiceTime = client.serverNow()
        policy.choiceVersion = purposePolicy?.version
        policy.reconfirm = false
        remoteDisabled = false
        pauseReason = nil
        policy.agreement = agreementVersion()
        policy.pending = true
        failures = 0
        retryAt = 0
        let saved = persist()
        if !saved && granted {
            // 写入失败不能启用统计。撤回即使无法落盘也应在本轮停采并继续同步。
            policy = previous
            discard()
        } else {
            verifyRestoredGrant = false
        }
        schedule()
        return saved
    }

    /// 当前在线玩家的本地选择与平台确认情况。是否可入队另看 status。
    public var consentStatus: String {
        guard loggedIn else { return "unavailable" }
        if policy.pending && !policy.granted { return "revoke_pending" }
        if policy.reconfirm == true { return "reconfirmation_required" }
        if let pauseReason { return pauseReason }
        if !policy.granted && policy.decided == true { return "revoked" }
        if rule == .off { return purposePolicy?.valid() == true ? "disabled" : "policy_required" }
        if policy.granted && !permitsGrant { return "policy_required" }
        if policy.pending { return "grant_pending" }
        if policy.granted { return "granted" }
        return "unset"
    }

    /// Local enqueue readiness. Existing rules allow offline queuing during ticket refresh.
    public var status: String {
        guard loggedIn, policy.granted, privacy(), allowsCollection(), permitsGrant, policy.agreement == agreementVersion(), !remoteDisabled else {
            return "disabled"
        }
        return policy.pending || !verified || policy.rules == nil ? "pending" : "ready"
    }

    public func setForeground(_ value: Bool) {
        foreground = value
        schedule(force: true)
    }

    public func setPlayable(_ value: Bool) {
        playable = value && loggedIn && privacy()
        schedule()
    }

    private func schedule(force: Bool = false) {
        guard automatic, loggedIn, policy.granted || policy.pending else { return }
        if worker == nil {
            worker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    if !self.policy.pending && !self.policy.granted {
                        self.worker = nil
                        return
                    }
                    if self.foreground || self.policy.pending { await self.process() }
                }
            }
        }
        Task { [weak self] in await self?.process(force: force) }
    }

    nonisolated static func identifier(_ text: String) -> Bool {
        text.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_.:\-]{0,127}\z"#, options: .regularExpression) != nil
    }

    nonisolated static func productIdentifier(_ text: String) -> Bool {
        identifier(text) || text.range(of: #"\A[A-Za-z0-9_.-]{1,64}\z"#, options: .regularExpression) != nil
    }

    nonisolated static func validURL(_ text: String) -> Bool {
        guard let parts = URLComponents(string: text), parts.scheme == "https",
              !(parts.host ?? "").isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.port == nil || parts.port == 443 else { return false }
        return parts.percentEncodedPath == "/sdk/client/v1/ops/events/batch"
    }

    public nonisolated static func checkoutContext(_ input: [String: String]?) -> [String: String]? {
        guard let input, let scene = input["entryScene"], ["shop", "energy_low", "order"].contains(scene) else { return nil }
        var result = ["entryScene": scene]
        for field in ["viewId", "blockId"] {
            if let value = input[field], !value.isEmpty {
                guard identifier(value) else { return nil }
                result[field] = value
            }
        }
        guard scene != "energy_low" || result["blockId"] != nil else { return nil }
        return result
    }

    public func allowsCheckout(playerId: String) -> Bool {
        authorized && verified && policy.rules != nil && owner == playerId
    }

    /// 仅用于真正调起商店的订单。恢复购买、补单与验单均不经过该入口。
    public func checkoutStarted(playerId: String, orderId: String) {
        guard allowsCheckout(playerId: playerId), Self.identifier(orderId) else { return }
        let version = revision
        let now = eventNow
        Task {
            guard active(version) else { return }
            _ = await enqueue("checkout_start", ["orderId": orderId], nil, "start-" + orderId, now)
        }
    }

    @discardableResult
    public func reportOfferView(productId: String, viewId: String, entryScene: String, blockId: String? = nil) async -> String {
        var params: [String: String] = ["viewId": viewId, "entryScene": entryScene]
        if let blockId { params["blockId"] = blockId }
        guard Self.productIdentifier(productId), Self.identifier(viewId), Self.checkoutContext(params) != nil else { return "invalid" }
        params["productId"] = productId
        return await report("offer_view", params: params, eventId: "offer-" + viewId)
    }

    /// queued 表示已持久化到重试队列，最终收件以数据服务逐条回执为准。
    @discardableResult
    public func report(_ eventName: String, params: [String: Any], boardId: String? = nil,
                       eventId: String = UUID().uuidString) async -> String {
        guard !["daily_active", "checkout_start", "pay_success", "purchase_granted", "refund"].contains(eventName) else { return "invalid" }
        return await enqueue(eventName, params, boardId, eventId, eventNow)
    }

    private func enqueue(_ name: String, _ params: JSON, _ board: String?, _ id: String, _ time: Int64) async -> String {
        guard authorized, verified, let scope = policy.rules,
              name == "checkout_start" || scope.events.contains(name) else { return "disabled" }
        guard Self.identifier(id), board.map(Self.identifier) ?? true,
              name.range(of: #"\A[a-z][a-z0-9_]{1,47}\z"#, options: .regularExpression) != nil,
              NPOpsSchema.valid(name, params: params, board: board) else { return "invalid" }
        guard pendingWrites < 256 else { return "full" }
        var event: JSON = ["eventName": name, "eventId": id, "params": params, "eventTime": time]
        if let board { event["boardId"] = board }
        guard JSONSerialization.isValidJSONObject(event),
              let bytes = try? JSONSerialization.data(withJSONObject: event), bytes.count <= 8192 else { return "invalid" }
        let version = revision
        let file = policy.file
        pendingWrites += 1
        let result = await withCheckedContinuation { continuation in
            journal.append(bytes, to: file, version: scope.version) { continuation.resume(returning: $0) }
        }
        pendingWrites -= 1
        guard active(version), file == policy.file else { return "disabled" }
        if result == "queued" {
            added += 1
            if flushAt == nil { flushAt = client.serverNow() + 10_000 }
            if name == "daily_active" || name == "board_enter" || name == "checkout_start" { flushAt = 0 }
            if added >= 20 || flushAt == 0 { schedule(force: true) }
        }
        return result
    }

    private func signal(_ path: String, body: JSON, owner: String) async throws -> Any? {
        try await client.call("POST", "/ops/" + path, body: body, requireLogin: true, expectedToken: owner)
    }

    private static func flag(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private enum Failure: Error { case retry }

    private func decisionFields(recheck: Bool = false) -> JSON {
        let source: String
        if !policy.granted {
            source = "WITHDRAWN"
        } else if recheck {
            source = "RECHECK"
        } else if policy.decided == false {
            source = "DEFAULT"
        } else if !explicitForCurrentPolicy {
            source = "MIGRATED"
        } else {
            source = policy.choiceSource ?? "MIGRATED"
        }
        var body: JSON = ["choiceSource": source]
        if let purposePolicy, purposePolicy.valid() { body["purposeVersion"] = purposePolicy.version }
        if agreementVersion() > 0 { body["agreementVersion"] = agreementVersion() }
        return body
    }

    /// 服务未启用与撤回含义不同。仅明确撤回或未确认的手动开启才改变本地状态。
    private func acceptDenial(confirmed: Bool, unconfirmed: Bool = false) {
        let prompt = verifyRestoredGrant || unconfirmed
        revision &+= 1
        discard()
        policy.granted = false
        policy.decided = true
        policy.pending = !confirmed
        policy.reconfirm = prompt
        policy.choiceSource = unconfirmed ? "MIGRATED" : "WITHDRAWN"
        policy.choiceTime = nil
        policy.choiceVersion = purposePolicy?.version
        policy.agreement = agreementVersion()
        verifyRestoredGrant = false
        pauseReason = nil
        remoteDisabled = false
        failures = 0
        retryAt = 0
        persist()
        if policy.pending { schedule() }
        if prompt && confirmed { onReconfirmationRequired?() }
    }

    private func pause(_ reason: String, after seconds: Int64) {
        pauseReason = reason
        remoteDisabled = true
        discard()
        persist()
        retryAt = client.serverNow() + seconds * 1_000 + Int64.random(in: 0...seconds * 100)
    }

    private func disabled(_ response: JSON) -> Bool {
        guard Self.flag(response["enabled"]) == false, policy.granted else { return false }
        switch response["reason"] as? String {
        case "WITHDRAWN": acceptDenial(confirmed: Self.flag(response["withdrawalPending"]) != true)
        case "UNCONFIRMED": acceptDenial(confirmed: true, unconfirmed: true)
        case "POLICY_REQUIRED": pause("policy_required", after: 300)
        case "POLICY_STALE":
            pause("policy_required", after: 300)
            onPolicyStale?()
        default: pause("disabled", after: 60)
        }
        return true
    }

    private func incompatible(_ error: Error) -> Bool {
        guard let error = error as? NPError else { return false }
        return (error.code == NPErrorCode.badResponse &&
            ["HTTP 404:", "HTTP 405:", "HTTP 410:"].contains(where: { error.message.hasPrefix($0) })) ||
            error.code == 2006
    }

    /// 同一会话已完成核验时允许离线排队。重连后必须重新核对票据、环境和授权轮次。
    private func queueActivity(_ version: UInt64) async {
        guard active(version), verified, foreground, playable,
              policy.rules?.events.contains("daily_active") == true else { return }
        let activityTime = eventNow
        let day = (activityTime + 28_800_000) / 86_400_000
        guard day > (policy.day ?? -1) else { return }
        let result = await enqueue("daily_active", [:], nil, UUID().uuidString, activityTime)
        if active(version), result == "queued" { policy.day = day; persist() }
    }

    /// 网络等待期间允许切号、撤权与追加。恢复执行时必须再次核对版本和令牌。
    func process(force: Bool = false) async {
        guard loggedIn, !running, !Task.isCancelled else { return }
        // 运营用途独立于广告许可，缺策略时仍可发送撤回。
        if policy.granted && (!privacy() || !allowsCollection() || !permitsGrant || policy.agreement != agreementVersion()) { return }
        guard policy.pending || authorized else { return }
        let now = client.serverNow()
        running = true
        defer { running = false }
        let version = revision
        let login = token
        if !policy.pending { await queueActivity(version) }
        guard revision == version, loggedIn, now >= retryAt else { return }
        do {
            if policy.pending {
                // 老服务不支持该接口时继续等待，绝不改用手动授权接口重试。
                let automaticGrant = policy.granted && (policy.decided == false || verifyRestoredGrant)
                var body = decisionFields(recheck: policy.granted && verifyRestoredGrant)
                body["policyVersion"] = 1
                if !automaticGrant { body["granted"] = policy.granted }
                let response = try await signal(automaticGrant ? "default-consent" : "consent", body: body, owner: login) as? JSON
                guard revision == version && loggedIn else { return }
                if let response, disabled(response) { return }
                if policy.granted, let response, Self.flag(response["granted"]) == false {
                    acceptDenial(confirmed: Self.flag(response["synced"]) == true && Self.flag(response["withdrawalPending"]) != true)
                    return
                }
                guard let response, Self.flag(response["granted"]) == policy.granted,
                      Self.flag(response["synced"]) == true else { throw Failure.retry }
                policy.pending = false
                pauseReason = nil
                remoteDisabled = false
                verifyRestoredGrant = false
                persist()
            }
            guard active(version) else { return }
            let time = eventNow
            if ticket == nil || ticket!.expires <= time + 10_000 {
                if let ticket, verified, flushAt == nil, added == 0,
                   !foreground || (!force && time - ticket.issued < ticket.idleDelay) { return }
                let response = try await signal("ticket", body: decisionFields(), owner: login) as? JSON
                guard active(version) else { return }
                guard let response, Self.flag(response["enabled"]) != nil else { throw Failure.retry }
                if disabled(response) { return }
                try updateTicket(response, now: now)
                await queueActivity(version)
                guard active(version) else { return }
            }
            if let flushAt, force || flushAt <= now || added >= 20 {
                for _ in 0..<4 {
                    guard active(version), self.flushAt != nil else { break }
                    try await flush(version: version, login: login, now: now)
                }
            }
            guard active(version) else { return }
            failures = 0
            retryAt = 0
        } catch {
            guard revision == version else { return }
            // 不支持的授权/票据 API 只低频探测，任何失败都不能降级到手动开启。
            if policy.granted && (policy.pending || ticket == nil) && incompatible(error) {
                pause("incompatible", after: 900)
                return
            }
            failures = min(failures + 1, 8)
            let delay: Int64 = 1_000 << failures
            retryAt = client.serverNow() + Int64.random(in: (delay * 8 / 10)...(delay * 12 / 10))
        }
    }

    private func updateTicket(_ data: JSON, now: Int64) throws {
        guard data.str("playerId") == owner, data.str("gameId") == client.config.appId,
              data.str("platform") == "ios", data.str("source") == "client",
              let events = data["events"] as? [String], let environment = data["environment"] as? String,
              ["SANDBOX", "PRODUCTION"].contains(environment),
              let epoch = data["epoch"] as? Int64, epoch > 0, let version = data["version"] as? Int64, version > 0,
              let expiry = data["exp"] as? Int64, let issued = data["serverTime"] as? Int64,
              issued > 0, issued >= now - 300_000, issued <= now + 300_000, expiry > issued, expiry - issued <= 120_000,
              let target = data["uploadUrl"] as? String, Self.validURL(target),
              let bearer = data["ticket"] as? String, !bearer.isEmpty,
              bearer.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { throw Failure.retry }
        let next = Scope(environment: environment, version: version, epoch: epoch, events: Set(events))
        if policy.rules != next {
            // 同一玩家、环境和授权轮次下，服务端按发生时间和当前配置复核自定义事件。
            if policy.rules?.environment != next.environment || policy.rules?.epoch != next.epoch {
                discard()
            }
            policy.rules = next
            persist()
        }
        remoteDisabled = false
        pauseReason = nil
        ticket = Ticket(expires: expiry, issued: issued, received: client.serverNow(), target: target, bearer: bearer)
        verified = true
    }

    private func flush(version: UInt64, login: String, now: Int64) async throws {
        let file = policy.file
        guard let scope = policy.rules else { return }
        let batch = try await journal.batch(file, now: eventNow, version: scope.version, enabled: scope.events)
        guard active(version), let ticket else { return }
        guard batch.segment != nil else {
            flushAt = added == 0 ? nil : now + 10_000
            return
        }
        var done = Set<Int>()
        if let first = batch.entries.first, first.checkout {
            let event = try JSONSerialization.jsonObject(with: first.bytes) as? JSON
            guard let event, var body = event["params"] as? JSON else { throw Failure.retry }
            body["eventId"] = first.id
            body["eventTime"] = event["eventTime"]
            do {
                _ = try await signal("checkout-start", body: body, owner: login)
            } catch let error as NPError where [2006, 2203, 2210].contains(error.code) {}
            done.insert(0)
        } else if !batch.entries.isEmpty {
            let items = try batch.entries.map { try JSONSerialization.jsonObject(with: $0.bytes) }
            let envelope: JSON = ["schemaVersion": 1, "batchId": UUID().uuidString, "events": items]
            let body = try JSONSerialization.data(withJSONObject: envelope)
            guard body.count <= 65_536, ticket.expires > eventNow, active(version) else { throw Failure.retry }
            let request = NPHTTPRequest(method: "POST", url: ticket.target,
                headers: ["Authorization": "Bearer " + ticket.bearer, "Content-Type": "application/json",
                          "X-Trace-Id": NPClient.randomHex(8)], body: body)
            let response = try await upload.execute(request)
            guard active(version) else { return }
            if [401, 403].contains(response.status) { self.ticket = nil }
            guard response.status == 200,
                  let result = try JSONSerialization.jsonObject(with: response.body) as? JSON, result["code"] as? Int == 0,
                  let receipts = (result["data"] as? JSON)?["results"] as? [JSON],
                  receipts.count == batch.entries.count else { throw Failure.retry }
            for (index, receipt) in receipts.enumerated() {
                guard receipt["eventId"] as? String == batch.entries[index].id else { throw Failure.retry }
                if ["accepted", "duplicate", "invalid", "conflict"].contains(receipt.str("status")) { done.insert(index) }
            }
        }
        guard active(version) else { return }
        let remaining = try await journal.commit(file, batch: batch, finished: done)
        guard active(version) else { return }
        droppedOnConfigChange += batch.discarded
        added = max(0, added - batch.entries.count - batch.discarded)
        flushAt = remaining ? now + 1_000 : (added == 0 ? nil : now + 10_000)
        if done.count < batch.entries.count { throw Failure.retry }
    }
}
