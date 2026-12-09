import Foundation
@testable import NicePlayCore

final class FakeClock: @unchecked Sendable {
    var time: Int64
    init(_ time: Int64 = 1_800_000_000_000) { self.time = time }
    var clock: NPClock { { self.time } }
    func advance(seconds: Int64) { time += seconds * 1000 }
}

struct OfflineError: Error {}

/// 假的传输层：按路径返回预设的响应，记录收到的请求。
final class FakeTransport: NPTransport, @unchecked Sendable {
    var requests = [NPHTTPRequest]()
    var offline = false
    private var handlers = [String: (NPHTTPRequest) -> NPHTTPResponse]()

    func on(_ path: String, _ handler: @escaping (NPHTTPRequest) -> NPHTTPResponse) { handlers[path] = handler }
    func ok(_ path: String, _ data: String) { on(path) { _ in NPHTTPResponse(status: 200, body: Data("{\"code\":0,\"message\":\"success\",\"data\":\(data),\"timeMillis\":1}".utf8)) } }
    func fail(_ path: String, _ code: Int) { on(path) { _ in NPHTTPResponse(status: 200, body: Data("{\"code\":\(code),\"message\":\"failed\",\"data\":null,\"timeMillis\":1}".utf8)) } }

    func execute(_ request: NPHTTPRequest) async throws -> NPHTTPResponse {
        requests.append(request)
        if offline { throw OfflineError() }
        var path = request.url.components(separatedBy: NPClient.clientPrefix).last ?? ""
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        return handlers[path]?(request) ?? NPHTTPResponse(status: 404, body: Data("not found".utf8))
    }
}

func userJSON(userId: String = "1001", token: String = "tok-1", authType: String = "GUEST") -> String {
    "{\"userId\":\"\(userId)\",\"token\":\"\(token)\",\"expireAt\":1900000000000,\"authType\":\"\(authType)\",\"newUser\":false,\"binds\":[{\"authType\":\"\(authType)\"}]}"
}

func newAPI(_ transport: NPTransport, clock: @escaping NPClock = FakeClock().clock) -> NPAPI {
    NPAPI(client: NPClient(config: NPConfig(baseURL: "http://localhost:1", appId: "10001", appKey: "test-app-key"), transport: transport, clock: clock))
}

func npError(_ block: () async throws -> Void) async -> NPError? {
    do { try await block(); return nil } catch { return error as? NPError }
}
