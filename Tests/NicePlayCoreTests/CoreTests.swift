import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@_spi(NativeCallbacks) @testable import NicePlayCore

final class ClientTests: XCTestCase {
    func testOnlyForegroundInitWaitsAndRetryKeepsDeadline() async throws {
        let transport = FakeTransport()
        var calls = 0
        transport.on("/init") { _ in
            calls += 1
            let code = calls == 1 ? 2003 : 0
            return NPHTTPResponse(status: 200, body: Data("{\"code\":\(code),\"timeMillis\":123,\"data\":{}}".utf8))
        }
        let api = newAPI(transport)
        let before = ProcessInfo.processInfo.systemUptime
        _ = try await api.startupConfig(trace: NPRequestTrace())
        let after = ProcessInfo.processInfo.systemUptime
        _ = try await api.initConfig()
        transport.ok("/login/guest", userJSON())
        _ = try await api.loginGuest(guestId: "guest")
        let deadlines = transport.requests.map(\.startupDeadline)
        let deadline = try XCTUnwrap(deadlines.first ?? nil)
        XCTAssertTrue((before + 30 ... after + 30).contains(deadline))
        XCTAssertEqual(deadlines, [deadline, deadline, nil, nil])
    }

    func testStartupWaitConfiguration() throws {
        let base = URLSessionConfiguration.ephemeral
        base.timeoutIntervalForRequest = 15
        let config = try NPURLSessionTransport.startupConfiguration(from: base, deadline: 130, now: 100)
        #if canImport(Darwin)
        XCTAssertTrue(config.waitsForConnectivity)
        XCTAssertFalse(base.waitsForConnectivity)
        #endif
        XCTAssertEqual(base.timeoutIntervalForRequest, 15)
        XCTAssertEqual(config.timeoutIntervalForRequest, 30)
        XCTAssertEqual(config.timeoutIntervalForResource, 30)
        let retry = try NPURLSessionTransport.startupConfiguration(from: base, deadline: 130, now: 128)
        XCTAssertEqual(retry.timeoutIntervalForResource, 2)
        XCTAssertThrowsError(try NPURLSessionTransport.startupConfiguration(from: base, deadline: 130, now: 130)) {
            XCTAssertEqual(($0 as? URLError)?.code, .timedOut)
        }
    }

    func testSignsEveryRequestAndSendsToken() async throws {
        let transport = FakeTransport()
        transport.ok("/user/profile", "{\"binds\":[{\"authType\":\"GOOGLE\"}]}")
        let api = newAPI(transport)
        api.client.token = "tok-9"
        let binds = try await api.profileBinds()
        XCTAssertEqual(binds.map { $0.authType }, ["GOOGLE"])
        let h = transport.requests[0].headers
        XCTAssertEqual(h["X-NP-Token"], "tok-9")
        XCTAssertEqual(h["X-NP-Platform"], "ios")
        XCTAssertEqual(h["X-NP-Sign"], NPSigner.sign(method: "GET", path: "/sdk/client/v1/user/profile", appId: "10001", timestamp: h["X-NP-Timestamp"]!, nonce: h["X-NP-Nonce"]!, body: Data(), key: "test-app-key"))
        XCTAssertNil(transport.requests[0].body)
    }

    func testBodyIsSignedExactlyAsSent() async throws {
        let transport = FakeTransport()
        transport.ok("/login/guest", userJSON())
        _ = try await newAPI(transport).loginGuest(guestId: "g-1234567890abcdef")
        let request = transport.requests[0]
        let h = request.headers
        XCTAssertEqual(h["X-NP-Sign"], NPSigner.sign(method: "POST", path: "/sdk/client/v1/login/guest", appId: "10001", timestamp: h["X-NP-Timestamp"]!, nonce: h["X-NP-Nonce"]!, body: request.body!, key: "test-app-key"))
        XCTAssertEqual(h["Content-Type"], "application/json")
    }

