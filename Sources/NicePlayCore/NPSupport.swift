import Foundation

/// 单次请求的短编号。重试产生新编号，商店查询复用对应商品接口最终一次请求的编号。
public final class NPRequestTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var value = NPClient.randomHex(8)

    public init() {}

    public var id: String {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func rotate() -> String {
        lock.lock(); defer { lock.unlock() }
        value = NPClient.randomHex(8)
        return value
    }

    static func valid(_ value: String) -> Bool {
        value.utf8.count == 16 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public struct NPSupportInfo: Equatable, Sendable {
    public let traceId: String
    public let stage: String
    public let code: String
    public let timeMs: Int64
    public let requested: Int
    public let priced: Int
    public let retryable: Bool

    /// 内置阶段、受控码和计数。绝不附带 URL、请求内容、订单、商品或玩家标识。
    public var summary: String {
        "\(stage) code=\(code) requested=\(requested) priced=\(priced) retryable=\(retryable)"
    }

    /// One bounded format for both log stores. The local stage still distinguishes catalog from store lookup.
    public var storeSummary: String {
        let reported: String
        switch code {
        case "BILLING_-1009": reported = "OFFLINE"
        case "BILLING_-1001": reported = "TIMEOUT"
        case "BILLING_-1003", "BILLING_-1004", "BILLING_-1005", "BILLING_-1006": reported = "NETWORK"
        case "NO_PRODUCTS", "MISSING_ID", "NO_PRICE", "PARTIAL", "OK", "CANCELLED": reported = code
        default:
            reported = code.range(of: #"\ABILLING_-?[0-9]{1,3}\z"#, options: .regularExpression) == nil ? "UNKNOWN" : code
        }
        return "STORE_QUERY code=\(reported) requested=\(requested) priced=\(priced) retryable=\(retryable)"
    }
}

public enum NPSupportStage: String, Sendable {
    case initialization = "INIT"
    case login = "LOGIN"
    case products = "STORE_PRODUCTS"
    case storeQuery = "STORE_QUERY"
    case purchase = "STORE_PURCHASE"
    case create = "ORDER_CREATE"
    case verify = "ORDER_VERIFY"
    case status = "ORDER_STATUS"
    case ads = "ADS_CONFIG"
    case opsConsent = "OPS_CONSENT"
    case opsTicket = "OPS_TICKET"
    case opsUpload = "OPS_UPLOAD"

    static func forPath(_ path: String) -> NPSupportStage? {
        switch path.prefix(while: { $0 != "?" }) {
        case "/init": return .initialization
        case "/login/guest", "/login/third", "/login/token", "/login/switch", "/login/qr/poll": return .login
        case "/pay/products", "/pay/entitlements": return .products
        case "/pay/order/create": return .create
        case "/pay/verify": return .verify
        case "/pay/order/confirm", "/pay/order/status": return .status
        case "/ops/default-consent", "/ops/consent": return .opsConsent
        case "/ops/ticket": return .opsTicket
        default: return nil
        }
    }
}

public enum NPSupportCode: Sendable {
    case ok, partial, noPrice, noProducts, missingId, invalidConfig, missingAdMobId, appIdMismatch
    case missingForcedAds, umpUnavailable, pending, cancelled, sdk(Int), billing(Int)

    var value: String {
        switch self {
        case .ok: return "OK"
        case .partial: return "PARTIAL"
        case .noPrice: return "NO_PRICE"
        case .noProducts: return "NO_PRODUCTS"
        case .missingId: return "MISSING_ID"
        case .invalidConfig: return "INVALID_CONFIG"
        case .missingAdMobId: return "MISSING_ADMOB_ID"
        case .appIdMismatch: return "ADMOB_ID_MISMATCH"
        case .missingForcedAds: return "MISSING_FORCED_PLACEMENT"
        case .umpUnavailable: return "UMP_UNAVAILABLE"
        case .pending: return "PENDING"
        case .cancelled: return "CANCELLED"
        case .sdk(let code): return "SDK_\(Int32(clamping: code))"
        case .billing(let code): return "BILLING_\(Int32(clamping: code))"
        }
    }
}

/// 只在内存保存最近一次排障结果。读取不依赖登录或诊断授权，不会把历史条目补传。
public final class NPSupport: @unchecked Sendable {
    private let lock = NSLock()
    private var current: NPSupportInfo?
    private let clock: NPClock

    public init(clock: @escaping NPClock = npSystemClock) { self.clock = clock }

    public var latest: NPSupportInfo? {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        guard let current, now >= current.timeMs, now - current.timeMs < 1_800_000 else {
            self.current = nil
            return nil
        }
        return current
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        current = nil
    }

    @discardableResult
    public func record(_ stage: NPSupportStage, code: NPSupportCode, traceId: String? = nil,
                       requested: Int = 0, priced: Int = 0, retryable: Bool = false) -> NPSupportInfo {
        let id = traceId.flatMap { NPRequestTrace.valid($0) ? $0 : nil } ?? NPClient.randomHex(8)
        let count = min(max(requested, 0), 100_000)
        let entry = NPSupportInfo(traceId: id, stage: stage.rawValue, code: code.value, timeMs: clock(),
                                  requested: count, priced: min(max(priced, 0), count), retryable: retryable)
        lock.lock(); defer { lock.unlock() }
        // 周期性续期也会核对广告配置，不能冲掉玩家正在查看的登录或查价排障编号。
        if stage == .ads, let old = current, old.stage != stage.rawValue,
           entry.timeMs >= old.timeMs, entry.timeMs - old.timeMs < 1_800_000 { return entry }
        current = entry
        return entry
    }

    @discardableResult
    public func storeResult(traceId: String, requested: Int, priced: Int, configured: Int, error: Int? = nil) -> NPSupportInfo {
        let code: NPSupportCode
        if requested == 0 { code = .noProducts }
        else if configured == 0 { code = .missingId }
        else if let error { code = .billing(error) }
        else if priced == 0 { code = .noPrice }
        else { code = priced < requested ? .partial : .ok }
        let stage: NPSupportStage = requested == 0 || configured == 0 ? .products : .storeQuery
        return record(stage, code: code, traceId: traceId, requested: requested, priced: priced,
                      retryable: configured > priced)
    }
}
