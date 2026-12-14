import Foundation
import XCTest
@testable import NicePlayCore

final class StartupPolicyTests: XCTestCase {
    func testFirstLoginAndSamePlayerAutoLoginPreserveOnlyTheCurrentChoice() {
        var choice = NPAnalyticsConsent(cachedPlayer: nil)
        choice.set(firebase: false, adjust: true)
        choice.configure(agreementVersion: 3)
        XCTAssertFalse(choice.selectPlayer("a"))
        XCTAssertFalse(choice.selectPlayer("a"))
        choice.configure(agreementVersion: 3)
        XCTAssertFalse(choice.firebase)
        XCTAssertTrue(choice.adjust)
        XCTAssertTrue(choice.matches("a"))
        XCTAssertFalse(choice.matches("b"))
        XCTAssertTrue(choice.selectPlayer("b"))
        XCTAssertFalse(choice.firebase)
        XCTAssertFalse(choice.adjust)
        choice.set(firebase: true, adjust: false)
        XCTAssertTrue(choice.selectPlayer("a"))
        XCTAssertFalse(choice.firebase)
        XCTAssertFalse(choice.adjust)
    }

    func testCachedIdentityPreventsCrossPlayerConsentWithoutRestoringAnyGrant() {
        var choice = NPAnalyticsConsent(cachedPlayer: "a")
        XCTAssertFalse(choice.firebase)
        XCTAssertFalse(choice.adjust)
        choice.configure(agreementVersion: 1)
        choice.set(firebase: true, adjust: true)
        XCTAssertTrue(choice.selectPlayer("b"))
        XCTAssertFalse(choice.firebase)
        XCTAssertFalse(choice.adjust)
        choice.set(firebase: true, adjust: true)
        XCTAssertFalse(choice.selectPlayer("b"))
        XCTAssertTrue(choice.firebase)
        XCTAssertTrue(choice.adjust)
        choice.configure(agreementVersion: 2)
        XCTAssertFalse(choice.firebase)
        XCTAssertFalse(choice.adjust)
        choice.set(firebase: true, adjust: false)
        XCTAssertTrue(choice.selectPlayer(nil))
        XCTAssertFalse(choice.firebase)
        XCTAssertFalse(choice.adjust)
        _ = choice.selectPlayer("b")
        XCTAssertFalse(choice.firebase)
    }

    func testKnownPlayerCannotShareConsentWithAnAnonymousOfflineGuest() {
        var choice = NPAnalyticsConsent(cachedPlayer: "a")
        choice.set(firebase: true, adjust: true)
        XCTAssertTrue(choice.selectPlayer(""))
        XCTAssertFalse(choice.firebase)
        XCTAssertFalse(choice.adjust)
    }

    @MainActor
    func testConsentUpdateCanTimeOutAndRetryWithoutWaitingForLateCallback() async {
        var blocked: CheckedContinuation<Void, Never>?
        let expired = await NPConsentUpdate.run(timeout: 10_000_000) {
            await withCheckedContinuation { blocked = $0 }
        }
        XCTAssertFalse(expired)
        let next = await NPConsentUpdate.run { }
        XCTAssertTrue(next)
        blocked?.resume()
        await Task.yield()
        let failed = await NPConsentUpdate.run { throw NPError(NPErrorCode.network, "") }
        XCTAssertFalse(failed)
    }

    func testScopeMatchesAndroidAndDoesNotMixGamesOrEnvironments() throws {
        let prod = try XCTUnwrap(NPStorageScope(appId: "10001", baseURL: "https://api.example.com/game///"))
        XCTAssertEqual(prod.digest, "d0519b248de0e8223f90ba87dc88dae67380a6056cb115bd8e9b6e51bda48773")
        XCTAssertEqual(prod, NPStorageScope(appId: "10001", baseURL: "https://api.example.com/game"))
        XCTAssertNil(NPStorageScope(appId: "10001\nx", baseURL: prod.baseURL))
        XCTAssertNil(NPStorageScope(appId: prod.appId, baseURL: "https://bad:password@example.com"))
        let suite = "niceplay.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("old", forKey: "niceplay.np.init")
        defaults.set("older", forKey: "runeplay.rp.init")
        let stored = NPDefaultsStore(defaults: defaults, prefix: prod.defaultsPrefix)
        XCTAssertNil(stored.string("np.init"))
        let id = prod.installationId(in: stored)
        XCTAssertEqual(prod.installationId(in: stored), id)
        stored.set("np.init", "current")
        for other in [NPStorageScope(appId: "10002", baseURL: prod.baseURL),
                      NPStorageScope(appId: prod.appId, baseURL: "https://test.example.com/game"),
                      NPStorageScope(appId: prod.appId, baseURL: "https://api.example.com/other")] {
            let scope = try XCTUnwrap(other)
            XCTAssertNotEqual(scope.keychainService, prod.keychainService)
            let isolated = NPDefaultsStore(defaults: defaults, prefix: scope.defaultsPrefix)
            XCTAssertNil(isolated.string("np.init"))
            XCTAssertNotEqual(scope.installationId(in: isolated), id)
        }
        XCTAssertEqual(stored.string("np.init"), "current")
        XCTAssertEqual(defaults.string(forKey: "niceplay.np.init"), "old")
    }

