import Foundation

/// 把购买凭据提交给服务器校验失败后，这笔购买接下来怎么办。规则见接口文档 /pay/verify。
public enum NPPurchaseRules {
    /// 旧购买的取消、失败与诊断不能记到新玩家名下。待处理只返回业务错误码。
    @_spi(NativeCallbacks) public static func checkoutErrorEvent(_ error: NPError, owner: NPUser?,
                                                                current: NPUser?, token: String?) -> String? {
        guard let owner, let current, !owner.offline, !current.offline, !owner.userId.isEmpty, !owner.token.isEmpty,
              owner.userId == current.userId, owner.token == current.token, owner.token == token,
              error.code != NPErrorCode.serverPurchasePending else { return nil }
        return error.isCancelled ? NPEvents.purchaseCancelled : NPEvents.purchaseFailed
    }

    /// 未指定当前游戏策略时，保留默认要求绑定的行为及原有接口。
    public static func validateBuyer(_ user: NPUser?) throws {
        try validateBuyer(user, guestPayEnabled: false)
    }

    /// 游客开关只影响在线新下单，不影响历史交易验单、补发和确认。
    public static func validateBuyer(_ user: NPUser?, guestPayEnabled: Bool) throws {
        guard let user else { throw NPError(NPErrorCode.notLoggedIn, "Sign in before purchasing") }
        if user.offline { throw NPError(NPErrorCode.network, "Reconnect before purchasing") }
        guard !user.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !user.userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NPError(NPErrorCode.notLoggedIn, "Sign in before purchasing")
        }
        if user.isGuest && !guestPayEnabled {
            throw NPError(NPErrorCode.serverGuestPayDisabled, "Link an account before purchasing")
        }
    }

    /// 只有同一会话下有效的苹果已支付订单，才能触发成功事件或结束 StoreKit 交易。
    public static func validateSettlement(_ order: NPOrder, expectedOrderId: String?) throws {
        guard order.isPaid, order.payChannel == NPPayChannel.apple, !order.orderId.isEmpty,
              !order.productCode.isEmpty, expectedOrderId == nil || order.orderId == expectedOrderId else {
            throw NPError(NPErrorCode.badResponse, "Invalid App Store settlement response")
        }
    }

    /// P07：客户端发货必须得到回执。服务端模式允许已进入可靠补发队列的订单。
    public static func canFinish(_ order: NPOrder) -> Bool {
        guard order.isPaid, order.payChannel == NPPayChannel.apple, !order.orderId.isEmpty,
              !order.productCode.isEmpty, !order.needClientDeliver else { return false }
        return order.deliveryStatus == 2 ||
            (order.deliveryMode == 1 && [1, 3].contains(order.deliveryStatus))
    }

    public enum Next {
        case retryLater
        /// 保留原交易，当前账号自动补单退避，手动恢复和切回原账号可立即复核。
        case retryAfterReview
    }

    public static func afterVerifyFailure(_ error: NPError) -> Next {
        switch error.code {
        case NPErrorCode.serverPurchaseInvalid, NPErrorCode.serverProductMismatch, NPErrorCode.serverOrderStateInvalid:
            return .retryAfterReview
        default:
            return .retryLater
        }
    }
}

/// 使用游戏环境独立的存储，限制同一玩家的自动重试。永远不持久化凭据和原始交易号。
public final class NPPurchaseRetryBook {
    private struct Record: Codable {
        let key: String
        let date: TimeInterval
        let delay: TimeInterval
    }

    private let store: NPStore
    private let key = "np.pay.retry"
    private var entries: [Record] {
        guard let value = store.string(key) else { return [] }
        return (try? JSONDecoder().decode([Record].self, from: Data(value.utf8))) ?? []
    }

    public init(store: NPStore) { self.store = store }

    private func digest(_ transaction: UInt64, player: String) -> String {
        NPSigner.sha256Hex(Data("\(player)\n\(transaction)".utf8))
    }

    public func shouldAttempt(_ transaction: UInt64, player: String, manual: Bool, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard !player.isEmpty else { return false }
        let id = digest(transaction, player: player)
        guard !manual, let entry = entries.first(where: { $0.key == id }) else { return true }
        return now < entry.date || now - entry.date >= min(86_400, entry.delay)
    }

    public func record(_ transaction: UInt64, player: String, error: NPError?, now: TimeInterval = Date().timeIntervalSince1970) {
        if let error, NPPurchaseRules.afterVerifyFailure(error) != .retryAfterReview { return }
        let id = digest(transaction, player: player)
        var list = entries
        let previous = list.first { $0.key == id }
        if previous == nil && error == nil { return }
        list.removeAll { $0.key == id }
        if error != nil {
            let delay = min(86_400, max(60, (previous?.delay ?? 0) * 5))
            list.append(Record(key: id, date: now, delay: delay))
        }
        if let data = try? JSONEncoder().encode(Array(list.suffix(128))) {
            store.set(key, list.isEmpty ? nil : String(decoding: data, as: UTF8.self))
        }
    }
}
