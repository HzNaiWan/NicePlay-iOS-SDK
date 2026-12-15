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
        return NPOps(client: client, store: store, directory: root, upload: transport ?? uploads, automatic: false,
                     agreementVersion: { agreement.version }, privacy: { agreement.agreed })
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
        XCTAssertEqual(post.headers, ["Authorization": "Bearer fixture-ticket", "Content-Type": "application/json"])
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

    @MainActor func testSwitchRevokeAndChangedRulesNeverForwardOldRows() async {
        for scenario in ["session", "revoke", "epoch", "environment", "privacy", "disabled"] {
            let f = Fixture()
            await f.authorize()
            _ = await f.report("from-a")
            f.clock.advance(seconds: 115)
            f.ticket()
            switch scenario {
            case "session":
                f.client.token = "second"
                f.ops.session(playerId: "202", token: "second")
                let status = await f.report("second")
                XCTAssertEqual(status, "disabled")
                f.client.token = "third"
                f.ops.session(playerId: "101", token: "third")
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

    @MainActor func testCompatibleBuiltInQueueSurvivesVersionChangeWithoutReplayingCustomSchema() async throws {
        let f = Fixture()
        await f.authorize()
        _ = await f.report("builtin")
        _ = await f.ops.report("custom_level", params: ["level": 1], eventId: "custom-old")
        f.clock.advance(seconds: 115)
        f.ticket(version: 8)
        await f.ops.process(force: true)
        let post = try XCTUnwrap(f.uploads.requests.first)
        XCTAssertEqual(events(post).map { $0.str("eventId") }, ["builtin"])
        XCTAssertEqual(f.ops.droppedOnConfigChange, 1)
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
