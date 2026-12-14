import Foundation
import Security
import UIKit

enum NPLog {
    static var debug = false

    /// 每行日志另外交给它一份（详细日志上传用）。它自己判断要不要留，这里不管。
    static var sink: ((_ level: String, _ message: String) -> Void)?

    static func d(_ message: @autoclosure () -> String) {
        guard debug || sink != nil else { return }
        let text = NPRedactor.redact(message())
        if debug { NSLog("[NicePlay] %@", text) }
        sink?("DEBUG", text)
    }

    /// 关键流程日志：初始化、登录、接口结果、商品和支付、广告。不受 debug 开关影响，联调和线上排查都靠它。
    static func i(_ message: String) {
        let text = NPRedactor.redact(message)
        NSLog("[NicePlay] %@", text)
        sink?("INFO", text)
    }

    static func w(_ message: String) {
        let text = NPRedactor.redact(message)
        NSLog("[NicePlay] %@", text)
        sink?("WARN", text)
    }
}

/// 本地存储。游客标识和登录状态放钥匙串：卸载重装后还在，游客不会因为重装丢号，令牌也不会进 iCloud 备份；
/// 其余（配置缓存、广告计数）放 UserDefaults。
final class NPDeviceStore: NPStore {
    private static let secureKeys: Set<String> = [NPSessionManager.keyGuestId, NPSessionManager.keyUser]
    private let defaults: NPDefaultsStore
    private let service: String
    private let lock = NSLock()
    private var cache: [String: String] = [:]

    init(scope: NPStorageScope, legacyStorageBaseUrl: String) {
        defaults = NPDefaultsStore(prefix: scope.defaultsPrefix)
        service = scope.keychainService
        guard !legacyStorageBaseUrl.isEmpty else { return }
        // 从同一版本的配置和钥匙串中成对取值。只复制一次游客号，旧数据保留，
        // 不读取旧登录令牌、角色、同意记录或购买缓存。
        let previous = UserDefaults.standard.string(forKey: "niceplay.np.init")
        let config = previous ?? UserDefaults.standard.string(forKey: "runeplay.rp.init")
        let key = NPSessionManager.keyGuestId
        guard scope.permitsGuestImport(from: legacyStorageBaseUrl, legacyConfig: config),
              read(baseQuery(key)) == nil, read(baseQuery(NPSessionManager.keyUser)) == nil else { return }
        let old = previous == nil ? baseQuery("rp.guest_id", in: "com.runeplay.sdk") : baseQuery(key, in: "com.niceplay.sdk")
        guard let guest = read(old), guest.count >= 16 else { return }
        // 使用全局唯一的钥匙串记录，防止使用另一环境重复认领和删除账号后旧游客复活。
        let claim = baseQuery("np.4.guest_import", in: "com.niceplay.sdk")
        guard insert(claim, scope.digest) == errSecSuccess else { return }
        if insert(baseQuery(key), guest) != errSecSuccess {
            _ = SecItemDelete(claim as CFDictionary)
            NPLog.w("Guest import failed")
        }
    }

    func string(_ key: String) -> String? {
        guard NPDeviceStore.secureKeys.contains(key) else { return defaults.string(key) }
        lock.lock(); defer { lock.unlock() }
        if let cached = cache[key] { return cached }
        if let value = read(baseQuery(key)) {
            cache[key] = value
            return value
        }
        return nil
    }

    private func read(_ base: [String: Any]) -> String? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func set(_ key: String, _ value: String?) {
        guard NPDeviceStore.secureKeys.contains(key) else {
            defaults.set(key, value)
            return
        }
        lock.lock(); defer { lock.unlock() }
        cache[key] = value
        write(key, value)
    }

    private func write(_ key: String, _ value: String?) {
        let query = baseQuery(key)
        guard let value = value else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound { NPLog.w("Keychain deletion failed: \(status)") }
            return
        }
        let changes = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound { status = insert(query, value) }
        if status != errSecSuccess { NPLog.w("Keychain write failed: \(status)") }
    }

    private func insert(_ query: [String: Any], _ value: String) -> OSStatus {
        var attributes = query
        attributes[kSecValueData as String] = Data(value.utf8)
        // 设备重启首次解锁后可供后台任务读取，不随备份迁移。
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    private func baseQuery(_ key: String, in namespace: String? = nil) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: namespace ?? service, kSecAttrAccount as String: key]
    }
}

enum NPDevice {
    static var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    static var model: String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }
    }

    static var language: String { Locale.preferredLanguages.first ?? "en" }

    static var country: String {
        if #available(iOS 16, *) { return Locale.current.region?.identifier ?? "" }
        return Locale.current.regionCode ?? ""
    }

    static func formatDate(_ millis: Int64) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: Double(millis) / 1000))
    }
}

/// SDK 界面文案，跟随系统语言，没有对应语言时用英文。
enum NPStrings {
    private static let table: [String: String] = {
        for preferred in Locale.preferredLanguages {
            let tag = preferred.lowercased()
            let key: String
            if tag.hasPrefix("zh") {
                key = (tag.contains("hant") || tag.contains("-tw") || tag.contains("-hk") || tag.contains("-mo")) ? "zh-Hant" : "zh-Hans"
            } else {
                key = String(tag.prefix(2))
            }
            if let found = NPStringTable.all[key] { return found }
        }
        return NPStringTable.all["en"] ?? [:]
    }()

    static func get(_ key: String, _ args: String...) -> String {
        var text = table[key] ?? NPStringTable.all["en"]?[key] ?? key
        for (index, arg) in args.enumerated() { text = text.replacingOccurrences(of: "%\(index + 1)$@", with: arg) }
        return text
    }

    static func channelName(_ authType: String) -> String {
        switch authType {
        case NPAuthType.google: return "Google"
        case NPAuthType.facebook: return "Facebook"
        case NPAuthType.tiktok: return "TikTok"
        case NPAuthType.apple: return "Apple"
        default: return authType
        }
    }

    static func loginLabel(_ authType: String) -> String { get("login_" + authType.lowercased()) }

    static func message(for error: NPError) -> String {
        if error.isNetwork { return get("error_network") }
        if error.code == NPErrorCode.serverBanned { return get("error_banned") }
        if error.code == NPErrorCode.serverLastAuth { return get("error_last_auth") }
        return get("error_generic", String(error.code))
    }
}
