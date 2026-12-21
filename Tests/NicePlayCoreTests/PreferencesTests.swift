import Foundation
import XCTest
@testable import NicePlayCore

private final class UnavailablePreferenceStore: NPStore {
    func string(_ key: String) -> String? { nil }
    func set(_ key: String, _ value: String?) {}
}

final class PreferencesTests: XCTestCase {
    func testDiagnosticsClearBothQueuesAndIgnoreLatePolicyOrRetry() async {
        let transport = FakeTransport()
        let api = newAPI(transport)
        let errors = NPErrorReporter(api: api, appVersion: "1", deviceModel: "test", osVersion: "test")
        let logs = NPLogUploader(api: api, appVersion: "1", deviceModel: "test", osVersion: "test")
        func select(_ token: String?) {
            errors.setDiagnosticsOwner(token)
            logs.setDiagnosticsOwner(token)
        }
        func record() {
            errors.add(type: "OTHER", code: "TEST", message: "sample")
            logs.add(level: "INFO", message: "sample")
        }
        api.client.token = "a"
        select(nil)
        record()
        _ = await logs.refreshPolicy()
        await errors.flush()
        XCTAssertTrue(transport.requests.isEmpty)
        select("a")
        transport.ok("/log/policy", #"{"verbose":true,"expireAt":4102444800000}"#)
        _ = await logs.refreshPolicy()
        record()
        XCTAssertEqual(errors.pendingCount, 1)
        XCTAssertEqual(logs.pendingCount, 1)
        select(nil)
        XCTAssertEqual(errors.pendingCount, 0)
        XCTAssertEqual(logs.pendingCount, 0)
        XCTAssertFalse(logs.active)

        select("a")
        transport.on("/log/policy") { _ in
            logs.setDiagnosticsOwner(nil)
            logs.setDiagnosticsOwner("a")
            return NPHTTPResponse(status: 200, body: Data(#"{"code":0,"data":{"verbose":true,"expireAt":4102444800000}}"#.utf8))
        }
        _ = await logs.refreshPolicy()
        XCTAssertFalse(logs.active)
        transport.on("/log/error") { _ in
            api.client.token = "b"
            errors.setDiagnosticsOwner("b")
            return NPHTTPResponse(status: 503, body: Data())
        }
        record()
        await errors.flush()
        XCTAssertEqual(api.client.token, "b")
        XCTAssertEqual(errors.pendingCount, 0)
        transport.on("/log/error") { _ in NPHTTPResponse(status: 200, body: Data()) }
        transport.ok("/log/policy", "{}")
    }

    func testStagedDenialSurvivesFailedWriteAndNeverSupersedesSavedChoice() {
        let denied = NPPrivacyPreferences(requireExplicitConsent: true)
        let unavailable = NPPreferenceStore(store: UnavailablePreferenceStore(), requireExplicitConsent: false)
        XCTAssertEqual(unavailable.preferences(player: "a", version: 1, ops: false, staged: denied), denied)
        let store = NPPreferenceStore(store: NPMemoryStore(), requireExplicitConsent: false)
        XCTAssertEqual(store.preferences(player: "a", version: 1, ops: false, staged: denied), denied)
        XCTAssertEqual(store.preferences(player: "a", version: 1, ops: false, staged: NPPrivacyPreferences()), denied)
        XCTAssertEqual(store.preferences(player: "b", version: 1, ops: true), NPPrivacyPreferences())
    }

    func testDelayedRejectionIsBoundToRejectedPlayerAndToken() async throws {
        let transport = FakeTransport()
        transport.ok("/login/guest", userJSON(userId: "a", token: "old"))
        transport.ok("/login/switch", userJSON(userId: "b", token: "new"))
        transport.fail("/pay/entitlements", NPErrorCode.serverAccountDeleted)
        let api = newAPI(transport)
        let session = NPSessionManager(api: api, store: NPMemoryStore())
        var rejected: NPUser?
        session.observeSessionRejection { _, owner in rejected = owner }
        _ = try await session.loginGuest()
        _ = await npError { _ = try await api.entitlements() }
        let old = try XCTUnwrap(rejected)
        XCTAssertEqual(old.userId, "a")
        let next = try await session.switchAccount(switchTicket: "switch")
        XCTAssertFalse(session.onTokenInvalid(ifMatching: old))
        XCTAssertEqual(session.currentUser?.userId, "b")
        XCTAssertEqual(session.cachedUser()?.userId, "b")
        XCTAssertEqual(api.client.token, next.token)
        XCTAssertTrue(session.onTokenInvalid(ifMatching: next))
        XCTAssertNil(session.cachedUser())
        XCTAssertNil(api.client.token)
    }

    func testFreshDefaultsAreNotConsentRecordsAndChangedFieldsSurviveSwitchAndUpgrade() {
        let db = NPMemoryStore()
        let store = NPPreferenceStore(store: db, requireExplicitConsent: false)
        let initial = NPPrivacyPreferences(firebase: true, adjust: true, diagnostics: true, ops: true)
        XCTAssertEqual(store.preferences(player: "a", version: 1, ops: true), initial)
        XCTAssertFalse(store.hasRecord(player: "a"))
        XCTAssertTrue(store.save(initial, player: "a", version: 1))
        XCTAssertFalse(store.hasRecord(player: "a"))
        var player = initial
        player.adjust = false
        player.diagnostics = false
        XCTAssertTrue(store.save(player, player: "a", version: 1))
        XCTAssertTrue(store.hasRecord(player: "a"))
        let restarted = NPPreferenceStore(store: db, requireExplicitConsent: false)
        XCTAssertEqual(restarted.preferences(player: "b", version: 1, ops: true), initial)
        XCTAssertEqual(restarted.preferences(player: "a", version: 1, ops: true), player)
        XCTAssertEqual(restarted.preferences(player: "a", version: 2, ops: true), player)
        // 仅默认开启的统计不能变成显式同意。运营统计实时取自独立的授权队列。
        let strict = NPPreferenceStore(store: db, requireExplicitConsent: true)
        XCTAssertEqual(strict.preferences(player: "a", version: 1, ops: false), NPPrivacyPreferences(requireExplicitConsent: true))
        XCTAssertTrue(strict.save(player, player: "a", version: 1))
        XCTAssertEqual(strict.preferences(player: "a", version: 1, ops: true), player)
        XCTAssertFalse(strict.preferences(player: "a", version: 2, ops: true).firebase)
        store.delete(player: "a")
        XCTAssertEqual(restarted.preferences(player: "a", version: 1, ops: true), initial)
    }

    func testOldConsentEntryCanRecordExplicitGrantAndOpsFailureDoesNotCommitPartialChange() {
        let db = NPMemoryStore()
        let store = NPPreferenceStore(store: db, requireExplicitConsent: false)
        let legacy = NPPrivacyPreferences(firebase: true, adjust: true, diagnostics: false, ops: false)
        XCTAssertTrue(store.save(legacy, player: "player", version: 1, explicitAnalytics: true))
        let strict = NPPreferenceStore(store: db, requireExplicitConsent: true)
        XCTAssertEqual(strict.preferences(player: "player", version: 1, ops: false), legacy)
        XCTAssertFalse(store.save(NPPrivacyPreferences(), player: "player", version: 1, commitOps: { false }))
        XCTAssertEqual(store.preferences(player: "player", version: 1, ops: false), legacy)
        XCTAssertFalse(store.save(legacy, player: "", version: 1))
        let unavailable = NPPreferenceStore(store: UnavailablePreferenceStore(), requireExplicitConsent: false)
        XCTAssertFalse(unavailable.save(legacy, player: "player", version: 1))
    }

    func testPreferencesAreScopedByGameServiceAndPlayer() throws {
        let suite = "niceplay.preferences." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func scoped(_ app: String, _ address: String) throws -> NPPreferenceStore {
            let scope = try XCTUnwrap(NPStorageScope(appId: app, baseURL: address))
            let store = NPDefaultsStore(defaults: defaults, prefix: scope.defaultsPrefix)
            return NPPreferenceStore(store: store, requireExplicitConsent: false)
        }
        let local = try scoped("a", "https://example.com")
        XCTAssertTrue(local.save(NPPrivacyPreferences(requireExplicitConsent: true), player: "same", version: 1))
        XCTAssertTrue(try scoped("a", "https://example.com/").hasRecord(player: "same"))
        XCTAssertFalse(try scoped("b", "https://example.com").hasRecord(player: "same"))
        XCTAssertFalse(try scoped("a", "https://sandbox.example.com").hasRecord(player: "same"))
        XCTAssertFalse(local.hasRecord(player: "other"))
    }

    func testBridgeRequiresFourBooleanValues() {
        var args: [String: Any] = ["firebase": true, "adjust": false, "diagnostics": false, "ops": true]
        XCTAssertEqual(NPPrivacyPreferences(arguments: args),
                       NPPrivacyPreferences(firebase: true, adjust: false, diagnostics: false, ops: true))
        for field in ["firebase", "adjust", "diagnostics", "ops"] {
            let original = args[field]
            args.removeValue(forKey: field)
            XCTAssertNil(NPPrivacyPreferences(arguments: args))
            args[field] = 1
            XCTAssertNil(NPPrivacyPreferences(arguments: args))
            args[field] = "true"
            XCTAssertNil(NPPrivacyPreferences(arguments: args))
            args[field] = original
        }
    }

    func testSupportedLanguageSelectionAndFallback() {
        let language = NPLanguage(device: { ["es-ES", "ko_KR"] })
        XCTAssertEqual(language.tag, "ko")
        for (input, table, tag) in [
            ("zh", "zh-Hans", "zh-CN"), ("zh_TW", "zh-Hant", "zh-TW"), ("zh-HK", "zh-Hant", "zh-TW"),
            ("ZH_mo", "zh-Hant", "zh-TW"), ("zh-Hant-CN", "zh-Hant", "zh-TW"), ("zh-Hans-HK", "zh-Hans", "zh-CN"),
            ("th-TH", "th", "th"), ("in_ID", "id", "id"), ("id", "id", "id"), ("ja_JP", "ja", "ja"),
            ("ar-EG", "ar", "ar"), ("vi-VN", "vi", "vi"), (" en-US ", "en", "en"),
            ("de-DE", "ko", "ko"), ("english", "ko", "ko"), ("zh--TW", "ko", "ko"),
            ("en\\r\\nX-Injected: yes", "ko", "ko"), ("", "ko", "ko")
        ] {
            language.setLanguage(input)
            XCTAssertEqual(language.tableKey, table, input)
            XCTAssertEqual(language.tag, tag, input)
        }
        XCTAssertEqual(NPLanguage(device: { ["xx", "fr"] }).tag, "en")
    }

    func testRuntimeLanguageUpdatesNoticesAndHeadersWithoutChangingRegion() async throws {
        let language = NPLanguage(device: { ["ja-JP"] })
        var config = NPConfig(baseURL: "https://example.com", appId: "game", appKey: "test")
        config.country = "KR"
        let transport = FakeTransport()
        transport.ok("/notice/list", "[]")
        let api = NPAPI(client: NPClient(config: config, languages: language, transport: transport))
        for (input, expected) in [("zh_Hant_HK", "zh-TW"), ("en-US", "en"), ("", "ja")] {
            language.setLanguage(input)
            _ = try await api.notices(language: language.tag)
            let request = try XCTUnwrap(transport.requests.last)
            XCTAssertTrue(request.url.hasSuffix("/notice/list?lang=" + expected))
            XCTAssertEqual(request.headers["Accept-Language"], expected)
            XCTAssertEqual(request.headers["X-NP-Country"], "KR")
        }
    }
}
