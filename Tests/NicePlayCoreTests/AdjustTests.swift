import Foundation
import XCTest
@testable import NicePlayCore

final class AdjustTests: XCTestCase {
    private let adid = "abcdef0123456789abcdef0123456789"
    private var cloud: [String: Any] {
        ["enabled": true, "version": 13, "platform": "ios", "environment": "PRODUCTION",
         "appToken": "a12345678901", "purchaseMode": "CLIENT",
         "eventTokens": [NPEvents.login: "login1", NPEvents.purchaseSuccess: "paid01"],
         "adRevenueEnabled": true, "attributionEnabled": true, "deepLinkHosts": ["promo.example.org"]]
    }

    private func resolve(_ value: Any?, sandbox: Bool = false) -> NPAdjustPolicy? {
        var raw: [String: Any] = [:]
        if let value { raw["adjust"] = value }
        return .resolve(raw: raw, sandbox: sandbox)
    }

    func testWithdrawalSurvivesRestartUntilMatchingPlayerAcknowledged() {
        let store = NPMemoryStore()
        let first = NPAdjustWithdrawals(store: store)
        first.mark("player-a")
        first.mark("")
        let restarted = NPAdjustWithdrawals(store: store)
        XCTAssertTrue(restarted.pending("player-a"))
        XCTAssertFalse(restarted.pending(""))
        XCTAssertFalse(restarted.pending("player-b"))
        restarted.acknowledge("player-b")
        XCTAssertTrue(restarted.pending("player-a"))
        restarted.acknowledge("player-a")
        XCTAssertFalse(first.pending("player-a"))
        XCTAssertEqual(NPAdjustWithdrawals.retryDelay(attempt: 0), 2_000_000_000)
        XCTAssertEqual(NPAdjustWithdrawals.retryDelay(attempt: 99), 300_000_000_000)
    }

    func testOnlyCurrentServerConfigCanEnableAdjust() throws {
        XCTAssertNil(resolve(nil))
        let active = try XCTUnwrap(resolve(cloud))
        XCTAssertEqual(active.version, 13)
        XCTAssertTrue(active.reportToServer)
        XCTAssertTrue(active.allowsEvent("login1"))
        XCTAssertFalse(active.allowsEvent("local2"))
        XCTAssertFalse(active.allowsEvent("paid01"))
        XCTAssertNil(resolve(NSNull()))
        XCTAssertNil(resolve([:]))
        XCTAssertNil(resolve(cloud, sandbox: true))
        for key in cloud.keys {
            var invalid = cloud
            invalid.removeValue(forKey: key)
            XCTAssertNil(resolve(invalid), key)
        }
    }

    func testMalformedDisabledAndWrongPlatformPoliciesFailClosed() {
        let faults: [(String, Any)] = [
            ("enabled", false), ("enabled", 1), ("version", 0), ("version", true), ("version", "1"),
            ("version", 1.5), ("platform", "android"), ("environment", "SANDBOX"),
            ("appToken", "bad"), ("purchaseMode", "unknown"), ("adRevenueEnabled", "yes"),
            ("attributionEnabled", 1), ("deepLinkHosts", ["https://example.org"]),
            ("deepLinkHosts", ["*.example.org"]), ("deepLinkHosts", ["promo.example.org", "promo.example.org"]),
            ("eventTokens", [NPEvents.login: "bad"]), ("eventTokens", [NPEvents.login: "login1"]),
            ("eventTokens", [NPEvents.purchaseSuccess: "paid01", NPEvents.login: "paid01"]),
            ("eventTokens", [NPEvents.purchaseSuccess: "paid01", NPEvents.login: "PAID01"]),
            ("eventTokens", [NPEvents.purchaseSuccess: "paid01", NPAdjustPolicy.firstPurchase: "first1"]),
            ("eventTokens", [NPEvents.purchaseSuccess: "paid01", "Unsafe event": "login1"])
        ]
        for (key, fault) in faults {
            var input = cloud
            input[key] = fault
            XCTAssertNil(resolve(input), key)
        }
    }

