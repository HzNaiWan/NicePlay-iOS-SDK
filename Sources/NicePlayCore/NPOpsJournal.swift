import Foundation

/// 每个授权、游戏环境和配置版本使用一个随机文件。文件中只有事件，没有会话或上传凭证。
final class NPOpsJournal: @unchecked Sendable {
    struct Entry {
        let id: String
        let bytes: Data
        let stored: Data
        let checkout: Bool
    }

    struct Batch {
        var segment: URL?
        var entries: [Entry] = []
        var discarded = 0
        var prefixLength = 0
        var bytes = 0
    }

    private let io = DispatchQueue(label: "com.niceplay.ops.journal", qos: .utility)
    private let directory: URL
    private let limit: Int

    init(directory: URL, limit: Int = 5 * 1024 * 1024) {
        self.directory = directory
        self.limit = limit
        pruneExpired(now: Date())
    }

    /// 未重登的玩家也需要清理过期文件。只核对 SDK 分段的文件名和最后修改时间。
    func pruneExpired(now: Date) {
        io.async {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
            let urls = (try? FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: Array(keys))) ?? []
            for url in urls where url.pathExtension == "q" {
                let stem = url.deletingPathExtension()
                guard UUID(uuidString: stem.deletingPathExtension().lastPathComponent) != nil,
                      stem.pathExtension.count == 12, Int64(stem.pathExtension) != nil,
                      let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true,
                      let modified = info.contentModificationDate, now.timeIntervalSince(modified) > 72 * 3600 else { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func segments(_ name: UUID) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let prefix = name.uuidString + "."
        return files.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "q" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 清除任务与追加任务严格按提交顺序执行。逻辑撤权在上层同步完成。
    func remove(_ name: UUID) {
        io.async {
            for url in self.segments(name) { try? FileManager.default.removeItem(at: url) }
        }
    }

    // Keep an unterminated tail isolated: it may contain complete JSON or a torn write.
    private func endsAtRecordBoundary(_ url: URL, size: Int) throws -> Bool {
        guard size > 0 else { return true }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        try input.seek(toOffset: UInt64(size - 1))
        return try input.read(upToCount: 1)?.first == 10
    }

    func append(_ bytes: Data, to name: UUID, version: Int64, done: @escaping (String) -> Void) {
        io.async {
            do {
                let manager = FileManager.default
                let line = Data("\(version)|".utf8) + bytes
                try manager.createDirectory(at: self.directory, withIntermediateDirectories: true)
                // 小文件分段，避免每个批次确认都重写整个离线队列。
                let files = self.segments(name)
                let sizes = try files.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
                guard sizes.reduce(0, +) + line.count + 1 <= self.limit else { done("full"); return }
                let url: URL
                if let last = files.last, let size = sizes.last, size + line.count + 1 <= 128 * 1024,
                   try self.endsAtRecordBoundary(last, size: size) {
                    url = last
                } else {
                    let last = files.last?.deletingPathExtension().pathExtension ?? "0"
                    let index = String(format: "%012lld", (Int64(last) ?? 0) + 1)
                    url = self.directory.appendingPathComponent(name.uuidString + "." + index + ".q")
                }
                if !manager.fileExists(atPath: url.path) {
                    guard manager.createFile(atPath: url.path, contents: nil) else {
                        done("unavailable")
                        return
                    }
                }
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                let count = try file.seekToEnd()
                guard count + UInt64(line.count + 1) <= UInt64(self.limit) else {
                    done("full")
                    return
                }
                try file.write(contentsOf: line + Data([10]))
                try file.synchronize()
                done("queued")
            } catch { done("unavailable") }
        }
    }

    func batch(_ name: UUID, now: Int64, version: Int64, enabled: Set<String>) async throws -> Batch {
        try await withCheckedThrowingContinuation { continuation in
            io.async {
                do {
                    var batch = Batch()
                    if let url = self.segments(name).first {
                        batch.segment = url
                        let data = try Data(contentsOf: url, options: .mappedIfSafe)
                        var start = data.startIndex
                        while start < data.endIndex && batch.entries.count < 20 {
                            let end = data[start...].firstIndex(of: 10) ?? data.endIndex
                            let stored = data.subdata(in: start..<end)
                            let next = end == data.endIndex ? end : end + 1
                            start = next
                            guard let split = stored.firstIndex(of: 124),
                                  let source = Int64(String(decoding: stored.prefix(upTo: split), as: UTF8.self)) else {
                                batch.prefixLength = next
                                continue
                            }
                            let line = stored.subdata(in: (split + 1)..<stored.endIndex)
                            guard line.count <= 8192,
                                  let item = (try? JSONSerialization.jsonObject(with: line)) as? JSON,
                                  let id = item["eventId"] as? String, let event = item["eventName"] as? String,
                                  let time = (item["eventTime"] as? NSNumber)?.int64Value, time >= now - 259_200_000 else {
                                batch.prefixLength = next
                                continue
                            }
                            let checkout = event == "checkout_start"
                            if (!checkout && !enabled.contains(event)) || source <= 0 || source > version {
                                batch.discarded += 1
                                batch.prefixLength = next
                                continue
                            }
                            if checkout && !batch.entries.isEmpty { break }
                            if batch.bytes + line.count > 63 * 1024 { break }
                            batch.entries.append(Entry(id: id, bytes: line, stored: stored, checkout: checkout))
                            batch.bytes += line.count
                            batch.prefixLength = next
                            if checkout { break }
                        }
                    }
                    continuation.resume(returning: batch)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// 仅替换已读取的前缀，保留网络请求期间新到达的事件。
    func commit(_ name: UUID, batch: Batch, finished: Set<Int>) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            io.async {
                do {
                    guard let url = batch.segment else { throw NPError(NPErrorCode.badResponse, "Missing segment") }
                    let raw = try Data(contentsOf: url)
                    guard raw.count >= batch.prefixLength else { throw NPError(NPErrorCode.badResponse, "Queue changed") }
                    var next = Data()
                    for (index, entry) in batch.entries.enumerated() where !finished.contains(index) {
                        next.append(entry.stored)
                        next.append(10)
                    }
                    next.append(raw.dropFirst(batch.prefixLength))
                    if next.isEmpty {
                        try FileManager.default.removeItem(at: url)
                    } else {
                        try next.write(to: url, options: .atomic)
                    }
                    continuation.resume(returning: !self.segments(name).isEmpty)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
