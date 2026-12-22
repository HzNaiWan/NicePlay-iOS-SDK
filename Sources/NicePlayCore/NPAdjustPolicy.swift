import Foundation
import CoreFoundation

/// 不依赖 Adjust 二进制的配置和事件校验。只接受当前平台和环境的服务端策略。
public struct NPAdjustPolicy: Equatable {
    public enum Purchase: String { case off = "OFF", client = "CLIENT", server = "S2S" }
    public static let firstPurchase = "np_first_purchase"
    public let version: Int
    public let appToken: String
    public let sandbox: Bool
    public let purchase: Purchase
    public let tokens: [String: String]
    public let adRevenue: Bool
    public let attribution: Bool
    public let hosts: Set<String>
    private let reservedTokens: Set<String>
    public var needsID: Bool { attribution || purchase == .server }
    public var reportToServer: Bool { version > 0 && needsID }

    public static func resolve(raw: [String: Any], sandbox: Bool) -> Self? {
        guard let j = raw["adjust"] as? [String: Any], boolean(j["enabled"]) == true,
              let number = positiveVersion(j["version"]),
              j["platform"] as? String == "ios", j["environment"] as? String == (sandbox ? "SANDBOX" : "PRODUCTION"),
              let token = j["appToken"] as? String, isAppToken(token),
              let mode = Purchase(rawValue: j["purchaseMode"] as? String ?? ""),
              let events = j["eventTokens"] as? [String: String],
              events.count <= 100, events.allSatisfy({ matches($0.key, "^[a-z][a-z0-9_]{0,63}$") && validToken($0.value) }),
              Set(events.values.map { $0.lowercased() }).count == events.count,
              mode == .off || events[NPEvents.purchaseSuccess] != nil,
              mode == .server || events[firstPurchase] == nil,
              let ad = boolean(j["adRevenueEnabled"]), let attr = boolean(j["attributionEnabled"]),
              let urls = j["deepLinkHosts"] as? [String], urls.count <= 32, Set(urls).count == urls.count,
              urls.allSatisfy({ $0 == $0.lowercased() && validHost($0) }) else { return nil }
        return Self(version: number, appToken: token, sandbox: sandbox, purchase: mode, tokens: events,
                    adRevenue: ad, attribution: attr, hosts: Set(urls),
                    reservedTokens: Set([events[NPEvents.purchaseSuccess] ?? "", events[firstPurchase] ?? ""].map { $0.lowercased() }))
    }

    public static func positiveVersion(_ raw: Any?) -> Int? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              let number = Int(value.stringValue), number > 0, number <= Int32.max else { return nil }
        return number
    }

    public static func boolean(_ raw: Any?) -> Bool? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    private static func matches(_ text: String, _ regex: String) -> Bool {
        guard text.utf8.count <= 256, let range = text.range(of: regex, options: .regularExpression) else { return false }
        return range == (text.startIndex..<text.endIndex)
    }
    private static func validToken(_ s: String) -> Bool { matches(s, "^[a-zA-Z0-9]{6}$") }
    private static func isAppToken(_ s: String) -> Bool { matches(s, "^[a-zA-Z0-9]{12}$") }
    public static func validAdid(_ s: String) -> Bool { matches(s, "^[a-fA-F0-9]{32}$") && s != String(repeating: "0", count: 32) }
    public static func validHost(_ s: String) -> Bool {
        let parts = s.components(separatedBy: ".")
        return s.utf8.count <= 253 && parts.count > 1 && matches(parts.last ?? "", "^[A-Za-z]{2,63}$")
            && parts.allSatisfy { matches($0, "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$") }
    }

    /// 购买事件专用令牌不可再当作普通内置事件或自定义事件发送。
    public func allowsEvent(_ token: String) -> Bool {
        Self.validToken(token) && !reservedTokens.contains(token.lowercased())
            && tokens.values.contains(token)
    }

    public static func safeParameters(_ params: [String: String]) -> [String: String] {
        let keys: Set<String> = ["method","type","code","channel","product","placement","format","network","level",
                                 "version","currency","source","scene","result","step","category","value","count","item","status"]
        return params.filter { keys.contains($0.key) && matches($0.value, "^[A-Za-z0-9._:-]{1,64}$")
            && !matches($0.value, "^[0-9]{15,}$") && !matches($0.value, "^[A-Fa-f0-9]{32}$")
            && UUID(uuidString: $0.value) == nil }
    }

    public static func labels(_ raw: [String: String]) -> [String: String] {
        let keys: Set<String> = ["network", "campaign", "adgroup", "creative", "tracker"]
        return raw.filter { keys.contains($0.key) && matches($0.value, #"^[\p{L}\p{N} ._()\-]{1,128}$"#)
            && !$0.value.trimmingCharacters(in: .whitespaces).isEmpty
            && !matches($0.value, "^[0-9]{15,}$") && !matches($0.value, "^[A-Fa-f0-9]{32}$")
            && UUID(uuidString: $0.value) == nil }
    }

    private static func unsafeLinkPart(_ value: String) -> Bool {
        value.rangeOfCharacter(from: .controlCharacters) != nil || value.contains("//")
            || value.contains(where: { "\\%?#@&;=:".contains($0) })
            || matches(value, "^[0-9]{15,}$") || matches(value, "^[A-Fa-f0-9]{32}$") || UUID(uuidString: value) != nil
    }

    public func deepLink(_ text: String) -> URL? { Self.checkedHTTPS(text, hosts: hosts) }

    static func checkedHTTPS(_ text: String, hosts: Set<String>? = nil) -> URL? {
        guard (9...2048).contains(text.utf8.count), text.utf8.allSatisfy({ (33...126).contains($0) }),
              text.prefix(8).lowercased() == "https://", !text.contains("#"),
              let authority = text.dropFirst(8).split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == "?" }).first,
              Self.validHost(authority.lowercased()), hosts?.contains(authority.lowercased()) != false, var parts = URLComponents(string: text),
              parts.host?.lowercased() == authority.lowercased(), parts.port == nil, parts.user == nil, parts.password == nil,
              let path = parts.percentEncodedPath.removingPercentEncoding, !Self.unsafeLinkPart(path),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        if let query = parts.percentEncodedQuery {
            let denied = #"(?i)token|session|credential|secret|auth|pass|jwt|cookie|sign|email|phone|user_?id|adid|idfa|advertising_?id|key|redirect|url|deeplink|^code$|^state$"#
            for field in query.components(separatedBy: "&") {
                let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let name = pair.first?.removingPercentEncoding, Self.matches(name, "^[A-Za-z0-9_.-]{1,64}$"),
                      name.range(of: denied, options: .regularExpression) == nil,
                      let value = (pair.count == 2 ? String(pair[1]) : "").removingPercentEncoding,
                      !Self.unsafeLinkPart(value) else { return nil }
            }
        }
        parts.scheme = "https"
        parts.host = authority.lowercased()
        return parts.url
    }

    /// 后端实付金额为主要货币单位，不取商品标价。拒绝 JSON bool、负数、NaN 和不完整文本。
    public static func amount(_ raw: Any?) -> Double? {
        let value: Double?
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { value = n.doubleValue }
        else if let s = raw as? String, matches(s, "^[0-9]{1,16}(?:[.][0-9]{1,12})?$") { value = Double(s) }
        else { value = nil }
        guard let result = value, result.isFinite, result > 0 else { return nil }
        return result
    }

    public func purchaseEvent(_ order: NPOrder) -> (token: String, amount: Double, currency: String)? {
        guard version > 0, order.adjustClientVersion == version, purchase == .client, let token = tokens[NPEvents.purchaseSuccess], order.isPaid,
              order.isExplicitSandbox == sandbox, !order.orderId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let amount = order.paidAmount,
              Self.matches(order.paidCurrency, "^[A-Z]{3}$") else { return nil }
        return (token, amount, order.paidCurrency)
    }
}

