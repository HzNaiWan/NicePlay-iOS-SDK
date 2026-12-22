import Foundation

/// 只接收本次在线初始化决定的地区和用途，不从系统语言、商店或宿主地区推断。
public enum NPDataPurpose: String, CaseIterable, Sendable {
    case firebase, adjust, diagnostics, ops
}

public struct NPPurposePolicy: Equatable, Sendable {
    public enum Rule: String, Sendable {
        case defaultOn = "DEFAULT_ON"
        case ask = "ASK"
        case off = "OFF"
    }

    public let version: Int
    public let region: String
    public let ttlSeconds: Int
    private let issuedMillis: Int64
    private let rules: [NPDataPurpose: Rule]

    private static func knownRegion(_ code: String) -> Bool {
        guard code.utf8.count == 2 else { return false }
        if #available(iOS 16.0, macOS 13.0, *) {
            return Locale.Region.isoRegions.contains { $0.identifier == code }
        }
        #if canImport(Darwin)
        return Locale.isoRegionCodes.contains(code)
        #else
        return false
        #endif
    }

    /// 拒绝残缺、过期或格式冲突的策略。系统时钟回拨也需要重新联网确认。
    public init?(online: [String: Any]?, requireExplicitConsent: Bool, now: Int64 = npSystemClock()) {
        guard let online, let version = NPAdjustPolicy.positiveVersion(online["version"]),
              let ttl = NPAdjustPolicy.positiveVersion(online["ttlSeconds"]), ttl <= 86_400,
              let region = online["region"] as? String, now > 0,
              region == "UNKNOWN" || Self.knownRegion(region) else { return nil }
        var rules = [NPDataPurpose: Rule]()
        for purpose in NPDataPurpose.allCases {
            guard let value = online[purpose.rawValue] as? String,
                  let rule = Rule(rawValue: value) else { return nil }
            rules[purpose] = rule == .defaultOn && (requireExplicitConsent || region == "UNKNOWN") ? .ask : rule
        }
        self.version = version
        self.region = region
        ttlSeconds = ttl
        issuedMillis = now
        self.rules = rules
    }

    public func valid(at now: Int64 = npSystemClock()) -> Bool {
        now >= issuedMillis && now - issuedMillis < Int64(ttlSeconds) * 1_000
    }

    public func sameRules(as other: NPPurposePolicy) -> Bool {
        version == other.version && region == other.region && rules == other.rules
    }

    public func remainingMillis(at now: Int64 = npSystemClock()) -> Int64 {
        valid(at: now) ? Int64(ttlSeconds) * 1_000 - (now - issuedMillis) : 0
    }

    public func rule(_ purpose: NPDataPurpose, at now: Int64 = npSystemClock()) -> Rule {
        valid(at: now) ? (rules[purpose] ?? .off) : .off
    }

    public func permits(_ purpose: NPDataPurpose, choice: Bool?, at now: Int64 = npSystemClock()) -> Bool {
        switch rule(purpose, at: now) {
        case .off: return false
        case .ask: return choice == true
        case .defaultOn: return choice != false
        }
    }
}

/// 请求冲突时给一次快速续期机会。多节点反复拒绝或来回切换前后台时，保持暂停直到常规续期。
public struct NPPurposeRefreshCooldown: Sendable {
    private var lastAttempt: TimeInterval?
    private var resumeAt: TimeInterval?

    public init() {}

    public mutating func rejected(_ policy: NPPurposePolicy, uptime: TimeInterval) -> UInt64 {
        let repeated = lastAttempt.map { uptime >= $0 && uptime - $0 < 60 } ?? false
        lastAttempt = uptime
        let seconds = repeated ? max(60, policy.ttlSeconds) : 2
        resumeAt = uptime + TimeInterval(seconds)
        return UInt64(seconds)
    }

    public func remaining(uptime: TimeInterval) -> UInt64? {
        guard let lastAttempt, let resumeAt, uptime >= lastAttempt, uptime < resumeAt else { return nil }
        return UInt64((resumeAt - uptime).rounded(.up))
    }
}

public struct NPPrivacyPolicyStatus: Equatable, Sendable {
    public let version: Int
    public let region: String
    public let opsStatus: String
    public let pending: Bool

    public init(policy: NPPurposePolicy?, opsStatus: String, awaitingChoice: Bool) {
        let current = policy.flatMap { $0.valid() ? $0 : nil }
        version = current?.version ?? 0
        region = current?.region ?? "UNKNOWN"
        self.opsStatus = opsStatus
        pending = current == nil || awaitingChoice ||
            ["grant_pending", "revoke_pending", "reconfirmation_required", "policy_required", "incompatible"].contains(opsStatus)
    }
}

public extension NPPrivacyPreferences {
    subscript(_ purpose: NPDataPurpose) -> Bool {
        get {
            switch purpose {
            case .firebase: return firebase
            case .adjust: return adjust
            case .diagnostics: return diagnostics
            case .ops: return ops
            }
        }
        set {
            switch purpose {
            case .firebase: firebase = newValue
            case .adjust: adjust = newValue
            case .diagnostics: diagnostics = newValue
            case .ops: ops = newValue
            }
        }
    }
}
