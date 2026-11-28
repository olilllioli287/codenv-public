import Foundation
import XCTest
@testable import Workbench

final class GraphSelectionTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var savedSelectedChat: UUID?

    override func setUp() {
        super.setUp()
        savedSelectedChat = RightPanelModel.shared.selectedChat
    }

    override func tearDown() {
        RightPanelModel.shared.unbindSelection()
        RightPanelModel.shared.selectedChat = savedSelectedChat
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "graph-sel-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - 1. 純函式：GraphSelection.nodeID(forActive:in:)

    func testNodeIDInSetReturnsActiveWhenPresent() {
        let chiefID = UUID()
        let workerID = UUID()
        let nodeIDs: Set<UUID> = [chiefID, workerID]

        XCTAssertEqual(GraphSelection.nodeID(forActive: chiefID, in: nodeIDs), chiefID)
        XCTAssertEqual(GraphSelection.nodeID(forActive: workerID, in: nodeIDs), workerID)
    }

    func testNodeIDInSetClearsWhenActiveIsOutsideGraph() {
        let chiefID = UUID()
        let workerID = UUID()
        let foreignID = UUID()
        let nodeIDs: Set<UUID> = [chiefID, workerID]

        XCTAssertNil(
            GraphSelection.nodeID(forActive: foreignID, in: nodeIDs),
            "切到不在這張關聯圖裡的聊天室時應清掉紫框（回傳 nil）"
        )
    }

    func testNodeIDInSetReturnsNilWhenActiveIsNilOrGraphEmpty() {
        let someID = UUID()
        XCTAssertNil(GraphSelection.nodeID(forActive: nil, in: [someID]))
        XCTAssertNil(GraphSelection.nodeID(forActive: someID, in: Set<UUID>()))
        XCTAssertNil(GraphSelection.nodeID(forActive: nil, in: Set<UUID>()))
    }

    // MARK: - 2. 純函式：GraphSelection.nodeID(forActive:inNodes:)

    func testNodeIDInNodesMatchesCenterChatAndAreaLeadAndIgnoresUnledArea() {
        let chiefID = UUID()
        let areaGroupWithLead = UUID()
        let areaLeadConvID = UUID()
        let unledAreaGroupID = UUID()
        let workerID = UUID()
        let foreignID = UUID()

        let nodes: [GraphNodeInfo] = [
            GraphNodeInfo(id: chiefID, kind: .center, title: "codenv", parent: nil, state: .idle, context: nil, placed: true, hue: 0),
            GraphNodeInfo(
                id: areaLeadConvID,
                kind: .area,
                title: "施工班（區長：副把手）",
                parent: chiefID,
                state: .idle,
                context: nil,
                placed: true,
                hue: 0.1,
                rawTitle: "副把手",
                isAreaLead: true,
                areaGroupID: areaGroupWithLead,
                representedConversationID: areaLeadConvID,
                areaLeadID: areaLeadConvID,
                areaLeadName: "副把手"
            ),
            GraphNodeInfo(
                id: unledAreaGroupID,
                kind: .area,
                title: "研究區",
                parent: chiefID,
                state: .idle,
                context: nil,
                placed: true,
                hue: 0.3,
                rawTitle: "研究區",
                isAreaLead: false,
                areaGroupID: unledAreaGroupID,
                representedConversationID: nil
            ),
            GraphNodeInfo(id: workerID, kind: .chat, title: "施工-sonnet", parent: areaLeadConvID, state: .working, context: nil, placed: true, hue: 0.1)
        ]

        XCTAssertEqual(GraphSelection.nodeID(forActive: chiefID, inNodes: nodes), chiefID)
        XCTAssertEqual(GraphSelection.nodeID(forActive: workerID, inNodes: nodes), workerID)
        XCTAssertEqual(GraphSelection.nodeID(forActive: areaLeadConvID, inNodes: nodes), areaLeadConvID)
        XCTAssertNil(GraphSelection.nodeID(forActive: unledAreaGroupID, inNodes: nodes), "無代表對話的純區節點不應被當成聊天室選取")
        XCTAssertNil(GraphSelection.nodeID(forActive: foreignID, inNodes: nodes), "不在圖中的聊天室應清掉紫框")
        XCTAssertNil(GraphSelection.nodeID(forActive: nil, inNodes: nodes), "現用聊天室為 nil 時不選")
    }

    func testNodeIDInNodesMapsRepresentedConversationIDWhenNodeIDDiffers() {
        let nodeID = UUID()
        let representedConvID = UUID()
        let node = GraphNodeInfo(
            id: nodeID,
            kind: .area,
            title: "區（區長：甲）",
            parent: nil,
            state: .idle,
            context: nil,
            placed: true,
            hue: 0.2,
            rawTitle: "甲",
            isAreaLead: true,
            representedConversationID: representedConvID
        )
        XCTAssertEqual(GraphSelection.nodeID(forActive: representedConvID, inNodes: [node]), nodeID)
    }

    // MARK: - 2b. 純函式：GraphSelection.syncedSelection

    func testSyncedSelectionPreservesManualSelectionWhenActiveAndSessionUnchanged() {
        let sessionA = UUID()
        let chiefID = UUID()
        let workerID = UUID()
        let nodesA: Set<UUID> = [chiefID, workerID]

        // 現用聊天室與 Session 都沒變（無關版面操作觸發同步）：必須保留使用者手動點選的 workerID
        let kept = GraphSelection.syncedSelection(
            currentSelection: workerID,
            previousActive: chiefID,
            active: chiefID,
            previousSession: sessionA,
            session: sessionA,
            in: nodesA
        )
        XCTAssertEqual(kept, workerID, "現用聊天室與 Session 皆未變時，不應重設使用者在圖上手動點的選取")

        // 即使手動清成 nil、兩者都沒變也不該跳回 chiefID
        let keptNil = GraphSelection.syncedSelection(
            currentSelection: nil,
            previousActive: chiefID,
            active: chiefID,
            previousSession: sessionA,
            session: sessionA,
            in: nodesA
        )
        XCTAssertNil(keptNil)
    }

    func testSyncedSelectionRecomputesWhenActiveChatOrSessionChanges() {
        let sessionA = UUID()
        let sessionB = UUID()
        let chiefA = UUID()
        let workerA = UUID()
        let foreignB = UUID()
        let nodesA: Set<UUID> = [chiefA, workerA]
        let nodesB: Set<UUID> = [foreignB]

        // 現用聊天室改變 → 覆蓋原本手動點選，改跟新現用聊天室
        let moved = GraphSelection.syncedSelection(
            currentSelection: workerA,
            previousActive: workerA,
            active: chiefA,
            previousSession: sessionA,
            session: sessionA,
            in: nodesA
        )
        XCTAssertEqual(moved, chiefA)

        // 現用聊天室換成不在圖中的聊天室 → 清掉紫框
        let cleared = GraphSelection.syncedSelection(
            currentSelection: workerA,
            previousActive: chiefA,
            active: foreignB,
            previousSession: sessionA,
            session: sessionA,
            in: nodesA
        )
        XCTAssertNil(cleared)

        // 現用聊天室同為 nil 但切換 Session → 重算並清掉上一個 Session 手動點選的殘留節點
        let switchedEmptySession = GraphSelection.syncedSelection(
            currentSelection: workerA,
            previousActive: nil,
            active: nil,
            previousSession: sessionA,
            session: sessionB,
            in: nodesB
        )
        XCTAssertNil(switchedEmptySession, "換 Session 時即使兩邊現用聊天室皆為 nil，也應重算並清掉舊圖殘留紫框")
    }

    // MARK: - 3. 整合：Store 切換單一來源驅動 RightPanelModel.selectedChat

    private struct TwoCommanderFixture {
        let store: Store
        let sessionA: UUID
        let sessionB: UUID
        let chiefA: UUID
        let workerA: UUID
        let areaLeadA: UUID
        let archivedA: UUID
        let browserA: UUID
        let chiefB: UUID
        let foreignB: UUID
    }

    private func makeFixture() throws -> TwoCommanderFixture {
        let root = try makeTempDir("graph-sel-store")
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let projADir = root.appendingPathComponent("proj-a", isDirectory: true)
        let projBDir = root.appendingPathComponent("proj-b", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projADir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projBDir, withIntermediateDirectories: true)

        let store = Store(directory: stateDir)

        let groupA = ConvGroup(name: "CmdAGroup")
        var subAreaA = ConvGroup(name: "施工班", parentID: groupA.id)
        let groupB = ConvGroup(name: "CmdBGroup")

        let projA = Project(name: "proj-a", path: projADir.path, groupID: groupA.id)
        let projB = Project(name: "proj-b", path: projBDir.path, groupID: groupB.id)

        var chiefA = Conversation(projectID: projA.id, title: "codenv")
        chiefA.groupID = groupA.id
        chiefA.renamed = true

        var workerA = Conversation(projectID: projA.id, title: "施工-sonnet")
        workerA.groupID = subAreaA.id
        workerA.renamed = true

        var areaLeadA = Conversation(projectID: projA.id, title: "副把手")
        areaLeadA.groupID = subAreaA.id
        areaLeadA.renamed = true
        subAreaA.areaLeadID = areaLeadA.id

        var archivedA = Conversation(projectID: projA.id, title: "已封存室")
        archivedA.groupID = groupA.id
        archivedA.manualArchive = true
        archivedA.archiveReadmeAt = Date()

        var browserA = Conversation(projectID: projA.id, title: "網頁")
        browserA.groupID = groupA.id
        browserA.browser = "https://example.com"

        var chiefB = Conversation(projectID: projB.id, title: "別的總指揮")
        chiefB.groupID = groupB.id
        chiefB.renamed = true

        var foreignB = Conversation(projectID: projB.id, title: "別組聊天室")
        foreignB.groupID = groupB.id
        foreignB.renamed = true

        // Session A：分頁 0 = chiefA、分頁 1 = split(workerA, areaLeadA)、分頁 2 = foreignB（不在圖 A）、分頁 3 = archivedA、分頁 4 = 空 Window
        let wA0 = WindowLayout(name: "1", root: .leaf(chiefA.id), focused: chiefA.id)
        let wA1 = WindowLayout(name: "2", root: .split(vertical: false, ratio: 0.5, a: .leaf(workerA.id), b: .leaf(areaLeadA.id)), focused: workerA.id)
        let wA2 = WindowLayout(name: "3", root: .leaf(foreignB.id), focused: foreignB.id)
        let wA3 = WindowLayout(name: "4", root: .leaf(archivedA.id), focused: archivedA.id)
        let wA4 = WindowLayout(name: "5", root: nil, focused: nil)
        let sA = SessionLayout(name: "CmdA", windows: [wA0, wA1, wA2, wA3, wA4], current: wA1.id, groups: [groupA.id], chief: chiefA.id)

        let wB0 = WindowLayout(name: "1", root: .leaf(chiefB.id), focused: chiefB.id)
        let sB = SessionLayout(name: "CmdB", windows: [wB0], current: wB0.id, groups: [groupB.id], chief: chiefB.id)

        store.groups = [groupA, subAreaA, groupB]
        store.projects = [projA, projB]
        store.conversations = [chiefA, workerA, areaLeadA, archivedA, browserA, chiefB, foreignB]
        store.sessions = [sA, sB]
        store.currentSession = sA.id
        store.selected = workerA.id

        return TwoCommanderFixture(
            store: store,
            sessionA: sA.id,
            sessionB: sB.id,
            chiefA: chiefA.id,
            workerA: workerA.id,
            areaLeadA: areaLeadA.id,
            archivedA: archivedA.id,
            browserA: browserA.id,
            chiefB: chiefB.id,
            foreignB: foreignB.id
        )
    }

    func testTabSidebarShortcutAndFocusSwitchesDriveGraphSelection() throws {
        let fx = try makeFixture()
        let panel = RightPanelModel.shared
        panel.bindSelection(to: fx.store)

        // 初始：在 workerA
        XCTAssertEqual(panel.selectedChat, fx.workerA)

        // 1) 上方分頁列切換到總指揮（toggleWindowSelection(at: 0)）
        fx.store.toggleWindowSelection(at: 0)
        XCTAssertEqual(fx.store.selected, fx.chiefA)
        XCTAssertEqual(panel.selectedChat, fx.chiefA, "從分頁列切到 codenv 後，紫框應跟著移到 codenv")

        // 2) 模擬單擊圖上另一節點：在現用聊天室與 Session 沒變時應保留單擊選取（按 i 看資訊用）
        panel.selectedChat = fx.workerA
        XCTAssertEqual(panel.selectedChat, fx.workerA)

        // 再點一次已經是現用的分頁（分頁列 onSelect(0)）：現用聊天室未變，不應重設使用者手動選取
        fx.store.toggleWindowSelection(at: 0)
        XCTAssertEqual(fx.store.selected, fx.chiefA)
        XCTAssertEqual(panel.selectedChat, fx.workerA, "重覆點目前分頁未改變現用聊天室，不應把手動選取跳回總指揮")

        // 3) 快捷鍵切下一個 Window（selectWindow(offset: 1) → 分頁 1 的 workerA）
        fx.store.selectWindow(offset: 1)
        XCTAssertEqual(fx.store.selected, fx.workerA)
        XCTAssertEqual(panel.selectedChat, fx.workerA)

        // 4) 分割格內切焦點（⌘ ] → focusCycle(1) → areaLeadA 區長節點）
        fx.store.focusCycle(1)
        XCTAssertEqual(fx.store.selected, fx.areaLeadA)
        XCTAssertEqual(panel.selectedChat, fx.areaLeadA, "切到區長聊天室時，紫框應移到區長對應節點")

        // 5) 側欄點擊（store.open）切回 chiefA
        fx.store.open(fx.chiefA)
        XCTAssertEqual(fx.store.selected, fx.chiefA)
        XCTAssertEqual(panel.selectedChat, fx.chiefA)

        // 6) 關聯圖雙擊叫出（summonConversation）切到 workerA
        fx.store.summonConversation(fx.workerA, inSession: fx.sessionA)
        XCTAssertEqual(fx.store.selected, fx.workerA)
        XCTAssertEqual(panel.selectedChat, fx.workerA)
    }

    func testUnrelatedLayoutOperationsPreserveManualGraphSelection() throws {
        let fx = try makeFixture()
        let panel = RightPanelModel.shared
        panel.bindSelection(to: fx.store)

        // 初始停在分頁 1：split(workerA, areaLeadA)，現用聊天室＝workerA
        XCTAssertEqual(fx.store.selected, fx.workerA)
        XCTAssertEqual(panel.selectedChat, fx.workerA)

        // 使用者在關聯圖上手動點選總指揮節點（現用聊天室維持 workerA）
        panel.selectedChat = fx.chiefA
        XCTAssertEqual(panel.selectedChat, fx.chiefA)

        // 1) 調整分割大小（resize 經 editWindow → syncSelection）：比例真的改變，但紫框不得跳回 workerA
        fx.store.resize(dx: 1, dy: 0)
        if case .split(_, let ratio, _, _) = fx.store.currentWindow?.root {
            XCTAssertEqual(ratio, 0.54, accuracy: 1e-6, "resize 應實際改變分割比例")
        } else {
            XCTFail("分頁 1 應維持分割版面")
        }
        XCTAssertEqual(fx.store.selected, fx.workerA)
        XCTAssertEqual(panel.selectedChat, fx.chiefA, "resize 不改現用聊天室，不得重設關聯圖手動選取")

        // 2) 切換放大（toggleZoom 經 editWindow → syncSelection）
        fx.store.toggleZoom()
        XCTAssertEqual(fx.store.currentWindow?.zoomed, true)
        XCTAssertEqual(panel.selectedChat, fx.chiefA, "toggleZoom 不得重設關聯圖手動選取")

        // 3) 重新命名目前 Window（renameWindow 經 editWindow → syncSelection）
        fx.store.renameWindow("工作分割窗")
        XCTAssertEqual(fx.store.currentWindow?.name, "工作分割窗")
        XCTAssertEqual(panel.selectedChat, fx.chiefA, "renameWindow 不得重設關聯圖手動選取")

        // 4) ensureLayout 與移除其他分頁上的對話（皆會呼叫 syncSelection，但不改現用聊天室）
        fx.store.ensureLayout()
        XCTAssertEqual(panel.selectedChat, fx.chiefA, "ensureLayout 不得重設關聯圖手動選取")
        fx.store.unplace(fx.foreignB)
        XCTAssertEqual(fx.store.selected, fx.workerA)
        XCTAssertEqual(panel.selectedChat, fx.chiefA, "移除其他分頁的格子不改現用聊天室，不得重設關聯圖手動選取")

        // 5) 真正切換現用聊天室（focusCycle → areaLeadA）後，紫框仍正常跟隨
        fx.store.focusCycle(1)
        XCTAssertEqual(fx.store.selected, fx.areaLeadA)
        XCTAssertEqual(panel.selectedChat, fx.areaLeadA, "現用聊天室真的改變時，紫框應跟著切到新聊天室")

        // 6) 兩個 Session 的目前 Window 皆為空（selected 同為 nil）時，換 Session 仍應清掉舊圖手動選取
        fx.store.toggleWindowSelection(at: 4)   // Session A 的空 Window
        XCTAssertNil(fx.store.selected)
        panel.selectedChat = fx.workerA
        fx.store.renameWindow("空白分頁")
        XCTAssertEqual(panel.selectedChat, fx.workerA, "空分頁上做無關版面操作也不應重設手動選取")
        if let sbIndex = fx.store.sessions.firstIndex(where: { $0.id == fx.sessionB }) {
            let emptyB = WindowLayout(name: "2", root: nil, focused: nil)
            fx.store.sessions[sbIndex].windows.append(emptyB)
            fx.store.sessions[sbIndex].current = emptyB.id
        }
        fx.store.selectSession(fx.sessionB)
        XCTAssertNil(fx.store.selected)
        XCTAssertNil(panel.selectedChat, "切換 Session 時即使兩邊現用聊天室皆為 nil，也應清掉上一個 Session 的手動選取")
    }

    func testNotInGraphChatsAndNilClearPurpleSelectionAndSwitchingCommanderFollows() throws {
        let fx = try makeFixture()
        let panel = RightPanelModel.shared
        panel.bindSelection(to: fx.store)
        XCTAssertEqual(panel.selectedChat, fx.workerA)

        // 切到分頁 2：別的總指揮的聊天室（不在圖 A 裡）→ 清掉紫框
        fx.store.toggleWindowSelection(at: 2)
        XCTAssertEqual(fx.store.selected, fx.foreignB)
        XCTAssertNil(panel.selectedChat, "切到不在目前關聯圖裡的別組聊天室應清掉紫框")

        // 切回分頁 0（在圖 A 裡）→ 紫框恢復
        fx.store.toggleWindowSelection(at: 0)
        XCTAssertEqual(panel.selectedChat, fx.chiefA)

        // 切到分頁 3：已封存聊天室（不在圖 A 裡）→ 清掉紫框
        fx.store.toggleWindowSelection(at: 3)
        XCTAssertEqual(fx.store.selected, fx.archivedA)
        XCTAssertNil(panel.selectedChat, "切到已封存聊天室應清掉紫框")

        // 切到分頁 4：空 Window（selected == nil）→ 清掉紫框
        fx.store.toggleWindowSelection(at: 0)
        XCTAssertEqual(panel.selectedChat, fx.chiefA)
        fx.store.toggleWindowSelection(at: 4)
        XCTAssertNil(fx.store.selected)
        XCTAssertNil(panel.selectedChat, "現用聊天室為 nil 時應不選")

        // 切到別的總指揮 Session B → 紫框跟到 Session B 的現用聊天室 chiefB
        fx.store.selectSession(fx.sessionB)
        XCTAssertEqual(fx.store.selected, fx.chiefB)
        XCTAssertEqual(panel.selectedChat, fx.chiefB, "切到別的總指揮時，紫框應移到該總指揮圖上的現用聊天室")

        // 瀏覽器對話不在關聯圖對話清單內
        XCTAssertFalse(RPData.graphConversationNodeIDs(fx.store).contains(fx.browserA))
    }
}
