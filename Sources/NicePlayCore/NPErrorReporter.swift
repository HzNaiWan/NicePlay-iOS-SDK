import Foundation

/// 由各队列自己的锁保护。版本变化后，旧请求即使返回也不能恢复已清除的内容。
struct NPDiagnosticsScope: Equatable {
    private(set) var owner: String?
    private var revision: UInt64 = 0
    private var policy: NPPurposePolicy?

    init() {}

    mutating func update(_ token: String?, policy next: NPPurposePolicy? = nil) -> Bool {
        let samePolicy = policy == next || (next.map { policy?.sameRules(as: $0) == true } ?? false)
        policy = next
        guard revision == 0 || token != owner || !samePolicy else { return false }
        revision &+= 1
        owner = token
        return true
    }

    func permits(_ client: NPClient) -> Bool {
        // 独立使用 Core 时保留原行为。移动 SDK 在初始化时即进入受管模式。
        revision == 0 || (owner?.isEmpty == false && owner == client.token &&
            (policy == nil || (policy?.rule(.diagnostics) ?? .off) != .off))
    }
}

/// 把登录、支付、广告等环节的错误攒起来分批上报。上报本身出任何问题都不抛错，不影响游戏。
/// 调用方不要把令牌、购买凭据、玩家个人信息写进 message 和 detail；写进来的也会在这里先打码（见 `NPRedactor`）。
public final class NPErrorReporter: @unchecked Sendable {
    public enum LogType {
        public static let login = "LOGIN"
        public static let pay = "PAY"
        public static let ad = "AD"
        public static let network = "NETWORK"
        public static let other = "OTHER"
    }

    public static let batchSize = 20
    public static let maxQueue = 100

    private let api: NPAPI
    private let appVersion: String
    private let deviceModel: String
    private let osVersion: String
    private let lock = NSLock()
    private var queue = [[String: Any]]()
    private var scope = NPDiagnosticsScope()

    public func setDiagnosticsOwner(_ token: String?, policy: NPPurposePolicy? = nil) {
        lock.lock(); defer { lock.unlock() }
        if scope.update(token, policy: policy) { queue.removeAll() }
    }

    public init(api: NPAPI, appVersion: String, deviceModel: String, osVersion: String) {
        self.api = api
        self.appVersion = appVersion
        self.deviceModel = deviceModel
        self.osVersion = osVersion
    }

    public func add(type: String, code: String, message: String?, detail: String? = nil, traceId: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard scope.permits(api.client) else { return }
        var entry: [String: Any] = [
            "type": type, "code": String(code.prefix(64)), "message": String(NPRedactor.redact(message).prefix(500)),
            "detail": String(NPRedactor.redact(detail).prefix(4000)), "clientTime": api.client.serverNow(),
        ]
        if let traceId, NPRequestTrace.valid(traceId) { entry["traceId"] = traceId }
        if queue.count >= NPErrorReporter.maxQueue { queue.removeFirst() }
        queue.append(entry)
    }

    public var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return queue.count
    }

    /// 上报一批（最多 20 条）。网络失败时放回队列等下次，其他失败直接丢弃。
    public func flush() async {
        guard let (batch, captured) = takeBatch() else { return }
        do {
            try await api.reportErrors(appVersion: appVersion, deviceModel: deviceModel, osVersion: osVersion,
                                       logs: batch, expectedToken: captured.owner)
        } catch {
            guard let error = error as? NPError, error.isNetwork else { return }
            putBack(batch, captured)
        }
    }

    private func takeBatch() -> ([[String: Any]], NPDiagnosticsScope)? {
        lock.lock(); defer { lock.unlock() }
        guard !queue.isEmpty, scope.permits(api.client) else { return nil }
        let batch = Array(queue.prefix(NPErrorReporter.batchSize))
        queue.removeFirst(batch.count)
        return (batch, scope)
    }

    private func putBack(_ batch: [[String: Any]], _ captured: NPDiagnosticsScope) {
        lock.lock(); defer { lock.unlock() }
        guard captured == scope, scope.permits(api.client) else { return }
        queue.insert(contentsOf: batch, at: 0)
        if queue.count > NPErrorReporter.maxQueue { queue.removeFirst(queue.count - NPErrorReporter.maxQueue) }
    }
}
