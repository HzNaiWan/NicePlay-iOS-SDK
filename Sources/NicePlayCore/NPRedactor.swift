import Foundation

/// 日志离开设备之前的脱敏：令牌、密钥、签名、购买凭据、邮箱一律打码。服务器收到后还会再处理一遍。
public enum NPRedactor {
    public static let mask = "***"

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // 表达式是写死的，编不过属于代码错误
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let keyValue = regex(
        "(\"?[\\w.-]*(?:token|secret|password|passwd|pwd|signature|sign|app_?key|api_?key|access_?key|private_?key|authorization|credential|receipt|cookie|id_?card|session_?id)[\\w.-]*\"?\\s*[=:]\\s*)"
            + "(\"(?:[^\"\\\\]|\\\\.)*\"|'[^']*'|(?:Bearer\\s+|Basic\\s+)?[^\\s,;&\"'}\\]]+)",
        [.caseInsensitive])
    private static let bearer = regex("\\b(Bearer|Basic)\\s+[A-Za-z0-9._~+/=-]{8,}", [.caseInsensitive])
    private static let jwt = regex("\\beyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{4,}")
    private static let privateKey = regex("-----BEGIN [A-Z ]*PRIVATE KEY-----[\\s\\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)")
    private static let email = regex("\\b([A-Za-z0-9._%+-])[A-Za-z0-9._%+-]*@([A-Za-z0-9.-]+\\.[A-Za-z]{2,})\\b")
    private static let longBlob = regex("[A-Za-z0-9+/_=-]{80,}")

    public static func redact(_ text: String?) -> String {
        guard let text = text, !text.isEmpty else { return "" }
        var result = replace(privateKey, in: text, with: "\\*\\*\\*")
        result = replace(keyValue, in: result, with: "$1\\*\\*\\*")
        result = replace(bearer, in: result, with: "$1 \\*\\*\\*")
        result = replace(jwt, in: result, with: "\\*\\*\\*")
        result = replace(email, in: result, with: "$1\\*\\*\\*@$2")
        result = replace(longBlob, in: result, with: "\\*\\*\\*")
        return result
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, options: [], range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