    func testPaidAmountUsesSettlementCurrencyAndMatchingEnvironment() throws {
        let policy = try XCTUnwrap(resolve(cloud))
        var test = cloud
        test["environment"] = "SANDBOX"
        let sandbox = try XCTUnwrap(resolve(test, sandbox: true))
        var values: [String: Any] = ["status": 2, "adjustClientVersion": 13, "orderId": "12345", "paidAmount": "7.99", "paidCurrency": "USD", "sandbox": false]
        let order = NPOrder(json: values)
        XCTAssertEqual(policy.purchaseEvent(order)?.token, "paid01")
        XCTAssertEqual(policy.purchaseEvent(order)?.amount, 7.99)
        XCTAssertEqual(policy.purchaseEvent(order)?.currency, "USD")
        XCTAssertNil(sandbox.purchaseEvent(order))
        values["sandbox"] = true
        values["paidAmount"] = 12.5
        XCTAssertNil(policy.purchaseEvent(NPOrder(json: values)))
        XCTAssertEqual(sandbox.purchaseEvent(NPOrder(json: values))?.amount, 12.5)
        values.removeValue(forKey: "sandbox")
        XCTAssertNil(policy.purchaseEvent(NPOrder(json: values)))
        values["sandbox"] = false
        for amount in [NSNull(), true, "NaN", "-1", "12x", "", 0, -1.5] as [Any] {
            values["paidAmount"] = amount
            XCTAssertNil(policy.purchaseEvent(NPOrder(json: values)))
        }
        values["paidAmount"] = 1
        values["paidCurrency"] = "usd"
        XCTAssertNil(policy.purchaseEvent(NPOrder(json: values)))
        values["paidCurrency"] = "USD"
        values["status"] = 4
        XCTAssertNil(policy.purchaseEvent(NPOrder(json: values)))
    }

    func testOnlyPaidOrdersMarkedWithCurrentManagedClientVersionCanGenerateRevenue() throws {
        let policy = try XCTUnwrap(resolve(cloud))
        var values: [String: Any] = ["status": 2, "orderId": "42", "paidAmount": "5", "paidCurrency": "USD", "sandbox": false]
        XCTAssertNil(policy.purchaseEvent(NPOrder(json: values)))
        for version in [12, 14, NSNull(), "13", true, 13.5, 0, -1] as [Any] {
            values["adjustClientVersion"] = version
            XCTAssertNil(policy.purchaseEvent(NPOrder(json: values)))
        }
        values["adjustClientVersion"] = 13
        XCTAssertNotNil(policy.purchaseEvent(NPOrder(json: values)))
    }

    func testServerRevenueNeverLeaksThroughOrdinaryOrPurchaseEvents() throws {
        var input = cloud
        input["purchaseMode"] = "S2S"
        input["attributionEnabled"] = false
        input["eventTokens"] = [NPEvents.purchaseSuccess: "paid01", NPAdjustPolicy.firstPurchase: "first1"]
        let config = try XCTUnwrap(resolve(input))
        XCTAssertTrue(config.reportToServer)
        XCTAssertFalse(config.attribution)
        XCTAssertFalse(config.allowsEvent("paid01"))
        XCTAssertFalse(config.allowsEvent("first1"))
        XCTAssertNil(config.purchaseEvent(NPOrder(json: ["status": 2, "adjustClientVersion": 13, "orderId": "1", "paidAmount": 10,
                                                       "paidCurrency": "USD", "sandbox": false])))
        input["eventTokens"] = [:] as [String: String]
        input["purchaseMode"] = "OFF"
        XCTAssertFalse(try XCTUnwrap(resolve(input)).reportToServer)
    }

    func testPurchaseClaimSurvivesRecreationWithoutRawOrderIds() {
        let store = NPMemoryStore()
        XCTAssertTrue(NPAdjustDedup(store: store).claim("synthetic-order"))
        XCTAssertFalse(NPAdjustDedup(store: store).claim("synthetic-order"))
        XCTAssertFalse((store.string("np.adjust.orders") ?? "").contains("synthetic-order"))
        XCTAssertTrue(NPAdjustDedup(store: NPMemoryStore()).claim("synthetic-order"))
    }

    func testAttributionAndEventFieldAllowlists() {
        XCTAssertEqual(NPAdjustPolicy.safeParameters(["method": "APPLE", "product": "coins.01",
            "order_id": "123", "item": "mail@example.org", "result": adid, "type": "123456789012345",
            "uid": "player", "source": "abc\n"]), ["method": "APPLE", "product": "coins.01"])
        XCTAssertEqual(NPAdjustPolicy.labels(["network": "Organic", "campaign": "Spring 2026", "other": "x",
            "tracker": adid, "creative": "https://example.org", "adgroup": "a@b"]), ["network": "Organic", "campaign": "Spring 2026"])
        XCTAssertFalse(NPAdjustPolicy.validAdid(String(repeating: "0", count: 32)))
    }

