import Foundation

/// 客户端接口的一对一封装，路径和字段见 docs/sdk-api.md。失败抛 `NPError`。
public final class NPAPI: @unchecked Sendable {
    public let client: NPClient

    public init(client: NPClient) {
        self.client = client
    }

    public func initConfig(trace: NPRequestTrace? = nil) async throws -> NPInitConfig { NPInitConfig(raw: try object(await client.call("POST", "/init", body: [:], trace: trace))) }

    /// 首次连接和校时重试共用 30 秒，后台策略刷新仍使用 initConfig。
    @_spi(NativeCallbacks) public func startupConfig(trace: NPRequestTrace) async throws -> NPInitConfig {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        let raw = try await client.call("POST", "/init", body: [:], trace: trace, startupDeadline: deadline)
        return NPInitConfig(raw: try object(raw))
    }

    /// 只接受已绑定的登录会话。撤回消息不包含设备或归因字段。
    public func reportAdjust(version: Int, consent: Bool, adid: String?, labels: [String: String],
                             expectedToken: String) async throws {
        try await reportAdjust(version: version, consent: consent, adid: adid, labels: labels,
                               expectedToken: expectedToken, trackingAuthorized: false)
    }

    public func reportAdjust(version: Int, consent: Bool, adid: String?, labels: [String: String],
                             expectedToken: String, trackingAuthorized: Bool, purposeVersion: Int? = nil,
                             choiceSource: String? = nil) async throws {
        let permitted = consent && trackingAuthorized
        guard version > 0 || (!permitted && version == 0) else { throw NPError(NPErrorCode.badResponse, "Invalid attribution version") }
        var body: [String: Any] = ["consent": permitted, "version": version]
        if permitted {
            if purposeVersion != nil || choiceSource != nil {
                guard let purposeVersion, purposeVersion > 0, purposeVersion <= Int32.max,
                      let choiceSource, ["DEFAULT", "EXPLICIT"].contains(choiceSource) else {
                    throw NPError(NPErrorCode.badRequest, "Invalid attribution policy")
                }
                body["purposeVersion"] = purposeVersion
                body["choiceSource"] = choiceSource
            }
            body["attAuthorized"] = true
            guard let adid, NPAdjustPolicy.validAdid(adid) else {
                throw NPError(NPErrorCode.badResponse, "Invalid attribution identifier")
            }
            body["adid"] = adid.lowercased()
            for (key, value) in NPAdjustPolicy.labels(labels) { body[key] = value }
        }
        let acknowledged = try await client.call("POST", "/analytics/adjust", body: body, requireLogin: true,
                                                  expectedToken: expectedToken)
        if permitted, NPAdjustPolicy.boolean(acknowledged) == false {
            throw NPError(NPErrorCode.purposePolicyChanged, "Purpose policy changed")
        }
        guard NPAdjustPolicy.boolean(acknowledged) == true else {
            throw NPError(NPErrorCode.badResponse, "Attribution not acknowledged")
        }
    }

    // MARK: 账号
    public func loginGuest(guestId: String) async throws -> NPUser { NPUser(json: try object(await client.call("POST", "/login/guest", body: ["guestId": guestId]))) }

    public func loginThird(_ credential: NPCredential) async throws -> NPUser { NPUser(json: try object(await client.call("POST", "/login/third", body: credential.toJSON()))) }

    public func loginToken() async throws -> NPUser { NPUser(json: try object(await client.call("POST", "/login/token", body: [:], requireLogin: true))) }

    public func bind(_ credential: NPCredential) async throws -> NPBindResult { NPBindResult(json: try object(await client.call("POST", "/bind", body: credential.toJSON(), requireLogin: true))) }

    public func loginSwitch(switchTicket: String) async throws -> NPUser { NPUser(json: try object(await client.call("POST", "/login/switch", body: ["switchTicket": switchTicket]))) }

    public func logout() async throws { try await client.call("POST", "/logout", body: [:], requireLogin: true) }

    @discardableResult
    public func deleteAccount() async throws -> NPDeleteResult {
        NPDeleteResult(json: try await client.call("POST", "/account/delete", body: [:], requireLogin: true) as? JSON)
    }

    /// 撤销注销申请，返回最新的绑定列表
    public func cancelDeleteAccount() async throws -> [NPBind] {
        NPBind.list(try object(await client.call("POST", "/account/delete/cancel", body: [:], requireLogin: true)).objects("binds"))
    }

    public func unbind(authType: String) async throws -> [NPBind] {
        NPBind.list(try object(await client.call("POST", "/unbind", body: ["authType": authType], requireLogin: true)).objects("binds"))
    }

    public func saveConsent(agreementVersion: Int?, pushConsent: Bool?, nightPushConsent: Bool?) async throws {
        var body: JSON = [:]
        if let agreementVersion = agreementVersion { body["agreementVersion"] = agreementVersion }
        if let pushConsent = pushConsent { body["pushConsent"] = pushConsent }
        if let nightPushConsent = nightPushConsent { body["nightPushConsent"] = nightPushConsent }
        try await client.call("POST", "/privacy/consent", body: body, requireLogin: true)
    }

    public func reportRole(event: String, role: NPRole) async throws {
        var body = role.toJSON()
        body["event"] = event
        try await client.call("POST", "/role/report", body: body, requireLogin: true)
    }

    public func profileBinds() async throws -> [NPBind] { NPBind.list(try object(await client.call("GET", "/user/profile", requireLogin: true)).objects("binds")) }