/// 撤回意图先写入游戏和环境隔离的存储。只保存账号摘要对应的标记，绝不缓存 ADID、登录令牌和归因。
public struct NPAdjustWithdrawals {
    private let store: NPStore
    public init(store: NPStore) { self.store = store }

    private func key(_ player: String) -> String {
        "np.adjust.withdraw." + NPSigner.sha256Hex(Data(player.utf8))
    }

    public func pending(_ player: String) -> Bool {
        !player.isEmpty && store.string(key(player)) == "1"
    }

    public func mark(_ player: String) {
        if !player.isEmpty { store.set(key(player), "1") }
    }

    public func acknowledge(_ player: String) {
        if !player.isEmpty { store.set(key(player), nil) }
    }

    public static func retryDelay(attempt: Int) -> UInt64 {
        let seconds: [UInt64] = [2, 10, 30, 120, 300]
        return seconds[min(max(attempt, 0), seconds.count - 1)] * 1_000_000_000
    }
}

/// 区分临时解除服务端绑定与玩家撤回。只持久化按玩家摘要隔离的状态，不保存设备或归因数据。
public struct NPAdjustBinding {
    private let store: NPStore
    public init(store: NPStore) { self.store = store }

    private func key(_ player: String) -> String {
        "np.adjust.binding." + NPSigner.sha256Hex(Data(player.utf8))
    }

    public func mayBeBound(_ player: String) -> Bool {
        !player.isEmpty && store.string(key(player)) != nil
    }

    public func awaitingRemoval(_ player: String) -> Bool {
        !player.isEmpty && store.string(key(player)) == "paused"
    }

    /// 网络超时也可能已写入。发出前先记录标志，不能确认落盘时拒绝新绑定。
    public func begin(_ player: String) -> Bool {
        guard !player.isEmpty, !awaitingRemoval(player) else { return false }
        store.set(key(player), "bound")
        return store.string(key(player)) == "bound"
    }

    public func pause(_ player: String) {
        if mayBeBound(player) { store.set(key(player), "paused") }
    }

    public func clear(_ player: String) {
        if !player.isEmpty { store.set(key(player), nil) }
    }
}

/// 在现有游戏/环境分区保存最近的去重摘要，不写原始订单号。
public struct NPAdjustDedup {
    private let store: NPStore
    public init(store: NPStore) { self.store = store }

    public func claim(_ orderId: String) -> Bool {
        guard !orderId.isEmpty else { return false }
        let key = "np.adjust.orders"
        let digest = NPSigner.sha256Hex(Data(orderId.utf8))
        let history = (store.string(key) ?? "").components(separatedBy: ",").filter { !$0.isEmpty }
        guard !history.contains(digest) else { return false }
        store.set(key, ([digest] + Array(history.prefix(255))).joined(separator: ","))
        return true
    }
}
