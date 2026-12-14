import XCTest
@testable import NicePlayCore

private func body(_ request: NPHTTPRequest?) -> [String: Any] {
    guard let data = request?.body else { return [:] }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

private func privacy(_ json: String) -> NPPrivacyConfig {
    NPPrivacyConfig(json: try! JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
}

final class AccountFlowTests: XCTestCase {
    private let transport = FakeTransport()
    private let store = NPMemoryStore()
    private func session() -> NPSessionManager { NPSessionManager(api: newAPI(transport), store: store) }

    func testLoginReasonTellsHowThePlayerGotHere() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/login/token", userJSON(token: "tok-2"))
        let first = try await session().loginGuest()
        XCTAssertEqual(first.loginReason, NPLoginReason.login)
        let auto = try await session().autoLogin()
        XCTAssertEqual(auto?.loginReason, NPLoginReason.auto)

        transport.offline = true
        let s = session()
        let offline = try await s.autoLogin()
        XCTAssertEqual(offline?.loginReason, NPLoginReason.auto)
        transport.offline = false
        let synced = await s.syncOffline()
        XCTAssertEqual(synced?.loginReason, NPLoginReason.resync)
    }

    func testSwitchAccountIsReportedAsSwitch() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/login/switch", userJSON(userId: "2002", token: "tok-b", authType: "APPLE"))
        let s = session()
        _ = try await s.loginGuest()
        let switched = try await s.switchAccount(switchTicket: "st")
        XCTAssertEqual(switched.loginReason, NPLoginReason.switched)
    }

    func testLoggingInAsAnotherPlayerIsReportedAsSwitch() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/login/third", userJSON(userId: "2002", token: "tok-b", authType: "APPLE"))
        let s = session()
        _ = try await s.loginGuest()
        // 账号中心里换号：已经有玩家时登录到了另一个玩家
        let other = try await s.loginThird(NPCredential(authType: NPAuthType.apple, idToken: "id"))
        XCTAssertEqual(other.loginReason, NPLoginReason.switched)
        // 同一个玩家再登录一次不算换人
        let again = try await s.loginThird(NPCredential(authType: NPAuthType.apple, idToken: "id"))
        XCTAssertEqual(again.loginReason, NPLoginReason.login)
        // 退出后再登录是一次普通登录
        await s.logout()
        let guest = try await s.loginGuest()
        XCTAssertEqual(guest.loginReason, NPLoginReason.login)
    }

    func testUnbindUpdatesBindsAndKeepsPlayer() async throws {
        transport.ok("/login/guest", "{\"userId\":\"1001\",\"token\":\"tok-1\",\"expireAt\":1900000000000,\"authType\":\"GUEST\",\"newUser\":false,\"binds\":[{\"authType\":\"GUEST\"},{\"authType\":\"APPLE\"}]}")
        transport.ok("/unbind", "{\"binds\":[{\"authType\":\"GUEST\"}]}")
        let s = session()
        _ = try await s.loginGuest()
        let user = try await s.unbind(authType: NPAuthType.apple)
        XCTAssertEqual(user.userId, "1001")
        XCTAssertEqual(user.binds.map { $0.authType }, [NPAuthType.guest])
        XCTAssertEqual(body(transport.requests.last)["authType"] as? String, NPAuthType.apple)
        XCTAssertEqual(s.cachedUser()?.binds.count, 1)

        transport.fail("/unbind", NPErrorCode.serverLastAuth)
        let error = await npError { _ = try await s.unbind(authType: NPAuthType.guest) }
        XCTAssertEqual(error?.code, 2112)
        XCTAssertEqual(s.currentUser?.userId, "1001")
    }

    func testCoolingOffDeletionKeepsGuestIdAndCanBeCancelled() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/account/delete", "{\"deleted\":false,\"deleteAt\":1900000000000}")
        let s = session()
        _ = try await s.loginGuest()
        let guestId = s.guestId
        let result = try await s.deleteAccount()
        XCTAssertFalse(result.deleted)
        XCTAssertEqual(result.deleteAt, 1_900_000_000_000)
        XCTAssertNil(s.currentUser)
        XCTAssertNil(s.cachedUser())
        XCTAssertEqual(s.guestId, guestId)

        transport.ok("/login/guest", "{\"userId\":\"1001\",\"token\":\"tok-5\",\"expireAt\":1900000000000,\"authType\":\"GUEST\",\"newUser\":false,\"deleteAt\":1900000000000,\"binds\":[{\"authType\":\"GUEST\"}]}")
        transport.ok("/account/delete/cancel", "{\"binds\":[{\"authType\":\"GUEST\"}]}")
        let back = try await s.loginGuest()
        XCTAssertTrue(back.isDeletionPending)
        XCTAssertEqual(s.cachedUser()?.deleteAt, 1_900_000_000_000)
        let restored = try await s.cancelDeleteAccount()
        XCTAssertFalse(restored.isDeletionPending)
        XCTAssertEqual(s.cachedUser()?.deleteAt, 0)
    }

    func testImmediateDeletionAcceptsOldAndNewResponse() async throws {
        transport.ok("/login/guest", userJSON())
        transport.ok("/account/delete", "{\"deleted\":true,\"deleteAt\":0}")
        let s = session()
        _ = try await s.loginGuest()
        let guestId = s.guestId
        let result = try await s.deleteAccount()
        XCTAssertTrue(result.deleted)
        XCTAssertNotEqual(s.guestId, guestId)
    }

    func testPurchaseRequestIsFilledFromLastRole() {
        let role = NPRole(roleId: "r-9", roleName: "Nine", serverId: "3")
        let filled = NPPurchaseRequest(productCode: "coins").withRole(role)
        XCTAssertEqual(filled.roleId, "r-9")
        XCTAssertEqual(filled.roleName, "Nine")
        XCTAssertEqual(filled.serverId, 3)
        let own = NPPurchaseRequest(productCode: "coins", roleId: "mine").withRole(role)
        XCTAssertEqual(own.roleId, "mine")
        XCTAssertNil(own.roleName)
        XCTAssertNil(NPPurchaseRequest(productCode: "coins").withRole(NPRole(roleId: "r", serverId: "s-abc")).serverId)
        XCTAssertNil(NPPurchaseRequest(productCode: "coins").withRole(nil).roleId)
    }

    func testPrivacyConfigDefaults() {
        let old = privacy("{}")
        XCTAssertEqual(old.agreementVersion, 1)
        XCTAssertFalse(old.krTermsEnabled)
        XCTAssertEqual(old.deleteCoolingDays, 0)
        XCTAssertFalse(old.guestPayEnabled)
        XCTAssertTrue(privacy("{\"guestPayEnabled\":true}").guestPayEnabled)
        for value in ["\"true\"", "\"1\"", "1", "1.0", "0", "false", "null", "{}", "[true]"] {
            XCTAssertFalse(privacy("{\"guestPayEnabled\":\(value)}").guestPayEnabled, value)
        }
        XCTAssertFalse(NPInitConfig(raw: ["guestPayEnabled": true]).privacy.guestPayEnabled)
        XCTAssertFalse(NPInitConfig(raw: ["privacy": true]).privacy.guestPayEnabled)
        let new = privacy("{\"agreementVersion\":3,\"krTermsEnabled\":true,\"deleteCoolingDays\":7,\"guestPayEnabled\":false}")
        XCTAssertEqual(new.agreementVersion, 3)
        XCTAssertTrue(new.krTermsEnabled)
        XCTAssertEqual(new.deleteCoolingDays, 7)
        XCTAssertFalse(new.guestPayEnabled)
    }
}