    // MARK: 支付
    public func payChannels() async throws -> [String] { try await client.call("GET", "/pay/channels") as? [String] ?? [] }

    private func malformedStore(_ trace: NPRequestTrace) -> NPError {
        client.support.record(.products, code: .sdk(NPErrorCode.badResponse), traceId: trace.id)
        return NPError(NPErrorCode.badResponse, "Unexpected store response")
    }

    public func products(trace: NPRequestTrace? = nil) async throws -> [NPProduct] {
        let attempt = trace ?? NPRequestTrace()
        let raw = try await client.call("GET", "/pay/products", trace: attempt)
        guard let items = raw as? [JSON], items.allSatisfy({
            guard let code = $0["productCode"] as? String else { return false }
            return !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { throw malformedStore(attempt) }
        return items.map { NPProduct(json: $0) }
    }

    public func createOrder(payChannel: String, _ request: NPPurchaseRequest, expectedToken: String? = nil, trace: NPRequestTrace? = nil) async throws -> NPOrderTicket {
        NPOrderTicket(json: try object(await client.call("POST", "/pay/order/create", body: request.toJSON(payChannel: payChannel), requireLogin: true, expectedToken: expectedToken, trace: trace)))
    }

    /// 提交 App Store 的交易 ID（StoreKit 2 的 `Transaction.id`）。补单、恢复购买时 `orderId` 传 nil。
    public func verifyApple(transactionId: String, orderId: String?) async throws -> NPOrder {
        var body: JSON = ["payChannel": NPPayChannel.apple, "transactionId": transactionId]
        if let orderId = orderId, !orderId.isEmpty { body["orderId"] = orderId }
        return NPOrder(json: try object(await client.call("POST", "/pay/verify", body: body, requireLogin: true)))
    }

    public func confirmOrder(orderId: String) async throws -> NPOrder { NPOrder(json: try object(await client.call("POST", "/pay/order/confirm", body: ["orderId": orderId], requireLogin: true))) }

    public func pendingOrders() async throws -> [NPOrder] { (try await client.call("GET", "/pay/order/pending", requireLogin: true) as? [JSON] ?? []).map { NPOrder(json: $0) } }

    public func orderStatus(orderId: String) async throws -> NPOrder { NPOrder(json: try object(await client.call("GET", "/pay/order/status?orderId=" + enc(orderId), requireLogin: true))) }

    public func entitlements() async throws -> [String] {
        let attempt = NPRequestTrace()
        let raw = try await client.call("GET", "/pay/entitlements", requireLogin: true, trace: attempt)
        guard let items = raw as? [String],
              items.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw malformedStore(attempt)
        }
        return items
    }

    // MARK: 广告、监控
    public func adRewardStatus(rewardId: String) async throws -> NPAdRewardStatus {
        NPAdRewardStatus(json: try object(await client.call("GET", "/ad/reward/status?rewardId=" + enc(rewardId), requireLogin: true)))
    }

    public func reportErrors(appVersion: String, deviceModel: String, osVersion: String, logs: [[String: Any]]) async throws {
        try await reportErrors(appVersion: appVersion, deviceModel: deviceModel, osVersion: osVersion, logs: logs, expectedToken: nil)
    }

    func reportErrors(appVersion: String, deviceModel: String, osVersion: String, logs: [[String: Any]], expectedToken: String?) async throws {
        try await client.call("POST", "/log/error", body: ["appVersion": appVersion, "deviceModel": deviceModel, "osVersion": osVersion, "logs": logs], expectedToken: expectedToken)
    }

    /// 这个玩家或设备要不要上传详细日志：`{"verbose": true, "expireAt": 毫秒时间戳}`。
    public func logPolicy() async throws -> [String: Any] { try await logPolicy(expectedToken: nil) }

    func logPolicy(expectedToken: String?) async throws -> [String: Any] {
        try object(await client.call("GET", "/log/policy", expectedToken: expectedToken))
    }

    public func uploadLogs(appVersion: String, deviceModel: String, osVersion: String, logs: [[String: Any]]) async throws {
        try await uploadLogs(appVersion: appVersion, deviceModel: deviceModel, osVersion: osVersion, logs: logs, expectedToken: nil)
    }

    func uploadLogs(appVersion: String, deviceModel: String, osVersion: String, logs: [[String: Any]], expectedToken: String?) async throws {
        try await client.call("POST", "/log/batch", body: ["appVersion": appVersion, "deviceModel": deviceModel, "osVersion": osVersion, "logs": logs], expectedToken: expectedToken)
    }

    // MARK: 公告、礼包码
    public func notices(language: String) async throws -> [NPNotice] { (try await client.call("GET", "/notice/list?lang=" + enc(language)) as? [JSON] ?? []).map { NPNotice(json: $0) } }

    public func redeemGift(code: String, serverId: Int? = nil, roleId: String? = nil) async throws -> NPGiftResult {
        var body: JSON = ["code": code]
        if let serverId = serverId { body["serverId"] = serverId }
        if let roleId = roleId { body["roleId"] = roleId }
        return NPGiftResult(json: try object(await client.call("POST", "/gift/redeem", body: body, requireLogin: true)))
    }

    private func object(_ data: Any?) throws -> JSON {
        guard let json = data as? JSON else { throw NPError(NPErrorCode.badResponse, "Unexpected response data") }
        return json
    }

    private func enc(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