    func testRequireLoginFailsLocallyWithoutToken() async {
        let transport = FakeTransport()
        let error = await npError { _ = try await newAPI(transport).entitlements() }
        XCTAssertEqual(error?.code, NPErrorCode.notLoggedIn)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testCorrectsClockOnceWhenServerRejectsTimestamp() async throws {
        let clock = FakeClock(1_000_000)
        let transport = FakeTransport()
        var calls = 0
        transport.on("/init") { request in
            calls += 1
            if request.headers["X-NP-Timestamp"] == "5000000" {
                return NPHTTPResponse(status: 200, body: Data("{\"code\":0,\"data\":{\"appId\":\"10001\",\"serverTime\":5000000},\"timeMillis\":5000000}".utf8))
            }
            return NPHTTPResponse(status: 200, body: Data("{\"code\":2003,\"message\":\"timestamp\",\"data\":null,\"timeMillis\":5000000}".utf8))
        }
        let api = newAPI(transport, clock: clock.clock)
        let config = try await api.initConfig()
        XCTAssertEqual(config.appId, "10001")
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(api.client.timeOffsetMillis, 4_000_000)
    }

    func testReportsRejectedSessionOnlyForRequestsThatCarriedTheCurrentToken() async {
        let transport = FakeTransport()
        transport.fail("/pay/entitlements", 2101); transport.fail("/login/switch", 2106); transport.fail("/init", 2101)
        let api = newAPI(transport)
        var rejected = [Int]()
        api.client.onSessionRejected = { rejected.append($0.code) }
        _ = await npError { _ = try await api.initConfig() }
        api.client.token = "tok"
        _ = await npError { _ = try await api.loginSwitch(switchTicket: "x") }
        XCTAssertTrue(rejected.isEmpty)
        _ = await npError { _ = try await api.entitlements() }
        XCTAssertEqual(rejected, [2101])
    }

    func testNegativeServerCodeIsNotMistakenForLocalError() async {
        let transport = FakeTransport()
        transport.fail("/init", -2)
        let error = await npError { _ = try await newAPI(transport).initConfig() }
        XCTAssertEqual(error?.code, NPErrorCode.badResponse)
        XCTAssertEqual(error?.isCancelled, false)
    }

    func testMapsTransportFailuresToNetworkErrors() async {
        let transport = FakeTransport()
        transport.on("/init") { _ in NPHTTPResponse(status: 502, body: Data("<html>bad gateway</html>".utf8)) }
        var error = await npError { _ = try await newAPI(transport).initConfig() }
        XCTAssertEqual(error?.isNetwork, true)
        transport.offline = true
        error = await npError { _ = try await newAPI(transport).initConfig() }
        XCTAssertEqual(error?.isNetwork, true)
        transport.offline = false
        transport.on("/init") { _ in NPHTTPResponse(status: 200, body: Data("<html>captive portal</html>".utf8)) }
        error = await npError { _ = try await newAPI(transport).initConfig() }
        XCTAssertEqual(error?.code, NPErrorCode.badResponse)
    }
}

final class SessionTests: XCTestCase {
    private let transport = FakeTransport()
    private let store = NPMemoryStore()
    private func session() -> NPSessionManager { NPSessionManager(api: newAPI(transport), store: store) }

    func testInstallationChangeClearsOnlySession() async throws {
        let api = newAPI(transport)
        let manager = NPSessionManager(api: api, store: store)
        let guest = manager.guestId
        transport.ok("/login/guest", userJSON())
        for replacement in [nil, "invalid", UUID().uuidString] {
            api.client.deviceId = UUID().uuidString
            store.set("np.installation", api.client.deviceId)
            _ = try await manager.loginGuest()
            manager.validateInstallation()
            XCTAssertNotNil(manager.cachedUser())
            store.set("np.installation", replacement)
            manager.validateInstallation()
            XCTAssertNil(manager.currentUser)
            XCTAssertNil(api.client.token)
            XCTAssertNil(store.string(NPSessionManager.keyUser))
            XCTAssertEqual(manager.guestId, guest)
            let restored = try await manager.autoLogin()
            XCTAssertNil(restored)
        }
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testLegacyReinstallBeforeNewInstallationId() {
        store.set(NPSessionManager.keyUser, userJSON())
        session().validateInstallation()
        XCTAssertNil(store.string(NPSessionManager.keyUser))
        XCTAssertNil(store.string("np.installation"))
    }

    func testLegacyUpgradeBindsOnlyAfterTokenValidation() async throws {
        let api = newAPI(transport)
        let manager = NPSessionManager(api: api, store: store)
        api.client.deviceId = UUID().uuidString
        store.set("np.installation", api.client.deviceId)
        store.set(NPSessionManager.keyUser, userJSON())
        manager.validateInstallation()
        transport.offline = true
        let offline = try await manager.autoLogin()
        XCTAssertEqual(offline?.offline, true)
        XCTAssertEqual(store.string(NPSessionManager.keyUser), userJSON())
        transport.offline = false
        transport.ok("/login/token", userJSON(token: "renewed"))
        let renewed = await manager.syncOffline()
        XCTAssertEqual(renewed?.token, "renewed")
        let saved = try XCTUnwrap(store.string(NPSessionManager.keyUser))
        XCTAssertTrue(saved.contains(api.client.deviceId))
        let next = session()
        next.validateInstallation()
        XCTAssertEqual(next.cachedUser()?.token, "renewed")
    }

    func testGuestIdIsStable() {
        let id = session().guestId
        XCTAssertEqual(id.count, 32)
        XCTAssertEqual(session().guestId, id)
    }

    func testGuestLoginSavesSessionAndAutoLoginRestoresIt() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/login/token", userJSON(token: "tok-2"))
        let first = try await session().loginGuest()
        XCTAssertEqual(first.userId, "1001")
        let user = try await session().autoLogin()
        XCTAssertEqual(user?.token, "tok-2")
        XCTAssertEqual(user?.offline, false)
        XCTAssertEqual(transport.requests.last?.headers["X-NP-Token"], "tok-1")
    }

