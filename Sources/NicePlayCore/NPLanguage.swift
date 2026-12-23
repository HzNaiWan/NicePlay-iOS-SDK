import Foundation

/// 游戏语言只影响 SDK 的文案与请求。地区、系统语言和宿主 Bundle 均保持原状。
public final class NPLanguage: @unchecked Sendable {
    /// Only the privacy preference sheet uses the current online policy's region.
    public static func privacyLanguage(_ region: String?) -> String {
        switch region {
        case "CN": return "zh-Hans"
        case "TW", "HK", "MO": return "zh-Hant"
        case "JP": return "ja"
        case "KR": return "ko"
        case "TH": return "th"
        case "VN": return "vi"
        case "ID": return "id"
        case "AE", "BH", "DZ", "EG", "IQ", "JO", "KW", "LB", "LY", "MA", "MR", "OM",
             "PS", "QA", "SA", "SD", "SY", "TN", "YE": return "ar"
        default: return "en"
        }
    }

    private struct Selection {
        let tag: String
        let key: String
    }

    private let lock = NSLock()
    private var selectedGame: Selection?
    private let device: @Sendable () -> [String]

    public init(device: @escaping @Sendable () -> [String] = { Locale.preferredLanguages }) {
        self.device = device
    }

    public func setLanguage(_ language: String) {
        let choice = Self.resolve(language)
        lock.lock()
        selectedGame = choice
        lock.unlock()
    }

    public var tag: String { selection.tag }
    public var tableKey: String { selection.key }

    private var selection: Selection {
        lock.lock()
        let game = selectedGame
        lock.unlock()
        if let game { return game }
        for language in device() {
            if let preferred = Self.resolve(language) { return preferred }
        }
        return Selection(tag: "en", key: "en")
    }

    private static func resolve(_ value: String) -> Selection? {
        let tag = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-")
        // 只将受支持、格式正确的标签用于 HTTP 头。不根据语言前两个字符推断。
        guard tag.utf8.count <= 80, tag.range(of:
            #"\A[A-Za-z]{2}(?:-[A-Za-z]{4})?(?:-[A-Za-z]{2}|-[0-9]{3})?(?:-[A-Za-z0-9]{5,8}|-[0-9][A-Za-z0-9]{3})*(?:-[0-9A-Za-z](?:-[0-9A-Za-z]{2,8})+)*\z"#,
            options: .regularExpression) != nil else { return nil }
        let parts = tag.lowercased().components(separatedBy: "-")
        let language = parts[0] == "in" ? "id" : parts[0]
        guard ["ar", "en", "id", "ja", "ko", "th", "vi", "zh"].contains(language) else { return nil }
        var next = 1
        var script = ""
        var region = ""
        if next < parts.count, parts[next].count == 4, parts[next].first?.isLetter == true {
            script = parts[next].capitalized
            next += 1
        }
        if next < parts.count, (2...3).contains(parts[next].count) {
            region = parts[next].uppercased()
        }
        let traditional = script == "Hant" || (script != "Hans" && ["TW", "HK", "MO"].contains(region))
        let key = language == "zh" ? (traditional ? "zh-Hant" : "zh-Hans") : language
        // 公告按资源语言匹配，不能将任意地区后缀透传给服务端。
        let requestTag = language == "zh" ? (traditional ? "zh-TW" : "zh-CN") : language
        return Selection(tag: requestTag, key: key)
    }
}