    func testCachedConfigurationRequiresCurrentGame() throws {
        let scope = try XCTUnwrap(NPStorageScope(appId: "10001", baseURL: "https://api.example.com/"))
        let good = #"{"appId":"10001"}"#
        XCTAssertNotNil(scope.cachedConfig(good))
        for json in [nil, "{}", "not JSON", #"{"appId":"10002"}"#] {
            XCTAssertNil(scope.cachedConfig(json))
        }
    }

    func testAdMobAppIDRequiresLocalApplicationIdentifier() {
        let id = "ca-app-pub-3940256099942544~1458002511"
        XCTAssertTrue(NPStartupPolicy.validAdMobAppID(id))
        let invalid: [Any?] = [nil, "", "  \t\n ", 123, ["id": id], "$(ADMOB_APP_ID)", " " + id, id + "\n",
                               id + "1", id.replacingOccurrences(of: "~", with: "/"), "ca-app-pub-123~456"]
        for value in invalid {
            XCTAssertFalse(NPStartupPolicy.validAdMobAppID(value))
        }
    }

    func testConsentCombinationsAndRevocation() {
        // 同时覆盖无广告应用、UMP 必需但无法更新，以及不要求 UMP 时的独立统计授权。
        for mask in 0..<1024 {
            func has(_ bit: Int) -> Bool { (mask & (1 << bit)) != 0 }
            let decision = NPStartupPolicy(started: has(0), agreementAccepted: has(1), umpRequired: has(2),
                                          umpUpdated: has(3), umpCanRequestAds: has(4), trackingAuthorized: has(5),
                                          firebaseConsent: has(6), adjustConsent: has(7), hasAdMobAppID: has(8),
                                          diagnosticsConsent: has(9))
            let allowed = has(0) && has(1) && (!has(2) || (has(8) && has(3) && has(4)))
            XCTAssertEqual(decision.canRequestAds, has(8) && allowed, "mask \(mask)")
            XCTAssertEqual(decision.firebase, allowed && has(6), "mask \(mask)")
            XCTAssertEqual(decision.diagnostics, allowed && has(9), "mask \(mask)")
            XCTAssertEqual(decision.trackingPurposeAllowed, allowed && has(7), "mask \(mask)")
            XCTAssertEqual(decision.adjust, allowed && has(5) && has(7), "mask \(mask)")
            XCTAssertEqual(decision.forwardTCF, decision.adjust && has(2), "mask \(mask)")
        }
    }

    func testTrackingPromptHasOneExplicitForegroundPath() {
        for mask in 0..<256 {
            func bit(_ i: Int) -> Bool { mask & (1 << i) != 0 }
            let policy = NPStartupPolicy(started: bit(0), agreementAccepted: true, umpRequired: false, umpUpdated: false,
                                         umpCanRequestAds: false, trackingAuthorized: false, firebaseConsent: true, adjustConsent: bit(1))
            let allowed = policy.canPromptTracking(enabled: bit(2), configured: bit(3), foreground: bit(4), undecided: bit(5),
                                                    busy: !bit(6), usage: bit(7) ? "Measure installs" : "  \n")
            XCTAssertEqual(allowed, mask == 255)
            XCTAssertFalse(policy.adjust)
        }
    }

