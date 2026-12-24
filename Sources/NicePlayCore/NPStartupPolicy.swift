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

    static func existingInstallationId(in store: NPStore) -> String? {
        guard let value = store.string("np.installation"), UUID(uuidString: value) != nil else { return nil }
        return value
    }

    /// 调用方仅在协议生效后获取。随机值只供自有服务排查问题，不取系统设备号。
    public func installationId(in store: NPStore) -> String {
        if let value = Self.existingInstallationId(in: store) { return value }
        let value = UUID().uuidString.lowercased()
        store.set("np.installation", value)
        return value
    }
}

/// 第三方更新可能不响应取消。每次请求独立地只接受第一个结果，超时后忽略迟到的回调。
@MainActor
public final class NPConsentUpdate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timer: Task<Void, Never>?
    private var update: Task<Void, Never>?

    public static func run(timeout: UInt64 = 8_000_000_000, operation: @escaping @MainActor () async throws -> Void) async -> Bool {
        let request = NPConsentUpdate()
        return await withCheckedContinuation { continuation in
            request.continuation = continuation
            request.timer = Task {
                do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                request.finish(false)
            }
            request.update = Task {
                do {
                    try await operation()
                    request.finish(!Task.isCancelled)
                } catch {
                    request.finish(false)
                }
            }
        }
    }

    private func finish(_ success: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        update?.cancel()
        timer = nil
        update = nil
        continuation.resume(returning: success)
    }
}

/// 仅保存本进程当前会话的开关。缓存身份只用于校验，联网确认玩家后由 SDK 恢复偏好。
public struct NPAnalyticsConsent {
    private var owner: String?
    private var version: Int?
    public private(set) var firebase = false
    public private(set) var adjust = false
    public private(set) var diagnostics = false

    public init(cachedPlayer: String?) {
        owner = cachedPlayer.flatMap { $0.isEmpty ? nil : $0 }
    }

    public mutating func set(firebase: Bool, adjust: Bool) {
        set(firebase: firebase, adjust: adjust, diagnostics: false)
    }

    public mutating func set(firebase: Bool, adjust: Bool, diagnostics: Bool) {
        self.firebase = firebase
        self.adjust = adjust
        self.diagnostics = diagnostics
    }

    public mutating func configure(agreementVersion: Int) {
        if let version, version != agreementVersion { set(firebase: false, adjust: false) }
        version = agreementVersion
    }

    /// 首次登录将本次选择关联到玩家。同账号自动登录、令牌刷新和离线补登录保留选择。
    /// 退出、切号或从已知玩家变为匿名游客时先失效，避免新账号首次登录事件继承旧选择。
    @discardableResult
    public mutating func selectPlayer(_ player: String?) -> Bool {
        let changed = player == nil || (owner != nil && owner != player)
        if changed { set(firebase: false, adjust: false) }
        owner = player.flatMap { $0.isEmpty ? nil : $0 }
        return changed
    }

    /// 登录请求返回至主线程回调之间，设备已有新会话时不转发旧玩家的事件。
    public func matches(_ player: String?) -> Bool {
        owner == nil || player == owner
    }
}

/// UMP 只能决定是否可以请求广告，不能替代游戏分别取得的统计和归因授权。
public struct NPStartupPolicy {
    public let canRequestAds: Bool
    public let firebase: Bool
    public let diagnostics: Bool
    public let adjust: Bool
    public let forwardTCF: Bool
    public let trackingPurposeAllowed: Bool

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
                  firebaseConsent: firebaseConsent, adjustConsent: adjustConsent, diagnosticsConsent: false)
    }

    public init(started: Bool, agreementAccepted: Bool, umpRequired: Bool, umpUpdated: Bool,
                umpCanRequestAds: Bool, trackingAuthorized: Bool, firebaseConsent: Bool, adjustConsent: Bool,
                diagnosticsConsent: Bool) {
        self.init(started: started, agreementAccepted: agreementAccepted, umpRequired: umpRequired,
                  umpUpdated: umpUpdated, umpCanRequestAds: umpCanRequestAds, trackingAuthorized: trackingAuthorized,
                  firebaseConsent: firebaseConsent, adjustConsent: adjustConsent, hasAdMobAppID: Self.hasAdMobAppID,
                  diagnosticsConsent: diagnosticsConsent)
    }

    init(started: Bool, agreementAccepted: Bool, umpRequired: Bool, umpUpdated: Bool,
         umpCanRequestAds: Bool, trackingAuthorized: Bool, firebaseConsent: Bool, adjustConsent: Bool,
         hasAdMobAppID: Bool, diagnosticsConsent: Bool = false) {
        // 没有 App ID 时无法取得本次 UMP 结果。即使存在历史许可，也不能作为当前授权。
        let ready = started && agreementAccepted && (!umpRequired || (hasAdMobAppID && umpUpdated && umpCanRequestAds))
        canRequestAds = hasAdMobAppID && ready
        firebase = ready && firebaseConsent
        diagnostics = ready && diagnosticsConsent
        trackingPurposeAllowed = ready && adjustConsent
        adjust = trackingPurposeAllowed && trackingAuthorized
        forwardTCF = adjust && umpRequired && umpUpdated
    }

    /// ATT 只由宿主主动请求。即使本地开关已关，系统授权状态仍以系统为准。
    public func canPromptTracking(enabled: Bool, configured: Bool, foreground: Bool, undecided: Bool,
                                  busy: Bool, usage: String?) -> Bool {
        trackingPurposeAllowed && enabled && configured && foreground && undecided && !busy &&
            usage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }
}

/// 只支持显式默认关闭的宿主。Firebase 的广告类用途永不从分析、ATT 或 UMP 推断。
public enum NPFirebasePolicy {
    public static let disabledKeys = [
        "FIREBASE_ANALYTICS_COLLECTION_ENABLED", "FirebaseCrashlyticsCollectionEnabled",
        "GOOGLE_ANALYTICS_DEFAULT_ALLOW_ANALYTICS_STORAGE", "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_STORAGE",
        "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_USER_DATA", "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_PERSONALIZATION_SIGNALS",
        "GOOGLE_ANALYTICS_IDFV_COLLECTION_ENABLED", "FirebaseAutomaticScreenReportingEnabled",
        "GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED"
    ]

    public static func validDefaults(_ fields: [String: Any]) -> Bool {
        disabledKeys.allSatisfy { NPAdjustPolicy.boolean(fields[$0]) == false }
    }

    public static func consent(_ analytics: Bool) -> [String: String] {
        ["analytics_storage": analytics ? "granted" : "denied", "ad_storage": "denied",
         "ad_user_data": "denied", "ad_personalization": "denied"]
    }

    /// 基础统计不带广告、归因、收入、玩家、角色、商品和订单标识。拒绝未知事件和自定义参数。
    public static func basicParameters(_ event: String, _ values: [String: String]) -> [String: String]? {
        switch event {
        case NPEvents.levelUp:
            guard let level = values["level"], level.range(of: #"\A[0-9]{1,6}\z"#, options: .regularExpression) != nil else { return [:] }
            return ["level": level]
        case NPEvents.loginBegin, NPEvents.login, NPEvents.register, NPEvents.loginFailed,
             NPEvents.bind, NPEvents.agreementAccepted, NPEvents.roleCreate, NPEvents.enterGame,
             NPEvents.firstEnterGame, NPEvents.exitGame, NPEvents.purchaseStart, NPEvents.purchaseSuccess,
             NPEvents.purchaseFailed, NPEvents.purchaseCancelled:
            return [:]
        default:
            return nil
        }
    }
}
