import Foundation

/// SDK 在设备上保存少量状态（游客标识、登录令牌、广告计数等）的地方。
public protocol NPStore: AnyObject {
    func string(_ key: String) -> String?
    func set(_ key: String, _ value: String?)
}

public extension NPStore {
    func int64(_ key: String, default defaultValue: Int64 = 0) -> Int64 { string(key).flatMap { Int64($0) } ?? defaultValue }
    func set(_ key: String, int64 value: Int64) { set(key, String(value)) }
}

public final class NPMemoryStore: NPStore {
    private var values = [String: String]()
    private let lock = NSLock()

    public init() {}

    public func string(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    public func set(_ key: String, _ value: String?) {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
    }
}

/// 用 UserDefaults 保存。广告计数等不敏感的状态放这里。
public final class NPDefaultsStore: NPStore {
    private let defaults: UserDefaults
    private let prefix: String

    public init(defaults: UserDefaults = .standard, prefix: String = "niceplay.") {
        self.defaults = defaults
        self.prefix = prefix
    }

    /// 0.2.x 及更早的版本用的键名（runeplay.rp.xxx）。同一个应用升级上来时接着用。
    private func legacyKey(_ key: String) -> String {
        "runeplay." + (key.hasPrefix("np.") ? "rp." + key.dropFirst(3) : key)
    }

    public func string(_ key: String) -> String? {
        if let value = defaults.string(forKey: prefix + key) { return value }
        guard prefix == "niceplay.", let old = defaults.string(forKey: legacyKey(key)) else { return nil }
        defaults.set(old, forKey: prefix + key)
        return old
    }

    public func set(_ key: String, _ value: String?) {
        if prefix == "niceplay." { defaults.removeObject(forKey: legacyKey(key)) }
        if let value = value { defaults.set(value, forKey: prefix + key) } else { defaults.removeObject(forKey: prefix + key) }
    }
}

/// 当前时间（毫秒）。测试里可以换成假的。
public typealias NPClock = () -> Int64

public let npSystemClock: NPClock = { Int64(Date().timeIntervalSince1970 * 1000) }