    func testDiagnosticsDoNotFollowLegacyAnalyticsConsentOrAnEarlierSession() {
        var choice = NPAnalyticsConsent(cachedPlayer: "old")
        choice.configure(agreementVersion: 2)
        XCTAssertFalse(choice.diagnostics)
        choice.set(firebase: false, adjust: false, diagnostics: true)
        XCTAssertFalse(choice.matches(nil))
        XCTAssertTrue(choice.matches("old"))
        XCTAssertFalse(choice.selectPlayer("old"))
        XCTAssertTrue(choice.diagnostics)
        choice.set(firebase: true, adjust: true)
        XCTAssertFalse(choice.diagnostics)
        choice.set(firebase: true, adjust: true, diagnostics: true)
        XCTAssertTrue(choice.selectPlayer("new"))
        XCTAssertFalse(choice.firebase || choice.adjust || choice.diagnostics)
        choice.set(firebase: true, adjust: true, diagnostics: true)
        choice.configure(agreementVersion: 3)
        XCTAssertFalse(choice.firebase || choice.adjust || choice.diagnostics)
        choice.set(firebase: true, adjust: true, diagnostics: true)
        XCTAssertTrue(choice.selectPlayer(nil))
        XCTAssertFalse(choice.firebase || choice.adjust || choice.diagnostics)
    }

    func testFirebaseRejectsPartialDefaultsAndNeverInfersAdPermissions() {
        var fields: [String: Any] = Dictionary(uniqueKeysWithValues: NPFirebasePolicy.disabledKeys.map { ($0, false) })
        XCTAssertEqual(fields.count, 9)
        XCTAssertTrue(NPFirebasePolicy.validDefaults(fields))
        for key in NPFirebasePolicy.disabledKeys {
            for bad: Any? in [nil, "false", true, 0, NSNull()] {
                fields[key] = bad
                XCTAssertFalse(NPFirebasePolicy.validDefaults(fields), key)
            }
            fields[key] = false
        }
        for allow in [false, true] {
            XCTAssertEqual(NPFirebasePolicy.consent(allow), ["analytics_storage": allow ? "granted" : "denied",
                            "ad_storage": "denied", "ad_user_data": "denied", "ad_personalization": "denied"])
        }
    }

    func testFirebaseBasicEventsExcludeAdvertisingRevenueAndIdentifiers() {
        let params = ["role_id": "player", "order_id": "sensitive", "network": "private", "value": "100", "level": "12"]
        XCTAssertEqual(NPFirebasePolicy.basicParameters(NPEvents.levelUp, params), ["level": "12"])
        XCTAssertEqual(NPFirebasePolicy.basicParameters(NPEvents.levelUp, ["level": "user@example.com"]), [:])
        XCTAssertEqual(NPFirebasePolicy.basicParameters(NPEvents.purchaseSuccess, params), [:])
        XCTAssertEqual(NPFirebasePolicy.basicParameters(NPEvents.login, params), [:])
        for event in [NPEvents.adRewarded, NPEvents.adInterstitialShown, "unmapped"] {
            XCTAssertNil(NPFirebasePolicy.basicParameters(event, params))
        }
    }

    func testFreshAndRepeatedInitOmitTokenAndInstallationId() async throws {
        let transport = FakeTransport()
        let api = newAPI(transport)
        transport.ok("/init", #"{"appId":"10001"}"#)
        transport.ok("/sample", "{}")
        _ = try await api.initConfig()
        api.client.token = "active-session"
        api.client.deviceId = "scoped-installation"
        _ = try await api.initConfig()
        for request in transport.requests {
            XCTAssertNil(request.headers["X-NP-DeviceId"])
            XCTAssertNil(request.headers["X-NP-Token"])
        }
        _ = try await api.client.call("GET", "/sample")
        XCTAssertEqual(transport.requests.last?.headers["X-NP-DeviceId"], "scoped-installation")
        XCTAssertEqual(transport.requests.last?.headers["X-NP-Token"], "active-session")
    }

    func testWithoutStartupPolicyGuestUsesNoTransportOrStoredToken() {
        let transport = FakeTransport()
        let api = newAPI(transport)
        api.client.token = "old-session"
        let store = NPMemoryStore()
        store.set(NPSessionManager.keyUser, userJSON())
        let session = NPSessionManager(api: api, store: store)
        let user = session.offlineGuest()
        XCTAssertTrue(user.offline)
        XCTAssertTrue(user.token.isEmpty)
        XCTAssertNil(api.client.token)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertNotNil(session.cachedUser())
    }
}
