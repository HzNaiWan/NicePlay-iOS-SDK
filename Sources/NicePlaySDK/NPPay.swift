import Foundation
import StoreKit
import UIKit

/// 支付（App Store 内购，StoreKit 2）。通过 `NicePlay.pay` 使用。
///
/// 流程：服务器下单 → 调起 App Store 购买（带上订单的 appAccountToken）→ 把交易 ID 交给服务器校验入账 → 结束交易。
/// 只有服务器确认入账后才结束交易；中途断网、被杀进程都没关系，下次启动、登录或回到前台时会自动补单。
///
/// iOS 上没有 MyCard：App Store 的包只能用内购。
@MainActor
public final class NPPay {
    private static let keyRejected = "np.pay.rejected"

    private let api: NPAPI
    private let store: NPStore
    private let errors: NPErrorReporter
    private let onEntitlements: (Set<String>) -> Void
    private let onPaid: (NPOrder, NPProduct?) -> Void
    private let onEvent: (String, [String: String]) -> Void
    private let lastRole: () -> NPRole?
    private let guestPayBlocked: () -> Bool
    private let onGuestPayBlocked: (UIViewController?) -> Void
    private var products: [NPProduct] = []
    private var entitlements: Set<String> = []
    private var recovering = false
    private var purchasing = false
    private var updatesTask: Task<Void, Never>?
    /// 正在走购买流程的交易由购买流程自己提交，后台监听不重复提交
    private var inFlight: Set<UInt64> = []
    private var reportedMissing = ""

    init(api: NPAPI, store: NPStore, errors: NPErrorReporter, onEntitlements: @escaping (Set<String>) -> Void, onPaid: @escaping (NPOrder, NPProduct?) -> Void,
         onEvent: @escaping (String, [String: String]) -> Void, lastRole: @escaping () -> NPRole?,
         guestPayBlocked: @escaping () -> Bool, onGuestPayBlocked: @escaping (UIViewController?) -> Void) {
        self.api = api
        self.store = store
        self.errors = errors
        self.onEntitlements = onEntitlements
        self.onPaid = onPaid
        self.onEvent = onEvent
        self.lastRole = lastRole
        self.guestPayBlocked = guestPayBlocked
        self.onGuestPayBlocked = onGuestPayBlocked
    }

