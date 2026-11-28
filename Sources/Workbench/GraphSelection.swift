import Foundation

/// 關聯圖選取（紫框）的純邏輯：由目前現用聊天室推導關聯圖應高亮的節點 id。
/// 不在圖中時一律清掉紫框（回傳 nil），避免紫框停在舊節點上誤導使用者。
enum GraphSelection {
    /// 依目前關聯圖的節點 id 集合，回傳現用聊天室對應的節點 id。
    /// - 現用聊天室在圖裡 → 回傳該 id
    /// - 現用聊天室不在圖裡 → nil（清掉紫框）
    /// - 現用聊天室為 nil → nil（不選）
    static func nodeID(forActive activeID: UUID?, in nodeIDs: Set<UUID>) -> UUID? {
        guard let activeID, nodeIDs.contains(activeID) else { return nil }
        return activeID
    }

    /// 依目前關聯圖的完整節點清單解析現用聊天室對應的節點 id。
    /// 區長併入區節點時透過 `representedConversationID` 對回該區節點 id，
    /// 沒有代表對話的純區節點（`kind == .area` 且 `representedConversationID == nil`）不列入匹配。
    static func nodeID(forActive activeID: UUID?, inNodes nodes: [GraphNodeInfo]) -> UUID? {
        guard let activeID else { return nil }
        for node in nodes {
            if let representedID = node.representedConversationID {
                if representedID == activeID { return node.id }
            } else if node.kind != .area, node.id == activeID {
                return node.id
            }
        }
        return nil
    }

    /// 同步關聯圖選取（紫框）的純狀態轉移：
    /// 只有在「現用聊天室改變」或「目前 Session 改變」時，才依新現用聊天室重算紫框；
    /// 兩者皆未變時（例如調整分割大小、切換縮放、重新命名 Window 等無關版面操作），
    /// 保留使用者目前在圖上點選的節點，不得重設。
    static func syncedSelection(
        currentSelection: UUID?,
        previousActive: UUID?,
        active: UUID?,
        previousSession: UUID?,
        session: UUID?,
        in nodeIDs: Set<UUID>
    ) -> UUID? {
        guard active != previousActive || session != previousSession else {
            return currentSelection
        }
        return nodeID(forActive: active, in: nodeIDs)
    }
}
