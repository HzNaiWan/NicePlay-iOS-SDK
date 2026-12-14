import Foundation

/// 同一应用中，只有游戏 ID 和服务地址都匹配时才能复用本地状态。轮换客户端密钥不影响玩家。
public struct NPStorageScope: Equatable {
    public let appId: String
    public let baseURL: String
    public let digest: String
    public var defaultsPrefix: String { "niceplay.4.\(digest)." }
    public var keychainService: String { "com.niceplay.sdk.4.\(digest)" }

    public init?(appId: String, baseURL: String) {
        var address = baseURL
        while address.hasSuffix("/") { address.removeLast() }
        guard !appId.isEmpty, appId.rangeOfCharacter(from: .newlines) == nil,
              address.hasPrefix("https://") || address.hasPrefix("http://"),
              let parts = URLComponents(string: address), !(parts.host ?? "").isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil else { return nil }
        self.appId = appId
        self.baseURL = address
        digest = NPSigner.sha256Hex(Data((appId + "\n" + address).utf8))
    }

    public func cachedConfig(_ json: String?) -> NPInitConfig? {
        guard let json = json, let raw = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return nil }
        let config = NPInitConfig(raw: raw)
        return config.appId == appId ? config : nil
    }

    /// 旧缓存没有服务域名。升级时必须由接入方明确指定来源，不能只靠同名游戏推断。
    public func permitsGuestImport(from address: String, legacyConfig: String?) -> Bool {
        guard let source = NPStorageScope(appId: appId, baseURL: address), source == self else { return false }
        return cachedConfig(legacyConfig) != nil
    }

    /// 调用方仅在协议生效后获取。随机值只供自有服务排查问题，不取系统设备号。
    public func installationId(in store: NPStore) -> String {
        let key = "np.installation"
        if let value = store.string(key), UUID(uuidString: value) != nil { return value }
        let value = UUID().uuidString.lowercased()
        store.set(key, value)
        return value
    }
}

/// UMP 只能决定是否可以请求广告，不能替代游戏分别取得的统计和归因授权。
public struct NPStartupPolicy {
    public let canRequestAds: Bool
    public let firebase: Bool
    public let adjust: Bool
    public let forwardTCF: Bool

    /// 仅信任安装包内的应用 ID。广告单元 ID、后端配置和未展开的构建变量均不可用于启动 Google SDK。
    public static let hasAdMobAppID = validAdMobAppID(Bundle.main.object(forInfoDictionaryKey: "GADApplicationIdentifier"))

    static func validAdMobAppID(_ value: Any?) -> Bool {
        guard let id = value as? String else { return false }
        return id.range(of: #"\Aca-app-pub-[0-9]{16}~[0-9]{10}\z"#, options: .regularExpression) != nil
    }

    public init(started: Bool, agreementAccepted: Bool, umpRequired: Bool, umpUpdated: Bool,
                umpCanRequestAds: Bool, trackingAuthorized: Bool, firebaseConsent: Bool, adjustConsent: Bool) {
        self.init(started: started, agreementAccepted: agreementAccepted, umpRequired: umpRequired,
                  umpUpdated: umpUpdated, umpCanRequestAds: umpCanRequestAds, trackingAuthorized: trackingAuthorized,
                  firebaseConsent: firebaseConsent, adjustConsent: adjustConsent, hasAdMobAppID: Self.hasAdMobAppID)
    }

    init(started: Bool, agreementAccepted: Bool, umpRequired: Bool, umpUpdated: Bool,
         umpCanRequestAds: Bool, trackingAuthorized: Bool, firebaseConsent: Bool, adjustConsent: Bool, hasAdMobAppID: Bool) {
        // 没有 App ID 时无法取得本次 UMP 结果。即使存在历史许可，也不能作为当前授权。
        let ready = started && agreementAccepted && (!umpRequired || (hasAdMobAppID && umpUpdated && umpCanRequestAds))
        canRequestAds = hasAdMobAppID && ready
        firebase = ready && trackingAuthorized && firebaseConsent
        adjust = ready && trackingAuthorized && adjustConsent
        forwardTCF = ready && trackingAuthorized && adjustConsent && umpRequired && umpUpdated
    }
}