    func testAutoLoginWithoutSavedSessionReturnsNil() async throws {
        let user = try await session().autoLogin()
        XCTAssertNil(user)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testExpiredTokenClearsSession() async throws {
        transport.ok("/login/guest", userJSON())
        _ = try await session().loginGuest()
        transport.fail("/login/token", 2101)
        let next = session()
        let user = try await next.autoLogin()
        XCTAssertNil(user)
        XCTAssertNil(next.cachedUser())
    }

    func testBannedAccountIsReported() async throws {
        transport.ok("/login/guest", userJSON())
        _ = try await session().loginGuest()
        transport.fail("/login/token", 2102)
        let s = session()
        let error = await npError { _ = try await s.autoLogin() }
        XCTAssertEqual(error?.code, 2102)
    }

    func testFirstLaunchOfflineGivesOfflineGuestThenSyncs() async throws {
        transport.offline = true
        let s = session()
        let offline = try await s.loginGuest()
        XCTAssertTrue(offline.offline)
        XCTAssertEqual(offline.userId, "")
        var synced = await s.syncOffline()
        XCTAssertNil(synced)
        transport.offline = false
        transport.ok("/login/guest", userJSON())
        synced = await s.syncOffline()
        XCTAssertEqual(synced?.offline, false)
        XCTAssertEqual(s.currentUser?.userId, "1001")
        synced = await s.syncOffline()
        XCTAssertNil(synced)
    }

    func testReturningPlayerOfflineKeepsIdentity() async throws {
        transport.ok("/login/guest", userJSON())
        _ = try await session().loginGuest()
        transport.offline = true
        let s = session()
        let user = try await s.autoLogin()
        XCTAssertEqual(user?.offline, true)
        XCTAssertEqual(user?.userId, "1001")
        transport.offline = false
        transport.ok("/login/token", userJSON(token: "tok-3"))
        let synced = await s.syncOffline()
        XCTAssertEqual(synced?.token, "tok-3")
    }

    func testBindConflictKeepsCurrentAccountUntilSwitch() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/bind", "{\"status\":\"CONFLICT\",\"switchTicket\":\"st-1\",\"conflictUserId\":\"2002\"}")
        transport.ok("/login/switch", userJSON(userId: "2002", token: "tok-b", authType: "APPLE"))
        let s = session()
        _ = try await s.loginGuest()
        let result = try await s.bind(NPCredential(authType: NPAuthType.apple, idToken: "id"))
        XCTAssertTrue(result.isConflict)
        XCTAssertEqual(s.currentUser?.userId, "1001")
        let switched = try await s.switchAccount(switchTicket: result.switchTicket)
        XCTAssertEqual(switched.userId, "2002")
        XCTAssertEqual(s.cachedUser()?.token, "tok-b")
    }

    func testBindSuccessUpdatesBinds() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/bind", "{\"status\":\"BOUND\",\"binds\":[{\"authType\":\"GUEST\"},{\"authType\":\"APPLE\"}]}")
        let s = session()
        let guest = try await s.loginGuest()
        XCTAssertTrue(guest.isGuest)
        _ = try await s.bind(NPCredential(authType: NPAuthType.apple, idToken: "id", nonce: "n"))
        XCTAssertEqual(s.currentUser?.isGuest, false)
        let sent = try JSONSerialization.jsonObject(with: transport.requests.last!.body!) as? [String: Any]
        XCTAssertEqual(sent?["idToken"] as? String, "id")
        XCTAssertEqual(sent?["nonce"] as? String, "n")
    }

    func testLogoutWorksOfflineAndDeleteResetsGuestId() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/account/delete", "true")
        let s = session()
        _ = try await s.loginGuest()
        let guestId = s.guestId
        transport.offline = true
        await s.logout()
        XCTAssertNil(s.currentUser)
        XCTAssertNil(s.cachedUser())
        transport.offline = false
        _ = try await s.loginGuest()
        try await s.deleteAccount()
        XCTAssertNil(s.currentUser)
        XCTAssertNotEqual(s.guestId, guestId)
    }
}

