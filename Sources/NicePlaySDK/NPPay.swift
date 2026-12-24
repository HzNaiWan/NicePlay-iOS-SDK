#if canImport(NicePlayCore)
@_spi(NativeCallbacks) import NicePlayCore
#endif
import Foundation
import StoreKit
import UIKit

/// 支付（App Store 内购，StoreKit 2）。通过 `NicePlay.pay` 使用。
///
/// 流程：服务器下单 → 调起 App Store 购买（带上订单的 appAccountToken）→ 把交易 ID 交给服务器校验入账 → 确认已发货或由服务器负责可靠补发 → 结束交易。
/// 客户端发货须先确认已交付。中途断网、被杀进程都没关系，下次启动、登录或回到前台时会自动补单。
///
/// 本 SDK 在 iOS 上只提供 StoreKit 内购。
@MainActor
public final class NPPay {
    private let api: NPAPI
    private let ops: NPOps
    private let retryBook: NPPurchaseRetryBook
    private let currentUser: () -> NPUser?
    private let guestPayEnabled: () -> Bool
    private let errors: NPErrorReporter
    private let onEntitlements: (Set<String>) -> Void
    private let onPaid: (NPOrder, NPProduct?) -> Void
    private let onEvent: (String, [String: String]) -> Void
    private let lastRole: () -> NPRole?
    private let onGuestPayBlocked: (UIViewController?) -> Void
    private var products: [NPProduct] = []
    private var entitlements: Set<String> = []
    private var recovering = false
    private var purchasing = false
    private var updatesTask: Task<Void, Never>?
    /// 正在走购买流程的交易由购买流程自己提交，后台监听不重复提交
    private var inFlight: Set<UInt64> = []
    private var waitingForDelivery = [String: (player: String, transaction: Transaction)]()
    private var reportedOrders = Set<String>()
    private var reportedMissing = ""
    private var reportedAt: Int64 = 0
    private var entitlementToken: String?
    private var productsToken: String?
    private var queryGeneration: UInt64 = 0
    private var entitlementGeneration: UInt64 = 0

    var entitlementsReady: Bool {
        loggedIn && entitlementToken != nil && entitlementToken == api.client.token && currentUser()?.token == entitlementToken
    }

    func recheckRemovalBinding() {
        if entitlementsReady { onEntitlements(entitlements) }
    }

    func canOfferRemoveAds(_ config: NPAdsConfig, mayRequestAds: Bool) -> Bool {
        config.canOfferRemoveAds(installed: Bundle.main.object(forInfoDictionaryKey: "GADApplicationIdentifier") as? String,
                                 mayRequestAds: mayRequestAds, online: loggedIn && productsToken == api.client.token,
                                 products: products, entitlements: entitlementsReady ? entitlements : nil)
    }

    init(api: NPAPI, ops: NPOps, store: NPStore, errors: NPErrorReporter, onEntitlements: @escaping (Set<String>) -> Void, onPaid: @escaping (NPOrder, NPProduct?) -> Void,
         onEvent: @escaping (String, [String: String]) -> Void, lastRole: @escaping () -> NPRole?,
         currentUser: @escaping () -> NPUser?, guestPayEnabled: @escaping () -> Bool,
         onGuestPayBlocked: @escaping (UIViewController?) -> Void) {
        self.api = api
        self.ops = ops
        self.retryBook = NPPurchaseRetryBook(store: store)
        self.currentUser = currentUser
        self.guestPayEnabled = guestPayEnabled
        self.errors = errors
        self.onEntitlements = onEntitlements
        self.onPaid = onPaid
        self.onEvent = onEvent
        self.lastRole = lastRole
        self.onGuestPayBlocked = onGuestPayBlocked
    }

