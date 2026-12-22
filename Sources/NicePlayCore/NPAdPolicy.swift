import Foundation

/// 授权撤回再同意、退出再登录也不能重新激活旧广告。仅保留本次展示所需的内存快照。
@_spi(NativeCallbacks) public struct NPAdSession: Equatable {
    private let generation: Int
    private let userId: String
    private let token: String?

    public init(generation: Int, userId: String, token: String?) {
        self.generation = generation
        self.userId = userId
        self.token = token
    }

    public func canReward(serverVerify: Bool) -> Bool {
        !serverVerify || (!userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                          !(token ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

/// 广告委托由多个全屏格式共用。实例和会话都相符时，每类回调最多接受一次。
@_spi(NativeCallbacks) public struct NPAdPlayback {
    private let ad: AnyObject
    private let session: NPAdSession
    public private(set) var presented = false
    public private(set) var earned = false
    private var paid = false

    public init(ad: AnyObject, session: NPAdSession) {
        self.ad = ad
        self.session = session
    }

    public func owns(_ id: ObjectIdentifier) -> Bool { ObjectIdentifier(ad) == id }
    public func current(_ active: NPAdSession) -> Bool { session == active }

    public mutating func acceptPresentation(_ id: ObjectIdentifier, _ active: NPAdSession) -> Bool {
        guard !presented, owns(id), current(active) else { return false }
        presented = true
        return true
    }

    public mutating func acceptReward(_ id: ObjectIdentifier, _ active: NPAdSession) -> Bool {
        guard !earned, owns(id), current(active) else { return false }
        earned = true
        return true
    }

    public mutating func acceptRevenue(_ id: ObjectIdentifier, _ active: NPAdSession) -> Bool {
        guard !paid, owns(id), current(active) else { return false }
        paid = true
        return true
    }
}

/// 广告策略：后台配置的新手保护、间隔、每日上限都在这里判断，计数存在本地。
/// 数值为 0 表示这一项不限制。只管“能不能出”，不碰广告 SDK。规则和 Android SDK 完全一致。
public final class NPAdPolicy: @unchecked Sendable {
    public enum Block: String {
        /// 后台关了广告，或还没拿到配置
        case disabled
        /// 玩家买了去广告
        case removed
        /// 还没通过保护关卡
        case protectLevel
        /// 首次启动后的保护时间内
        case protectTime
        /// 距离上一次插屏太近
        case interval
        /// 刚看完激励视频
        case afterRewarded
        /// 两次激励视频间隔太短
        case cooldown
        /// 今天的次数用完了
        case dailyCap
    }

    static let keyInstall = "np.install_time"
    static let keyLevel = "np.ad.level"
    static let keyRemoved = "np.ad.removed"
    static let keyInterCount = "np.ad.inter_count"
    static let keyInterLast = "np.ad.inter_last"
    static let keyRewardedCount = "np.ad.rewarded_count"
    static let keyRewardedLast = "np.ad.rewarded_last"

    private let store: NPStore
    private let clock: NPClock
    private var calendar: Calendar
    private let lock = NSLock()
    private var _config = NPAdsConfig(json: nil)

    public init(store: NPStore, clock: @escaping NPClock = npSystemClock, timeZone: TimeZone = .current) {
        self.store = store
        self.clock = clock
        calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
    }

    public var config: NPAdsConfig {
        get { lock.lock(); defer { lock.unlock() }; return _config }
        set { lock.lock(); _config = newValue; lock.unlock() }
    }

    /// 玩家是否拥有去广告商品，由支付模块在拉到权益后更新；本地有缓存，离线时沿用上次的结果。
    public var adsRemoved: Bool {
        get { store.string(NPAdPolicy.keyRemoved) == "1" }
        set { store.set(NPAdPolicy.keyRemoved, newValue ? "1" : nil) }
    }

    /// 玩家已通过的关卡数，由游戏上报。没上报过按 0 处理。
    public var passedLevel: Int {
        get { Int(store.int64(NPAdPolicy.keyLevel)) }
        set { store.set(NPAdPolicy.keyLevel, int64: Int64(max(0, newValue))) }
    }

    /// 首次启动时间，第一次调用时记下。
    @discardableResult
    public func installTime() -> Int64 {
        let saved = store.int64(NPAdPolicy.keyInstall)
        if saved > 0 { return saved }
        let now = clock()
        store.set(NPAdPolicy.keyInstall, int64: now)
        return now
    }

    /// - Returns: nil 表示可以出插屏，否则是拦下的原因
    public func checkInterstitial() -> Block? {
        let c = config
        if !c.enabled || c.interstitialUnitId.isEmpty { return .disabled }
        if adsRemoved { return .removed }
        if c.interstitialProtectLevel > 0 && passedLevel < c.interstitialProtectLevel { return .protectLevel }
        let now = clock()
        if c.interstitialProtectMinutes > 0 && elapsed(now, installTime()) < Int64(c.interstitialProtectMinutes) * 60_000 { return .protectTime }
        if c.interstitialDailyCap > 0 && todayCount(NPAdPolicy.keyInterCount) >= c.interstitialDailyCap { return .dailyCap }
        let lastInterstitial = store.int64(NPAdPolicy.keyInterLast)
        if c.interstitialIntervalSeconds > 0 && lastInterstitial > 0 && elapsed(now, lastInterstitial) < Int64(c.interstitialIntervalSeconds) * 1000 { return .interval }
        let lastRewarded = store.int64(NPAdPolicy.keyRewardedLast)
        if c.interstitialAfterRewardedSeconds > 0 && lastRewarded > 0 && elapsed(now, lastRewarded) < Int64(c.interstitialAfterRewardedSeconds) * 1000 { return .afterRewarded }
        return nil
    }

    /// - Returns: nil 表示可以出激励视频，否则是拦下的原因
    public func checkRewarded() -> Block? {
        let c = config
        if !c.enabled || c.rewardedUnitId.isEmpty { return .disabled }
        if c.rewardedDailyCap > 0 && todayCount(NPAdPolicy.keyRewardedCount) >= c.rewardedDailyCap { return .dailyCap }
        let last = store.int64(NPAdPolicy.keyRewardedLast)
        if c.rewardedCooldownSeconds > 0 && last > 0 && elapsed(clock(), last) < Int64(c.rewardedCooldownSeconds) * 1000 { return .cooldown }
        return nil
    }

    /// 插屏展示出来后调用。
    public func recordInterstitialShown() {
        increase(NPAdPolicy.keyInterCount)
        store.set(NPAdPolicy.keyInterLast, int64: clock())
    }

    /// 激励视频关闭后调用（不论是否看完，都算一次并开始计冷却）。
    public func recordRewardedShown() {
        increase(NPAdPolicy.keyRewardedCount)
        store.set(NPAdPolicy.keyRewardedLast, int64: clock())
    }

    /// 玩家把设备时间往回调时差值会是负数；按 0 算，不能靠改时间绕过间隔。
    private func elapsed(_ now: Int64, _ since: Int64) -> Int64 { max(0, now - since) }

    private func today() -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(clock()) / 1000))
        return String(format: "%04d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private func todayCount(_ key: String) -> Int {
        guard let parts = store.string(key)?.split(separator: ":"), parts.count == 2, String(parts[0]) == today() else { return 0 }
        return Int(parts[1]) ?? 0
    }

    private func increase(_ key: String) { store.set(key, today() + ":" + String(todayCount(key) + 1)) }
}