    func testStrictHttpsLinks() throws {
        let config = try XCTUnwrap(resolve(cloud))
        XCTAssertNotNil(config.deepLink("https://promo.example.org/sale?adj_t=promo1"))
        XCTAssertEqual(config.deepLink("HTTPS://PROMO.EXAMPLE.ORG/win")?.absoluteString, "https://promo.example.org/win")
        for text in ["https://promo.example.org/?code=secret", "https://promo.example.org/../sale",
                     "https://promo.example.org/?p=%2526bad", "https://promo.example.org/?state=x",
                     "https://promo.example.org/?p=https%3A%2F%2Fx", "http://promo.example.org", "https://sub.promo.example.org", "https://promo.example.org.invalid",
                     "https://u:pw@promo.example.org", "https://promo.example.org:443", "https://promo.example.org/a#f",
                     "https://promo.example.org/a?%74oken=bad", "https://promo.example.org/%0d%0a",
                     "https://promo.example.org/?redirect=https%3A%2F%2Finvalid.org"] {
            XCTAssertNil(config.deepLink(text), text)
        }
    }

    func testReportsUseSignedIOSSessionAndRevokeWithoutAnIdentifier() async throws {
        let transport = FakeTransport()
        transport.ok("/analytics/adjust", "true")
        let api = newAPI(transport)
        api.client.token = "session-A"
        try await api.reportAdjust(version: 3, consent: true, adid: adid, labels: ["network": "Organic", "token": "bad"], expectedToken: "session-A", trackingAuthorized: true)
        try await api.reportAdjust(version: 0, consent: false, adid: adid, labels: ["network": "Organic"], expectedToken: "session-A")
        let first = transport.requests[0]
        XCTAssertTrue(first.url.hasSuffix("/sdk/client/v1/analytics/adjust"))
        XCTAssertEqual(first.method, "POST")
        XCTAssertEqual(first.headers["X-NP-Token"], "session-A")
        XCTAssertEqual(first.headers["X-NP-Platform"], "ios")
        XCTAssertNotNil(first.headers["X-NP-Sign"])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(first.body)) as? [String: Any])
        XCTAssertEqual(body["adid"] as? String, adid)
        XCTAssertEqual(NPAdjustPolicy.boolean(body["attAuthorized"]), true)
        XCTAssertEqual(NPAdjustPolicy.boolean(body["consent"]), true)
        XCTAssertEqual(body["network"] as? String, "Organic")
        XCTAssertNil(body["token"])
        let revoke = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(transport.requests[1].body)) as? [String: Any])
        XCTAssertEqual(Set(revoke.keys), Set(["version", "consent"]))
        XCTAssertEqual(revoke["consent"] as? Bool, false)
        XCTAssertEqual(revoke["version"] as? Int, 0)
        let missing = await npError {
            try await api.reportAdjust(version: 0, consent: true, adid: self.adid, labels: [:], expectedToken: "session-A", trackingAuthorized: true)
        }
        XCTAssertNotNil(missing)
        api.client.token = "session-B"
        for id in ["session-A", ""] {
            let error = await npError {
                try await api.reportAdjust(version: 3, consent: true, adid: self.adid, labels: [:], expectedToken: id)
            }
            XCTAssertNotNil(error)
        }
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testMissingOrDeniedATTAndWithdrawalsNeverSendIdentifiers() async throws {
        let transport = FakeTransport()
        transport.ok("/analytics/adjust", "true")
        let api = newAPI(transport)
        api.client.token = "session-A"
        let fields = ["network": "Organic", "tracker": "campaign"]
        try await api.reportAdjust(version: 1, consent: true, adid: adid, labels: fields, expectedToken: "session-A")
        try await api.reportAdjust(version: 1, consent: true, adid: adid, labels: fields, expectedToken: "session-A", trackingAuthorized: false)
        try await api.reportAdjust(version: 1, consent: false, adid: adid, labels: fields, expectedToken: "session-A", trackingAuthorized: true)
        XCTAssertEqual(transport.requests.count, 3)
        for request in transport.requests {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? JSON)
            XCTAssertEqual(Set(body.keys), ["version", "consent"])
            XCTAssertEqual(NPAdjustPolicy.boolean(body["consent"]), false)
            XCTAssertEqual(request.headers["X-NP-Platform"], "ios")
        }
    }

    func testClockAdjustmentDoesNotReplayIdentifyingPayloadWithoutNewAuthorization() async throws {
        let transport = FakeTransport()
        let api = newAPI(transport)
        api.client.token = "session-A"
        transport.fail("/analytics/adjust", NPErrorCode.serverTimestamp)
        let failure = await npError {
            try await api.reportAdjust(version: 3, consent: true, adid: self.adid, labels: [:],
                                       expectedToken: "session-A", trackingAuthorized: true)
        }
        XCTAssertEqual(failure?.code, NPErrorCode.serverTimestamp)
        XCTAssertEqual(transport.requests.count, 1)
        transport.ok("/analytics/adjust", "true")
        try await api.reportAdjust(version: 3, consent: false, adid: nil, labels: [:], expectedToken: "session-A")
        let withdrawal = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(transport.requests.last?.body)) as? JSON)
        XCTAssertEqual(Set(withdrawal.keys), ["version", "consent"])
    }
}