final class AdPolicyTests: XCTestCase {
    private let clock = FakeClock()
    private let store = NPMemoryStore()
    private let base = "\"enabled\":true,\"rewardedUnitId\":\"r\",\"interstitialUnitId\":\"i\""

    private func policy(_ json: String) -> NPAdPolicy {
        let p = NPAdPolicy(store: store, clock: clock.clock, timeZone: TimeZone(identifier: "UTC")!)
        p.config = NPAdsConfig(json: try! JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return p
    }

    func testDisabledOrMissingConfigBlocks() {
        XCTAssertEqual(NPAdPolicy(store: store, clock: clock.clock).checkInterstitial(), .disabled)
        XCTAssertEqual(policy("{\"enabled\":false}").checkRewarded(), .disabled)
        XCTAssertEqual(policy("{\"enabled\":true,\"rewardedUnitId\":\"r\"}").checkInterstitial(), .disabled)
    }

    func testZeroMeansNoLimit() {
        let p = policy("{\(base)}")
        for _ in 0..<50 {
            XCTAssertNil(p.checkInterstitial()); p.recordInterstitialShown()
            XCTAssertNil(p.checkRewarded()); p.recordRewardedShown()
        }
    }

    func testEarlyLevelAndFirstMinutesProtection() {
        let p = policy("{\(base),\"interstitialProtectLevel\":5,\"interstitialProtectMinutes\":10}")
        XCTAssertEqual(p.checkInterstitial(), .protectLevel)
        p.passedLevel = 4
        XCTAssertEqual(p.checkInterstitial(), .protectLevel)
        p.passedLevel = 5
        XCTAssertEqual(p.checkInterstitial(), .protectTime)
        clock.advance(seconds: 599)
        XCTAssertEqual(p.checkInterstitial(), .protectTime)
        clock.advance(seconds: 1)
        XCTAssertNil(p.checkInterstitial())
        XCTAssertNil(p.checkRewarded())
    }

    func testIntervalAndAfterRewarded() {
        let p = policy("{\(base),\"interstitialIntervalSeconds\":90,\"interstitialAfterRewardedSeconds\":30}")
        XCTAssertNil(p.checkInterstitial())
        p.recordInterstitialShown()
        clock.advance(seconds: 89)
        XCTAssertEqual(p.checkInterstitial(), .interval)
        clock.advance(seconds: 1)
        XCTAssertNil(p.checkInterstitial())
        p.recordRewardedShown()
        clock.advance(seconds: 29)
        XCTAssertEqual(p.checkInterstitial(), .afterRewarded)
        clock.advance(seconds: 1)
        XCTAssertNil(p.checkInterstitial())
    }

    func testClockSetBackDoesNotBypassInterval() {
        let p = policy("{\(base),\"interstitialIntervalSeconds\":90}")
        p.recordInterstitialShown()
        clock.advance(seconds: -3600)
        XCTAssertEqual(p.checkInterstitial(), .interval)
    }

    func testDailyCapsResetNextDay() {
        let p = policy("{\(base),\"interstitialDailyCap\":2,\"rewardedDailyCap\":1,\"rewardedCooldownSeconds\":60}")
        p.recordInterstitialShown(); p.recordInterstitialShown()
        XCTAssertEqual(p.checkInterstitial(), .dailyCap)
        p.recordRewardedShown()
        XCTAssertEqual(p.checkRewarded(), .dailyCap)
        clock.advance(seconds: 86_400)
        XCTAssertNil(p.checkInterstitial())
        XCTAssertNil(p.checkRewarded())
    }

    func testRewardedCooldown() {
        let p = policy("{\(base),\"rewardedCooldownSeconds\":60}")
        p.recordRewardedShown()
        clock.advance(seconds: 59)
        XCTAssertEqual(p.checkRewarded(), .cooldown)
        clock.advance(seconds: 1)
        XCTAssertNil(p.checkRewarded())
    }

    func testRemoveAdsStopsInterstitialsOnly() {
        let p = policy("{\(base)}")
        p.adsRemoved = true
        XCTAssertEqual(p.checkInterstitial(), .removed)
        XCTAssertNil(p.checkRewarded())
        XCTAssertTrue(NPAdPolicy(store: store, clock: clock.clock).adsRemoved)
    }
}

final class RulesAndReporterTests: XCTestCase {
    func testCheckoutFailureBelongsOnlyToTheOriginalOnlineSession() {
        let owner = NPUser(json: ["userId": "one", "token": "old"])
        func event(_ code: Int, _ user: NPUser?, _ token: String?) -> String? {
            NPPurchaseRules.checkoutErrorEvent(NPError(code, ""), owner: owner, current: user, token: token)
        }
        XCTAssertNil(event(2205, owner, "old"))
        XCTAssertEqual(event(2204, owner, "old"), NPEvents.purchaseFailed)
        XCTAssertEqual(event(NPErrorCode.cancelled, owner, "old"), NPEvents.purchaseCancelled)
        for code in [NPErrorCode.notLoggedIn, NPErrorCode.cancelled, 2212] {
            XCTAssertNil(event(code, nil, nil))
            XCTAssertNil(event(code, owner, "new"))
            XCTAssertNil(event(code, NPUser(json: ["userId": "two", "token": "new"]), "new"))
            XCTAssertNil(event(code, NPUser(json: ["userId": "one", "token": "new"]), "new"))
        }
    }