    /// 监听购买流程之外到来的交易：家长批准的“请求购买”、延迟到账的付款、在别的设备上买的非消耗型商品、App Store 里兑换的促销码。
    func startObservingTransactions() {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                guard let self = self, case .verified(let transaction) = update else { continue }
                if self.inFlight.contains(transaction.id) || !self.loggedIn { continue }
                if transaction.revocationDate == nil && !self.rejectedIds().contains(String(transaction.id)) {
                    _ = try? await self.submit(transaction, orderId: nil)
                }
                try? await self.refreshEntitlements()
            }
        }
    }

    /// 玩家是否拥有某个非消耗型商品（如去广告）。以最近一次从服务器拉到的结果为准。
    public func hasEntitlement(_ productCode: String) -> Bool { entitlements.contains(productCode) }

    /// 查询在售商品。返回的 `localizedPrice` 是 App Store 给出的本地价格；
    /// 没在 App Store Connect 配置或查询失败的商品该字段为空，此时不要展示购买入口。
    public func queryProducts() async throws -> [NPProduct] {
        let session = api.client.token
        var list = try await api.products()
        let ids = list.map { $0.appleProductId }.filter { !$0.isEmpty }
        do {
            let storeProducts = try await Product.products(for: ids)
            let prices = Dictionary(storeProducts.map { ($0.id, $0.displayPrice) }, uniquingKeysWith: { first, _ in first })
            for index in list.indices { list[index].localizedPrice = prices[list[index].appleProductId] ?? "" }
            // 查不到的商品一定打日志，联调时能直接看到价格为空的原因
            for id in ids where prices[id] == nil {
                NPLog.w("App Store has no product '\(id)' for this app (not created in App Store Connect, not cleared for sale, bundle ID mismatch, or the Paid Apps agreement is not active). localizedPrice stays empty")
            }
            reportMissingProducts(ids.filter { prices[$0] == nil }, total: list.count)
        } catch {
            NPLog.w("App Store product query failed, localizedPrice stays empty: \(error.localizedDescription)")
        }
        NPLog.i("queryProducts: server returned \(list.count) products, App Store returned prices for \(list.filter { !$0.localizedPrice.isEmpty }.count)")
        if session != api.client.token { throw NPError(NPErrorCode.notLoggedIn, "Payment session changed") }
        products = list
        return list
    }

    /// 购买。返回的订单已经入账（`isPaid`）。
    ///
    /// 没填 `roleId` 时用最近一次 `NicePlay.reportRole` 上报的角色。
    /// 后台关了游客付款、当前玩家又只有游客身份时，SDK 提示玩家先绑定账号，并抛 `NPErrorCode.serverGuestPayDisabled`。
    /// - Throws: 玩家取消时 `NPError.isCancelled` 为 true；付款待确认（如“请求购买”等家长批准）时错误码为 2205，批准后 SDK 会自动入账并刷新权益。
    public func purchase(_ request: NPPurchaseRequest, from presenter: UIViewController? = nil) async throws -> NPOrder {
        guard !purchasing else { throw NPError(NPErrorCode.busy, "Purchase already in progress") }
        purchasing = true
        defer { purchasing = false }
        if guestPayBlocked() {
            onGuestPayBlocked(presenter)
            throw NPError(NPErrorCode.serverGuestPayDisabled, "Guest purchases are disabled. Link an account first")
        }
        let channel = NPPayChannel.apple
        onEvent(NPEvents.purchaseStart, ["product": request.productCode, "channel": channel])
        do {
            return try await buy(request.withRole(lastRole()))
        } catch let error as NPError {
            // 付款待确认不算失败：批准后会自动入账
            if error.code != NPErrorCode.serverPurchasePending {
                onEvent(error.isCancelled ? NPEvents.purchaseCancelled : NPEvents.purchaseFailed,
                        ["product": request.productCode, "channel": channel, "code": String(error.code)])
            }
            // 本地配置还是旧的、服务器说游客不能付款时，同样提示绑定
            if error.code == NPErrorCode.serverGuestPayDisabled { onGuestPayBlocked(presenter) }
            throw error
        }
    }

    private func buy(_ request: NPPurchaseRequest) async throws -> NPOrder {
        let session = api.client.token
        let ticket: NPOrderTicket
        do {
            ticket = try await api.createOrder(payChannel: NPPayChannel.apple, request)
        } catch let error as NPError {
            report("ORDER_CREATE_\(error.code)", error, request.productCode)
            throw error
        }
        do {
            guard let product = try await Product.products(for: [ticket.storeProductId]).first else {
                throw NPError(NPErrorCode.store, "Product \(ticket.storeProductId) is not available on the App Store")
            }
            try checkSession(session)
            guard let token = UUID(uuidString: ticket.appAccountToken), !ticket.orderId.isEmpty,
                  ticket.productCode == request.productCode else {
                throw NPError(NPErrorCode.badResponse, "Missing App Store order binding")
            }
            let result = try await product.purchase(options: [.appAccountToken(token)])
            try checkSession(session)
            switch result {
            case .success(let verification):
                guard case .verified(let transaction) = verification else {
                    throw NPError(NPErrorCode.store, "The App Store transaction could not be verified on this device")
                }
                guard transaction.productID == ticket.storeProductId, transaction.appAccountToken == token else {
                    throw NPError(NPErrorCode.badResponse, "Unexpected App Store transaction")
                }
                let order = try await submit(transaction, orderId: ticket.orderId)
                try? await refreshEntitlements()
                try checkSession(session)
                return order
            case .userCancelled:
                throw NPError(NPErrorCode.cancelled, "Cancelled")
            case .pending:
                throw NPError(NPErrorCode.serverPurchasePending, "Payment is pending")
            @unknown default:
                throw NPError(NPErrorCode.store, "Unknown purchase result")
            }
        } catch let error as NPError {
            if !error.isCancelled && error.code != NPErrorCode.serverPurchasePending { report("PURCHASE_\(error.code)", error, request.productCode) }
            throw error
        } catch {
            let wrapped = NPError(NPErrorCode.store, "STOREKIT: \(error.localizedDescription)")
            report("STOREKIT", wrapped, request.productCode)
            throw wrapped
        }
    }

    /// 把一笔交易交给服务器。入账成功才结束交易；服务器明确拒绝的记下来不再提交；其余情况保留，之后再试。
    private func submit(_ transaction: Transaction, orderId: String?, reportPurchase: Bool = true) async throws -> NPOrder {
        guard transaction.revocationDate == nil else { throw NPError(NPErrorCode.store, "Purchase revoked") }
        guard inFlight.insert(transaction.id).inserted else { throw NPError(NPErrorCode.busy, "Verification in progress") }
        defer { inFlight.remove(transaction.id) }
        let session = api.client.token
        let id = String(transaction.id)
        do {
            let order = try await api.verifyApple(transactionId: id, orderId: orderId)
            try checkSession(session)
            try NPPurchaseRules.validateSettlement(order, expectedOrderId: orderId)
            if reportPurchase {
                await transaction.finish()
                try checkSession(session)
                onPaid(order, products.first { $0.productCode == order.productCode })
            }
            return order
        } catch let error as NPError {
            if NPPurchaseRules.afterVerifyFailure(error) == .giveUp { addRejected(id) }
            if !error.isNetwork { report("VERIFY_\(error.code)", error, transaction.productID) }
            throw error
        }
    }

    /// 补单：把已付款但还没处理完的交易重新提交给服务器。SDK 在登录后和回到前台时会自动调用，游戏一般不用自己调。
    /// - Returns: 这次补上的订单（可能为空）
    @discardableResult
    public func recoverPurchases() async throws -> [NPOrder] { try await submitStoreTransactions(restore: false) }

    /// 恢复购买：仅恢复当前玩家已绑定的非消耗型商品（如去广告），不会将其他玩家的权益转入当前账号。
    /// 给“恢复购买”按钮用（App Store 审核要求有非消耗型商品的应用提供这个按钮）。可能会要求玩家输入 Apple 账号密码。
    @discardableResult
    public func restorePurchases() async throws -> [NPOrder] { try await submitStoreTransactions(restore: true) }

    private func submitStoreTransactions(restore: Bool) async throws -> [NPOrder] {
        guard loggedIn else { throw NPError(NPErrorCode.notLoggedIn, "Not logged in") }
        guard !recovering else { throw NPError(NPErrorCode.busy, "Recovery is in progress") }
        let session = api.client.token
        recovering = true
        defer { recovering = false }
        var todo: [UInt64: Transaction] = [:]
        if restore {
            // 和 App Store 同步一次，换设备、重装后才能看到以前买的东西
            try? await AppStore.sync()
            for await entitlement in Transaction.currentEntitlements {
                if case .verified(let transaction) = entitlement, transaction.revocationDate == nil { todo[transaction.id] = transaction }
            }
        }
        var unsettled = Set<UInt64>()
        for await unfinished in Transaction.unfinished {
            if case .verified(let transaction) = unfinished, transaction.revocationDate == nil {
                todo[transaction.id] = transaction
                unsettled.insert(transaction.id)
            }
        }
        let rejected = rejectedIds()
        var recovered: [NPOrder] = []
        var lastError: NPError?
        for transaction in todo.values.sorted(by: { $0.purchaseDate < $1.purchaseDate }) where !rejected.contains(String(transaction.id)) && !inFlight.contains(transaction.id) {
            try checkSession(session)
            do {
                recovered.append(try await submit(transaction, orderId: nil, reportPurchase: unsettled.contains(transaction.id)))
            } catch let error as NPError {
                lastError = error
                if error.isNetwork || error.code == NPErrorCode.serverTokenInvalid { break }
            }
        }
        try? await refreshEntitlements()
        try checkSession(session)
        if recovered.isEmpty, let error = lastError { throw error }
        return recovered
    }

    /// 客户端发货的游戏：把道具发给玩家后调用，告诉服务器这笔订单已发货。
    @discardableResult
    public func confirmDelivered(orderId: String) async throws -> NPOrder {
        let session = api.client.token
        let order = try await api.confirmOrder(orderId: orderId)
        try checkSession(session)
        return order
    }

    /// 客户端发货的游戏：已支付但还没确认发货的订单。启动时拉取，逐个补发后调 `confirmDelivered`。
    public func pendingDeliveries() async throws -> [NPOrder] {
        let session = api.client.token
        let orders = try await api.pendingOrders()
        try checkSession(session)
        return orders
    }

    /// 登录成功时由 SDK 调用：刷新权益并补单。
    func onSessionReady() {
        Task {
            try? await refreshEntitlements()
            _ = try? await recoverPurchases()
        }
    }

    func onLogout() {
        products = []
        entitlements = []
        onEntitlements([])
    }

    private var loggedIn: Bool { !(api.client.token ?? "").isEmpty }

    private func checkSession(_ session: String?) throws {
        guard let session, !session.isEmpty, session == api.client.token else {
            throw NPError(NPErrorCode.notLoggedIn, "Payment session changed")
        }
    }

    private func refreshEntitlements() async throws {
        let session = api.client.token
        let owned = Set(try await api.entitlements())
        try checkSession(session)
        entitlements = owned
        onEntitlements(owned)
    }

    private func rejectedIds() -> [String] { (store.string(NPPay.keyRejected) ?? "").split(separator: ",").map(String.init) }

    private func addRejected(_ id: String) {
        var ids = rejectedIds().filter { $0 != id }
        ids.append(id)
        store.set(NPPay.keyRejected, ids.suffix(50).joined(separator: ","))
    }

    /// 商店里查不到的商品报到后台（同一批只报一次），不用等研发来问才知道商品没配好。
    private func reportMissingProducts(_ missing: [String], total: Int) {
        if missing.isEmpty { return }
        let key = missing.sorted().joined(separator: ",")
        if key == reportedMissing { return }
        reportedMissing = key
        errors.add(type: NPErrorReporter.LogType.pay, code: "PRODUCT_NOT_IN_STORE",
                   message: "App Store returned no price for \(missing.count) of \(total) products", detail: "products=\(key)")
    }

    private func report(_ code: String, _ error: NPError, _ product: String) {
        if error.isNetwork { return }
        errors.add(type: NPErrorReporter.LogType.pay, code: code, message: error.message, detail: "product=\(product)")
    }
}
