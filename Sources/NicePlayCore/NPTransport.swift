import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct NPHTTPRequest {
    public let method: String
    public let url: String
    public let headers: [String: String]
    public let body: Data?
    var startupDeadline: TimeInterval? = nil
}

public struct NPHTTPResponse {
    public let status: Int
    public let body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// 发 HTTP 请求的地方。默认实现用 URLSession，测试里可以换成假的。实现抛出的任何错误都会被当成网络错误。
public protocol NPTransport {
    func execute(_ request: NPHTTPRequest) async throws -> NPHTTPResponse
}

private final class NPRejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class NPURLSessionTransport: NPTransport {
    private let session: URLSession

    public init(timeout: TimeInterval = 15, rejectRedirects: Bool = false) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        if rejectRedirects {
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            configuration.httpShouldSetCookies = false
            session = URLSession(configuration: configuration, delegate: NPRejectRedirects(), delegateQueue: nil)
        } else {
            session = URLSession(configuration: configuration)
        }
    }

    // 每次前台启动单独配置，不能改变普通 API 或后台刷新使用的共享会话。
    static func startupConfiguration(from base: URLSessionConfiguration, deadline: TimeInterval,
                                     now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws -> URLSessionConfiguration {
        let remaining = deadline - now
        guard remaining > 0 else { throw URLError(.timedOut) }
        let config = base.copy() as! URLSessionConfiguration
        #if canImport(Darwin)
        config.waitsForConnectivity = true
        #endif
        config.timeoutIntervalForRequest = remaining
        config.timeoutIntervalForResource = remaining
        return config
    }

    public func execute(_ request: NPHTTPRequest) async throws -> NPHTTPResponse {
        guard let url = URL(string: request.url) else { throw NPError(NPErrorCode.badResponse, "Invalid URL") }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        urlRequest.httpBody = request.body
        let startupSession: URLSession?
        if let deadline = request.startupDeadline {
            let config = try Self.startupConfiguration(from: session.configuration, deadline: deadline)
            startupSession = URLSession(configuration: config, delegate: session.delegate, delegateQueue: nil)
        } else {
            startupSession = nil
        }
        defer { startupSession?.finishTasksAndInvalidate() }
        let prepared = urlRequest
        return try await withCheckedThrowingContinuation { continuation in
            (startupSession ?? session).dataTask(with: prepared) { data, response, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let http = response as? HTTPURLResponse {
                    continuation.resume(returning: NPHTTPResponse(status: http.statusCode, body: data ?? Data()))
                } else {
                    continuation.resume(throwing: NPError(NPErrorCode.network, "No HTTP response"))
                }
            }.resume()
        }
    }
}
