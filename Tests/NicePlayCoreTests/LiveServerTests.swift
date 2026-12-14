import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import NicePlayCore

/// 对着一个真正在运行的 NICEPLAY 服务跑一遍主要流程。需要环境变量 NP_BASE_URL、NP_APP_ID、NP_APP_KEY，没设置时跳过。
/// 模拟支付使用 NP_MOCK_STORE_CTL 和 NP_MOCK_BOUND_GUEST_ID（隔离测试库中已绑定第三方账号的合成玩家）。
/// 另可传入 NP_PRODUCT_CODE、NP_GIFT_CODE。
final class LiveServerTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func make(_ store: NPStore, clock: @escaping NPClock = npSystemClock, key: String? = nil) throws -> (NPAPI, NPSessionManager) {
        guard let base = env["NP_BASE_URL"], !base.isEmpty else { throw XCTSkip("NP_BASE_URL not set") }
        var config = NPConfig(baseURL: base, appId: env["NP_APP_ID"] ?? "", appKey: key ?? env["NP_APP_KEY"] ?? "")
        config.deviceId = "swift-live-test"
        config.country = "TH"
        let api = NPAPI(client: NPClient(config: config, clock: clock))
        return (api, NPSessionManager(api: api, store: store))
    }

    func testInitReturnsConfig() async throws {
        let (api, _) = try make(NPMemoryStore())
        let config = try await api.initConfig()
        XCTAssertEqual(config.appId, env["NP_APP_ID"])
        XCTAssertGreaterThan(config.serverTime, 0)
        XCTAssertFalse(config.gameName.isEmpty)
        print("init: game=\(config.gameName) channels=\(config.loginChannels.map { $0.channel }) ads=\(config.ads.enabled) consent=\(config.privacy.consentEnabled) att=\(config.privacy.attEnabled)")
    }

    func testWrongDeviceClockIsCorrectedAutomatically() async throws {
        let (api, _) = try make(NPMemoryStore(), clock: { npSystemClock() - 3_600_000 })
        let config = try await api.initConfig()
        XCTAssertGreaterThan(config.serverTime, 0)
        XCTAssertGreaterThan(api.client.timeOffsetMillis, 3_500_000)
    }

    func testWrongKeyIsRejected() async throws {
        let (api, _) = try make(NPMemoryStore(), key: "wrong-key")
        let error = await npError { _ = try await api.initConfig() }
        XCTAssertEqual(error?.code, 2005)
    }

    func testGuestLifecycle() async throws {
        let store = NPMemoryStore()
        let (api, session) = try make(store)
        let first = try await session.loginGuest()
        XCTAssertTrue(first.newUser)
        XCTAssertTrue(first.isGuest)
        XCTAssertFalse(first.offline)

        // 重启应用：新的对象，同一份本地存储
        let (api2, session2) = try make(store)
        let again = try await session2.autoLogin()
        XCTAssertEqual(again?.userId, first.userId)
        let binds = try await api2.profileBinds()
        XCTAssertEqual(binds.map { $0.authType }, [NPAuthType.guest])
        let sameDevice = try await session2.loginGuest()
        XCTAssertEqual(sameDevice.userId, first.userId)

        let notices = try await api2.notices(language: "zh-TW")
        let channels = try await api2.payChannels()
        let products = try await api2.products()
        let entitlements = try await api2.entitlements()
        print("notices=\(notices.map { $0.title }) pay channels=\(channels) products=\(products.map { $0.productCode + ":" + $0.appleProductId }) entitlements=\(entitlements)")
        XCTAssertTrue(channels.contains(NPPayChannel.apple))
        let pending = try await api2.pendingOrders()
        XCTAssertTrue(pending.isEmpty)

        let reporter = NPErrorReporter(api: api2, appVersion: "1.0.0", deviceModel: "Linux", osVersion: "test")
        reporter.add(type: NPErrorReporter.LogType.other, code: "LIVE_TEST", message: "swift core live test")
        await reporter.flush()
        XCTAssertEqual(reporter.pendingCount, 0)

        // 退出后令牌失效
        let oldToken = session2.currentUser!.token
        await session2.logout()
        XCTAssertNil(session2.currentUser)
        api.client.token = oldToken
        let rejected = await npError { _ = try await api.loginToken() }
        XCTAssertEqual(rejected?.code, 2101)

        // 注销账号后，同一台设备游客登录得到新玩家
        let (_, session3) = try make(store)
        let back = try await session3.loginGuest()
        XCTAssertEqual(back.userId, first.userId)
        let config = try await api.initConfig()
        let result = try await session3.deleteAccount()
        if config.privacy.deleteCoolingDays > 0 {
            XCTAssertFalse(result.deleted)
            _ = try await session3.loginGuest()
            _ = try await session3.cancelDeleteAccount()
        } else {
            XCTAssertTrue(result.deleted)
            let fresh = try await session3.loginGuest()
            XCTAssertNotEqual(fresh.userId, first.userId)
        }
    }

    func testRoleConsentAndDeletionFlow() async throws {
        let store = NPMemoryStore()
        let (api, session) = try make(store)
        let config = try await api.initConfig()
        let user = try await session.loginGuest()
        let roles = NPRoleTracker(api: api, store: store)
        var first = try await roles.report(event: NPRoleEvent.create, role: NPRole(roleId: "live-s1", roleName: "Live", serverId: "1", serverName: "S1", level: 1, vipLevel: 0), online: true)
        XCTAssertFalse(first)
        first = try await roles.report(event: NPRoleEvent.enter, role: NPRole(roleId: "live-s1", serverId: "1"), online: true)
        XCTAssertTrue(first)
        try await roles.report(event: NPRoleEvent.levelUp, role: NPRole(roleId: "live-s1", serverId: "1", level: 2), online: true)
        let badEvent = await npError { try await api.reportRole(event: "NOPE", role: NPRole(roleId: "live-s1")) }
        XCTAssertEqual(badEvent?.code, 2006)

        let agreement = NPAgreement(store: store)
        agreement.accept(version: config.privacy.agreementVersion, pushConsent: true, nightPushConsent: false)
        var synced = await agreement.sync(api: api, userId: user.userId)
        XCTAssertTrue(synced)
        synced = await agreement.sync(api: api, userId: user.userId)
        XCTAssertFalse(synced)

        let notBound = await npError { _ = try await session.unbind(authType: NPAuthType.google) }
        XCTAssertEqual(notBound?.code, 2113)

        let result = try await session.deleteAccount()
        print("delete: deleted=\(result.deleted) deleteAt=\(result.deleteAt) coolingDays=\(config.privacy.deleteCoolingDays)")
        if config.privacy.deleteCoolingDays > 0 {
            XCTAssertFalse(result.deleted)
            let back = try await session.loginGuest()
            XCTAssertEqual(back.userId, user.userId)
            XCTAssertEqual(back.deleteAt, result.deleteAt)
            let restored = try await session.cancelDeleteAccount()
            XCTAssertFalse(restored.isDeletionPending)
            let auto = try await session.autoLogin()
            XCTAssertEqual(auto?.isDeletionPending, false)
        } else {
            XCTAssertTrue(result.deleted)
            let fresh = try await session.loginGuest()
            XCTAssertNotEqual(fresh.userId, user.userId)
        }
    }

    func testGuestOrderMatchesConfiguredPolicy() async throws {
        guard env["NP_MOCK_STORE_CTL"]?.isEmpty == false else { throw XCTSkip("NP_MOCK_STORE_CTL not set") }
        let (api, session) = try make(NPMemoryStore())
        let config = try await api.initConfig()
        let guest = try await session.loginGuest()
        XCTAssertTrue(guest.isGuest)
        let request = NPPurchaseRequest(productCode: env["NP_PRODUCT_CODE"] ?? "coins_100", roleId: "r-1001")
        if config.privacy.guestPayEnabled {
            let ticket = try await api.createOrder(payChannel: NPPayChannel.apple, request)
            XCTAssertFalse(ticket.orderId.isEmpty)
            XCTAssertNotNil(UUID(uuidString: ticket.appAccountToken))
        } else {
            let error = await npError { _ = try await api.createOrder(payChannel: NPPayChannel.apple, request) }
            XCTAssertEqual(error?.code, NPErrorCode.serverGuestPayDisabled)
        }
    }

    func testApplePurchaseVerifyAndRecovery() async throws {
        guard let ctl = env["NP_MOCK_STORE_CTL"], !ctl.isEmpty else { throw XCTSkip("NP_MOCK_STORE_CTL not set") }
        guard let fixture = env["NP_MOCK_BOUND_GUEST_ID"], !fixture.isEmpty else { throw XCTSkip("NP_MOCK_BOUND_GUEST_ID not set") }
        let (api, _) = try make(NPMemoryStore())
        let player = try await api.loginGuest(guestId: fixture)
        guard !player.isGuest else { return XCTFail("The fixture must have a linked identity") }
        api.client.token = player.token
        let ticket = try await api.createOrder(payChannel: NPPayChannel.apple,
                                               NPPurchaseRequest(productCode: env["NP_PRODUCT_CODE"] ?? "coins_100", roleId: "r-1001", cpOrderId: "swift-live", extra: "from=swift"))
        XCTAssertFalse(ticket.orderId.isEmpty)
        XCTAssertFalse(ticket.storeProductId.isEmpty)
        XCTAssertNotNil(UUID(uuidString: ticket.appAccountToken), "appAccountToken 必须是 UUID，StoreKit 才接受")
        let created = try await api.orderStatus(orderId: ticket.orderId)
        XCTAssertEqual(created.status, 1)

        // 无效交易和商店暂未能查到的交易都保留，前者自动退避，后者稍后重试。
        let invalid = await npError { _ = try await api.verifyApple(transactionId: "999", orderId: ticket.orderId) }
        let rejected = try XCTUnwrap(invalid)
        XCTAssertTrue([NPErrorCode.serverPurchaseInvalid, NPErrorCode.serverStoreUnavailable].contains(rejected.code))
        XCTAssertEqual(NPPurchaseRules.afterVerifyFailure(rejected), rejected.code == NPErrorCode.serverPurchaseInvalid ? .retryAfterReview : .retryLater)

        // 模拟 App Store 里出现这笔交易（沙盒环境，带下单时的 appAccountToken）
        let txId = "2" + String(UInt64.random(in: 100_000_000...999_999_999))
        let tx: [String: Any] = ["transactionId": txId, "originalTransactionId": txId, "bundleId": env["NP_BUNDLE_ID"] ?? "com.niceplay.demo.ios",
                                 "productId": ticket.storeProductId, "purchaseDate": 1_796_660_000_000, "type": "Consumable", "environment": "Sandbox",
                                 "price": 990, "currency": "USD", "storefront": "THA", "appAccountToken": ticket.appAccountToken]
        try await post(ctl, ["apple_sandbox": [txId: tx]])

        // 补单路径：不带订单号，服务端靠 appAccountToken 找回订单
        let order = try await api.verifyApple(transactionId: txId, orderId: nil)
        XCTAssertTrue(order.isPaid)
        XCTAssertTrue(order.sandbox)
        XCTAssertEqual(order.orderId, ticket.orderId)
        XCTAssertEqual(order.cpOrderId, "swift-live")
        // 重复提交不会重复入账
        let repeated = try await api.verifyApple(transactionId: txId, orderId: ticket.orderId)
        XCTAssertEqual(repeated.orderId, ticket.orderId)
        let status = try await api.orderStatus(orderId: order.orderId)
        print("order \(order.orderId) paid, deliveryMode=\(order.deliveryMode) deliveryStatus=\(status.deliveryStatus)")
    }

    func testGiftCodeRedeem() async throws {
        guard let code = env["NP_GIFT_CODE"], !code.isEmpty else { throw XCTSkip("NP_GIFT_CODE not set") }
        let (api, session) = try make(NPMemoryStore())
        _ = try await session.loginGuest()
        let result = try await api.redeemGift(code: code.lowercased(), serverId: 1, roleId: "r-1001")
        XCTAssertFalse(result.items.isEmpty)
        let twice = await npError { _ = try await api.redeemGift(code: code) }
        XCTAssertEqual(twice?.code, 2405)
        let unknown = await npError { _ = try await api.redeemGift(code: "NOSUCHCODE") }
        XCTAssertEqual(unknown?.code, 2401)
        print("gift \(result.batchName): \(result.items.map { "\($0.itemId) x \($0.count)" })")
    }

    private func post(_ url: String, _ json: [String: Any]) async throws {
        let response = try await NPURLSessionTransport().execute(NPHTTPRequest(method: "POST", url: url, headers: ["Content-Type": "application/json"],
                                                                         body: try JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(response.status, 200)
    }
}
