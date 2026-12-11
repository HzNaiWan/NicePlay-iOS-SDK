import Foundation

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

    public init(api: NPAPI, appVersion: String, deviceModel: String, osVersion: String) {
        self.api = api
        self.appVersion = appVersion
        self.deviceModel = deviceModel
        self.osVersion = osVersion
    }

    public func add(type: String, code: String, message: String?, detail: String? = nil) {
        let entry: [String: Any] = [
            "type": type, "code": String(code.prefix(64)), "message": String(NPRedactor.redact(message).prefix(500)),
            "detail": String(NPRedactor.redact(detail).prefix(4000)), "clientTime": api.client.serverNow(),
        ]
        lock.lock(); defer { lock.unlock() }
        if queue.count >= NPErrorReporter.maxQueue { queue.removeFirst() }
        queue.append(entry)
    }

    public var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return queue.count
    }

    /// 上报一批（最多 20 条）。网络失败时放回队列等下次，其他失败直接丢弃。
    public func flush() async {
        let batch = takeBatch()
        if batch.isEmpty { return }
        do {
            try await api.reportErrors(appVersion: appVersion, deviceModel: deviceModel, osVersion: osVersion, logs: batch)
        } catch {
            guard let error = error as? NPError, error.isNetwork else { return }
            putBack(batch)
        }
    }

    private func takeBatch() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        let batch = Array(queue.prefix(NPErrorReporter.batchSize))
        queue.removeFirst(batch.count)
        return batch
    }

    private func putBack(_ batch: [[String: Any]]) {
        lock.lock(); defer { lock.unlock() }
        queue.insert(contentsOf: batch, at: 0)
        if queue.count > NPErrorReporter.maxQueue { queue.removeFirst(queue.count - NPErrorReporter.maxQueue) }
    }
}
