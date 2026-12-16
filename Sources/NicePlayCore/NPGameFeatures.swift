import Foundation

public enum NPWebPage: String { case activity, support }
public enum NPShareType: String { case link, image, video }
public enum NPShareStatus: String { case shared = "SHARED", cancelled = "CANCELLED", handedOff = "HANDED_OFF" }

public enum NPFeatureRules {
    public static func webURL(_ page: NPWebPage, config: NPPrivacyConfig) -> URL? {
        let address = page == .activity ? config.activityUrl : config.supportUrl
        guard config.embeddedWebEnabled, !address.contains("?"),
              page != .support || supportURL(address) != nil else { return nil }
        return NPAdjustPolicy.checkedHTTPS(address, hosts: Set(config.webAllowedHosts))
    }

    public static func allowsNavigation(_ url: URL, origin: URL) -> Bool {
        guard let host = origin.host?.lowercased(), origin.scheme == "https", origin.port == nil else { return false }
        return NPAdjustPolicy.checkedHTTPS(url.absoluteString, hosts: [host]) != nil
    }

    private static func hasPrivateID(_ value: String) -> Bool {
        value.split(separator: "/").contains {
            String($0).range(of: #"\A(?:[0-9]{15,}|[0-9a-fA-F]{32}|[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})\z"#, options: .regularExpression) != nil
        }
    }

    // External support may target a public help section. Keep the embedded
    // webview and generic sharing policies independent.
    public static func supportURL(_ text: String) -> URL? {
        guard text.utf8.count <= 500,
              text.range(of: #"\A[A-Za-z0-9_./~+%?&=#:-]+\z"#, options: .regularExpression) != nil else { return nil }
        let pieces = text.components(separatedBy: "#")
        guard pieces.count <= 2,
              let base = NPAdjustPolicy.checkedHTTPS(pieces[0]),
              var url = URLComponents(url: base, resolvingAgainstBaseURL: false),
              let route = url.percentEncodedPath.removingPercentEncoding, !hasPrivateID(route), !route.contains("\u{fffd}") else { return nil }
        if let query = url.percentEncodedQuery {
            guard let decoded = query.removingPercentEncoding, !decoded.contains("\u{fffd}"),
                  decoded.range(of: #"(?i)token|auth|ticket|password|secret|session|cookie|appkey|credential"#,
                                options: .regularExpression) == nil else { return nil }
            for field in query.components(separatedBy: "&") {
                let key = String(field.prefix(while: { $0 != "=" }))
                guard let value = String(field.dropFirst(key.count + 1)).removingPercentEncoding, !hasPrivateID(value) else { return nil }
                guard key.range(of: #"\A[A-Za-z0-9_.-]{1,64}\z"#, options: .regularExpression) != nil else { return nil }
            }
        }
        if pieces.count == 2 {
            let section = pieces[1]
            guard section.range(of: #"\A[A-Za-z0-9_./~+-]{1,128}\z"#, options: .regularExpression) != nil,
                  !hasPrivateID(section),
                  !section.contains("//"), !section.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                return nil
            }
            url.fragment = section
        }
        return url.url
    }

    public static func supportEmailURL(_ address: String) -> URL? {
        let parts = address.components(separatedBy: "@")
        guard address.utf8.count <= 128, address.utf8.allSatisfy({ (33...126).contains($0) }),
              parts.count == 2, parts[0].utf8.count <= 64,
              parts[0].range(of: #"\A[a-zA-Z0-9_+-]+(?:\.[a-zA-Z0-9_+-]+)*\z"#, options: .regularExpression) != nil,
              NPAdjustPolicy.validHost(parts[1]) else { return nil }
        return URL(string: "mailto:" + address)
    }

    public static func shareURL(_ text: String) -> URL? {
        guard let url = NPAdjustPolicy.checkedHTTPS(text),
              url.query?.removingPercentEncoding?.range(of: "ticket", options: .caseInsensitive) == nil else { return nil }
        return url
    }

    public static func localMediaURL(_ text: String, type: NPShareType, roots: [URL]) -> URL? {
        let url: URL
        if text.hasPrefix("/") {
            url = URL(fileURLWithPath: text)
        } else {
            guard text.hasPrefix("file:///"), let file = URL(string: text), file.isFileURL,
                  file.query == nil, file.fragment == nil, file.host?.isEmpty != false else { return nil }
            url = file
        }
        let target = url.standardizedFileURL.resolvingSymlinksInPath()
        let suffix = target.pathExtension.lowercased()
        guard type == .image ? ["jpg","jpeg","png","heic","webp"].contains(suffix)
                             : type == .video && ["mov","mp4","m4v"].contains(suffix),
              roots.contains(where: { target.path.hasPrefix($0.standardizedFileURL.resolvingSymlinksInPath().path + "/niceplay-share/") }),
              let info = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 256 * 1024 * 1024 else { return nil }
        return target
    }
}

/// 单次前台激活最多一次，由宿主显式调用。使用单调时钟，素材最多保留四小时。
public struct NPAppOpenPolicy {
    private var lastShown: TimeInterval?
    private var shownThisSession = false
    public init() {}
    public mutating func didEnterBackground() { shownThisSession = false }
    public mutating func didShow(now: TimeInterval) { lastShown = now; shownThisSession = true }
    public func canShow(loaded: TimeInterval, now: TimeInterval, interval: Int) -> Bool {
        guard !shownThisSession, loaded <= now, now - loaded < 4 * 3600 else { return false }
        return lastShown.map { now - $0 >= Double(max(interval, 0)) } ?? true
    }
}

public enum NPQRStatus: String {
    case pending = "PENDING", denied = "DENIED", approved = "APPROVED", expired = "EXPIRED"
}

public struct NPQRChallenge: CustomStringConvertible {
    fileprivate let code: String
    fileprivate let pollToken: String
    public let expiresIn: Int
    public var qrText: String { "niceplay://login?code=" + code }
    public var description: String { "NPQRChallenge(redacted)" }

    fileprivate static func valid(_ text: String) -> Bool {
        text.utf8.count == 43 && text.range(of: #"\A[A-Za-z0-9_-]{43}\z"#, options: .regularExpression) != nil
    }

    public static func parse(_ text: String) -> String? {
        let prefix = "niceplay://login?code="
        guard text.hasPrefix(prefix), text.utf8.count == prefix.utf8.count + 43 else { return nil }
        let code = String(text.dropFirst(prefix.count))
        return valid(code) ? code : nil
    }

    init(json: [String: Any]) throws {
        guard let code = json["code"] as? String, Self.valid(code),
              let token = json["pollToken"] as? String, Self.valid(token), token != code,
              let seconds = NPAdjustPolicy.positiveVersion(json["expiresIn"]) else {
            throw NPError(NPErrorCode.badResponse, "Invalid QR challenge")
        }
        self.code = code
        pollToken = token
        expiresIn = seconds
    }
}

public struct NPQRPoll: CustomStringConvertible {
    public let status: NPQRStatus
    let login: NPUser?
    public var description: String { "QR " + status.rawValue }

    init(json: [String: Any]) throws {
        guard let status = NPQRStatus(rawValue: json.str("status")) else {
            throw NPError(NPErrorCode.badResponse, "Invalid QR status")
        }
        self.status = status
        if status == .approved {
            guard let data = json.object("login") else { throw NPError(NPErrorCode.badResponse, "Missing QR login") }
            let user = NPUser(json: data)
            guard !user.token.isEmpty, !user.userId.isEmpty, !user.isGuest else {
                throw NPError(NPErrorCode.badResponse, "Invalid QR login")
            }
            login = user
        } else {
            login = nil
        }
    }
}

@_spi(NativeQR) public extension NPAPI {
    func createQR() async throws -> NPQRChallenge {
        let data = try await client.call("POST", "/login/qr/create", body: [:])
        return try NPQRChallenge(json: data as? JSON ?? [:])
    }

    func pollQR(_ challenge: NPQRChallenge) async throws -> NPQRPoll {
        let data = try await client.call("POST", "/login/qr/poll", body: ["code": challenge.code, "pollToken": challenge.pollToken])
        return try NPQRPoll(json: data as? JSON ?? [:])
    }

    func confirmQR(_ text: String, approve: Bool, expectedToken: String) async throws {
        guard let code = NPQRChallenge.parse(text) else { throw NPError(NPErrorCode.badRequest, "Invalid login QR") }
        let data = try await client.call("POST", "/login/qr/confirm", body: ["code": code, "approve": approve],
                                         requireLogin: true, expectedToken: expectedToken)
        guard NPAdjustPolicy.boolean(data) == true else { throw NPError(NPErrorCode.badResponse, "QR response rejected") }
    }
}
