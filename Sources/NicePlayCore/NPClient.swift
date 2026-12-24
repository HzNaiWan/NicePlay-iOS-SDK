import Foundation

public let npSDKVersion = "0.3.12"

/// 接入一款游戏需要的参数。appKey 是客户端密钥；serverSecret 绝不能放进客户端。
public struct NPConfig {
    public var baseURL: String
    public var appId: String
    public var appKey: String
    public var platform = "ios"
    public var sdkVersion = npSDKVersion
    public var appVersion = ""
    public var deviceId = ""
    public var country = ""
    public var language = "en"
    var networkLogger: NPNetworkLogger?
    #if SWIFT_PACKAGE
    package mutating func enableNetworkLogging() { networkLogger = NPNetworkLogger() }
    #else
    mutating func enableNetworkLogging() { networkLogger = NPNetworkLogger() }
    #endif

    public init(baseURL: String, appId: String, appKey: String) {
        precondition(baseURL.hasPrefix("https://") || baseURL.hasPrefix("http://"), "baseURL must start with http:// or https://")
        precondition(!appId.isEmpty && !appKey.isEmpty, "appId and appKey are required")
        self.baseURL = baseURL
        self.appId = appId
        self.appKey = appKey
    }
}

/// 按 NICEPLAY 的规则签名并发送请求，把统一的响应外壳拆开。
public final class NPClient: @unchecked Sendable {
    public static let clientPrefix = "/sdk/client/v1"

    public let config: NPConfig
    public let support: NPSupport
    public let startupDiagnostics: NPStartupDiagnostics
    private let languages: NPLanguage?
    private let transport: NPTransport
    private let clock: NPClock
    private let lock = NSLock()
    private var _timeOffset: Int64 = 0
    private var _token: String?
    private var _deviceId: String
    private var _onSessionRejected: ((NPError) -> Void)?
    private var _onRejectedToken: ((NPError, String) -> Void)?
    private var _logger: ((String) -> Void)?
    private var _requestLog: ((String, String) -> Void)?

    public init(config: NPConfig, languages: NPLanguage? = nil, transport: NPTransport = NPURLSessionTransport(), clock: @escaping NPClock = npSystemClock) {
        self.config = config
        support = NPSupport(clock: clock)
        startupDiagnostics = NPStartupDiagnostics(clock: clock)
        self.languages = languages
        _deviceId = config.deviceId
        self.transport = transport
        self.clock = clock
    }

    /// 服务器时间减设备时间（毫秒），用来修正设备时间不准的问题。
    public var timeOffsetMillis: Int64 {
        get { lock.lock(); defer { lock.unlock() }; return _timeOffset }
        set { lock.lock(); _timeOffset = newValue; lock.unlock() }
    }

    /// 当前登录令牌，由 `NPSessionManager` 维护。
    public var token: String? {
        get { lock.lock(); defer { lock.unlock() }; return _token }
        set { lock.lock(); _token = newValue; lock.unlock() }
    }

    public var deviceId: String {
        get { lock.lock(); defer { lock.unlock() }; return _deviceId }
        set { lock.lock(); _deviceId = newValue; lock.unlock() }
    }