final class AgreementTests: XCTestCase {
    private let store = NPMemoryStore()

    func testNewVersionAsksAgain() {
        let agreement = NPAgreement(store: store)
        let v1 = privacy("{\"agreementRequired\":true,\"agreementVersion\":1}")
        XCTAssertTrue(agreement.needsPrompt(v1, region: "TH"))
        agreement.accept(version: 1)
        XCTAssertFalse(agreement.needsPrompt(v1, region: "TH"))
        XCTAssertTrue(agreement.needsPrompt(privacy("{\"agreementRequired\":true,\"agreementVersion\":2}"), region: "TH"))
        XCTAssertFalse(agreement.needsPrompt(privacy("{\"agreementRequired\":false,\"agreementVersion\":2}"), region: "TH"))
    }

    func testLegacyFlagCountsAsVersionOne() {
        store.set(NPAgreement.keyLegacy, "1")
        let agreement = NPAgreement(store: store)
        XCTAssertEqual(agreement.acceptedVersion, 1)
        XCTAssertFalse(agreement.needsPrompt(privacy("{\"agreementRequired\":true}"), region: ""))
    }

    func testKoreaTermsOnlyInKoreaAndEvenWhenAgreementIsOff() {
        let agreement = NPAgreement(store: store)
        let config = privacy("{\"agreementRequired\":false,\"krTermsEnabled\":true}")
        XCTAssertTrue(agreement.usesKrTerms(config, region: "kr"))
        XCTAssertFalse(agreement.usesKrTerms(config, region: "JP"))
        XCTAssertTrue(agreement.needsPrompt(config, region: "KR"))
        XCTAssertFalse(agreement.needsPrompt(config, region: "JP"))
        agreement.accept(version: 1, pushConsent: true, nightPushConsent: false)
        XCTAssertFalse(agreement.needsPrompt(config, region: "KR"))
        XCTAssertEqual(agreement.pushConsent, true)
        XCTAssertEqual(agreement.nightPushConsent, false)
        agreement.setPushConsent(nil, nightPushConsent: true)
        XCTAssertEqual(agreement.pushConsent, true)
        XCTAssertEqual(agreement.nightPushConsent, true)
    }