    /// 监听购买流程之外到来的交易：家长批准的“请求购买”、延迟到账的付款、在别的设备上买的非消耗型商品、App Store 里兑换的促销码。
    func startObservingTransactions() {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                guard let self = self, case .verified(let transaction) = update else { continue }
                guard self.loggedIn, let player = self.playerId(), !self.inFlight.contains(transaction.id) else { continue }
                if transaction.revocationDate == nil && !self.purchasing && self.retryBook.shouldAttempt(transaction.id, player: player, manual: false) {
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
        let loading = NPLoading.begin(.loading)
        defer { loading?.finish() }
        let session = api.client.token
        queryGeneration &+= 1
        let generation = queryGeneration
        productsToken = nil
        let trace = NPRequestTrace()
        let diagnostics = NicePlay.analytics.diagnosticsConsent
        var list = try await api.products(trace: trace)
        guard session == api.client.token, queryGeneration == generation else {
            throw NPError(NPErrorCode.notLoggedIn, "Payment session changed")
        }
        let ids = list.map { $0.appleProductId }.filter { !$0.isEmpty }
        var storeError: Int?
        if !ids.isEmpty {
            do {
                let storeProducts = try await Product.products(for: Set(ids))
                let prices = Dictionary(storeProducts.map { ($0.id, $0.displayPrice) }, uniquingKeysWith: { first, _ in first })
                for index in list.indices { list[index].localizedPrice = prices[list[index].appleProductId] ?? "" }
            } catch {
                // 只提取受控数值，异常正文可能含商品、商店地区或账号。
                storeError = (error as NSError).code
            }
        }
        guard session == api.client.token, queryGeneration == generation else {
            throw NPError(NPErrorCode.notLoggedIn, "Payment session changed")
        }
        let priced = list.filter { !$0.localizedPrice.isEmpty }.count
        let result = api.client.support.storeResult(traceId: trace.id, requested: list.count, priced: priced,
                                                    configured: ids.count, error: storeError)
        if diagnostics && NicePlay.analytics.diagnosticsConsent {
            reportStoreResult(result)
        }
        if result.code != "OK" {
            NPToast.showSupport(result.traceId, message: NPStrings.get("support_retry"))
        }
        if loggedIn, !entitlementsReady, !NicePlay.initConfig.ads.removeAdsProductCode.isEmpty {
            try? await refreshEntitlements()
            guard session == api.client.token, queryGeneration == generation else {
                throw NPError(NPErrorCode.notLoggedIn, "Payment session changed")
            }
        }
        productsToken = session
        products = list
        return list
    }

    /// 购买。返回的订单已经入账（`isPaid`）。
    ///
    /// 没填 `roleId` 时用最近一次 `NicePlay.reportRole` 上报的角色。
    /// 当前游戏未开放游客付款，或服务端下单时返回 2212，SDK 会提示绑定并抛 `NPErrorCode.serverGuestPayDisabled`。
    /// - Throws: 玩家取消时 `NPError.isCancelled` 为 true；付款待确认（如“请求购买”等家长批准）时错误码为 2205，批准后 SDK 会自动入账并刷新权益。
    public func purchase(_ request: NPPurchaseRequest, from presenter: UIViewController? = nil) async throws -> NPOrder {
        guard !purchasing else { throw NPError(NPErrorCode.busy, "Purchase already in progress") }
        let user = currentUser()
        do {
            try NPPurchaseRules.validateBuyer(user, guestPayEnabled: guestPayEnabled())
        } catch let error as NPError {
            if error.code == NPErrorCode.serverGuestPayDisabled { onGuestPayBlocked(presenter) }
            throw error
        }
        try checkSession(user?.token)
        purchasing = true
        defer { purchasing = false }
        let channel = NPPayChannel.apple
        onEvent(NPEvents.purchaseStart, ["product": request.productCode, "channel": channel])
        do {
            try checkSession(user?.token)
            return try await buy(request.withRole(lastRole()), from: presenter)
        } catch let error as NPError {
            if let name = NPPurchaseRules.checkoutErrorEvent(error, owner: user, current: currentUser(), token: api.client.token) {
                onEvent(name, ["product": request.productCode, "channel": channel, "code": String(error.code)])
            }
            // 游戏配置可能已变化。迟到的拒绝不得让新登录的玩家看到上一笔订单的提示。
            try checkSession(user?.token)
            if error.code == NPErrorCode.serverGuestPayDisabled {
                onGuestPayBlocked(presenter)
            }
            throw error
        }
    }

    private func buy(_ request: NPPurchaseRequest, from presenter: UIViewController?) async throws -> NPOrder {
        var loading = NPLoading.begin(.processing, from: presenter)
        defer { loading?.finish() }
        let session = api.client.token
        let ticket: NPOrderTicket
        let trace = NPRequestTrace()
        var orderRequest = request
        let owner = playerId() ?? ""
        if !ops.allowsCheckout(playerId: owner) { orderRequest.opsContext = nil }
        do {
            ticket = try await api.createOrder(payChannel: NPPayChannel.apple, orderRequest, expectedToken: session, trace: trace)
            try checkSession(session)
        } catch let error as NPError {
            try checkSession(session)
            report("ORDER_CREATE_\(error.code)", error, request.productCode)
            throw error
        }
        var verifying = false
        do {
            guard let product = try await Product.products(for: [ticket.storeProductId]).first else {
                throw NPError(NPErrorCode.store, "Product unavailable on the App Store")
            }
            try checkSession(session)
            guard let token = UUID(uuidString: ticket.appAccountToken), !ticket.orderId.isEmpty,
                  ticket.productCode == request.productCode else {
                throw NPError(NPErrorCode.badResponse, "Missing App Store order binding")
            }
            // 商品和订单均已核实。仅记录真实调用，不在恢复、验单或补单路径推断发起。
            if NPOps.checkoutContext(orderRequest.opsContext) != nil {
                ops.checkoutStarted(playerId: owner, orderId: ticket.orderId)
            }
            loading?.finish(immediate: true)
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
                let result = api.client.support.record(.purchase, code: .ok, traceId: trace.id)
                NicePlay.logSupport(result)
                loading = NPLoading.begin(.processing, from: presenter)
                verifying = true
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
            try checkSession(session)
            if !verifying {
                let code: NPSupportCode = error.isCancelled ? .cancelled :
                    (error.code == NPErrorCode.serverPurchasePending ? .pending : .sdk(error.code))
                let result = api.client.support.record(.purchase, code: code, traceId: trace.id)
                NicePlay.logSupport(result)
                if !error.isCancelled && error.code != NPErrorCode.serverPurchasePending {
                    report("PURCHASE_\(error.code)", error, request.productCode)
                }
            }
            throw error
        } catch {
            try checkSession(session)
            let result = api.client.support.record(.purchase, code: .billing((error as NSError).code),
                                                   traceId: trace.id)
            NicePlay.logSupport(result)
            let wrapped = NPError(NPErrorCode.store, "StoreKit request failed")
            report("STOREKIT", wrapped, request.productCode)
            throw wrapped
        }
    }

    /// 把一笔交易交给服务器。恢复时由服务端根据 appAccountToken 校验原账号，不允许改绑。
    private func submit(_ transaction: Transaction, orderId: String?, reportPurchase: Bool = true) async throws -> NPOrder {
        guard transaction.revocationDate == nil else { throw NPError(NPErrorCode.store, "Purchase revoked") }
        guard inFlight.insert(transaction.id).inserted else { throw NPError(NPErrorCode.busy, "Verification in progress") }
        defer { inFlight.remove(transaction.id) }
        let session = api.client.token
        guard loggedIn, let player = playerId() else { throw NPError(NPErrorCode.notLoggedIn, "Online login required") }
        let id = String(transaction.id)
        do {
            let order = try await api.verifyApple(transactionId: id, orderId: orderId)
            try checkSession(session)
            try NPPurchaseRules.validateSettlement(order, expectedOrderId: orderId)
            retryBook.record(transaction.id, player: player, error: nil)
            if reportPurchase {
                if NPPurchaseRules.canFinish(order) {
                    waitingForDelivery.removeValue(forKey: order.orderId)
                    await transaction.finish()
                    try checkSession(session)
                } else {
                    waitingForDelivery[order.orderId] = (player, transaction)
                }
                if reportedOrders.insert(order.orderId).inserted {
                    onPaid(order, products.first { $0.productCode == order.productCode })
                }
            }
            return order
        } catch let error as NPError {
            try checkSession(session)
            retryBook.record(transaction.id, player: player, error: error)
            if !error.isNetwork { report("VERIFY_\(error.code)", error, transaction.productID) }
            throw error
        }
    }

    /// 补单：把已付款但还没处理完的交易重新提交给服务器。SDK 在登录后和回到前台时会自动调用，游戏一般不用自己调。
    /// - Returns: 这次补上的订单（可能为空）
    @discardableResult
    public func recoverPurchases() async throws -> [NPOrder] { try await submitStoreTransactions(restore: false, manual: true) }

    func recoverAutomatically() async {
        _ = try? await submitStoreTransactions(restore: false, manual: false)
    }

    /// 恢复购买：仅恢复当前玩家已绑定的非消耗型商品（如去广告），不会将其他玩家的权益转入当前账号。
    /// 给“恢复购买”按钮用（App Store 审核要求有非消耗型商品的应用提供这个按钮）。可能会要求玩家输入 Apple 账号密码。
    @discardableResult
    public func restorePurchases() async throws -> [NPOrder] { try await submitStoreTransactions(restore: true, manual: true) }

    private func submitStoreTransactions(restore: Bool, manual: Bool) async throws -> [NPOrder] {
        guard loggedIn, let player = playerId() else { throw NPError(NPErrorCode.notLoggedIn, "Not logged in") }
        guard !recovering, !purchasing else { throw NPError(NPErrorCode.busy, "Recovery is in progress") }
        let session = api.client.token
        recovering = true
        defer { recovering = false }
        if restore { try? await AppStore.sync() }
        let loading = manual ? NPLoading.begin(.restoring) : nil
        defer { loading?.finish() }
        var todo: [UInt64: Transaction] = [:]
        if restore {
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
        var recovered: [NPOrder] = []
        var lastError: NPError?
        for transaction in todo.values.sorted(by: { $0.purchaseDate < $1.purchaseDate }) where !inFlight.contains(transaction.id) {
            guard retryBook.shouldAttempt(transaction.id, player: player, manual: manual) else { continue }
            try checkSession(session)
            do {
                recovered.append(try await submit(transaction, orderId: nil, reportPurchase: unsettled.contains(transaction.id)))
            } catch let error as NPError {
                if lastError?.code != NPErrorCode.serverOrderStateInvalid { lastError = error }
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
        guard loggedIn, let player = playerId() else { throw NPError(NPErrorCode.notLoggedIn, "Online login required") }
        let order = try await api.confirmOrder(orderId: orderId)
        try checkSession(session)
        guard order.orderId == orderId, order.isPaid, order.deliveryStatus == 2 else {
            throw NPError(NPErrorCode.badResponse, "Missing delivery acknowledgement")
        }
        if let pending = waitingForDelivery[orderId], pending.player == player {
            guard NPPurchaseRules.canFinish(order) else { throw NPError(NPErrorCode.badResponse, "Invalid App Store delivery") }
            waitingForDelivery.removeValue(forKey: orderId)
            await pending.transaction.finish()
            try checkSession(session)
        } else if order.payChannel == NPPayChannel.apple {
            // 重启后游戏可能先于自动补单完成发货。重新枚举未结束交易，按服务端最新状态复核。
            await recoverAutomatically()
            try checkSession(session)
        }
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
        if entitlementToken != api.client.token { entitlementToken = nil; entitlements = [] }
        Task {
            try? await refreshEntitlements()
            await recoverAutomatically()
        }
    }

    func onLogout() {
        waitingForDelivery.removeAll()
        reportedOrders.removeAll()
        entitlementToken = nil
        productsToken = nil
        reportedMissing = ""
        queryGeneration &+= 1
        entitlementGeneration &+= 1
        products = []
        entitlements = []
        onEntitlements([])
    }

    private func playerId() -> String? { currentUser().flatMap { $0.offline ? nil : $0.userId } }
    private var loggedIn: Bool { !(api.client.token ?? "").isEmpty && !(playerId() ?? "").isEmpty }

    private func checkSession(_ session: String?) throws {
        guard loggedIn, let session, !session.isEmpty, session == api.client.token, currentUser()?.token == session else {
            throw NPError(NPErrorCode.notLoggedIn, "Payment session changed")
        }
    }

    private func refreshEntitlements() async throws {
        let session = api.client.token
        entitlementGeneration &+= 1
        let generation = entitlementGeneration
        let owned = Set(try await api.entitlements())
        try checkSession(session)
        guard generation == entitlementGeneration else { return }
        entitlementToken = session
        entitlements = owned
        onEntitlements(owned)
    }

    private func reportStoreResult(_ info: NPSupportInfo) {
        NicePlay.logSupport(info, storeLookup: true)
        guard info.code != "OK" else { reportedMissing = ""; return }
        let key = info.storeSummary
        guard key != reportedMissing || info.timeMs < reportedAt || info.timeMs - reportedAt >= 300_000 else { return }
        reportedMissing = key
        reportedAt = info.timeMs
        errors.add(type: NPErrorReporter.LogType.pay, code: "STORE_QUERY", message: key, traceId: info.traceId)
        Task { await errors.flush() }
    }

    private func report(_ code: String, _ error: NPError, _: String) {
        if error.isNetwork || error.isCancelled || error.code == NPErrorCode.serverPurchasePending { return }
        let entry = api.client.support.latest
        errors.add(type: NPErrorReporter.LogType.pay, code: code,
                   message: entry?.summary ?? "Payment failed", traceId: entry?.traceId)
    }
}
