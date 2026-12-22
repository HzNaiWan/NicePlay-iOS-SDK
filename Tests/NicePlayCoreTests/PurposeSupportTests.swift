import XCTest
import Foundation
@testable import NicePlayCore

final class PurposeSupportTests: XCTestCase {
    func testMalformedStoreDataDoesNotClearEntitlementsOrBecomeAnEmptyShop() async throws {
        let transport = FakeTransport()
        let api = newAPI(transport)
        api.client.token = "fixture-session"
        for json in ["null", "{}", "[null]", "[1]", "[\"unlock\", \" \"]"] {
            transport.ok("/pay/entitlements", json)
            let error = await npError { _ = try await api.entitlements() }
            XCTAssertEqual(error?.code, NPErrorCode.badResponse)
            XCTAssertEqual(api.client.support.latest?.stage, "STORE_PRODUCTS")
            XCTAssertEqual(api.client.support.latest?.traceId, transport.requests.last?.headers["X-Trace-Id"])
        }
        for json in ["null", "{}", "[null]", "[{}]", "[{\"productCode\":\" \"}]", "[{\"productCode\":1}]"] {
            transport.ok("/pay/products", json)
            let error = await npError { _ = try await api.products() }
            XCTAssertEqual(error?.code, NPErrorCode.badResponse)
        }
        transport.ok("/pay/entitlements", "[]")
        transport.ok("/pay/products", "[]")
        let entitlements = try await api.entitlements()
        let products = try await api.products()
        XCTAssertTrue(entitlements.isEmpty && products.isEmpty)
    }

    func testChangingRemoveAdsBindingReevaluatesCurrentOwnership() {
        let owned: Set<String> = ["B"]
        XCTAssertEqual(NPAdsConfig(json: ["removeAdsProductCode":"A"]).removalStatus(owned: owned), false)
        XCTAssertEqual(NPAdsConfig(json: ["removeAdsProductCode":"B"]).removalStatus(owned: owned), true)
        XCTAssertNil(NPAdsConfig(json: ["removeAdsProductCode":"B"]).removalStatus(owned: nil))
        XCTAssertNil(NPAdsConfig(json: nil).removalStatus(owned: owned))
    }

    private func config(_ mode: String = "DEFAULT_ON", region: String = "HK", version: Int = 3, ttl: Int = 3_600) -> JSON {
        ["version": version, "ttlSeconds": ttl, "region": region,
         "firebase": mode, "adjust": mode, "diagnostics": mode, "ops": mode]
    }

    func testOnlyFreshCompletePolicyFromKnownRegionCanSupplyDefaults() throws {
        let now: Int64 = 1_800_000_000_000
        let valid = try XCTUnwrap(NPPurposePolicy(online: config(ttl: 1), requireExplicitConsent: false, now: now))
        for field in NPDataPurpose.allCases {
            XCTAssertTrue(valid.permits(field, choice: nil, at: now))
            XCTAssertFalse(valid.permits(field, choice: false, at: now))
            XCTAssertFalse(valid.permits(field, choice: true, at: now - 1))
            XCTAssertFalse(valid.permits(field, choice: nil, at: now + 1_000))
        }
        for (key, invalid) in [("version", false), ("ttlSeconds", 86_401), ("ttlSeconds", 0),
                               ("region", "zh-CN"), ("ops", "default_on"), ("diagnostics", NSNull())] as [(String, Any)] {
            var candidate = config()
            candidate[key] = invalid
            XCTAssertNil(NPPurposePolicy(online: candidate, requireExplicitConsent: false))
        }
        var missing = config()
        missing.removeValue(forKey: "firebase")
        XCTAssertNil(NPPurposePolicy(online: missing, requireExplicitConsent: false))
        for region in ["UNKNOWN", "HK"] {
            let strict = try XCTUnwrap(NPPurposePolicy(online: config(region: region), requireExplicitConsent: region == "HK"))
            XCTAssertEqual(strict.rule(.firebase), .ask)
            XCTAssertFalse(strict.permits(.ops, choice: nil))
            XCTAssertTrue(strict.permits(.ops, choice: true))
        }
        let off = try XCTUnwrap(NPPurposePolicy(online: config("OFF"), requireExplicitConsent: true))
        XCTAssertFalse(off.permits(.firebase, choice: true))
    }

