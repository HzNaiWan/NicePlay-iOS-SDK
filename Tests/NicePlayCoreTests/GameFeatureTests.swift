import Foundation
import XCTest
@_spi(NativeQR) @testable import NicePlayCore

final class GameFeatureTests: XCTestCase {
    private let code = String(repeating: "q", count: 43)
    private let pollToken = String(repeating: "p", count: 43)

    func testOptionalFeaturesRequireExplicitBooleanAndUnitIDs() throws {
        for privacy in [NPPrivacyConfig(json: nil), NPPrivacyConfig(json: [
            "floatingEnabled": 1, "embeddedWebEnabled": "true", "shareEnabled": 1, "qrLoginEnabled": "yes"
        ])] {
            XCTAssertFalse(privacy.floatingEnabled || privacy.embeddedWebEnabled || privacy.shareEnabled || privacy.qrLoginEnabled)
        }
        let config = NPInitConfig(raw: ["privacy": ["floatingEnabled": true, "embeddedWebEnabled": true,
            "shareEnabled": true, "qrLoginEnabled": true], "ads": ["enabled": true,
            "bannerUnitId": " banner ", "appOpenUnitId": "open", "appOpenIntervalSeconds": 0]])
        XCTAssertTrue(config.privacy.floatingEnabled && config.privacy.embeddedWebEnabled)
        XCTAssertTrue(config.privacy.shareEnabled && config.privacy.qrLoginEnabled)
        XCTAssertEqual(config.ads.bannerUnitId, "banner")
        XCTAssertEqual(config.ads.appOpenUnitId, "open")
        XCTAssertEqual(config.ads.appOpenIntervalSeconds, 0)
        XCTAssertEqual(NPAdsConfig(json: nil).appOpenIntervalSeconds, 300)
        XCTAssertEqual(NPAdsConfig(json: ["appOpenIntervalSeconds": false]).appOpenIntervalSeconds, 300)
    }

    func testEmbeddedEntryAndSubsequentNavigationMustBeTrusted() throws {
        let entry = "https://promo.example.org/play"
        let hosts = ["promo.example.org", "support.example.org"]
        func config(_ text: String, allowed: [String], enabled: Bool = true) -> NPPrivacyConfig {
            NPPrivacyConfig(json: ["activityUrl": text, "supportUrl": "https://support.example.org",
                                   "embeddedWebEnabled": enabled, "webAllowedHosts": allowed])
        }
        XCTAssertNil(NPFeatureRules.webURL(.activity, config: config(entry, allowed: [])))
        XCTAssertNil(NPFeatureRules.webURL(.activity, config: config(entry, allowed: hosts, enabled: false)))
        XCTAssertNil(NPFeatureRules.webURL(.activity, config: config(entry, allowed: ["*.example.org"])))
        let trusted = config(entry, allowed: hosts)
        let origin = try XCTUnwrap(NPFeatureRules.webURL(.activity, config: trusted))
        let support = try XCTUnwrap(NPFeatureRules.webURL(.support, config: trusted))
        XCTAssertTrue(NPFeatureRules.allowsNavigation(URL(string: entry + "/next")!, origin: origin))
        XCTAssertFalse(NPFeatureRules.allowsNavigation(support, origin: origin))
        for url in ["http://promo.example.org", "https://promo.example.org:443", "https://a@promo.example.org",
                    "https://promo.example.org.evil.org", "https://sub.promo.example.org", entry + "?token=abc",
                    entry + "#route", entry + "/%2e%2e", "javascript:alert(1)", "niceplay://login"] {
            XCTAssertNil(NPFeatureRules.webURL(.activity, config: config(url, allowed: hosts)), url)
            if let link = URL(string: url) { XCTAssertFalse(NPFeatureRules.allowsNavigation(link, origin: origin), url) }
        }
        XCTAssertNil(NPFeatureRules.webURL(.activity, config: config(entry + "?a=1", allowed: hosts)))
    }