    func testSyncSendsOncePerPlayerAndState() async {
        let transport = FakeTransport()
        transport.ok("/privacy/consent", "true")
        let api = newAPI(transport)
        api.client.token = "tok"
        let agreement = NPAgreement(store: store)
        var sent = await agreement.sync(api: api, userId: "1001")
        XCTAssertFalse(sent, "nothing accepted yet")
        agreement.accept(version: 2, pushConsent: true)
        sent = await agreement.sync(api: api, userId: "1001")
        XCTAssertTrue(sent)
        let json = body(transport.requests.last)
        XCTAssertEqual(json["agreementVersion"] as? Int, 2)
        XCTAssertEqual(json["pushConsent"] as? Bool, true)
        XCTAssertNil(json["nightPushConsent"])
        sent = await agreement.sync(api: api, userId: "1001")
        XCTAssertFalse(sent)
        sent = await agreement.sync(api: api, userId: "2002")
        XCTAssertTrue(sent)
        agreement.setPushConsent(false, nightPushConsent: nil)
        transport.offline = true
        sent = await agreement.sync(api: api, userId: "2002")
        XCTAssertFalse(sent)
        transport.offline = false
        sent = await agreement.sync(api: api, userId: "2002")
        XCTAssertTrue(sent, "a failed sync is retried")
        sent = await agreement.sync(api: api, userId: "")
        XCTAssertFalse(sent)
    }
}

final class RoleTrackerTests: XCTestCase {
    private let transport = FakeTransport()
    private let store = NPMemoryStore()

    private func tracker() -> NPRoleTracker {
        let api = newAPI(transport)
        api.client.token = "tok"
        return NPRoleTracker(api: api, store: store)
    }

    func testReportSendsRoleAndRemembersIt() async throws {
        transport.ok("/role/report", "true")
        let roles = tracker()
        let first = try await roles.report(event: NPRoleEvent.create, role: NPRole(roleId: "r-1", roleName: "Hero", serverId: "2", serverName: "S2", level: 1, vipLevel: 0), online: true)
        XCTAssertFalse(first)
        let json = body(transport.requests.last)
        XCTAssertEqual(json["event"] as? String, "CREATE")
        XCTAssertEqual(json["roleId"] as? String, "r-1")
        XCTAssertEqual(json["serverId"] as? String, "2")
        XCTAssertEqual(json["level"] as? Int, 1)
        XCTAssertEqual(roles.lastRole?.roleName, "Hero")
        XCTAssertEqual(tracker().lastRole?.roleId, "r-1")
    }

    func testFirstEnterIsPerRoleAndServer() async throws {
        transport.ok("/role/report", "true")
        let roles = tracker()
        var first = try await roles.report(event: NPRoleEvent.enter, role: NPRole(roleId: "r-1", serverId: "1"), online: true)
        XCTAssertTrue(first)
        first = try await roles.report(event: NPRoleEvent.enter, role: NPRole(roleId: "r-1", serverId: "1"), online: true)
        XCTAssertFalse(first)
        first = try await roles.report(event: NPRoleEvent.enter, role: NPRole(roleId: "r-1", serverId: "2"), online: true)
        XCTAssertTrue(first)
        first = try await roles.report(event: NPRoleEvent.levelUp, role: NPRole(roleId: "r-2", serverId: "1"), online: true)
        XCTAssertFalse(first)
    }

    func testOfflineReportsAreQueuedAndFlushedInOrder() async throws {
        let roles = tracker()
        try await roles.report(event: NPRoleEvent.enter, role: NPRole(roleId: "r-1"), online: false)
        XCTAssertTrue(transport.requests.isEmpty)
        transport.offline = true
        try await roles.report(event: NPRoleEvent.levelUp, role: NPRole(roleId: "r-1", level: 2), online: true)
        await roles.flush()
        transport.offline = false
        transport.ok("/role/report", "true")
        transport.requests.removeAll()
        await roles.flush()
        XCTAssertEqual(transport.requests.map { body($0)["event"] as? String }, ["ENTER", "LEVEL_UP"])
        transport.requests.removeAll()
        await roles.flush()
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testServerRejectionIsThrownNotQueued() async {
        transport.fail("/role/report", 2006)
        let roles = tracker()
        var error = await npError { try await roles.report(event: "NOPE", role: NPRole(roleId: "r-1"), online: true) }
        XCTAssertEqual(error?.code, 2006)
        error = await npError { try await roles.report(event: NPRoleEvent.enter, role: NPRole(roleId: "  "), online: true) }
        XCTAssertEqual(error?.code, NPErrorCode.badRequest)
        transport.requests.removeAll()
        await roles.flush()
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testClearForgetsRoleOfPreviousPlayer() async throws {
        let roles = tracker()
        try await roles.report(event: NPRoleEvent.enter, role: NPRole(roleId: "r-1"), online: false)
        await roles.clear()
        XCTAssertNil(roles.lastRole)
        transport.ok("/role/report", "true")
        await roles.flush()
        XCTAssertTrue(transport.requests.isEmpty)
    }
}
