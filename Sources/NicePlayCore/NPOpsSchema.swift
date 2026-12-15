import Foundation
import CoreFoundation

/// 持久化前检查字段范围。业务枚举、资产变化和去重仍由数据服务判定。
enum NPOpsSchema {
    private static let fields: [String: (String, String)] = [
        "daily_active": ("", ""),
        "checkout_start": ("orderId", ""),
        "offer_view": ("viewId productId entryScene", "blockId"),
        "board_enter": ("visitId energy freeSlots activeOrderCount", ""),
        "generator_produce": ("produceId generatorId generatorLevel energyCost drops freeSlotsAfter", ""),
        "produce_blocked": ("blockId generatorId reason energy freeSlots", "missingEnergy cooldownLeftS"),
        "energy_change": ("flowId reason delta balanceBefore balanceAfter", "refId"),
        "item_merge": ("mergeId chainId inputItemId inputLevel outputItemId outputLevel freeSlotsAfter", ""),
        "board_full": ("fullId triggerAction mergeablePairs", ""),
        "board_space_restored": ("fullId action freeSlotsAfter", ""),
        "order_created": ("orderInstanceId templateId needs rewards", ""),
        "order_ready": ("orderInstanceId readySource", ""),
        "order_delivered": ("orderInstanceId spentItems rewards", ""),
        "item_removed": ("actionId action itemId level qty rewards", "fullId"),
        "storage_move": ("actionId direction itemId level qty storageFreeSlots", "fullId"),
        "order_closed": ("orderInstanceId reason missingItems", "")
    ]

    private static func integer(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let result = Int64(n.stringValue) else { return nil }
        return result
    }

    private static func inventory(_ field: String, _ value: Any) -> Bool {
        guard let items = value as? [JSON], items.count <= 50, field == "rewards" || !items.isEmpty else { return false }
        for item in items {
            guard let qty = integer(item["qty"]), qty > 0 else { return false }
            if let id = item["itemId"] as? String, item.count == 3, NPOps.identifier(id),
               let level = integer(item["level"]), level >= 0 { continue }
            if field == "rewards", let id = item["resourceId"] as? String, item.count == 2, NPOps.identifier(id) { continue }
            return false
        }
        return true
    }

    static func valid(_ name: String, params: JSON, board: String?) -> Bool {
        if name.hasPrefix("custom_") {
            guard board == nil, params.count <= 12 else { return false }
            for (key, value) in params {
                guard key.range(of: #"\A[a-z][a-zA-Z0-9]{0,23}\z"#, options: .regularExpression) != nil else { return false }
                if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() { continue }
                if let n = integer(value), Int32(exactly: n) != nil { continue }
                if let text = value as? String,
                   text.range(of: #"\A[a-zA-Z0-9_]{1,32}\z"#, options: .regularExpression) != nil { continue }
                return false
            }
            return true
        }
        let needsBoard = !["daily_active", "offer_view", "checkout_start"].contains(name)
        guard let (required, optional) = fields[name], needsBoard == (board != nil) else { return false }
        let requiredKeys = Set(required.split(separator: " ").map(String.init))
        let optionalKeys = Set(optional.split(separator: " ").map(String.init))
        guard requiredKeys.isSubset(of: params.keys) else { return false }
        for (key, value) in params {
            guard requiredKeys.contains(key) || optionalKeys.contains(key) else { return false }
            if optionalKeys.contains(key), value is NSNull { continue }
            if ["drops", "rewards", "needs", "spentItems", "missingItems"].contains(key) {
                guard inventory(key, value) else { return false }
            } else if key.hasSuffix("Id") || ["entryScene", "reason", "action", "direction", "readySource", "triggerAction"].contains(key) {
                guard let text = value as? String, NPOps.identifier(text) else { return false }
            } else {
                guard let n = integer(value), key == "delta" || n >= 0 else { return false }
            }
        }
        if name == "offer_view" {
            return NPOps.checkoutContext(params.compactMapValues { $0 as? String }) != nil
        }
        return true
    }
}