    func testShareRejectsLocalSecretsAndSymlinkEscapes() throws {
        XCTAssertNotNil(NPFeatureRules.shareURL("https://promo.example.org/game?source=host"))
        XCTAssertNil(NPFeatureRules.shareURL("https://promo.example.org/game?ticket=abc"))
        for value in ["file:///outside/image.png", "http://site.org", "https://site.org/?token=secret", "https://user@site.org"] {
            XCTAssertNil(NPFeatureRules.shareURL(value))
        }
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("niceplay-share")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let allowed = root.appendingPathComponent("game.png")
        let secret = base.appendingPathComponent("other.png")
        try Data([1]).write(to: allowed)
        try Data([1]).write(to: secret)
        let symlink = root.appendingPathComponent("outside.png")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: secret)
        XCTAssertNotNil(NPFeatureRules.localMediaURL(allowed.path, type: .image, roots: [base]))
        XCTAssertNotNil(NPFeatureRules.localMediaURL(allowed.absoluteString, type: .image, roots: [base]))
        XCTAssertNil(NPFeatureRules.localMediaURL(allowed.path, type: .video, roots: [base]))
        XCTAssertNil(NPFeatureRules.localMediaURL(secret.path, type: .image, roots: [base]))
        XCTAssertNil(NPFeatureRules.localMediaURL(symlink.path, type: .image, roots: [base]))
        XCTAssertNil(NPFeatureRules.localMediaURL("https://site.org/file.mov", type: .video, roots: [base]))
    }

    func testAppOpenLimitsEachForegroundAndDiscardsStaleCreative() {
        var policy = NPAppOpenPolicy()
        XCTAssertTrue(policy.canShow(loaded: 1, now: 2, interval: 300))
        policy.didShow(now: 2)
        XCTAssertFalse(policy.canShow(loaded: 3, now: 500, interval: 0))
        policy.didEnterBackground()
        XCTAssertFalse(policy.canShow(loaded: 3, now: 301, interval: 300))
        XCTAssertTrue(policy.canShow(loaded: 3, now: 302, interval: 300))
        XCTAssertTrue(policy.canShow(loaded: 3, now: 4, interval: 0))
        XCTAssertFalse(policy.canShow(loaded: 3, now: 14_403, interval: 300))
    }

    func testQRStrictFormatAndInvalidServerReplies() throws {
        let text = "niceplay://login?code=" + code
        XCTAssertEqual(NPQRChallenge.parse(text), code)
        for bad in [code, String(text.dropLast()), text + "Q", text + "#x", text + "&approve=true",
                    text + "\n", text.replacingOccurrences(of: "login", with: "evil"), "https://host.org/?code=" + code] {
            XCTAssertNil(NPQRChallenge.parse(bad))
        }
        XCTAssertThrowsError(try NPQRChallenge(json: ["code": code, "pollToken": code, "expiresIn": 90]))
        XCTAssertThrowsError(try NPQRChallenge(json: ["code": code, "pollToken": pollToken, "expiresIn": 0]))
        XCTAssertThrowsError(try NPQRPoll(json: ["status": "APPROVED"]))
        XCTAssertThrowsError(try NPQRPoll(json: ["status": "APPROVED", "login": ["userId": "u", "token": "t"]]))
        XCTAssertThrowsError(try NPQRPoll(json: ["status": "UNKNOWN"]))
        for status in ["PENDING","DENIED","EXPIRED"] {
            let poll = try NPQRPoll(json: ["status": status, "login": ["userId": "u", "token": "bad"]])
            XCTAssertNil(poll.login)
        }
    }

    func testQRSignsThreeRoutesButOnlyConfirmationUsesOnlineSession() async throws {
        let transport = FakeTransport()
        let api = newAPI(transport)
        let session = NPSessionManager(api: api, store: NPMemoryStore())
        api.client.token = "test-token"
        transport.ok("/login/qr/create", #"{"code":"\#(code)","pollToken":"\#(pollToken)","expiresIn":90}"#)
        transport.ok("/login/qr/poll", #"{"status":"APPROVED","login":{"userId":"u","token":"signed-in","binds":[{"authType":"GOOGLE"}]}}"#)
        transport.ok("/login/qr/confirm", "true")
        let challenge = try await api.createQR()
        XCTAssertFalse(challenge.qrText.contains(pollToken))
        XCTAssertFalse(String(describing: challenge).contains(code))
        try await api.confirmQR(challenge.qrText, approve: false, expectedToken: "test-token")
        let result = try await api.pollQR(challenge)
        let requests = transport.requests
        XCTAssertEqual(requests.count, 3)
        for request in requests {
            XCTAssertEqual(request.method, "POST")
            XCTAssertNotNil(request.headers["X-NP-Sign"])
        }
        XCTAssertNil(requests[0].headers["X-NP-Token"])
        XCTAssertEqual(requests[1].headers["X-NP-Token"], "test-token")
        XCTAssertNil(requests[2].headers["X-NP-Token"])
        let confirmation = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[1].body!) as? JSON)
        XCTAssertEqual(confirmation["approve"] as? Bool, false)
        XCTAssertEqual(confirmation["code"] as? String, code)
        XCTAssertNil(confirmation["pollToken"])
        let poll = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[2].body!) as? JSON)
        XCTAssertEqual(poll["pollToken"] as? String, pollToken)
        XCTAssertThrowsError(try session.acceptQRLogin(result, expectedToken: "wrong-player"))
        let user = try session.acceptQRLogin(result, expectedToken: nil)
        XCTAssertEqual(user.userId, "u")
        XCTAssertEqual(api.client.token, "signed-in")
        XCTAssertEqual(session.cachedUser()?.userId, "u")
        let stale = await npError { try await api.confirmQR(challenge.qrText, approve: true, expectedToken: "test-token") }
        XCTAssertNotNil(stale)
        XCTAssertEqual(transport.requests.count, 3)
    }
}
