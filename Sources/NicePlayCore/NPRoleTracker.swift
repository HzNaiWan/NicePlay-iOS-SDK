import Foundation

/// 角色上报。记住最近一次上报的角色（下单时用来补角色信息），
/// 没网或没登录时先把上报存在本地，之后 `flush()` 补报。
public actor NPRoleTracker {
    public static let keyLast = "np.role.last"
    public static let keyPending = "np.role.pending"
    public static let keyEntered = "np.role.entered"
    private static let pendingMax = 20
    private static let enteredMax = 200

    private let api: NPAPI
    // 存储本身是线程安全的，`lastRole` 要能不经过 actor 直接读
    private nonisolated(unsafe) let store: NPStore

    public init(api: NPAPI, store: NPStore) {
        self.api = api
        self.store = store
    }

    /// 最近一次上报的角色，没有为 nil。退出登录时清掉
    public nonisolated var lastRole: NPRole? {
        guard let text = store.string(NPRoleTracker.keyLast), let data = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return NPRole(json: json)
    }

    /// 上报一次。
    /// - Returns: 这个角色是不是第一次在这台设备上进入游戏（只对 `NPRoleEvent.enter` 有意义）
    /// - Throws: 参数不对等服务器明确拒绝的情况；连不上服务器不抛，留到下次补报
    @discardableResult
    public func report(event: String, role: NPRole, online: Bool) async throws -> Bool {
        if role.roleId.trimmingCharacters(in: .whitespaces).isEmpty { throw NPError(NPErrorCode.badRequest, "roleId is required") }
        store.set(NPRoleTracker.keyLast, NPRoleTracker.text(role.toJSON()))
        var first = false
        if event == NPRoleEvent.enter {
            let key = (role.serverId ?? "") + "/" + role.roleId
            var entered = store.string(NPRoleTracker.keyEntered)?.components(separatedBy: "\n") ?? []
            if !entered.contains(key) {
                first = true
                entered.append(key)
                store.set(NPRoleTracker.keyEntered, entered.suffix(NPRoleTracker.enteredMax).joined(separator: "\n"))
            }
        }
        if !online {
            enqueue(event, role)
            return first
        }
        do {
            try await api.reportRole(event: event, role: role)
        } catch let error as NPError {
            if error.isNetwork { enqueue(event, role) } else { throw error }
        }
        return first
    }

    /// 补报之前没发出去的上报。仍然连不上就留着；服务器拒绝的直接丢掉
    public func flush() async {
        let pending = self.pending()
        if pending.isEmpty { return }
        var left = [[String: Any]]()
        var stopped = false
        for item in pending {
            if stopped {
                left.append(item)
                continue
            }
            do {
                try await api.reportRole(event: item.str("event"), role: NPRole(json: item))
            } catch let error as NPError {
                if error.isNetwork || error.code == NPErrorCode.notLoggedIn {
                    stopped = true
                    left.append(item)
                }
            } catch {
                stopped = true
                left.append(item)
            }
        }
        store.set(NPRoleTracker.keyPending, left.isEmpty ? nil : NPRoleTracker.text(left))
    }

    /// 退出登录、换号时调用：角色属于上一个玩家，不能带到下一个玩家身上
    public func clear() {
        store.set(NPRoleTracker.keyLast, nil)
        store.set(NPRoleTracker.keyPending, nil)
    }

    private func enqueue(_ event: String, _ role: NPRole) {
        var item = role.toJSON()
        item["event"] = event
        // 只留最近的几条，升级这类高频事件不值得无限攒
        var next = Array(pending().suffix(NPRoleTracker.pendingMax - 1))
        next.append(item)
        store.set(NPRoleTracker.keyPending, NPRoleTracker.text(next))
    }

    private func pending() -> [[String: Any]] {
        guard let text = store.string(NPRoleTracker.keyPending), let data = text.data(using: .utf8) else { return [] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    }

    private static func text(_ json: Any) -> String? {
        (try? JSONSerialization.data(withJSONObject: json)).map { String(decoding: $0, as: UTF8.self) }
    }
}
