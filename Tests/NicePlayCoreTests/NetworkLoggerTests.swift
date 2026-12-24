import XCTest
@testable import NicePlayCore

final class NetworkLoggerTests: XCTestCase {
    private let transport = FakeTransport()
    private var lines = [String]()
    private var client: NPClient {
        var config = NPConfig(baseURL: "https://example.invalid", appId: "10001", appKey: "private-key")
        XCTAssertNil(config.networkLogger)
        config.enableNetworkLogging()
        XCTAssertNotNil(config.networkLogger)
        config.networkLogger = NPNetworkLogger { self.lines.append($0) }
        return NPClient(config: config, transport: transport)
    }

    func testRawValuesOnlyInConsole() async throws {
        let api = client
        api.token = "private-token"
        api.deviceId = "1234567890123456"
        var summaries = [String]()
        api.requestLog = { line, _ in summaries.append(line) }
        transport.ok("/test", #"{"userId":"2135658097394991106","binds":[{"id_token":"private-response","nickname":"private-name"}],"mode":"DEFAULT_ON"}"#)
        let value = try await api.call("POST", "/test?lang=zh&authCode=private-query", body: [
            "authType": "APPLE", "guestId": "abcdefghijklm", "code": "private-gift",
            "params": [["codeVerifier": "private-verifier", "receipt": "private-receipt", "appKey": "private-key"]]
        ]) as? [String: Any]
        XCTAssertEqual(value?["userId"] as? String, "2135658097394991106")
        XCTAssertEqual(summaries, ["API POST /test ok"])
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.headers["X-NP-Token"], "private-token")
        let text = lines.joined()
        for field in ["SUCCESS", "Status: 200", "Duration:", "Query:", "lang", "APPLE", "DEFAULT_ON",
                      "1234567890123456", "2135658097394991106", "abcdefghijklm", "private-token",
                      "private-response", "private-name", "private-query", "private-gift", "private-verifier",
                      "private-receipt", "private-key", try XCTUnwrap(request.headers["X-NP-Sign"])] {
            XCTAssertTrue(text.contains(field), field)
        }
    }

    func testFailuresAndUpload() async throws {
        let api = client
        transport.ok("/log/batch", "null")
        _ = try await api.call("POST", "/log/batch", body: ["details": "never-print"])
        XCTAssertTrue(lines.joined().contains("Body: <omitted>"))
        transport.on("/invalid") { _ in NPHTTPResponse(status: 200, body: Data("never-print".utf8)) }
        _ = try? await api.call("GET", "/invalid")
        _ = try? await api.call("GET", "/missing")
        transport.offline = true
        _ = try? await api.call("GET", "/offline")
        let text = lines.joined()
        for field in ["PARSE ERROR", "HTTP ERROR", "NETWORK ERROR"] { XCTAssertTrue(text.contains(field)) }
        XCTAssertFalse(text.contains("never-print"))
        XCTAssertFalse(text.contains("Query:"))
    }

    func testRetryTraces() async throws {
        var count = 0
        transport.on("/init") { _ in
            count += 1
            let code = count == 1 ? 2003 : 0
            return NPHTTPResponse(status: 200, body: Data("{\"code\":\(code),\"timeMillis\":123}".utf8))
        }
        _ = try await client.call("POST", "/init", body: [:])
        let ids = transport.requests.compactMap { $0.headers["X-Trace-Id"] }
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(lines.joined().contains(ids.joined(separator: " -> ")))
        XCTAssertTrue(lines.first?.contains("BUSINESS ERROR") == true)
        XCTAssertTrue(lines.last?.contains("SUCCESS") == true)
    }

    func testLongUnicodeAndTimeout() async throws {
        let title = String(repeating: "游戏", count: 900)
        transport.ok("/init", "{\"gameName\":\"\(title)\"}")
        _ = try await client.call("POST", "/init", body: [:])
        let trace = try XCTUnwrap(transport.requests.first?.headers["X-Trace-Id"])
        XCTAssertEqual(lines.count, 1)
        let record = try XCTUnwrap(lines.first)
        XCTAssertTrue(record.hasPrefix("[NicePlay][HTTP] SUCCESS\n"))
        XCTAssertTrue(record.contains("TraceId: \(trace)"))
        XCTAssertTrue(record.contains(title))
        let logger = NPNetworkLogger { self.lines.append($0) }
        logger.record(transport.requests[0], start: .init(), trace: trace, error: URLError(.timedOut))
        XCTAssertTrue(lines.last?.contains("Error: -1001") == true)
    }
}
