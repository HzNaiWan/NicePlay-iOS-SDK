import Foundation

/// 仅为已有有效诊断许可的同一玩家保存一条短时失败记录。与详细日志队列隔离，不落盘。
public final class NPStartupDiagnostics: @unchecked Sendable {
    struct Permit: Equatable {
        let owner: String
        let policy: NPPurposePolicy
        let explicit: Bool
        let revision: UInt64

        func matches(_ other: Permit) -> Bool {
            owner == other.owner && policy.sameRules(as: other.policy) &&
                explicit == other.explicit && revision == other.revision
        }
    }

    private let lock = NSLock()
    private let clock: NPClock
    private var revision: UInt64 = 0
    private var permit: Permit?
    private var buffered: (Permit, NPSupportInfo, String)?

    init(clock: @escaping NPClock) { self.clock = clock }

    /// Check every online response, even if the SDK is still waiting for an agreement or UMP.
    /// A later return to a permitted region must not make an invalidated incident eligible again.
    public func refreshPolicy(_ policy: NPPurposePolicy?) {
        lock.lock(); defer { lock.unlock() }
        guard let policy, policy.region != "UNKNOWN", policy.valid(at: clock()) else {
            reset()
            return
        }
        if let previous = permit ?? buffered?.0,
           !previous.policy.sameRules(as: policy) ||
            !policy.permits(.diagnostics, choice: previous.explicit ? true : nil, at: clock()) {
            reset()
        }
    }

    public func authorize(player: String, policy: NPPurposePolicy, explicit: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard !player.isEmpty, policy.region != "UNKNOWN",
              policy.permits(.diagnostics, choice: explicit ? true : nil, at: clock()) else {
            reset()
            return
        }
        let playerKey = NPSigner.sha256Hex(Data(player.utf8))
        let candidate = Permit(owner: playerKey, policy: policy, explicit: explicit, revision: revision)
        if let previous = permit ?? buffered?.0, !candidate.matches(previous) { reset() }
        permit = Permit(owner: playerKey, policy: policy, explicit: explicit, revision: revision)
    }

    /// 临时重新连接不改变玩家选择。切号、撤回或策略不符则彻底销毁已缓存的一条记录。
    public func suspend() {
        lock.lock(); defer { lock.unlock() }
        permit = nil
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        reset()
    }

    private func reset() {
        permit = nil
        buffered = nil
        revision &+= 1
    }

    func capture(_ stage: NPSupportStage?) -> Permit? {
        guard stage == .initialization || stage == .login else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let permit, permit.policy.valid(at: clock()) else { return nil }
        return permit
    }

    func retain(_ failure: NPSupportInfo, error: NPError, captured: Permit?) {
        guard let captured, ["INIT", "LOGIN"].contains(failure.stage), !error.isCancelled else { return }
        lock.lock(); defer { lock.unlock() }
        guard let permit, captured.matches(permit), permit.policy.valid(at: clock()) else { return }
        let code: String
        if error.isNetwork {
            if error.message == "TIMEOUT" || error.message == "OFFLINE" { code = error.message }
            else if error.message.range(of: #"\AHTTP [1-5][0-9]{2}\z"#, options: .regularExpression) != nil {
                code = "HTTP_" + error.message.suffix(3)
            } else { code = "NETWORK" }
        } else {
            code = (-999_999...999_999).contains(error.code) ? "SDK_\(error.code)" : "UNKNOWN"
        }
        buffered = (permit, failure, code)
    }

    /// 取出即删除，即使上传超时或被网关拒绝也不重试。
    func take() -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        guard let permit, let (old, entry, code) = buffered else { return nil }
        buffered = nil
        let now = clock()
        guard old.matches(permit), permit.policy.valid(at: now),
              now >= entry.timeMs, now - entry.timeMs < 600_000 else { return nil }
        return ["traceId": entry.traceId, "stage": entry.stage, "code": code, "timeMs": entry.timeMs,
                "purposeVersion": permit.policy.version, "choiceSource": permit.explicit ? "EXPLICIT" : "DEFAULT"]
    }
}
