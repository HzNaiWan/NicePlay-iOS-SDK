import Foundation

/// Local console only. Never route these records through NPLog or its upload sink.
struct NPNetworkLogger {
    private static let lock = NSLock()
    private let output: (String) -> Void
    init(output: @escaping (String) -> Void = { Swift.print($0) }) { self.output = output }

    struct Timing {
        let date = Date()
        let uptime = DispatchTime.now().uptimeNanoseconds
    }

    func retry(from: String, to: String) {
        write("RETRY", "TraceId: \(from) -> \(to)")
    }

    func record(_ request: NPHTTPRequest, start: Timing, trace: String,
                response: NPHTTPResponse? = nil, json: Any? = nil, error: Error? = nil) {
        let duration = (DispatchTime.now().uptimeNanoseconds - start.uptime) / 1_000_000
        var url = URLComponents(string: request.url)
        let query = url?.queryItems ?? []
        url?.user = nil
        url?.password = nil
        url?.query = nil
        url?.fragment = nil
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var lines = ["URL: \(request.method) \(url?.string ?? "<invalid>")",
                     "Time: \(date.string(from: start.date))", "TraceId: \(trace)", "Duration: \(duration) ms"]
        if let response { lines.append("Status: \(response.status)") }
        lines.append("\nHeaders:\n" + Self.pretty(request.headers))
        if !query.isEmpty {
            let items = query.map { [$0.name: $0.value ?? ""] }
            lines.append("\nQuery:\n" + Self.pretty(items))
        }
        if let body = request.body {
            let upload = url?.path.contains(NPClient.clientPrefix + "/log/") == true
            if upload {
                lines.append("\nBody: <omitted>")
            } else if let object = try? JSONSerialization.jsonObject(with: body) {
                lines.append((object as? [String: Any])?.isEmpty == true
                             ? "\nBody: {}" : "\nBody:\n" + Self.pretty(object))
            } else {
                lines.append("\nBody: <invalid JSON>")
            }
        }
        let state: String
        if let response {
            if !(200...299).contains(response.status) { state = "HTTP ERROR" }
            else if let code = (json as? [String: Any])?["code"] as? Int { state = code == 0 ? "SUCCESS" : "BUSINESS ERROR" }
            else { state = "PARSE ERROR" }
            lines.append("\nResponse:\n" + (json.map { Self.pretty($0) } ?? "<non-JSON, \(response.body.count) bytes>"))
        } else {
            state = "NETWORK ERROR"
            // A transport's localizedDescription can include a URL with credentials.
            let code = (error as NSError?)?.code ?? -1
            let message: String
            switch (error as? URLError)?.code {
            case .timedOut: message = "Request timed out."
            case .notConnectedToInternet: message = "Offline."
            case .cancelled: message = "Cancelled."
            default: message = "Network request failed."
            }
            lines.append("\nError: \(code)\nMessage: \(message)")
        }
        write(state, lines.joined(separator: "\n"))
    }

    private static func pretty(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]) else { return "<invalid JSON>" }
        return String(decoding: data, as: UTF8.self)
    }

    private func write(_ state: String, _ text: String) {
        let rule = String(repeating: "-", count: 50)
        let prefix = "[NicePlay][HTTP] " + state
        let record = "\(prefix)\n\(rule)\n\(text)\n\(rule)"
        Self.lock.lock()
        defer { Self.lock.unlock() }
        output(record)
    }
}