    func testRefreshConflictHonorsCooldownOnForegroundAndPassiveAdsKeepPurchaseId() throws {
        let policy = try XCTUnwrap(NPPurposePolicy(online: config(ttl: 900), requireExplicitConsent: false))
        var cooldown = NPPurposeRefreshCooldown()
        XCTAssertNil(cooldown.remaining(uptime: 5))
        XCTAssertEqual(cooldown.rejected(policy, uptime: 10), 2)
        XCTAssertEqual(cooldown.remaining(uptime: 11.99), 1)
        XCTAssertNil(cooldown.remaining(uptime: 12))
        XCTAssertEqual(cooldown.rejected(policy, uptime: 13), 900)
        XCTAssertEqual(cooldown.remaining(uptime: 200), 713)
        XCTAssertNil(cooldown.remaining(uptime: 913))
        XCTAssertEqual(cooldown.rejected(policy, uptime: 914), 2)
        let support = NPSupport()
        let info = support.record(.storeQuery, code: .noPrice)
        support.record(.ads, code: .appIdMismatch)
        XCTAssertEqual(support.latest, info)
        support.clear()
        support.record(.ads, code: .appIdMismatch)
        XCTAssertEqual(support.latest?.stage, "ADS_CONFIG")
    }

    func testDeniedPurposeSurvivesAgreementChangeAnotherFieldEditAndDefaultRegion() throws {
        let db = NPMemoryStore()
        let store = NPPreferenceStore(store: db, requireExplicitConsent: false)
        let automatic = try XCTUnwrap(NPPurposePolicy(online: config(), requireExplicitConsent: false))
        let ask = try XCTUnwrap(NPPurposePolicy(online: config("ASK", version: 4), requireExplicitConsent: false))
        let paused = try XCTUnwrap(NPPurposePolicy(online: config("OFF", version: 5), requireExplicitConsent: false))
        func choices(_ policy: NPPurposePolicy?, _ version: Int = 1) -> NPPreferenceResolution {
            store.resolve(player: "A", version: version, policy: policy, ops: false)
        }
        XCTAssertFalse(choices(nil).value.firebase)
        XCTAssertTrue(choices(automatic).permits(.firebase, policy: automatic))
        XCTAssertFalse(store.hasRecord(player: "A"))
        let key = "np.preferences." + NPSigner.sha256Hex(Data("A".utf8))
        let automaticEvidence = try XCTUnwrap(db.string(key + ".defaults"))
        XCTAssertTrue(automaticEvidence.contains("DEFAULT"))
        XCTAssertFalse(automaticEvidence.contains("EXPLICIT"))
        var selection = choices(automatic).value
        selection.adjust = false
        XCTAssertTrue(store.saveDecisions(selection, player: "A", version: 1, policy: automatic, fields: [.adjust]))
        XCTAssertEqual(choices(ask, 2).ask, [.firebase, .diagnostics])
        XCTAssertFalse(choices(ask, 2).permits(.firebase, policy: ask))
        XCTAssertTrue(store.saveDecisions(selection, player: "A", version: 2, policy: ask, fields: [.firebase]))
        XCTAssertEqual(choices(ask, 2).ask, [.diagnostics])
        XCTAssertFalse(choices(paused, 2).permits(.firebase, policy: paused))
        XCTAssertTrue(choices(ask, 2).permits(.firebase, policy: ask))
        XCTAssertFalse(choices(automatic, 2).value.adjust)
        let next = try XCTUnwrap(NPPurposePolicy(online: config("ASK", version: 6), requireExplicitConsent: false))
        XCTAssertEqual(choices(next, 2).ask, [.firebase, .diagnostics])
        XCTAssertFalse(choices(next, 2).permits(.firebase, policy: next))
        let anotherRegion = try XCTUnwrap(NPPurposePolicy(online: config("ASK", region: "DE", version: 4),
                                                          requireExplicitConsent: false))
        XCTAssertTrue(choices(anotherRegion, 2).permits(.firebase, policy: anotherRegion))
        XCTAssertTrue(store.resolve(player: "B", version: 2, policy: automatic, ops: false).value.adjust)
        let saved = try XCTUnwrap(db.string("np.preferences." + NPSigner.sha256Hex(Data("A".utf8))))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(saved.utf8)) as? JSON)
        let history = try XCTUnwrap(json["history"] as? [JSON])
        XCTAssertEqual(history.map { $0["source"] as? String }, ["WITHDRAWN", "EXPLICIT"])
        XCTAssertEqual(history.map { $0["purposeVersion"] as? Int }, [3, 4])
        XCTAssertEqual(history.map { $0["agreementVersion"] as? Int }, [1, 2])
        XCTAssertTrue(history.allSatisfy { ($0["timeMs"] as? Int64 ?? 0) > 0 })
        store.delete(player: "A")
        XCTAssertNil(db.string(key))
        XCTAssertNil(db.string(key + ".defaults"))
    }

    func testUnprovenLegacyGrantIsNotExplicitAndDecliningUnchangedOffPersists() throws {
        let db = NPMemoryStore()
        let store = NPPreferenceStore(store: db, requireExplicitConsent: false)
        let key = "np.preferences." + NPSigner.sha256Hex(Data("a".utf8))
        db.set(key, #"{"version":1,"firebase":true,"adjust":false}"#)
        let policy = try XCTUnwrap(NPPurposePolicy(online: config("ASK"), requireExplicitConsent: false))
        let needs = store.resolve(player: "a", version: 1, policy: policy, ops: false)
        XCTAssertFalse(needs.value.firebase)
        XCTAssertEqual(needs.ask, [.firebase, .diagnostics])
        XCTAssertTrue(store.saveDecisions(needs.value, player: "a", version: 1, policy: policy, fields: needs.ask))
        let automatic = try XCTUnwrap(NPPurposePolicy(online: config(), requireExplicitConsent: false))
        let choices = store.resolve(player: "a", version: 2, policy: automatic, ops: false)
        XCTAssertEqual(choices.value, NPPrivacyPreferences(requireExplicitConsent: true))
        XCTAssertFalse(try XCTUnwrap(db.string(key)).contains("EXPLICIT"))
    }

    func testTargetedRequestCorrelationOmitsQueryAndPrivateMessageAndAvoidsLogRecursion() async throws {
        let f = FakeTransport()
        let api = newAPI(f)
        api.client.token = "private-token"
        var logs = [(String, String)]()
        api.client.requestLog = { logs.append(($0, $1)) }
        f.on("/pay/order/status") { _ in
            NPHTTPResponse(status: 200, body: Data(#"{"code":2210,"message":"sensitive text"}"#.utf8))
        }
        _ = try? await api.orderStatus(orderId: "private-order")
        _ = try? await api.logPolicy()
        XCTAssertEqual(logs.count, 1)
        XCTAssertEqual(logs.first?.1, f.requests.first?.headers["X-Trace-Id"])
        XCTAssertEqual(logs.first?.0, "API GET /pay/order/status failed: 2210")
    }

    func testStartupTraceAndRetryHaveDistinctIdsAndNoRawFailureText() async throws {
        let f = FakeTransport()
        var cfg = NPConfig(baseURL: "http://localhost:1", appId: "10001", appKey: "test")
        cfg.appVersion = "2.3.456"
        let client = NPClient(config: cfg, transport: f)
        let trace = NPRequestTrace()
        f.fail("/init", 2003)
        _ = try? await NPAPI(client: client).initConfig(trace: trace)
        XCTAssertEqual(f.requests.count, 2)
        let ids = f.requests.compactMap { $0.headers["X-Trace-Id"] }
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertTrue(ids.allSatisfy { NPRequestTrace.valid($0) })
        XCTAssertEqual(ids.last, trace.id)
        XCTAssertEqual(f.requests.first?.headers["X-NP-AppVersion"], "2.3.456")
        XCTAssertEqual(client.support.latest?.traceId, trace.id)
        XCTAssertEqual(client.support.latest?.stage, "INIT")
        XCTAssertEqual(client.support.latest?.code, "SDK_2003")
        await client.flushStartupDiagnostic()
        XCTAssertEqual(f.requests.count, 2)
    }

    func testSupportIsShortLivedAndPriceReasonsAreBounded() {
        let clock = FakeClock()
        let support = NPSupport(clock: clock.clock)
        let invalid = support.record(.login, code: .sdk(-5), traceId: "not-a-trace", requested: -100, priced: Int.max)
        XCTAssertTrue(NPRequestTrace.valid(invalid.traceId))
        XCTAssertEqual(invalid.priced, 0)
        let trace = NPClient.randomHex(8)
        let entry = support.storeResult(traceId: trace, requested: 4, priced: 0, configured: 4)
        XCTAssertEqual(entry.summary, "STORE_QUERY code=NO_PRICE requested=4 priced=0 retryable=true")
        XCTAssertEqual(entry.traceId, trace)
        XCTAssertEqual(support.storeResult(traceId: trace, requested: 4, priced: 2, configured: 4).code, "PARTIAL")
        XCTAssertEqual(support.storeResult(traceId: trace, requested: 4, priced: 0, configured: 0).code, "MISSING_ID")
        XCTAssertEqual(support.latest?.stage, "STORE_PRODUCTS")
        XCTAssertEqual(support.storeResult(traceId: trace, requested: 0, priced: 0, configured: 0).code, "NO_PRODUCTS")
        XCTAssertEqual(support.latest?.stage, "STORE_PRODUCTS")
        XCTAssertEqual(support.latest?.storeSummary, "STORE_QUERY code=NO_PRODUCTS requested=0 priced=0 retryable=false")
        for (value, expected) in [(-1009,"OFFLINE"),(-1001,"TIMEOUT"),(-1005,"NETWORK"),(3,"BILLING_3"),(10001,"UNKNOWN")] {
            let issue = support.storeResult(traceId: trace, requested: 4, priced: 0, configured: 4, error: value)
            XCTAssertEqual(issue.storeSummary, "STORE_QUERY code=\(expected) requested=4 priced=0 retryable=true")
        }
        XCTAssertEqual(NPSupportCode.appIdMismatch.value, "ADMOB_ID_MISMATCH")
        XCTAssertEqual(NPSupportCode.missingForcedAds.value, "MISSING_FORCED_PLACEMENT")
        XCTAssertEqual(support.storeResult(traceId: trace, requested: 4, priced: 0, configured: 4, error: 3).code, "BILLING_3")
        XCTAssertEqual(support.storeResult(traceId: trace, requested: 4, priced: 4, configured: 4).code, "OK")
        clock.advance(seconds: 1_800)
        XCTAssertNil(support.latest)
    }

    func testStartupFailureOnlyOnceWithSameActiveOwnerAndPolicyWithoutIdentifiers() async throws {
        for scenario in ["ok", "first", "expired", "different", "version", "withdraw", "after", "paused", "sameAgain",
                         "offlineToUnknown", "viaOtherRegion", "diagnosticsOff", "otherRuleChanged", "invalidResponse"] {
            let f = FakeTransport()
            let clock = FakeClock()
            let api = newAPI(f, clock: clock.clock)
            let client = api.client
            client.token = "private-session"
            client.deviceId = "private-device"
            func grant(player: String = "A", version: Int = 3) throws {
                let policy = try XCTUnwrap(NPPurposePolicy(online: config(version: version), requireExplicitConsent: false, now: clock.time))
                client.startupDiagnostics.authorize(player: player, policy: policy, explicit: true)
            }
            if !["first", "after"].contains(scenario) { try grant() }
            f.offline = true
            _ = try? await api.loginToken()
            let failure = try XCTUnwrap(client.support.latest)
            XCTAssertEqual(failure.stage, "LOGIN")
            XCTAssertEqual(failure.traceId, f.requests.first?.headers["X-Trace-Id"])
            f.offline = false
            switch scenario {
            case "expired": clock.advance(seconds: 600)
            case "different": try grant(player: "B")
            case "version": try grant(version: 4)
            case "withdraw": client.startupDiagnostics.clear()
            case "after": try grant()
            case "paused": client.startupDiagnostics.suspend()
            case "sameAgain": client.startupDiagnostics.suspend(); try grant()
            case "offlineToUnknown", "viaOtherRegion", "diagnosticsOff", "otherRuleChanged", "invalidResponse":
                client.startupDiagnostics.suspend()
                var changed = config()
                if scenario == "offlineToUnknown" { changed = config("ASK", region: "UNKNOWN") }
                if scenario == "viaOtherRegion" { changed = config(region: "US") }
                if scenario == "diagnosticsOff" { changed["diagnostics"] = "OFF" }
                if scenario == "otherRuleChanged" { changed["ops"] = "ASK" }
                if scenario == "invalidResponse" { changed.removeValue(forKey: "version") }
                client.startupDiagnostics.refreshPolicy(NPPurposePolicy(online: changed, requireExplicitConsent: false, now: clock.time))
                try grant()
            default: break
            }
            f.fail("/log/startup", NPErrorCode.serverTimestamp)
            await client.flushStartupDiagnostic()
            await client.flushStartupDiagnostic()
            guard ["ok", "sameAgain"].contains(scenario) else {
                XCTAssertEqual(f.requests.count, 1, scenario)
                continue
            }
            XCTAssertEqual(f.requests.count, 2, scenario)
            let request = try XCTUnwrap(f.requests.last)
            XCTAssertTrue(request.url.hasSuffix("/log/startup"))
            XCTAssertNil(request.headers["X-NP-Token"])
            XCTAssertNil(request.headers["X-NP-DeviceId"])
            XCTAssertNil(request.headers["X-NP-Country"])
            XCTAssertNotNil(request.headers["X-NP-Sign"])
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body ?? Data()) as? JSON)
            XCTAssertEqual(Set(json.keys), ["stage", "code", "traceId", "timeMs", "purposeVersion", "choiceSource"])
            XCTAssertEqual(json["traceId"] as? String, failure.traceId)
            XCTAssertEqual(json["choiceSource"] as? String, "EXPLICIT")
            XCTAssertEqual(json["code"] as? String, "NETWORK")
        }
    }

    func testAdReadinessRequiresARealForcedPlacementMatchingPaidProductAndCurrentOwner() {
        let appID = "ca-app-pub-3940256099942544~1458002511"
        let adUnit = "ca-app-pub-3940256099942544/4411468910"
        let base: JSON = ["enabled": true, "admobAppId": appID, "removeAdsProductCode": "remove",
                          "rewardedUnitId": "ca-app-pub-3940256099942544/1712485313"]
        func product(_ type: Int = 2, owned: Bool = false, id: String = "shop.remove", price: String = "1.99") -> NPProduct {
            var item = NPProduct(json: ["productCode": "remove", "type": type, "appleProductId": id, "owned": owned])
            item.localizedPrice = price
            return item
        }
        let rewarded = NPAdsConfig(json: base)
        XCTAssertFalse(rewarded.hasForcedPlacement)
        XCTAssertNotNil(rewarded.configurationIssue(installed: appID, umpRequired: true))
        XCTAssertNotNil(NPAdsConfig(json: nil).configurationIssue(installed: nil, umpRequired: true))
        for field in ["interstitialUnitId", "bannerUnitId", "appOpenUnitId"] {
            var raw = base
            raw[field] = adUnit
            let ads = NPAdsConfig(json: raw)
            XCTAssertTrue(ads.hasForcedPlacement)
            XCTAssertNil(ads.configurationIssue(installed: appID, umpRequired: true))
            XCTAssertFalse(ads.matchesApp("ca-app-pub-3940256099942544~1458002512"))
            XCTAssertFalse(ads.matchesApp(adUnit))
            func available(_ products: [NPProduct], _ owned: Set<String>? = [],
                           granted: Bool = true, online: Bool = true) -> Bool {
                ads.canOfferRemoveAds(installed: appID, mayRequestAds: granted, online: online,
                                      products: products, entitlements: owned)
            }
            XCTAssertTrue(available([product()]))
            XCTAssertFalse(available([product()], granted: false))
            XCTAssertFalse(available([product()], online: false))
            XCTAssertFalse(available([product()], nil))
            XCTAssertFalse(available([product(1)]))
            XCTAssertFalse(available([product(id: "")]))
            XCTAssertFalse(available([product(price: "")]))
            XCTAssertFalse(available([product(), product()]))
            XCTAssertFalse(available([product(owned: true)]))
            XCTAssertFalse(available([product()], ["remove"]))
            let policy = NPAdPolicy(store: NPMemoryStore())
            policy.config = ads
            policy.adsRemoved = true
            XCTAssertNotNil(policy.checkInterstitial())
            XCTAssertNil(policy.checkRewarded())
            policy.adsRemoved = false
            if field == "interstitialUnitId" { XCTAssertNil(policy.checkInterstitial()) }
        }
    }

    func testAdjustPauseHasNoWithdrawalRecordAndRebindWaitsForAcknowledgement() async throws {
        let db = NPMemoryStore()
        let binding = NPAdjustBinding(store: db)
        let withdrawn = NPAdjustWithdrawals(store: db)
        XCTAssertFalse(binding.mayBeBound("A"))
        binding.pause("A")
        XCTAssertFalse(binding.awaitingRemoval("A"))
        XCTAssertTrue(binding.begin("A"))
        binding.pause("A")
        XCTAssertTrue(NPAdjustBinding(store: db).awaitingRemoval("A"))
        XCTAssertFalse(withdrawn.pending("A"))
        XCTAssertFalse(binding.mayBeBound("B"))
        XCTAssertFalse(binding.begin("A"))
        binding.clear("A")
        XCTAssertTrue(binding.begin("A"))
        let f = FakeTransport()
        f.ok("/analytics/adjust", "true")
        let api = newAPI(f)
        api.client.token = "fixture"
        for source in ["EXPLICIT", "DEFAULT"] {
            try await api.reportAdjust(version: 7, consent: true, adid: String(repeating: "a", count: 32), labels: [:],
                                       expectedToken: "fixture", trackingAuthorized: true, purposeVersion: 4, choiceSource: source)
            let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: f.requests.last?.body ?? Data()) as? JSON)
            XCTAssertEqual(payload["purposeVersion"] as? Int, 4)
            XCTAssertEqual(payload["choiceSource"] as? String, source)
        }
        try await api.reportAdjust(version: 7, consent: false, adid: String(repeating: "a", count: 32), labels: [:],
                                   expectedToken: "fixture", trackingAuthorized: true, purposeVersion: 4, choiceSource: "EXPLICIT")
        let paused = try XCTUnwrap(try JSONSerialization.jsonObject(with: f.requests.last?.body ?? Data()) as? JSON)
        XCTAssertEqual(Set(paused.keys), ["version", "consent"])
        let rejected = await npError {
            try await api.reportAdjust(version: 7, consent: true, adid: String(repeating: "a", count: 32), labels: [:],
                                       expectedToken: "fixture", trackingAuthorized: true, purposeVersion: 4, choiceSource: "UNKNOWN")
        }
        XCTAssertEqual(rejected?.code, NPErrorCode.badRequest)
        XCTAssertEqual(f.requests.count, 3)
    }

    func testAttributionMustReturnExplicitAffirmativeConfirmation() async {
        let f = FakeTransport()
        let api = newAPI(f)
        api.client.token = "fixture"
        for result in ["false", "null", "{}", "1", "\"true\""] {
            f.ok("/analytics/adjust", result)
            let error = await npError {
                try await api.reportAdjust(version: 7, consent: true, adid: String(repeating: "a", count: 32), labels: [:],
                                           expectedToken: "fixture", trackingAuthorized: true, purposeVersion: 4, choiceSource: "DEFAULT")
            }
            XCTAssertEqual(error?.code, result == "false" ? NPErrorCode.purposePolicyChanged : NPErrorCode.badResponse, result)
        }
    }

    func testFailedReadinessCannotUploadExpiredOrUncertainDiagnostics() async throws {
        let f = FakeTransport()
        let api = newAPI(f)
        api.client.token = "session"
        let errors = NPErrorReporter(api: api, appVersion: "1", deviceModel: "test", osVersion: "test")
        let expired = try XCTUnwrap(NPPurposePolicy(online: config(), requireExplicitConsent: false, now: 1))
        errors.setDiagnosticsOwner("session", policy: expired)
        errors.add(type: "PAY", code: "STORE_QUERY", message: "ignored")
        XCTAssertEqual(errors.pendingCount, 0)
        let unknown = try XCTUnwrap(NPPurposePolicy(online: config(region: "UNKNOWN"), requireExplicitConsent: false))
        api.client.startupDiagnostics.authorize(player: "A", policy: unknown, explicit: true)
        XCTAssertNil(api.client.startupDiagnostics.capture(.login))
        let valid = try XCTUnwrap(NPPurposePolicy(online: config(), requireExplicitConsent: false))
        errors.setDiagnosticsOwner("session", policy: valid)
        let id = NPClient.randomHex(8)
        errors.add(type: "PAY", code: "STORE_QUERY", message: "safe", traceId: id)
        XCTAssertEqual(errors.pendingCount, 1)
        f.ok("/log/error", "{}")
        await errors.flush()
        let request = try XCTUnwrap(f.requests.first)
        let data = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body ?? Data()) as? JSON)
        let logs = try XCTUnwrap(data["logs"] as? [JSON])
        XCTAssertEqual(logs.first?["traceId"] as? String, id)
        XCTAssertNotEqual(request.headers["X-Trace-Id"], id)
    }

    func testTargetedLogExpiresBeforeFlushAndTraceIsValidated() async throws {
        let f = FakeTransport()
        let clock = FakeClock()
        let api = newAPI(f, clock: clock.clock)
        let logs = NPLogUploader(api: api, appVersion: "1", deviceModel: "test", osVersion: "test")
        f.ok("/log/policy", "{\"verbose\":true,\"expireAt\":\(clock.time + 1_000)}")
        f.ok("/log/batch", "{}")
        _ = await logs.refreshPolicy()
        logs.add(level: "INFO", message: "checked", traceId: "invalid")
        let trace = NPClient.randomHex(8)
        logs.add(level: "INFO", message: "checked", traceId: trace)
        await logs.flush()
        let data = try XCTUnwrap(f.requests.last?.body)
        let messages = try XCTUnwrap((try JSONSerialization.jsonObject(with: data) as? JSON)?["logs"] as? [JSON])
        XCTAssertNil(messages.first?["traceId"])
        XCTAssertEqual(messages.last?["traceId"] as? String, trace)
        logs.add(level: "WARN", message: "do not upload", traceId: trace)
        clock.advance(seconds: 1)
        await logs.flush()
        XCTAssertEqual(f.requests.count, 2)
        XCTAssertEqual(logs.pendingCount, 0)
    }
}
