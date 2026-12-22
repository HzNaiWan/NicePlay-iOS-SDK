import Foundation
import XCTest
@testable import NicePlayCore

private func body(_ request: NPHTTPRequest) -> JSON {
    (try? JSONSerialization.jsonObject(with: request.body ?? Data())) as? JSON ?? [:]
}

private func events(_ request: NPHTTPRequest) -> [JSON] { body(request)["events"] as? [JSON] ?? [] }

private func receipts(_ request: NPHTTPRequest, status: [String] = []) -> NPHTTPResponse {
    let rows = events(request).enumerated().map { i, event in
        ["eventId": event.str("eventId"), "status": status.indices.contains(i) ? status[i] : "accepted"]
    }
    return NPHTTPResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["results": rows]] as JSON))
}

private func opsPolicy(_ mode: String = "DEFAULT_ON", version: Int = 7) -> NPPurposePolicy {
    NPPurposePolicy(online: ["version": version, "ttlSeconds": 3_600, "region": "HK",
                             "firebase": "ASK", "adjust": "ASK", "diagnostics": "ASK", "ops": mode],
                    requireExplicitConsent: false)!
}

private final class OpsConsent {
    var agreed = true
    var version = 1
}

@MainActor private final class Fixture {
    let signed = FakeTransport()
    let uploads = FakeTransport()
    let store = NPMemoryStore()
    let clock = FakeClock()
    let consent = OpsConsent()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    lazy var client = newAPI(signed, clock: clock.clock).client
    lazy var ops = make()
    let batchPath = "/ops/events/batch"