    /// 带着令牌的请求被服务器以“令牌失效、账号被封、账号已注销”拒绝时调用。上层用它清掉登录状态并通知游戏。
    public var onSessionRejected: ((NPError) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onSessionRejected }
        set { lock.lock(); _onSessionRejected = newValue; lock.unlock() }
    }

    /// 内部会话处理需要请求实际携带的令牌，不能在异步回调中重读当前令牌。
    var onRejectedToken: ((NPError, String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onRejectedToken }
        set { lock.lock(); _onRejectedToken = newValue; lock.unlock() }
    }

    /// 每次接口调用的结果（成功或失败各一行，不含令牌和请求内容），由外层决定怎么打印。
    public var logger: ((String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _logger }
        set { lock.lock(); _logger = newValue; lock.unlock() }
    }

    /// 仅发送固定接口名、受控结果和对应请求编号。不记录查询参数、服务器消息或请求正文。
    public var requestLog: ((String, String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _requestLog }
        set { lock.lock(); _requestLog = newValue; lock.unlock() }
    }

    /// 服务器的当前时间（估算，毫秒）。
    public func serverNow() -> Int64 { clock() + timeOffsetMillis }

    /// 独立签名请求不使用登录令牌、安装标识或玩家地区。
    public func flushStartupDiagnostic() async {
        guard let body = startupDiagnostics.take() else { return }
        _ = try? await call("POST", "/log/startup", body: body)
    }

    /// 调用客户端接口。
    /// - Parameter path: 接口前缀之后的部分，如 `/init`、`/pay/order/status?orderId=1`
    /// - Returns: 响应里的 data：字典、数组、字符串、数字、布尔，或 nil
    @discardableResult
    public func call(_ method: String, _ path: String, body: [String: Any]? = nil, requireLogin: Bool = false, expectedToken: String? = nil, trace: NPRequestTrace? = nil) async throws -> Any? {
        try await call(method, path, body: body, requireLogin: requireLogin, expectedToken: expectedToken,
                       trace: trace, startupDeadline: nil)
    }

    func call(_ method: String, _ path: String, body: [String: Any]?, requireLogin: Bool = false,
              expectedToken: String? = nil, trace: NPRequestTrace?, startupDeadline: TimeInterval?) async throws -> Any? {
        let currentToken = ["/init", "/login/qr/create", "/login/qr/poll", "/log/startup"].contains(path) ? nil : token
        let captured = startupDiagnostics.capture(NPSupportStage.forPath(path))
        if let expectedToken, currentToken != expectedToken || expectedToken.isEmpty || Task.isCancelled {
            throw NPError(NPErrorCode.notLoggedIn, "Session changed")
        }
        if requireLogin && (currentToken ?? "").isEmpty {
            throw NPError(NPErrorCode.notLoggedIn, "Not logged in")
        }
        let name = method.uppercased() + " " + (path.split(separator: "?").first.map(String.init) ?? path)
        let attempt = trace ?? NPRequestTrace()
        var traceId = attempt.rotate()
        var outcome = await send(method, path, body, currentToken, traceId, startupDeadline: startupDeadline)
        if case .failure(let error) = outcome.result, error.code == NPErrorCode.serverTimestamp, outcome.serverTime > 0, path != "/log/startup" {
            // 设备时间不准时服务器返回 2003，响应里带着服务器时间，校正后重试一次。
            if expectedToken != nil && (currentToken != token || Task.isCancelled) {
                throw NPError(NPErrorCode.notLoggedIn, "Session changed")
            }
            timeOffsetMillis = outcome.serverTime - clock()
            // 携带 ADID 的请求不能由通用网络层原样重放。让归因层用当前授权重新构造请求。
            if path == "/analytics/adjust", body?["adid"] != nil { throw error }
            let nextTrace = attempt.rotate()
            config.networkLogger?.retry(from: traceId, to: nextTrace)
            traceId = nextTrace
            outcome = await send(method, path, body, currentToken, traceId, startupDeadline: startupDeadline)
        }
        switch outcome.result {
        case .success(let data):
            let accepted = path != "/analytics/adjust" || NPAdjustPolicy.boolean(data) == true
            let line = "API \(name) \(accepted ? "ok" : "not acknowledged")"
            logger?(line)
            if !path.hasPrefix("/log/"), currentToken == token { requestLog?(line, traceId) }
            return data
        case .failure(let error):
            if currentToken == token || path == "/init", let stage = NPSupportStage.forPath(path) {
                // 后台票据刷新不覆盖玩家正在排查的登录或付款故障。
                if stage != .opsConsent && stage != .opsTicket || support.latest == nil {
                    let entry = support.record(stage, code: .sdk(error.code), traceId: traceId, retryable: error.isNetwork)
                    startupDiagnostics.retain(entry, error: error, captured: captured)
                }
            }
            let line = "API \(name) failed: \(error.code)"
            if expectedToken == nil && !path.hasPrefix("/login/qr/") { logger?(line) }
            if !path.hasPrefix("/log/"), currentToken == token { requestLog?(line, traceId) }
            throw error
        }
    }

    private func send(_ method: String, _ path: String, _ body: [String: Any]?, _ currentToken: String?, _ traceId: String, startupDeadline: TimeInterval?) async -> (result: Result<Any?, NPError>, serverTime: Int64) {
        let fullPath = NPClient.clientPrefix + path
        var raw: Data?
        if let body = body {
            guard let encoded = try? JSONSerialization.data(withJSONObject: body) else {
                return (.failure(NPError(NPErrorCode.badResponse, "Request body is not valid JSON")), 0)
            }
            raw = encoded
        }
        let timestamp = String(serverNow())
        let nonce = NPClient.randomHex(16)
        var headers: [String: String] = [
            "X-Trace-Id": traceId,
            "X-NP-AppId": config.appId,
            "X-NP-Timestamp": timestamp,
            "X-NP-Nonce": nonce,
            "X-NP-Sign": NPSigner.sign(method: method, path: fullPath, appId: config.appId, timestamp: timestamp, nonce: nonce, body: raw ?? Data(), key: config.appKey),
            "X-NP-Platform": config.platform,
            "X-NP-SdkVersion": config.sdkVersion,
            "Accept-Language": languages?.tag ?? config.language,
            "Accept": "application/json",
        ]
        if config.appVersion.utf8.count <= 32,
           config.appVersion.range(of: #"\A[0-9]{1,8}(?:\.[0-9]{1,8}){0,3}\z"#, options: .regularExpression) != nil {
            headers["X-NP-AppVersion"] = config.appVersion
        }
        let installation = deviceId
        if path != "/init", path != "/log/startup", !installation.isEmpty { headers["X-NP-DeviceId"] = installation }
        if path != "/log/startup", !config.country.isEmpty { headers["X-NP-Country"] = config.country }
        if let currentToken = currentToken, !currentToken.isEmpty { headers["X-NP-Token"] = currentToken }
        if raw != nil { headers["Content-Type"] = "application/json" }

        var base = config.baseURL
        while base.hasSuffix("/") { base.removeLast() }
        let request = NPHTTPRequest(method: method.uppercased(), url: base + fullPath, headers: headers, body: raw, startupDeadline: startupDeadline)
        let timing = config.networkLogger.map { _ in NPNetworkLogger.Timing() }
        let response: NPHTTPResponse
        do {
            response = try await transport.execute(request)
        } catch {
            if let timing { config.networkLogger?.record(request, start: timing, trace: traceId, error: error) }
            let code: String
            switch (error as? URLError)?.code {
            case .timedOut: code = "TIMEOUT"
            case .notConnectedToInternet: code = "OFFLINE"
            default: code = "NETWORK"
            }
            return (.failure(NPError(NPErrorCode.network, code)), 0)
        }
        let json = try? JSONSerialization.jsonObject(with: response.body)
        if let timing { config.networkLogger?.record(request, start: timing, trace: traceId, response: response, json: json) }
        guard let envelope = json as? [String: Any], let code = envelope["code"] as? Int else {
            // 网关、负载均衡返回的错误页不是 JSON：5xx 和 429 按网络问题处理，可重试
            if response.status >= 500 || response.status == 429 {
                return (.failure(NPError(NPErrorCode.network, "HTTP \(response.status)")), 0)
            }
            return (.failure(NPError(NPErrorCode.badResponse, "HTTP \(response.status): unexpected response")), 0)
        }
        let serverTime = (envelope["timeMillis"] as? NSNumber)?.int64Value ?? 0
        if code == 0 {
            let data = envelope["data"]
            return (.success(data is NSNull ? nil : data), serverTime)
        }
        // 负数是 SDK 本地错误码的范围（-2 是“玩家取消”）。服务器的通用异常恰好也用负数，
        // 不能原样交给游戏，否则服务器出错会被当成玩家取消而没有任何提示
        let error = code < 0
            ? NPError(NPErrorCode.badResponse, "Server error \(code): \(envelope["message"] as? String ?? "")")
            : NPError(code, envelope["message"] as? String ?? "Request failed")
        if let currentToken = currentToken, !currentToken.isEmpty, currentToken == token,
           code == NPErrorCode.serverTokenInvalid || code == NPErrorCode.serverBanned || code == NPErrorCode.serverAccountDeleted {
            onRejectedToken?(error, currentToken)
            onSessionRejected?(error)
        }
        return (.failure(error), serverTime)
    }

    public static func randomHex(_ byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return NPSigner.hex((0..<byteCount).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }
}