    func testServerVerifiedRewardRequiresBothPlayerAndSession() {
        for row in [("", nil as String?), ("player", nil), ("", "token"), ("player", "  ")] {
            let session = NPAdSession(generation: 1, userId: row.0, token: row.1)
            XCTAssertFalse(session.canReward(serverVerify: true))
            XCTAssertTrue(session.canReward(serverVerify: false))
        }
        XCTAssertTrue(NPAdSession(generation: 2, userId: "one", token: "test").canReward(serverVerify: true))
    }

    func testFullScreenCallbacksNeedTheSameAdPlayerSessionAndGrant() {
        let ad = NSObject(), nextAd = NSObject()
        let same = NPAdSession(generation: 1, userId: "one", token: "old")
        let other = ObjectIdentifier(nextAd), original = ObjectIdentifier(ad)
        var state = NPAdPlayback(ad: ad, session: same)
        XCTAssertFalse(state.owns(other))
        XCTAssertFalse(state.acceptPresentation(other, same))
        XCTAssertFalse(state.acceptReward(other, same))
        XCTAssertFalse(state.acceptRevenue(other, same))
        for stale in [
            NPAdSession(generation: 1, userId: "two", token: "new"),
            NPAdSession(generation: 1, userId: "one", token: "new"),
            NPAdSession(generation: 1, userId: "", token: nil),
            NPAdSession(generation: 2, userId: "one", token: "old")
        ] {
            XCTAssertFalse(state.current(stale))
            XCTAssertFalse(state.acceptPresentation(original, stale))
            XCTAssertFalse(state.acceptReward(original, stale))
            XCTAssertFalse(state.acceptRevenue(original, stale))
        }
        XCTAssertTrue(state.acceptPresentation(original, same))
        XCTAssertTrue(state.acceptReward(original, same))
        XCTAssertTrue(state.acceptRevenue(original, same))
        XCTAssertFalse(state.acceptPresentation(original, same))
        XCTAssertFalse(state.acceptReward(original, same))
        XCTAssertFalse(state.acceptRevenue(original, same))
        state = NPAdPlayback(ad: nextAd, session: same)
        XCTAssertFalse(state.owns(original))
        XCTAssertFalse(state.acceptReward(original, same))
        XCTAssertFalse(state.earned)
    }

    func testAppleSettlementRequiresPaidOrderBoundToTicket() {
        let valid: JSON = ["status": 2, "payChannel": "APPLE", "orderId": "1001", "productCode": "coins"]
        XCTAssertNoThrow(try NPPurchaseRules.validateSettlement(NPOrder(json: valid), expectedOrderId: "1001"))
        XCTAssertNoThrow(try NPPurchaseRules.validateSettlement(NPOrder(json: valid), expectedOrderId: nil))
        XCTAssertThrowsError(try NPPurchaseRules.validateSettlement(NPOrder(json: valid), expectedOrderId: "1002"))
        let changes: [JSON] = [
            ["status": 1], ["status": 3], ["status": 4], ["payChannel": "GOOGLE"],
            ["orderId": ""], ["productCode": ""]
        ]
        for change in changes {
            let invalid = NPOrder(json: valid.merging(change) { _, replacement in replacement })
            XCTAssertThrowsError(try NPPurchaseRules.validateSettlement(invalid, expectedOrderId: nil)) {
                XCTAssertEqual(($0 as? NPError)?.code, NPErrorCode.badResponse)
            }
        }
    }

