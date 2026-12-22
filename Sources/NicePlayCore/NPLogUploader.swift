import Foundation

/// 详细日志上传。平时什么都不做；后台在“详细日志上传”里点名了这个玩家或这台设备之后，
/// 到期之前把 SDK 的运行日志攒起来分批传给服务器，方便远程排查。
/// 上传前先脱敏；上传本身出任何问题都不抛错，不影响游戏。
public final class NPLogUploader: @unchecked Sendable {
    public static let batchSize = 100
    public static let maxQueue = 1000
    public static let maxMessage = 2000

    private let api: NPAPI
    private let appVersion: String
    private let deviceModel: String
    private let osVersion: String
    private let lock = NSLock()
    private var queue = [[String: Any]]()
    private var until: Int64 = 0
    private var scope = NPDiagnosticsScope()

    @discardableResult
    public func setDiagnosticsOwner(_ token: String?, policy: NPPurposePolicy? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard scope.update(token, policy: policy) else { return false }
        until = 0
        queue.removeAll()
        return true
    }

    public init(api: NPAPI, appVersion: String, deviceModel: String, osVersion: String) {
        self.api = api
        self.appVersion = appVersion
        self.deviceModel = deviceModel
        self.osVersion = osVersion
    }

    /// 上传到什么时候为止（服务器时间，毫秒）。0 表示没开。
    public var activeUntil: Int64 {
        lock.lock(); defer { lock.unlock() }
        return scope.permits(api.client) ? until : 0
    }

    public var active: Bool { activeUntil > api.client.serverNow() }

    /// 问服务器这个玩家或设备要不要上传。问不到时保持原样。返回当前是否在上传。
    @discardableResult
    public func refreshPolicy() async -> Bool {
        guard let captured = currentScope() else { return false }
        let policy = try? await api.logPolicy(expectedToken: captured.owner)
        return apply(policy, captured)
    }

    // 锁只在同步方法里拿，不跨 await
    private func currentScope() -> NPDiagnosticsScope? {
        lock.lock(); defer { lock.unlock() }
        return scope.permits(api.client) ? scope : nil
    }

    private func apply(_ policy: [String: Any]?, _ captured: NPDiagnosticsScope) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard captured == scope, scope.permits(api.client) else { return false }
        if let policy {
            let verbose = policy["verbose"] as? Bool ?? false
            let expireAt = (policy["expireAt"] as? NSNumber)?.int64Value ?? 0
            until = verbose ? expireAt : 0
        }
        if until > api.client.serverNow() { return true }
        queue.removeAll()
        return false
    }

    /// 记一行。没开上传时直接返回，不占内存。
    public func add(level: String, message: String, traceId: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard until > api.client.serverNow(), scope.permits(api.client) else { return }
        var entry: [String: Any] = [
            "level": level, "message": String(NPRedactor.redact(message).prefix(NPLogUploader.maxMessage)),
            "clientTime": api.client.serverNow(),
        ]
        if let traceId, NPRequestTrace.valid(traceId) { entry["traceId"] = traceId }
        if queue.count >= NPLogUploader.maxQueue { queue.removeFirst() }
        queue.append(entry)
    }

    public var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return queue.count
    }

    /// 把攒着的都传上去，一次请求最多 100 行。网络失败时放回队列等下次，其他失败直接丢弃。
    public func flush() async {
        while true {
            guard let (batch, captured) = takeBatch() else { return }
            do {
                try await api.uploadLogs(appVersion: appVersion, deviceModel: deviceModel, osVersion: osVersion,
                                         logs: batch, expectedToken: captured.owner)
            } catch {
                if let error = error as? NPError, error.isNetwork { putBack(batch, captured) }
                return
            }
        }
    }

    private func takeBatch() -> ([[String: Any]], NPDiagnosticsScope)? {
        lock.lock(); defer { lock.unlock() }
        guard until > api.client.serverNow(), scope.permits(api.client) else {
            queue.removeAll()
            return nil
        }
        guard !queue.isEmpty else { return nil }
        let batch = Array(queue.prefix(NPLogUploader.batchSize))
        queue.removeFirst(batch.count)
        return (batch, scope)
    }

    private func putBack(_ batch: [[String: Any]], _ captured: NPDiagnosticsScope) {
        lock.lock(); defer { lock.unlock() }
        guard captured == scope, scope.permits(api.client), until > api.client.serverNow() else { return }
        queue.insert(contentsOf: batch, at: 0)
        if queue.count > NPLogUploader.maxQueue { queue.removeFirst(queue.count - NPLogUploader.maxQueue) }
    }
}