    init() {
        client.token = "fixture-token"
        signed.ok("/ops/consent", #"{"granted":true,"synced":true,"policyVersion":1,"epoch":33}"#)
        signed.ok("/ops/checkout-start", #"{}"#)
        uploads.on(batchPath) { receipts($0) }
        ticket()
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func make(_ transport: NPTransport? = nil) -> NPOps {
        let agreement = consent
        let ops = NPOps(client: client, store: store, directory: root, upload: transport ?? uploads, automatic: false,
                        agreementVersion: { agreement.version }, privacy: { agreement.agreed })
        ops.applyPurposePolicy(opsPolicy())
        return ops
    }

    func ticket(player: String = "101", epoch: Int = 33, version: Int = 5, env: String = "SANDBOX",
                platform: String = "ios", source: String = "client", game: String = "10001", timeDelta: Int64 = 0) {
        let value: JSON = [
            "enabled": true, "playerId": player, "gameId": game, "platform": platform, "source": source,
            "uploadUrl": "https://collect.example/sdk/client/v1/ops/events/batch",
            "ticket": "fixture-ticket", "exp": clock.time + timeDelta + 120_000, "serverTime": clock.time + timeDelta,
            "environment": env, "epoch": epoch, "version": version,
            "events": ["daily_active", "board_enter", "offer_view", "custom_level"]
        ]
        signed.ok("/ops/ticket", String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self))
    }

    func authorize(_ instance: NPOps? = nil) async {
        let service = instance ?? ops
        service.session(playerId: "101", token: client.token)
        XCTAssertTrue(service.setConsent(true))
        await service.process()
    }

    func report(_ id: String) async -> String {
        await ops.report("board_enter", params: ["visitId": id, "energy": 3, "freeSlots": 2, "activeOrderCount": 0],
                         boardId: "main", eventId: id)
    }
}

private actor SuspendedUpload: NPTransport {
    private(set) var received: [String] = []
    private var pending: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func execute(_ request: NPHTTPRequest) async throws -> NPHTTPResponse {
        received.append(contentsOf: events(request).map { $0.str("eventId") })
        if received.count > 1 { return receipts(request) }
        await withCheckedContinuation { c in
            pending = c
            started?.resume()
            started = nil
        }
        return receipts(request)
    }

    func wait() async {
        if pending != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func finish() {
        pending?.resume()
        pending = nil
    }
}

final class OpsTests: XCTestCase {
    @MainActor func testPurposePolicyRequiresOnlineServerAndKeepsPreviousChoiceOnPause() async throws {
        let f = Fixture()
        f.ops.applyPurposePolicy(nil)
        f.ops.session(playerId: "101", token: f.client.token)
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        XCTAssertEqual(f.ops.consentStatus, "policy_required")
        XCTAssertFalse(f.ops.setConsent(true))
        await f.ops.process()
        XCTAssertTrue(f.signed.requests.isEmpty)
        f.ops.applyPurposePolicy(opsPolicy("DEFAULT_ON"))
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        f.signed.ok("/ops/default-consent", #"{"granted":true,"synced":true}"#)
        await f.ops.process()
        XCTAssertEqual(f.ops.status, "ready")
        XCTAssertEqual(body(f.signed.requests[0])["choiceSource"] as? String, "DEFAULT")
        XCTAssertEqual(body(f.signed.requests[0])["purposeVersion"] as? Int, 7)
        XCTAssertEqual(body(f.signed.requests[0])["agreementVersion"] as? Int, 1)
        XCTAssertEqual(body(f.signed.requests[1])["choiceSource"] as? String, "DEFAULT")
        f.ops.applyPurposePolicy(opsPolicy("ASK", version: 8))
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        XCTAssertTrue(f.ops.needsDecision)
        XCTAssertFalse(f.ops.selection)
        XCTAssertFalse(f.ops.allowsCheckout(playerId: "101"))
        await f.ops.process()
        XCTAssertEqual(f.signed.requests.count, 2)
        XCTAssertTrue(f.ops.setConsent(true))
        await f.ops.process()
        XCTAssertEqual(body(f.signed.requests[2])["choiceSource"] as? String, "EXPLICIT")
        XCTAssertEqual(body(f.signed.requests[2])["purposeVersion"] as? Int, 8)
        XCTAssertEqual(f.ops.status, "ready")
        f.ops.applyPurposePolicy(opsPolicy("OFF", version: 9))
        await f.ops.process()
        XCTAssertTrue(f.ops.selection)
        XCTAssertEqual(f.ops.status, "disabled")
        XCTAssertEqual(f.signed.requests.count, 4)
        f.ops.applyPurposePolicy(opsPolicy("ASK", version: 8))
        await f.ops.process()
        XCTAssertFalse(f.ops.needsDecision)
        XCTAssertEqual(f.ops.status, "ready")
        XCTAssertEqual(f.signed.requests.count, 5)
        f.ops.applyPurposePolicy(opsPolicy("ASK", version: 10))
        XCTAssertTrue(f.ops.needsDecision)
        XCTAssertFalse(f.ops.selection)
        XCTAssertEqual(f.ops.status, "disabled")
        XCTAssertTrue(f.ops.setConsent(true))
        await f.ops.process()
        XCTAssertEqual(f.ops.status, "ready")
        XCTAssertEqual(body(f.signed.requests[5])["purposeVersion"] as? Int, 10)
        f.ops.applyPurposePolicy(nil)
        XCTAssertTrue(f.ops.setConsent(false))
        f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
        await f.ops.process()
        let withdrawal = body(try XCTUnwrap(f.signed.requests.last))
        XCTAssertEqual(withdrawal["choiceSource"] as? String, "WITHDRAWN")
        XCTAssertNil(withdrawal["purposeVersion"])
        f.ops.applyPurposePolicy(opsPolicy("DEFAULT_ON"))
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        XCTAssertEqual(f.ops.consentStatus, "revoked")
    }

    @MainActor func testDisabledIsNotWithdrawalAndTransientFailuresBackOff() async {
        for reason in ["GAME_DISABLED", "SERVICE_DISABLED", "POLICY_STALE", "POLICY_REQUIRED"] {
            let f = Fixture()
            f.ops.session(playerId: "101", token: f.client.token)
            f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
            f.signed.ok("/ops/default-consent", "{\"enabled\":false,\"reason\":\"\(reason)\"}")
            await f.ops.process()
            XCTAssertEqual(f.ops.consentStatus, reason.hasPrefix("POLICY") ? "policy_required" : "disabled")
            XCTAssertTrue(f.ops.selection)
            XCTAssertEqual(f.ops.status, "disabled")
            f.clock.advance(seconds: 30)
            await f.ops.process(force: true)
            XCTAssertEqual(f.signed.requests.count, 1)
            f.clock.advance(seconds: 320)
            f.ticket()
            f.signed.ok("/ops/default-consent", #"{"granted":true,"synced":true}"#)
            await f.ops.process(force: true)
            XCTAssertEqual(f.ops.status, "ready")
            XCTAssertFalse(f.signed.requests.contains { $0.url.hasSuffix("/ops/consent") })
        }
        let f = Fixture()
        f.ops.session(playerId: "101", token: f.client.token)
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        f.signed.offline = true
        await f.ops.process()
        await f.ops.process(force: true)
        f.clock.advance(seconds: 1)
        await f.ops.process()
        XCTAssertEqual(f.signed.requests.count, 1)
        f.clock.advance(seconds: 2)
        await f.ops.process()
        XCTAssertEqual(f.signed.requests.count, 2)
        XCTAssertEqual(f.ops.consentStatus, "grant_pending")
        XCTAssertTrue(f.signed.requests.allSatisfy { $0.url.hasSuffix("/ops/default-consent") })
    }

    @MainActor func testStalePolicyTriggersOneRefreshWhileDisabledAndLegacyDefaultsUseSafeEndpoint() async throws {
        let f = Fixture()
        let key = "np.ops." + NPSigner.sha256Hex(Data("10001\nhttp://localhost:1\n101".utf8))
        f.store.set(key, #"{"granted":true,"pending":true,"decided":false,"agreement":1,"file":"4D18283E-2370-46FF-8BE7-1D05D54D6692"}"#)
        f.ops.session(playerId: "101", token: f.client.token)
        var refreshes = 0
        f.ops.onPolicyStale = { refreshes += 1 }
        f.signed.ok("/ops/default-consent", #"{"enabled":false,"reason":"POLICY_STALE"}"#)
        await f.ops.process()
        await f.ops.process(force: true)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(f.ops.consentStatus, "policy_required")
        XCTAssertEqual(f.signed.requests.count, 1)
        let request = try XCTUnwrap(f.signed.requests.first)
        XCTAssertTrue(request.url.hasSuffix("/ops/default-consent"))
        XCTAssertEqual(body(request)["choiceSource"] as? String, "DEFAULT")
    }

    @MainActor func testPendingManualGrantCannotResurrectRemoteWithdrawal() async throws {
        for reason in ["WITHDRAWN", "UNCONFIRMED"] {
            let f = Fixture()
            f.ops.session(playerId: "101", token: f.client.token)
            XCTAssertTrue(f.ops.setConsent(true))
            let restored = f.make()
            restored.session(playerId: "101", token: f.client.token)
            f.signed.ok("/ops/default-consent", "{\"enabled\":false,\"reason\":\"\(reason)\"}")
            await restored.process()
            XCTAssertEqual(restored.consentStatus, "reconfirmation_required")
            XCTAssertTrue(restored.needsDecision)
            XCTAssertFalse(restored.selection)
            XCTAssertEqual(body(try XCTUnwrap(f.signed.requests.first))["choiceSource"] as? String, "RECHECK")
            XCTAssertEqual(f.signed.requests.count, 1)
            restored.applyPreferenceDefaults(requireExplicitConsent: false)
            await restored.process()
            XCTAssertEqual(f.signed.requests.count, 1)
            XCTAssertTrue(restored.setConsent(true))
            await restored.process()
            XCTAssertEqual(restored.status, "ready")
        }
    }

    @MainActor func testImplicitOpsGrantNeedsOnlinePlayerStartupAndPlatformConfirmation() async throws {
        let f = Fixture()
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        XCTAssertEqual(f.ops.consentStatus, "unavailable")
        f.consent.agreed = false
        f.ops.session(playerId: "101", token: f.client.token)
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        XCTAssertEqual(f.ops.consentStatus, "unset")
        f.consent.agreed = true
        f.ops.applyPreferenceDefaults(requireExplicitConsent: true)
        XCTAssertEqual(f.ops.consentStatus, "unset")
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        XCTAssertEqual(f.ops.consentStatus, "grant_pending")
        XCTAssertFalse(f.ops.allowsCheckout(playerId: "101"))
        f.signed.ok("/ops/default-consent", #"{"granted":true,"synced":true}"#)
        await f.ops.process()
        let request = try XCTUnwrap(f.signed.requests.first)
        XCTAssertTrue(request.url.hasSuffix("/ops/default-consent"))
        XCTAssertEqual(body(request)["policyVersion"] as? Int, 1)
        XCTAssertNil(body(request)["granted"])
        XCTAssertEqual(f.ops.status, "ready")
        XCTAssertTrue(f.ops.allowsCheckout(playerId: "101"))
        f.ops.applyPreferenceDefaults(requireExplicitConsent: true)
        XCTAssertEqual(f.ops.consentStatus, "policy_required")
        XCTAssertTrue(f.ops.needsDecision)
        XCTAssertFalse(f.ops.allowsCheckout(playerId: "101"))
        f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
        XCTAssertEqual(f.ops.consentStatus, "granted")
        XCTAssertFalse(f.ops.allowsCheckout(playerId: "101"))
        await f.ops.process()
        XCTAssertTrue(f.ops.allowsCheckout(playerId: "101"))
        XCTAssertFalse(f.signed.requests.contains { $0.url.hasSuffix("/ops/consent") })
    }

    @MainActor func testDefaultCannotOverrideRemoteWithdrawalOrRetryAsManualGrant() async {
        for manual in [false, true] {
            let f = Fixture()
            f.ops.session(playerId: "101", token: f.client.token)
            if manual {
                XCTAssertTrue(f.ops.setConsent(true))
            } else {
                f.ops.applyPreferenceDefaults(requireExplicitConsent: false)
            }
            let restored = f.make()
            restored.session(playerId: "101", token: f.client.token)
            restored.applyPreferenceDefaults(requireExplicitConsent: manual)
            // 旧服务无默认接口，不能退回到有覆盖能力的手动授权接口。
            await restored.process()
            XCTAssertEqual(restored.consentStatus, "incompatible")
            f.clock.advance(seconds: 10)
            await restored.process(force: true)
            XCTAssertEqual(f.signed.requests.count, 1)
            f.clock.advance(seconds: 1_000)
            f.signed.ok("/ops/default-consent", #"{"granted":false,"synced":true}"#)
            await restored.process()
            XCTAssertEqual(restored.consentStatus, manual ? "reconfirmation_required" : "revoked")
            restored.session(playerId: nil, token: nil)
            restored.session(playerId: "101", token: f.client.token)
            restored.applyPreferenceDefaults(requireExplicitConsent: false)
            XCTAssertEqual(restored.consentStatus, manual ? "reconfirmation_required" : "revoked")
            XCTAssertEqual(f.signed.requests.count, 2)
            XCTAssertTrue(f.signed.requests.allSatisfy { $0.url.hasSuffix("/ops/default-consent") })
            XCTAssertTrue(restored.setConsent(true))
            await restored.process()
            XCTAssertEqual(restored.consentStatus, "granted")
            XCTAssertTrue(f.signed.requests.contains { $0.url.hasSuffix("/ops/consent") })
        }
    }

    @MainActor func testRegionGatePausesCollectionButPermitsWithdrawal() async {
        let f = Fixture()
        var allowed = false
        let ops = NPOps(client: f.client, store: f.store, directory: f.root, upload: f.uploads, automatic: false,
                        allowsCollection: { allowed }, privacy: { true })
        ops.applyPurposePolicy(opsPolicy())
        ops.session(playerId: "101", token: f.client.token)
        ops.applyPreferenceDefaults(requireExplicitConsent: false)
        await ops.process()
        XCTAssertEqual(ops.status, "disabled")
        XCTAssertEqual(ops.consentStatus, "grant_pending")
        XCTAssertTrue(f.signed.requests.isEmpty)
        allowed = true
        f.signed.ok("/ops/default-consent", #"{"granted":true,"synced":true}"#)
        await ops.process()
        XCTAssertEqual(ops.status, "ready")
        allowed = false
        XCTAssertFalse(ops.allowsCheckout(playerId: "101"))
        XCTAssertTrue(ops.setConsent(false))
        f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
        await ops.process()
        XCTAssertEqual(ops.consentStatus, "revoked")
    }

    @MainActor func testWithdrawalOnAnotherDeviceCancelsInflightGrant() async {
        for confirmed in [false, true] {
            let f = Fixture()
            f.signed.ok("/ops/consent", confirmed
                ? #"{"granted":false,"synced":true}"#
                : #"{"granted":false,"synced":false,"withdrawalPending":true}"#)
            await f.authorize()
            XCTAssertEqual(f.ops.consentStatus, confirmed ? "revoked" : "revoke_pending")
            f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
            await f.ops.process()
            XCTAssertEqual(f.ops.consentStatus, "revoked")
            XCTAssertEqual(f.ops.status, "disabled")
            XCTAssertEqual(f.signed.requests.count, confirmed ? 1 : 2)
        }
    }

    @MainActor func testTrailingSlashWithdrawalOverridesAnOlderGrantAndMigratesOnce() async {
        let f = Fixture()
        await f.authorize()
        let key = "np.ops." + NPSigner.sha256Hex(Data("10001\nhttp://localhost:1/\n101".utf8))
        f.store.set(key, #"{"granted":false,"pending":true,"agreement":1,"file":"4D18283E-2370-46FF-8BE7-1D05D54D6692"}"#)
        f.ops = f.make()
        f.ops.session(playerId: "101", token: f.client.token)
        XCTAssertEqual(f.ops.consentStatus, "revoke_pending")
        XCTAssertNil(f.store.string(key))
        let blocked = await f.report("pending")
        XCTAssertEqual(blocked, "disabled")
        f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
        await f.ops.process()
        XCTAssertEqual(body(f.signed.requests.last!)["choiceSource"] as? String, "WITHDRAWN")
        f.ops = f.make()
        f.ops.session(playerId: "101", token: f.client.token)
        XCTAssertEqual(f.ops.consentStatus, "revoked")
    }

    @MainActor func testOldEmptyPolicyIsNotAnAcknowledgedWithdrawal() async {
        let f = Fixture()
        let key = "np.ops." + NPSigner.sha256Hex(Data("10001\nhttp://localhost:1\n101".utf8))
        f.store.set(key, #"{"granted":false,"pending":false,"agreement":1,"file":"4D18283E-2370-46FF-8BE7-1D05D54D6692"}"#)
        XCTAssertEqual(f.ops.consentStatus, "unavailable")
        f.ops.session(playerId: "101", token: f.client.token)
        XCTAssertEqual(f.ops.consentStatus, "unset")
        f.ops.session(playerId: nil, token: nil)
        f.ops.session(playerId: "101", token: f.client.token)
        XCTAssertEqual(f.ops.consentStatus, "unset")
        XCTAssertTrue(f.ops.setConsent(false))
        XCTAssertEqual(f.ops.consentStatus, "revoke_pending")
        // A stale grant acknowledgement must not clear the withdrawal.
        await f.ops.process()
        XCTAssertEqual(f.ops.consentStatus, "revoke_pending")
        f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
        f.clock.advance(seconds: 3)
        await f.ops.process()
        f.ops = f.make()
        f.ops.session(playerId: "101", token: f.client.token)
        XCTAssertEqual(f.ops.consentStatus, "revoked")
        XCTAssertEqual(f.signed.requests.count, 2)
    }

    @MainActor func testWithdrawLogoutRestartAndSwitchRetryOnlyForOriginalOwner() async throws {
        let f = Fixture()
        await f.authorize()
        XCTAssertEqual(f.ops.consentStatus, "granted")
        _ = await f.report("before")
        XCTAssertTrue(f.ops.setConsent(false))
        XCTAssertFalse(f.ops.setConsent(true))
        XCTAssertEqual(f.ops.consentStatus, "revoke_pending")
        f.ops.session(playerId: nil, token: nil)
        f.client.token = nil
        await f.ops.process(force: true)
        XCTAssertEqual(f.ops.consentStatus, "unavailable")
        f.client.token = "session-b"
        f.ops.session(playerId: "202", token: f.client.token)
        await f.ops.process(force: true)
        XCTAssertEqual(f.ops.consentStatus, "unset")
        XCTAssertEqual(f.signed.requests.count, 2)
        f.client.token = "session-a2"
        f.ops = f.make()
        f.ops.session(playerId: "101", token: f.client.token)
        f.ops.session(playerId: "202", token: "session-b")
        XCTAssertEqual(f.ops.consentStatus, "revoke_pending")
        let status = await f.report("blocked")
        XCTAssertEqual(status, "disabled")
        f.signed.offline = true
        await f.ops.process()
        XCTAssertEqual(f.ops.consentStatus, "revoke_pending")
        f.ops = f.make()
        f.ops.session(playerId: "101", token: f.client.token)
        f.signed.offline = false
        f.signed.ok("/ops/consent", #"{"granted":false,"synced":false}"#)
        await f.ops.process()
        XCTAssertFalse(f.ops.setConsent(true))
        XCTAssertTrue(f.ops.setConsent(false))
        XCTAssertEqual(f.ops.consentStatus, "revoke_pending")
        f.consent.agreed = false
        f.clock.advance(seconds: 3)
        f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
        await f.ops.process()
        f.ops = f.make()
        f.ops.session(playerId: "101", token: f.client.token)
        XCTAssertEqual(f.ops.consentStatus, "revoked")
        XCTAssertEqual(f.ops.status, "disabled")
        XCTAssertEqual(f.signed.requests.count, 5)
        for request in f.signed.requests.dropFirst(2) {
            XCTAssertTrue(request.url.hasSuffix("/ops/consent"))
            XCTAssertEqual(request.headers["X-NP-Token"], "session-a2")
            XCTAssertEqual(body(request)["granted"] as? Bool, false)
        }
        let key = "np.ops." + NPSigner.sha256Hex(Data("10001\nhttp://localhost:1\n101".utf8))
        let saved = try XCTUnwrap(f.store.string(key))
        for value in ["fixture-token", "session-a2", "session-b", "fixture-ticket"] {
            XCTAssertFalse(saved.contains(value))
        }
        f.consent.agreed = true
        f.signed.ok("/ops/consent", #"{"granted":true,"synced":true}"#)
        f.ticket(epoch: 90)
        XCTAssertTrue(f.ops.setConsent(true))
        XCTAssertEqual(f.ops.consentStatus, "grant_pending")
        await f.ops.process(force: true)
        XCTAssertEqual(f.ops.status, "ready")
        XCTAssertTrue(f.uploads.requests.isEmpty)
    }

    @MainActor func testOptInRequiresOnlineIdentityPrivacyAndServerSync() async {
        let f = Fixture()
        XCTAssertFalse(f.ops.setConsent(true))
        f.ops.session(playerId: "101", token: f.client.token)
        f.ops.setPlayable(true)
        f.ops.setForeground(true)
        await f.ops.process(force: true)
        XCTAssertTrue(f.signed.requests.isEmpty)
        f.consent.agreed = false
        XCTAssertFalse(f.ops.setConsent(true))
        f.consent.agreed = true
        f.signed.ok("/ops/consent", #"{"granted":true,"synced":false}"#)
        await f.authorize()
        XCTAssertEqual(f.ops.status, "pending")
        let status = await f.report("unsynced")
        XCTAssertEqual(status, "disabled")
        XCTAssertEqual(f.signed.requests.count, 1)
        XCTAssertTrue(f.uploads.requests.isEmpty)
        f.clock.advance(seconds: 3)
        f.signed.ok("/ops/consent", #"{"granted":true,"synced":true}"#)
        await f.ops.process(force: true)
        XCTAssertEqual(f.ops.status, "ready")
        XCTAssertEqual(f.uploads.requests.count, 1)
        XCTAssertEqual(f.signed.requests.first?.headers["X-NP-Token"], "fixture-token")
    }

    @MainActor func testDailyActiveUsesBeijingMidnightAndOnlyPlayableForeground() async throws {
        let f = Fixture()
        f.clock.time = 1_800_000_000_000 / 86_400_000 * 86_400_000 + 57_599_000
        f.ticket()
        await f.authorize()
        f.ops.setForeground(true)
        await f.ops.process(force: true)
        XCTAssertTrue(f.uploads.requests.isEmpty)
        f.ops.setPlayable(true)
        await f.ops.process(force: true)
        await f.ops.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 1)
        f.ops.setForeground(false)
        f.clock.advance(seconds: 2)
        await f.ops.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 1)
        f.ops.setForeground(true)
        await f.ops.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 2)
        let post = try XCTUnwrap(f.uploads.requests.last)
        let trace = try XCTUnwrap(post.headers["X-Trace-Id"])
        XCTAssertTrue(NPRequestTrace.valid(trace))
        XCTAssertEqual(post.headers, ["Authorization": "Bearer fixture-ticket", "Content-Type": "application/json", "X-Trace-Id": trace])
        XCTAssertEqual(events(post).first?.str("eventName"), "daily_active")
        XCTAssertEqual(events(post).first?["eventTime"] as? Int64, f.clock.time)
        let restarted = f.make()
        restarted.session(playerId: "101", token: f.client.token)
        restarted.setForeground(true)
        restarted.setPlayable(true)
        await restarted.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 2)
    }

    @MainActor func testDurableRetryRetainsOriginalIDAndTimeWithoutCredentials() async throws {
        let f = Fixture()
        await f.authorize()
        let recorded = f.clock.time
        let status = await f.report("evt-1")
        XCTAssertEqual(status, "queued")
        let files = try FileManager.default.contentsOfDirectory(at: f.root, includingPropertiesForKeys: nil)
        let text = try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8)
        XCTAssertFalse(text.contains("fixture-token"))
        XCTAssertFalse(text.contains("fixture-ticket"))
        f.uploads.offline = true
        await f.ops.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 1)
        f.uploads.offline = false
        await f.ops.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 1)
        f.clock.advance(seconds: 4)
        let recovered = f.make()
        recovered.session(playerId: "101", token: f.client.token)
        await recovered.process(force: true)
        await recovered.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 2)
        let row = try XCTUnwrap(events(f.uploads.requests[1]).first)
        XCTAssertEqual(row.str("eventId"), "evt-1")
        XCTAssertEqual(row.str("boardId"), "main")
        XCTAssertEqual(row["eventTime"] as? Int64, recorded)
        XCTAssertEqual((row["params"] as? JSON)?.str("visitId"), "evt-1")
    }

    @MainActor func testMixedAcknowledgementsAndMissingReceiptBackOff() async throws {
        let f = Fixture()
        await f.authorize()
        for n in 1...5 { _ = await f.report("event-\(n)") }
        f.uploads.on(f.batchPath) { receipts($0, status: ["accepted", "invalid", "retryable", "conflict", "duplicate"]) }
        await f.ops.process(force: true)
        f.clock.advance(seconds: 3)
        f.uploads.ok(f.batchPath, #"{"results":[]}"#)
        await f.ops.process(force: true)
        let retry = try XCTUnwrap(f.uploads.requests.last)
        XCTAssertEqual(events(retry).map { $0.str("eventId") }, ["event-3"])
        f.uploads.on(f.batchPath) { receipts($0) }
        f.clock.advance(seconds: 6)
        await f.ops.process(force: true)
        await f.ops.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 3)
    }

    @MainActor func testPendingQueueReturnsOnlyToTheVerifiedOriginalPlayer() async throws {
        for scenario in ["logout", "switch", "delete", "epoch", "environment", "revoke", "expired"] {
            let f = Fixture()
            await f.authorize()
            let when = f.clock.time
            let result = await f.report("short-visit")
            XCTAssertEqual(result, "queued")
            if scenario == "logout" { f.ops.session(playerId: nil, token: nil) }
            f.client.token = "second"
            f.ticket(player: "202")
            f.ops.session(playerId: "202", token: "second")
            XCTAssertTrue(f.ops.setConsent(true))
            await f.ops.process(force: true)
            XCTAssertEqual(f.ops.status, "ready")
            XCTAssertTrue(f.uploads.requests.isEmpty)
            if scenario == "delete" { f.ops.accountDeleted(playerId: "101") }
            f.client.token = "return-token"
            f.clock.advance(seconds: scenario == "expired" ? 72 * 3600 + 1 : 1)
            f.ticket(epoch: scenario == "epoch" ? 34 : 33, env: scenario == "environment" ? "PRODUCTION" : "SANDBOX")
            let returned = f.make()
            returned.session(playerId: "101", token: f.client.token)
            XCTAssertEqual(returned.status, scenario == "delete" ? "disabled" : "pending")
            if scenario == "revoke" {
                f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
                XCTAssertTrue(returned.setConsent(false))
            }
            await returned.process(force: true)
            if ["logout", "switch"].contains(scenario) {
                let item = try XCTUnwrap(events(try XCTUnwrap(f.uploads.requests.first)).first)
                XCTAssertEqual(item.str("eventId"), "short-visit")
                XCTAssertEqual(item["eventTime"] as? Int64, when)
            } else { XCTAssertTrue(f.uploads.requests.isEmpty, scenario) }
        }
    }

    @MainActor func testRevokeAndChangedRulesNeverForwardOldRows() async {
        for scenario in ["revoke", "epoch", "environment", "privacy", "disabled"] {
            let f = Fixture()
            await f.authorize()
            _ = await f.report("from-a")
            f.clock.advance(seconds: 115)
            f.ticket()
            switch scenario {
            case "revoke":
                f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
                XCTAssertTrue(f.ops.setConsent(false))
            case "epoch": f.ticket(epoch: 34)
            case "environment": f.ticket(env: "PRODUCTION")
            case "privacy":
                f.consent.version += 1
                f.ops.privacyChanged()
                XCTAssertFalse(f.ops.allowsCheckout(playerId: "101"))
            default: f.signed.ok("/ops/ticket", #"{"enabled":false}"#)
            }
            await f.ops.process(force: true)
            XCTAssertTrue(f.uploads.requests.isEmpty, scenario)
        }
    }

    @MainActor func testMismatchedTicketAndRedirectTargetsAreRejected() async {
        for option in 0...3 {
            let f = Fixture()
            switch option {
            case 0: f.ticket(platform: "android")
            case 1: f.ticket(game: "10002")
            case 2: f.ticket(source: "server")
            default: f.ticket(player: "202")
            }
            await f.authorize()
            let status = await f.report("invalid-owner")
            XCTAssertEqual(status, "disabled")
            XCTAssertTrue(f.uploads.requests.isEmpty)
        }
        let path = "/sdk/client/v1/ops/events/batch"
        XCTAssertTrue(NPOps.validURL("https://collector.example" + path))
        for candidate in ["http://collector.example" + path, "https://user@collector.example" + path,
                          "https://collector.example" + path + "?x=1", "https://collector.example/other",
                          "https://collector.example" + path + "#fragment"] { XCTAssertFalse(NPOps.validURL(candidate)) }
    }

    @MainActor func testQueueBoundsReservedEventsAndExpiration() async {
        let f = Fixture()
        await f.authorize()
        for name in ["checkout_start","purchase_granted","daily_active","pay_success","refund"] {
            let state = await f.ops.report(name, params: [:])
            XCTAssertEqual(state, "invalid")
        }
        let rejected = await f.ops.report("custom_level", params: ["items": Array(repeating: 0, count: 51)])
        XCTAssertEqual(rejected, "invalid")
        let unknown = await f.ops.report("unknown", params: [:])
        XCTAssertEqual(unknown, "disabled")
        for i in 1...22 { _ = await f.report("event-\(i)") }
        await f.ops.process()
        XCTAssertEqual(f.uploads.requests.map { events($0).count }, [20, 2])
        _ = await f.report("expired")
        f.clock.advance(seconds: 72 * 3600 + 1)
        f.ticket()
        await f.ops.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 2)
    }

    @MainActor func testIdleSessionRevalidatesWithinFiveMinutesAndStopsIfRevoked() async {
        let f = Fixture()
        await f.authorize()
        f.ops.setForeground(true)
        for _ in 0..<239 {
            f.clock.advance(seconds: 1)
            await f.ops.process()
        }
        XCTAssertEqual(f.signed.requests.filter { $0.url.hasSuffix("/ops/ticket") }.count, 1)
        XCTAssertTrue(f.uploads.requests.isEmpty)
        f.clock.advance(seconds: 61)
        f.signed.ok("/ops/ticket", #"{"enabled":false}"#)
        await f.ops.process()
        XCTAssertEqual(f.signed.requests.filter { $0.url.hasSuffix("/ops/ticket") }.count, 2)
        XCTAssertEqual(f.ops.status, "disabled")
        let state = await f.report("off")
        XCTAssertEqual(state, "disabled")
        XCTAssertTrue(f.uploads.requests.isEmpty)
    }

    @MainActor func testFirstEventAfterIdleNeedsFreshTicketAndTheSameScope() async throws {
        for mode in ["same","epoch","environment","revoked"] {
            let f = Fixture()
            await f.authorize()
            f.ops.setForeground(true)
            f.clock.advance(seconds: 150)
            await f.ops.process()
            XCTAssertEqual(f.signed.requests.filter { $0.url.hasSuffix("/ops/ticket") }.count, 1)
            let state = await f.report("first")
            XCTAssertEqual(state, "queued")
            switch mode {
            case "epoch": f.ticket(epoch: 34)
            case "environment": f.ticket(env: "PRODUCTION")
            case "revoked": f.signed.ok("/ops/ticket", #"{"enabled":false}"#)
            default: f.ticket()
            }
            await f.ops.process(force: true)
            XCTAssertEqual(f.signed.requests.filter { $0.url.hasSuffix("/ops/ticket") }.count, 2)
            if mode == "same" {
                XCTAssertEqual(f.uploads.requests.count, 1)
                XCTAssertEqual(events(try XCTUnwrap(f.uploads.requests.first)).first?.str("eventId"), "first")
            } else {
                XCTAssertTrue(f.uploads.requests.isEmpty, mode)
            }
        }
    }

    @MainActor func testOfflineVerifiedDayRetainsPlayableTimeAndRevalidatesBeforeUpload() async throws {
        let f = Fixture()
        f.clock.time = 1_800_000_000_000 / 86_400_000 * 86_400_000 + 57_450_000
        f.ticket()
        await f.authorize()
        f.ops.setForeground(true)
        f.ops.setPlayable(true)
        await f.ops.process()
        XCTAssertEqual(f.uploads.requests.count, 1)
        f.signed.offline = true
        f.clock.advance(seconds: 151)
        let played = f.clock.time
        await f.ops.process()
        XCTAssertEqual(f.uploads.requests.count, 1)
        f.ops.setPlayable(false)
        let state = await f.report("offline")
        XCTAssertEqual(state, "queued")
        f.signed.offline = false
        f.clock.advance(seconds: 3)
        f.ticket()
        await f.ops.process(force: true)
        f.ops.setPlayable(true)
        await f.ops.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 2)
        let sent = events(try XCTUnwrap(f.uploads.requests.last))
        XCTAssertEqual(sent.map { $0.str("eventName") }, ["daily_active", "board_enter"])
        XCTAssertEqual(sent.first?["eventTime"] as? Int64, played)
        XCTAssertEqual(sent.last?.str("eventId"), "offline")
        f.clock.advance(seconds: 600)
        f.ops.setForeground(false)
        let before = f.signed.requests.count
        await f.ops.process(force: true)
        XCTAssertEqual(f.signed.requests.count, before)
    }

    @MainActor func testPermittedCustomEventsSurviveVersionChangeForServerValidation() async throws {
        let f = Fixture()
        await f.authorize()
        _ = await f.report("builtin")
        _ = await f.ops.report("custom_level", params: ["level": 1], eventId: "custom-old")
        f.clock.advance(seconds: 115)
        f.ticket(version: 8)
        await f.ops.process(force: true)
        let post = try XCTUnwrap(f.uploads.requests.first)
        XCTAssertEqual(events(post).map { $0.str("eventId") }, ["builtin", "custom-old"])
        XCTAssertEqual(f.ops.droppedOnConfigChange, 0)
    }

    @MainActor func testAppendsDuringUploadSurviveReceiptCommit() async throws {
        let f = Fixture()
        let network = SuspendedUpload()
        let ops = f.make(network)
        await f.authorize(ops)
        _ = await ops.report("custom_level", params: ["level": 1], eventId: "first")
        let task = Task { await ops.process(force: true) }
        await network.wait()
        _ = await ops.report("custom_level", params: ["level": 2], eventId: "after")
        await network.finish()
        await task.value
        let delivered = await network.received
        XCTAssertEqual(delivered, ["first","after"])
    }

    @MainActor func testOrderContextContainsOnlySupportedKeysAndCheckoutUsesSignedPath() async throws {
        let f = Fixture()
        let p = NPPurchaseRequest(productCode: "gems", opsContext: ["entryScene": "shop", "viewId": "v1", "extra": "ignored"])
        let encoded = p.toJSON(payChannel: NPPayChannel.apple)
        XCTAssertEqual(encoded["opsContext"] as? [String: String], ["entryScene":"shop", "viewId":"v1"])
        XCTAssertNil(NPOps.checkoutContext(["entryScene":"energy_low"]))
        XCTAssertNil(NPOps.checkoutContext(["entryScene":"other"]))
        await f.authorize()
        f.ops.checkoutStarted(playerId: "202", orderId: "900")
        f.ops.checkoutStarted(playerId: "101", orderId: "901")
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 5_000_000)
            await f.ops.process(force: true)
            if f.signed.requests.contains(where: { $0.url.hasSuffix("/ops/checkout-start") }) { break }
        }
        let starts = f.signed.requests.filter { $0.url.hasSuffix("/ops/checkout-start") }
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(body(try XCTUnwrap(starts.first)).str("orderId"), "901")
        XCTAssertTrue(f.uploads.requests.isEmpty)
    }

    @MainActor func testFirstActivityUsesIssueTimeNotEarlierConsentRequest() async throws {
        let f = Fixture()
        f.ticket(timeDelta: 2400)
        f.ops.session(playerId: "101", token: f.client.token)
        f.ops.setForeground(true)
        f.ops.setPlayable(true)
        XCTAssertTrue(f.ops.setConsent(true))
        await f.ops.process(force: true)
        let first = try XCTUnwrap(f.uploads.requests.first)
        XCTAssertEqual(events(first).first?["eventTime"] as? Int64, f.clock.time + 2400)
    }

    @MainActor func testLateCompletionAfterWithdrawalCannotConsumeNewConsentGeneration() async throws {
        let f = Fixture()
        let network = SuspendedUpload()
        let ops = f.make(network)
        await f.authorize(ops)
        _ = await ops.report("custom_level", params: ["level": 1], eventId: "stale")
        let task = Task { await ops.process(force: true) }
        await network.wait()
        XCTAssertTrue(ops.setConsent(false))
        XCTAssertEqual(ops.status, "disabled")
        let disabled = await ops.report("custom_level", params: ["level": 3], eventId: "withdrawn")
        XCTAssertEqual(disabled, "disabled")
        await network.finish()
        await task.value
        f.signed.ok("/ops/consent", #"{"granted":false,"synced":true}"#)
        await ops.process()
        f.signed.ok("/ops/consent", #"{"granted":true,"synced":true}"#)
        f.ticket(epoch: 89)
        XCTAssertTrue(ops.setConsent(true))
        await ops.process()
        let ready = await ops.report("custom_level", params: ["level": 2], eventId: "fresh")
        XCTAssertEqual(ready, "queued")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: f.root, includingPropertiesForKeys: nil).first)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("fresh"))
        XCTAssertFalse(text.contains("stale"))
    }

    @MainActor func testUnauthorizedResponseRenewsTicketAndPreservesEvent() async throws {
        let f = Fixture()
        await f.authorize()
        _ = await f.report("retry")
        f.uploads.on(f.batchPath) { _ in NPHTTPResponse(status: 401, body: Data()) }
        await f.ops.process(force: true)
        f.clock.advance(seconds: 3)
        f.ticket()
        f.uploads.on(f.batchPath) { receipts($0) }
        await f.ops.process(force: true)
        XCTAssertEqual(f.signed.requests.filter { $0.url.hasSuffix("/ops/ticket") }.count, 2)
        XCTAssertEqual(f.uploads.requests.count, 2)
        XCTAssertEqual(events(try XCTUnwrap(f.uploads.requests.last)).first?.str("eventId"), "retry")
    }

    func testFieldContractsRejectUnboundedOrUnrelatedValuesBeforePersistence() {
        let item: JSON = ["itemId": "gem", "level": 2, "qty": 1]
        let params: JSON = ["orderInstanceId":"o1", "spentItems":[item], "rewards":[["resourceId":"energy","qty":60]]]
        XCTAssertTrue(NPOpsSchema.valid("order_delivered", params:params, board:"main"))
        XCTAssertFalse(NPOpsSchema.valid("order_delivered", params:params, board:nil))
        XCTAssertFalse(NPOpsSchema.valid("order_delivered", params:params.merging(["receipt":"redacted"]) { _,v in v }, board:"main"))
        XCTAssertFalse(NPOpsSchema.valid("order_delivered", params:params.merging(["spentItems":Array(repeating:item,count:51)]) { _,v in v }, board:"main"))
        XCTAssertTrue(NPOpsSchema.valid("custom_level", params:["ok":true, "level":1, "state":"open"], board:nil))
        XCTAssertFalse(NPOpsSchema.valid("custom_level", params:["value":"arbitrary free text"], board:nil))
        XCTAssertFalse(NPOpsSchema.valid("custom_level", params:["level":Int64(Int32.max)+1], board:nil))
    }

    func testGameplayConditionsBeforePersistence() {
        func valid(_ name: String, _ row: JSON) -> Bool {
            NPOpsSchema.valid(name, params: row, board: name == "offer_view" ? nil : "main")
        }
        var closed: JSON = ["orderInstanceId":"o","reason":"expire"]
        XCTAssertFalse(valid("order_closed", closed))
        closed["missingItems"] = [JSON]()
        XCTAssertTrue(valid("order_closed", closed))
        closed["reason"] = "bad"
        XCTAssertFalse(valid("order_closed", closed))
        var block: JSON = ["blockId":"b","generatorId":"g","reason":"energy_low","energy":1,"freeSlots":0]
        XCTAssertFalse(valid("produce_blocked", block))
        block["missingEnergy"] = 1
        XCTAssertTrue(valid("produce_blocked", block))
        block["cooldownLeftS"] = 1
        XCTAssertFalse(valid("produce_blocked", block))
        block["reason"] = "cooldown"
        block["missingEnergy"] = nil
        XCTAssertTrue(valid("produce_blocked", block))
        block["cooldownLeftS"] = 0
        XCTAssertFalse(valid("produce_blocked", block))
        var energy: JSON = ["flowId":"f","reason":"produce","delta":-1,"balanceBefore":2,"balanceAfter":1]
        XCTAssertFalse(valid("energy_change", energy))
        energy["refId"] = "p"
        XCTAssertTrue(valid("energy_change", energy))
        energy["balanceAfter"] = 2
        XCTAssertFalse(valid("energy_change", energy))
        energy["delta"] = 0
        XCTAssertFalse(valid("energy_change", energy))
        energy["delta"] = Int64.min
        XCTAssertFalse(valid("energy_change", energy))
        XCTAssertFalse(valid("board_space_restored", ["fullId":"f","action":"merge","freeSlotsAfter":0]))
        XCTAssertFalse(valid("order_ready", ["orderInstanceId":"o","readySource":"unknown"]))
        let item: JSON = ["itemId":"x","level":1,"qty":1]
        let reward: JSON = ["resourceId":"r","qty":Int64.max]
        XCTAssertFalse(valid("order_delivered", ["orderInstanceId":"o","spentItems":[item],"rewards":[reward,reward]]))
        for code in ["_product",".p","-a","a:4",String(repeating:"a",count:128),String(repeating:"_",count:64)] {
            XCTAssertTrue(valid("offer_view", ["viewId":"v","entryScene":"shop","productId":code]))
            XCTAssertFalse(valid("offer_view", ["viewId":"v","entryScene":"energy_low","productId":code]))
        }
        for code in ["_.:p"," ",String(repeating:"_",count:65),String(repeating:"a",count:129)] {
            XCTAssertFalse(valid("offer_view", ["viewId":"v","entryScene":"shop","productId":code]))
        }
    }

    @MainActor func testDetachedQueueExpirationLeavesUnrelatedFilesAlone() async throws {
        let f = Fixture()
        await f.authorize()
        _ = await f.report("expiring")
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: f.root, includingPropertiesForKeys: nil).first)
        let other = f.root.appendingPathComponent("unrelated.q")
        try Data().write(to: other)
        let queue = NPOpsJournal(directory: f.root)
        queue.pruneExpired(now: Date().addingTimeInterval(73 * 3600))
        _ = try await queue.batch(UUID(), now: f.clock.time, version: 5, enabled: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    @MainActor func testOfflineRestartKeepsExact72HourBoundaryAndNewerEventsOnly() async throws {
        let f = Fixture()
        await f.authorize()
        let start = f.clock.time
        for (index, id) in ["expired", "boundary", "recent"].enumerated() {
            f.clock.time = start + Int64(index)
            let state = await f.report(id)
            XCTAssertEqual(state, "queued")
        }
        f.uploads.offline = true
        await f.ops.process(force: true)
        let original = events(try XCTUnwrap(f.uploads.requests.first))
        XCTAssertEqual(original.count, 3)

        f.clock.time = start + 1 + 72 * 3_600_000
        f.ticket()
        f.uploads.offline = false
        let restored = f.make()
        restored.session(playerId: "101", token: f.client.token)
        await restored.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 2)
        let replay = events(try XCTUnwrap(f.uploads.requests.last))
        XCTAssertEqual(replay.map { $0.str("eventId") }, ["boundary", "recent"])
        let originalTimes = try original.dropFirst().map { try XCTUnwrap($0["eventTime"] as? Int64) }
        let replayTimes = try replay.map { try XCTUnwrap($0["eventTime"] as? Int64) }
        XCTAssertEqual(replayTimes, originalTimes)
        XCTAssertEqual(restored.droppedOnConfigChange, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.root.path).isEmpty)
        let again = f.make()
        again.session(playerId: "101", token: f.client.token)
        await again.process(force: true)
        XCTAssertEqual(f.uploads.requests.count, 2)
    }

    func testFullJournalReclaimsOnlyAcknowledgedBytesAndDrainsAcrossSegments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now: Int64 = 1_800_000_000_000
        let limit = 18 * 8192
        let id = UUID()
        let queue = NPOpsJournal(directory: root, limit: limit)
        let enabled: Set<String> = ["daily_active"]
        func append(_ index: Int, extra: Int = 0, expected: String = "queued") async {
            // Pad valid JSON to an 8 KiB persisted line, including the version prefix and LF.
            let row = #"{"eventId":"item-\#(index)","eventTime":\#(now),"eventName":"daily_active","params":{}}"#
            let bytes = Data(row.padding(toLength: 8189 + extra, withPad: " ", startingAt: 0).utf8)
            let state = await withCheckedContinuation { done in
                queue.append(bytes, to: id, version: 1) { done.resume(returning: $0) }
            }
            XCTAssertEqual(state, expected)
        }
        func sizes() throws -> [Int] {
            let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
            return try files.sorted { $0.lastPathComponent < $1.lastPathComponent }.map {
                try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            }
        }
        for i in 0..<18 { await append(i) }
        await append(18, expected: "full")
        XCTAssertEqual(try sizes(), [128 * 1024, 16 * 1024])
        let first = try await queue.batch(id, now: now, version: 1, enabled: enabled)
        XCTAssertEqual(first.entries.map(\.id), (0...6).map { "item-\($0)" })
        let more = try await queue.commit(id, batch: first, finished: Set(1...6))
        XCTAssertTrue(more)
        XCTAssertEqual(try sizes().reduce(0, +), limit - 6 * 8192)
        for i in 18...22 { await append(i) }
        await append(23, extra: 1, expected: "full")
        await append(23)
        XCTAssertEqual(try sizes().reduce(0, +), limit)

        let restored = NPOpsJournal(directory: root, limit: limit)
        var received = [String]()
        while true {
            let batch = try await restored.batch(id, now: now, version: 1, enabled: enabled)
            guard (1...7).contains(batch.entries.count) else { return XCTFail("Unexpected replay batch size") }
            received.append(contentsOf: batch.entries.map(\.id))
            guard received.count <= 18 else { return XCTFail("Unconfirmed journal grew during drain") }
            let remaining = try await restored.commit(id, batch: batch, finished: Set(batch.entries.indices))
            if !remaining { break }
        }
        XCTAssertEqual(received, ["item-0"] + (7...23).map { "item-\($0)" })
        XCTAssertTrue(try sizes().isEmpty)
    }

    func testRestartingAfterATornWriteNeverJoinsTheNextEventToTheOldTail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let now: Int64 = 1_800_000_000_000
        func row(_ id: String) -> String {
            #"{"eventId":"\#(id)","eventTime":\#(now),"eventName":"daily_active","params":{}}"#
        }
        for intact in [false, true] {
            let id = UUID()
            let file = root.appendingPathComponent(id.uuidString + ".000000000001.q")
            // A crash can leave either a partial JSON object or a complete one without the final LF.
            let interrupted = intact ? row("tail") : String(row("tail").prefix(2))
            try Data("1|\(row("prior"))\n1|\(interrupted)".utf8).write(to: file)
            let restored = NPOpsJournal(directory: root)
            let state = await withCheckedContinuation { done in
                restored.append(Data(row("new").utf8), to: id, version: 1) { done.resume(returning: $0) }
            }
            XCTAssertEqual(state, "queued")
            var received = [String]()
            var more = true
            while more {
                let batch = try await restored.batch(id, now: now, version: 1, enabled: ["daily_active"])
                received.append(contentsOf: batch.entries.map(\.id))
                more = try await restored.commit(id, batch: batch, finished: Set(batch.entries.indices))
            }
            XCTAssertEqual(received, intact ? ["prior", "tail", "new"] : ["prior", "new"])
        }
    }

    func testJournalHasFixedDiskBudgetAndBoundedSegmentSizes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = NPOpsJournal(directory: root)
        let id = UUID()
        let payload = Data(repeating: 120, count: 8189)
        for index in 0...640 {
            let state = await withCheckedContinuation { done in
                queue.append(payload, to: id, version: 1) { done.resume(returning: $0) }
            }
            XCTAssertEqual(state, index < 640 ? "queued" : "full")
        }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
        let sizes = try files.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        XCTAssertEqual(sizes.reduce(0,+), 5 * 1024 * 1024)
        XCTAssertTrue(sizes.allSatisfy { $0 <= 128 * 1024 })
    }
}