    func testNewBuyerErrorsSeparateOfflineFromMissingSessionAndBinding() {
        let bound: JSON = ["userId": "p", "token": "session", "binds": [["authType": "APPLE"]]]
        func expect(_ user: NPUser?, _ code: Int) {
            XCTAssertThrowsError(try NPPurchaseRules.validateBuyer(user)) {
                XCTAssertEqual(($0 as? NPError)?.code, code)
            }
        }
        expect(nil, NPErrorCode.notLoggedIn)
        expect(NPUser(json: [:]), NPErrorCode.notLoggedIn)
        expect(NPUser(json: [:], offline: true), NPErrorCode.network)
        expect(NPUser(json: bound, offline: true), NPErrorCode.network)
        expect(NPUser(json: ["userId": "p", "token": "session"]), NPErrorCode.serverGuestPayDisabled)
        XCTAssertNoThrow(try NPPurchaseRules.validateBuyer(NPUser(json: bound)))
    }

    func testGuestPaymentOnlyRelaxesBindingForOnlineBuyers() throws {
        let guest: JSON = ["userId": "p", "token": "session", "binds": [["authType": "GUEST"]]]
        let player = NPUser(json: guest)
        XCTAssertTrue(player.isGuest)
        XCTAssertNoThrow(try NPPurchaseRules.validateBuyer(player, guestPayEnabled: true))
        for enabled in [true, false] {
            func reject(_ user: NPUser?, _ code: Int) {
                XCTAssertThrowsError(try NPPurchaseRules.validateBuyer(user, guestPayEnabled: enabled)) {
                    XCTAssertEqual(($0 as? NPError)?.code, code)
                }
            }
            reject(nil, NPErrorCode.notLoggedIn)
            reject(NPUser(json: guest, offline: true), NPErrorCode.network)
            reject(NPUser(json: ["token": "session", "userId": " "]), NPErrorCode.notLoggedIn)
            reject(NPUser(json: ["token": " ", "userId": "p"]), NPErrorCode.notLoggedIn)
            if !enabled { reject(player, 2212) }
            var bound = guest
            bound["binds"] = [["authType": "APPLE"]]
            XCTAssertNoThrow(try NPPurchaseRules.validateBuyer(NPUser(json: bound), guestPayEnabled: enabled))
        }
    }

    func testGuestPaymentServerRecheckAndRecoveryAreIndependent() async throws {
        let transport = FakeTransport()
        let api = newAPI(transport)
        let session = NPSessionManager(api: api, store: NPMemoryStore())
        let json = #"{"appId":"10001","privacy":{"guestPayEnabled":true}}"#
        transport.ok("/init", json)
        let config = try await api.initConfig()
        XCTAssertTrue(config.privacy.guestPayEnabled)
        let other = try XCTUnwrap(NPStorageScope(appId: "10002", baseURL: "https://sdk.example.test"))
        XCTAssertNil(other.cachedConfig(json))
        transport.ok("/login/guest", userJSON())
        let user = try await session.loginGuest()
        try NPPurchaseRules.validateBuyer(user, guestPayEnabled: config.privacy.guestPayEnabled)
        transport.fail("/pay/order/create", 2212)
        let error = await npError {
            _ = try await api.createOrder(payChannel: NPPayChannel.apple, NPPurchaseRequest(productCode: "coins"))
        }
        XCTAssertEqual(error?.code, NPErrorCode.serverGuestPayDisabled)
        transport.ok("/init", #"{"appId":"10001","privacy":{"guestPayEnabled":false}}"#)
        let refreshed = try await api.initConfig()
        XCTAssertThrowsError(try NPPurchaseRules.validateBuyer(user, guestPayEnabled: refreshed.privacy.guestPayEnabled))
        let paid = #"{"orderId":"123","productCode":"coins","payChannel":"APPLE","status":2,"deliveryStatus":2}"#
        transport.ok("/pay/verify", paid)
        transport.ok("/pay/order/confirm", paid)
        let order = try await api.verifyApple(transactionId: "1", orderId: nil)
        try NPPurchaseRules.validateSettlement(order, expectedOrderId: nil)
        let confirmed = try await api.confirmOrder(orderId: order.orderId)
        XCTAssertTrue(NPPurchaseRules.canFinish(confirmed))
        XCTAssertEqual(transport.requests.filter { $0.url.hasSuffix("/pay/order/create") }.count, 1)
    }

    func testOnlyKnownThirdPartyBindingsMakeAPlayerNonGuest() {
        func player(_ authType: String) -> NPUser {
            NPUser(json: ["authType": "GUEST", "binds": [["authType": "GUEST"], ["authType": authType]]])
        }
        XCTAssertTrue(NPUser(json: [:]).isGuest)
        for unlinked in ["", "GUEST", "UNKNOWN"] { XCTAssertTrue(player(unlinked).isGuest) }
        for linked in ["GOOGLE", "APPLE", "FACEBOOK", "TIKTOK"] { XCTAssertFalse(player(linked).isGuest) }
    }

    func testFinishRequiresReliableDelivery() {
        let base: JSON = ["status": 2, "payChannel": "APPLE", "orderId": "1001", "productCode": "coins"]
        func canFinish(_ patch: JSON) -> Bool {
            NPPurchaseRules.canFinish(NPOrder(json: base.merging(patch) { _, new in new }))
        }
        XCTAssertFalse(canFinish([:]))
        for state in [1, 3] {
            XCTAssertTrue(canFinish(["deliveryMode": 1, "deliveryStatus": state]))
            XCTAssertFalse(canFinish(["deliveryMode": 2, "deliveryStatus": state]))
            XCTAssertFalse(canFinish(["deliveryMode": true, "deliveryStatus": state]))
            XCTAssertFalse(canFinish(["deliveryMode": 1, "deliveryStatus": state, "needClientDeliver": true]))
        }
        for mode in [1, 2] {
            XCTAssertTrue(canFinish(["deliveryMode": mode, "deliveryStatus": 2]))
            XCTAssertFalse(canFinish(["deliveryMode": mode, "deliveryStatus": 4]))
            XCTAssertFalse(canFinish(["deliveryMode": mode, "deliveryStatus": 2, "status": 4]))
            XCTAssertFalse(canFinish(["deliveryMode": mode, "deliveryStatus": 2, "payChannel": "GOOGLE"]))
        }
    }

    func testAutomaticReviewIsBoundedAndScopedToPlayer() {
        let store = NPMemoryStore()
        let book = NPPurchaseRetryBook(store: store)
        let error = NPError(2210, "Use the original account")
        book.record(123456789, player: "player-a", error: error, now: 1)
        let restarted = NPPurchaseRetryBook(store: store)
        XCTAssertFalse(restarted.shouldAttempt(123456789, player: "player-a", manual: false, now: 60))
        XCTAssertTrue(restarted.shouldAttempt(123456789, player: "player-b", manual: false, now: 2))
        XCTAssertTrue(restarted.shouldAttempt(123456789, player: "player-a", manual: true, now: 2))
        XCTAssertTrue(restarted.shouldAttempt(123456789, player: "player-a", manual: false, now: 61))
        restarted.record(123456789, player: "player-a", error: NPError(2204, ""), now: 61)
        XCTAssertFalse(restarted.shouldAttempt(123456789, player: "player-a", manual: false, now: 121))
        XCTAssertFalse(store.string("np.pay.retry")!.contains("player-a"))
        XCTAssertFalse(store.string("np.pay.retry")!.contains("123456789"))
        restarted.record(123456789, player: "player-a", error: nil)
        XCTAssertNil(store.string("np.pay.retry"))
        XCTAssertTrue(restarted.shouldAttempt(123456789, player: "player-a", manual: false, now: 122))
    }

    func testInvalidPurchasesRemainReviewable() {
        XCTAssertEqual(NPPurchaseRules.afterVerifyFailure(NPError(2210, "")), .retryAfterReview)
        XCTAssertEqual(NPPurchaseRules.afterVerifyFailure(NPError(2204, "")), .retryAfterReview)
        XCTAssertEqual(NPPurchaseRules.afterVerifyFailure(NPError(2206, "")), .retryAfterReview)
        for code in [2205, 2207, 2101, NPErrorCode.network, NPErrorCode.badResponse, 1500] {
            XCTAssertEqual(NPPurchaseRules.afterVerifyFailure(NPError(code, "")), .retryLater, "code \(code)")
        }
    }

    func testReporterBatchesTruncatesAndNeverThrows() async {
        let transport = FakeTransport()
        var bodies = [[String: Any]]()
        transport.on("/log/error") { request in
            bodies.append((try? JSONSerialization.jsonObject(with: request.body!)) as? [String: Any] ?? [:])
            return NPHTTPResponse(status: 200, body: Data("{\"code\":0,\"data\":true}".utf8))
        }
        let reporter = NPErrorReporter(api: newAPI(transport), appVersion: "1.0", deviceModel: "iPhone", osVersion: "18")
        for i in 0..<25 { reporter.add(type: NPErrorReporter.LogType.pay, code: "E\(i)", message: String(repeating: "m ", count: 300), detail: String(repeating: "d ", count: 2500)) }
        await reporter.flush()
        let logs = bodies[0]["logs"] as? [[String: Any]] ?? []
        XCTAssertEqual(logs.count, 20)
        XCTAssertEqual((logs[0]["message"] as? String)?.count, 500)
        XCTAssertEqual((logs[0]["detail"] as? String)?.count, 4000)
        XCTAssertEqual(reporter.pendingCount, 5)
        transport.offline = true
        await reporter.flush()
        XCTAssertEqual(reporter.pendingCount, 5)
        transport.offline = false
        transport.fail("/log/error", 1500)
        await reporter.flush()
        XCTAssertEqual(reporter.pendingCount, 0)
        for _ in 0..<150 { reporter.add(type: NPErrorReporter.LogType.ad, code: "X", message: nil) }
        XCTAssertEqual(reporter.pendingCount, NPErrorReporter.maxQueue)
    }
}

final class RedactorTests: XCTestCase {
    func testMasksCredentialsAndKeepsOrdinaryText() {
        let plain = "API POST /login/guest failed: 2001 Invalid signature; product=gem_60 order 1234567890123456789"
        XCTAssertEqual(NPRedactor.redact(plain), plain)
        XCTAssertEqual(NPRedactor.redact(nil), "")
        XCTAssertEqual(NPRedactor.redact("token=abc123 user=5"), "token=*** user=5")
        XCTAssertEqual(NPRedactor.redact("X-NP-Token: 9f8e7d6c5b4a"), "X-NP-Token: ***")
        XCTAssertEqual(NPRedactor.redact("{\"purchaseToken\":\"opaque.value-1\",\"productId\":\"gem_60\"}"), "{\"purchaseToken\":***,\"productId\":\"gem_60\"}")
        XCTAssertEqual(NPRedactor.redact("appKey=k3y&appId=np10004"), "appKey=***&appId=np10004")
        XCTAssertEqual(NPRedactor.redact("Authorization: Bearer abcdefgh12345678"), "Authorization: ***")
        XCTAssertEqual(NPRedactor.redact("header Bearer abcdefgh12345678"), "header Bearer ***")
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        XCTAssertEqual(NPRedactor.redact("got \(jwt) from provider"), "got *** from provider")
        XCTAssertEqual(NPRedactor.redact("receipt " + String(repeating: "A", count: 120)), "receipt ***")
        XCTAssertEqual(NPRedactor.redact("account someone@example.com not found"), "account s***@example.com not found")
    }
}

final class LogUploaderTests: XCTestCase {
    func testUploadsOnlyWhenServerTurnsItOn() async {
        let transport = FakeTransport()
        let clock = FakeClock()
        var bodies = [[String: Any]]()
        transport.on("/log/batch") { request in
            if let body = request.body, let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] { bodies.append(json) }
            return NPHTTPResponse(status: 200, body: Data("{\"code\":0,\"data\":null}".utf8))
        }
        transport.ok("/log/policy", "{\"verbose\":false,\"expireAt\":0}")
        let uploader = NPLogUploader(api: newAPI(transport, clock: clock.clock), appVersion: "1.0", deviceModel: "iPhone", osVersion: "18")
        // 没开：不留、不传
        let off = await uploader.refreshPolicy()
        XCTAssertFalse(off)
        uploader.add(level: "INFO", message: "init")
        await uploader.flush()
        XCTAssertEqual(uploader.pendingCount, 0)
        XCTAssertEqual(bodies.count, 0)
        // 后台点名之后：攒着分批传，内容先脱敏
        transport.ok("/log/policy", "{\"verbose\":true,\"expireAt\":\(clock.time + 3_600_000)}")
        let on = await uploader.refreshPolicy()
        XCTAssertTrue(on)
        uploader.add(level: "WARN", message: "login failed token=abc123")
        for i in 0..<120 { uploader.add(level: "DEBUG", message: "line \(i)") }
        await uploader.flush()
        XCTAssertEqual(bodies.count, 2)
        let first = bodies[0]["logs"] as? [[String: Any]] ?? []
        XCTAssertEqual(first.count, 100)
        XCTAssertEqual((bodies[1]["logs"] as? [[String: Any]])?.count, 21)
        XCTAssertEqual(first[0]["level"] as? String, "WARN")
        XCTAssertEqual(first[0]["message"] as? String, "login failed token=***")
        XCTAssertEqual(bodies[0]["deviceModel"] as? String, "iPhone")
        // 没网：留着等下次；策略问不到时保持原样
        transport.offline = true
        uploader.add(level: "INFO", message: "offline line")
        await uploader.flush()
        XCTAssertEqual(uploader.pendingCount, 1)
        let still = await uploader.refreshPolicy()
        XCTAssertTrue(still)
        transport.offline = false
        // 后台关掉或到期：清空，不再收
        transport.ok("/log/policy", "{\"verbose\":true,\"expireAt\":\(clock.time - 1000)}")
        let expired = await uploader.refreshPolicy()
        XCTAssertFalse(expired)
        XCTAssertEqual(uploader.pendingCount, 0)
        uploader.add(level: "INFO", message: "ignored")
        XCTAssertEqual(uploader.pendingCount, 0)
    }
}
