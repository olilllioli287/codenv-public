import AppKit
import XCTest
@testable import Workbench

/// 規格 2.6「移除 Argon 並遷移至 Carbon」遷移矩陣單元測試（全程隔離於暫存目錄，絕不碰正式 state.json／正式偏好／真 agy）。
final class ArgonMigrationTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var savedDefaultModel: String?
    private var savedAgyEnabled: Bool = true
    private var savedAgyConversations: Any?
    private var hadDefaultModelKey = false
    private var hadAgyEnabledKey = false

    override func setUp() {
        super.setUp()
        hadDefaultModelKey = appDefaults.object(forKey: "defaultModel") != nil
        savedDefaultModel = Prefs.shared.defaultModel
        hadAgyEnabledKey = appDefaults.object(forKey: "agyEnabled") != nil
        savedAgyEnabled = Prefs.shared.agyEnabled
        savedAgyConversations = appDefaults.object(forKey: "agyConversations")
    }

    override func tearDown() {
        if hadDefaultModelKey {
            Prefs.shared.defaultModel = savedDefaultModel
        } else {
            Prefs.shared.defaultModel = nil
            appDefaults.removeObject(forKey: "defaultModel")
        }
        if hadAgyEnabledKey {
            Prefs.shared.agyEnabled = savedAgyEnabled
        } else {
            appDefaults.removeObject(forKey: "agyEnabled")
        }
        if let savedAgyConversations {
            appDefaults.set(savedAgyConversations, forKey: "agyConversations")
        } else {
            appDefaults.removeObject(forKey: "agyConversations")
        }
        for dir in tempDirs {
            // 若測試設過 0555 唯讀目錄，先恢復寫權限再清暫存
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("argon-mig-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func writeStateJSON(
        in dir: URL,
        filename: String = "state.json",
        projects: [Project],
        conversations: [Conversation],
        sessions: [SessionLayout]? = nil,
        groups: [ConvGroup]? = nil
    ) throws -> URL {
        struct RawState: Encodable {
            var projects: [Project]
            var conversations: [Conversation]
            var sessions: [SessionLayout]?
            var groups: [ConvGroup]?
        }
        let state = RawState(projects: projects, conversations: conversations, sessions: sessions, groups: groups)
        let data = try JSONEncoder().encode(state)
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url)
        return url
    }

    private func decodeConversations(from url: URL) throws -> [Conversation] {
        struct RawState: Decodable { var conversations: [Conversation] }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(RawState.self, from: data).conversations
    }

    private func makeTheme() -> Theme {
        Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
    }

    // MARK: - 模型清單與遷移對應純函式驗證

    func testAgyModelCatalogRemovesArgonAndAddsCarbonWithoutXHigh() {
        let ids = AgyBridge.models.map(\.id)
        XCTAssertTrue(ids.contains("gemini-4-carbon-high"), "AgyBridge.models 必須包含 gemini-4-carbon-high")
        XCTAssertFalse(ids.contains(where: { $0.lowercased().contains("argon") }), "AgyBridge.models 不得再包含任何 argon 模型")
        XCTAssertFalse(ids.contains("gemini-pro-orchestrator-g1-pro"), "已下架的 Orchestrator (Argon) 必須自選單移除")
        XCTAssertFalse(AgyBridge.fixedModels.contains("gemini-pro-orchestrator-g1-pro"))
        XCTAssertTrue(AgyBridge.fixedModels.contains("gpt-oss-120b-medium"))
        XCTAssertEqual(AgyBridge.name("gemini-4-carbon-high"), "Gemini 4 Carbon")
        XCTAssertEqual(AgyBridge.name("gemini-4-carbon-low"), "Gemini 4 Carbon")
        XCTAssertEqual(AgyBridge.levels(for: "gemini-4-carbon-high"), ["low", "medium", "high"], "Carbon 實查無 xhigh")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-carbon-high", effort: "low"), "gemini-4-carbon-low")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-carbon-high", effort: "xhigh"), "gemini-4-carbon-high", "Carbon 不支援 xhigh 時應維持 high")

        // 精確遷移表（含前綴、無前綴、大小寫、xhigh 降階、未知尾碼、Orchestrator、非 Argon 不誤傷）
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-4-argon-low"), "agy:gemini-4-carbon-low")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-4-argon-medium"), "agy:gemini-4-carbon-medium")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-4-argon-high"), "agy:gemini-4-carbon-high")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-4-argon-xhigh"), "agy:gemini-4-carbon-high")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-4-argon"), "agy:gemini-4-carbon-high")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-4-argon-preview"), "agy:gemini-4-carbon-high")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-pro-orchestrator-g1-pro"), "agy:gemini-4-carbon-high")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-pro-orchestrator-argon"), "agy:gemini-4-carbon-high")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "AGY:Gemini-4-Argon-Low"), "agy:gemini-4-carbon-low")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "gemini-4-argon-low"), "gemini-4-carbon-low")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "gemini-4-argon-xhigh"), "gemini-4-carbon-high")
        XCTAssertEqual(AgyBridge.carbonModel(forLegacyArgon: "gemini-pro-orchestrator-g1-pro"), "gemini-4-carbon-high")

        XCTAssertNil(AgyBridge.carbonModel(forLegacyArgon: "sonnet"))
        XCTAssertNil(AgyBridge.carbonModel(forLegacyArgon: "codex:gpt-6-luna"))
        XCTAssertNil(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-4-hydrogen-xhigh"))
        XCTAssertNil(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-4-carbon-high"))
        XCTAssertNil(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-pro-orchestrator"))
        XCTAssertNil(AgyBridge.carbonModel(forLegacyArgon: "agy:gemini-pro-orchestrator-neon"))

        XCTAssertEqual(AgyBridge.sanitizedEffort(for: "agy:gemini-4-carbon-low", effort: "low"), "low")
        XCTAssertEqual(AgyBridge.sanitizedEffort(for: "agy:gemini-4-carbon-high", effort: "MEDIUM"), "medium")
        XCTAssertNil(AgyBridge.sanitizedEffort(for: "agy:gemini-4-carbon-high", effort: "xhigh"))
        XCTAssertNil(AgyBridge.sanitizedEffort(for: "agy:gemini-4-carbon-high", effort: "ultra"))
        XCTAssertNil(AgyBridge.sanitizedEffort(for: "agy:gemini-4-carbon-high", effort: nil))
    }

    // MARK: - 矩陣 1：一般聊天室遷移、保留強度與對話編號、紀錄路徑不變、一次性提示生命週期

    @MainActor
    func testMatrix1GeneralArgonLowConversationMigratesPreservingEffortAndSession() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("m1")
        let proj = Project(name: "p1", path: dir.path)
        var conv = Conversation(projectID: proj.id, title: "一般阿公對話")
        conv.model = "agy:gemini-4-argon-low"
        conv.effort = "low"
        AgyBridge.setConversation("agy-conv-legacy-001", for: conv.claudeSession)
        let expectedTranscript = AgyBridge.transcript(for: conv.claudeSession)
        let stateURL = try writeStateJSON(in: dir, projects: [proj], conversations: [conv])

        let store = Store(directory: dir)
        let migrated = try XCTUnwrap(store.conversation(conv.id))
        XCTAssertEqual(migrated.model, "agy:gemini-4-carbon-low")
        XCTAssertEqual(migrated.effort, "low")
        XCTAssertEqual(migrated.modelCategory, "agy")
        XCTAssertEqual(store.displayModel(conv.id), "Gemini 4 Carbon")
        XCTAssertEqual(migrated.pendingModelMigrationNotice, Store.argonMigrationNoticeText())
        XCTAssertEqual(AgyBridge.conversation(for: conv.claudeSession), "agy-conv-legacy-001", "決定 #7：遷移時保留 agyConversations 不動")

        // 確認已落盤至 state.json（且未看到前待顯示提示仍在）
        let persisted = try decodeConversations(from: stateURL)
        XCTAssertEqual(persisted.first(where: { $0.id == conv.id })?.model, "agy:gemini-4-carbon-low")
        XCTAssertEqual(persisted.first(where: { $0.id == conv.id })?.pendingModelMigrationNotice, Store.argonMigrationNoticeText())

        // 背景開啟（window == nil）時不得消耗提示；實際放進視窗後顯示恰一次並清掉持久化標記
        let ws = Workspace(store: store, theme: makeTheme())
        let pane1 = try XCTUnwrap(ws.pane(for: migrated) as? ChatPane)
        XCTAssertEqual(pane1.session.agyModel, "gemini-4-carbon-low")
        XCTAssertEqual(pane1.session.resolvedAgyLaunchModel, "gemini-4-carbon-low")
        XCTAssertEqual(pane1.session.transcriptURL, expectedTranscript, "遷移前後同屬 agy 引擎，紀錄檔路徑不變")
        XCTAssertTrue(pane1.hasPendingMigrationNoticeForTest, "尚未進入視窗前應保留待顯示遷移提示")
        XCTAssertFalse(pane1.testDeliverPendingMigrationNoticeAssumingWebReady(), "window == nil 不得視為使用者已看過")
        XCTAssertNotNil(store.pendingMigrationNotice(for: conv.id))

        let offscreen = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        offscreen.contentView?.addSubview(pane1)
        XCTAssertTrue(pane1.testDeliverPendingMigrationNoticeAssumingWebReady(), "進入視窗後應顯示遷移提示恰 1 次")
        XCTAssertEqual(pane1.migrationNoticeDisplayedCountForTest, 1)
        XCTAssertFalse(pane1.testDeliverPendingMigrationNoticeAssumingWebReady(), "同一格不得重複顯示第二次")
        XCTAssertNil(store.pendingMigrationNotice(for: conv.id))
        XCTAssertNil(try decodeConversations(from: stateURL).first(where: { $0.id == conv.id })?.pendingModelMigrationNotice, "顯示後必須立即自 state.json 清除")

        // 關閉並重新開啟同一格 → 不再提示
        pane1.removeFromSuperview()
        ws.close(conv.id)
        let pane2 = try XCTUnwrap(ws.pane(for: try XCTUnwrap(store.conversation(conv.id))) as? ChatPane)
        offscreen.contentView?.addSubview(pane2)
        XCTAssertFalse(pane2.hasPendingMigrationNoticeForTest)
        XCTAssertFalse(pane2.testDeliverPendingMigrationNoticeAssumingWebReady())
        XCTAssertEqual(pane2.migrationNoticeDisplayedCountForTest, 0)

        // 重開整個 Store（模擬重開 App）→ 不再提示
        let reloaded = Store(directory: dir)
        XCTAssertEqual(reloaded.conversation(conv.id)?.model, "agy:gemini-4-carbon-low")
        XCTAssertNil(reloaded.pendingMigrationNotice(for: conv.id))
    }

    // MARK: - 矩陣 2：high／xhigh／無尾碼／未知尾碼／Orchestrator 與非 Argon 不誤傷

    func testMatrix2VariantsAndNonArgonModels() throws {
        let dir = try makeTempDir("m2")
        let proj = Project(name: "p2", path: dir.path)

        func makeConv(_ title: String, model: String?, effort: String? = nil) -> Conversation {
            var c = Conversation(projectID: proj.id, title: title)
            c.model = model
            c.effort = effort
            return c
        }

        let cHigh = makeConv("high", model: "agy:gemini-4-argon-high", effort: "high")
        let cMed = makeConv("med", model: "agy:gemini-4-argon-medium", effort: "medium")
        let cXHigh = makeConv("xhigh", model: "agy:gemini-4-argon-xhigh", effort: "xhigh")
        let cBare = makeConv("bare", model: "agy:gemini-4-argon", effort: "ultra")
        let cWeird = makeConv("weird", model: "agy:gemini-4-argon-weird", effort: "weird")
        let cOrch = makeConv("orch", model: "agy:gemini-pro-orchestrator-g1-pro", effort: nil)
        let cHydro = makeConv("hydro", model: "agy:gemini-4-hydrogen-xhigh", effort: "xhigh")
        let cSonnet = makeConv("sonnet", model: "sonnet", effort: "max")
        let cCodex = makeConv("codex", model: "codex:gpt-6-luna", effort: "xhigh")

        _ = try writeStateJSON(in: dir, projects: [proj], conversations: [cHigh, cMed, cXHigh, cBare, cWeird, cOrch, cHydro, cSonnet, cCodex])
        let store = Store(directory: dir)

        XCTAssertEqual(store.conversation(cHigh.id)?.model, "agy:gemini-4-carbon-high")
        XCTAssertEqual(store.conversation(cHigh.id)?.effort, "high")
        XCTAssertEqual(store.conversation(cMed.id)?.model, "agy:gemini-4-carbon-medium")
        XCTAssertEqual(store.conversation(cMed.id)?.effort, "medium")
        XCTAssertEqual(store.conversation(cXHigh.id)?.model, "agy:gemini-4-carbon-high")
        XCTAssertNil(store.conversation(cXHigh.id)?.effort, "Carbon 不支援 xhigh，舊 effort 應清為 nil")
        XCTAssertEqual(store.conversation(cBare.id)?.model, "agy:gemini-4-carbon-high")
        XCTAssertNil(store.conversation(cBare.id)?.effort)
        XCTAssertEqual(store.conversation(cWeird.id)?.model, "agy:gemini-4-carbon-high")
        XCTAssertNil(store.conversation(cWeird.id)?.effort)
        XCTAssertEqual(store.conversation(cOrch.id)?.model, "agy:gemini-4-carbon-high")

        // 非 Argon 模型絕不可誤改
        XCTAssertEqual(store.conversation(cHydro.id)?.model, "agy:gemini-4-hydrogen-xhigh")
        XCTAssertEqual(store.conversation(cHydro.id)?.effort, "xhigh")
        XCTAssertEqual(store.conversation(cSonnet.id)?.model, "sonnet")
        XCTAssertEqual(store.conversation(cSonnet.id)?.effort, "max")
        XCTAssertEqual(store.conversation(cCodex.id)?.model, "codex:gpt-6-luna")
        XCTAssertEqual(store.conversation(cCodex.id)?.effort, "xhigh")
    }

    // MARK: - 矩陣 4：Commander team 成員遷移與 CLI 建立驗證

    func testMatrix4CommanderTeamPreservedAndCliRejectsArgonAcceptsCarbon() throws {
        let dir = try makeTempDir("m4")
        let group = ConvGroup(name: "TeamG")
        let proj = Project(name: "TeamP", path: dir.path, groupID: group.id)
        var chief = Conversation(projectID: proj.id, title: "總指揮")
        chief.groupID = group.id
        var member = Conversation(projectID: proj.id, title: "阿公隊員")
        member.groupID = group.id
        member.topic = "負責審查"
        member.worktreePath = dir.path
        member.model = "agy:gemini-4-argon-high"
        let session = SessionLayout(name: "TeamG", windows: [], groups: [group.id], chief: chief.id)

        _ = try writeStateJSON(in: dir, projects: [proj], conversations: [chief, member], sessions: [session], groups: [group])
        Prefs.shared.agyEnabled = true
        let store = Store(directory: dir)

        let migratedMember = try XCTUnwrap(store.conversation(member.id))
        XCTAssertEqual(migratedMember.model, "agy:gemini-4-carbon-high")
        XCTAssertEqual(migratedMember.groupID, group.id)
        XCTAssertEqual(migratedMember.topic, "負責審查")
        XCTAssertEqual(migratedMember.worktreePath, dir.path)
        XCTAssertEqual(migratedMember.modelCategory, "agy")

        // 新建 --engine agy --model gemini-4-argon-high 必須被拒
        let rejected = store.commanderCreateEngine(
            caller: chief.id.uuidString, name: "新阿公", engine: "agy", dir: dir.path,
            project: nil, model: "gemini-4-argon-high", effort: nil, mcp: nil, topic: nil
        )
        XCTAssertEqual(rejected.reply["ok"] as? Bool, false)
        XCTAssertNil(rejected.conversation)

        // 新建 --engine agy --model gemini-4-carbon-high + xhigh 必須被拒
        let rejectedXHigh = store.commanderCreateEngine(
            caller: chief.id.uuidString, name: "新CarbonX", engine: "agy", dir: dir.path,
            project: nil, model: "gemini-4-carbon-high", effort: "xhigh", mcp: nil, topic: nil
        )
        XCTAssertEqual(rejectedXHigh.reply["ok"] as? Bool, false)
        XCTAssertNil(rejectedXHigh.conversation)

        // 新建 --engine agy --model gemini-4-carbon-high 正常建立
        let accepted = store.commanderCreateEngine(
            caller: chief.id.uuidString, name: "新Carbon", engine: "agy", dir: dir.path,
            project: nil, model: "gemini-4-carbon-high", effort: "medium", mcp: nil, topic: nil
        )
        XCTAssertEqual(accepted.reply["ok"] as? Bool, true)
        XCTAssertEqual(accepted.conversation?.model, "agy:gemini-4-carbon-medium")
    }

    // MARK: - 矩陣 3 與 5：排程資料、Outbox、草稿與 commanderDispatches 完整保留

    @MainActor
    func testMatrix3And5ScheduleOutboxDraftAndDispatchesPreserved() throws {
        let dir = try makeTempDir("m35")
        let proj = Project(name: "p35", path: dir.path)
        var conv = Conversation(projectID: proj.id, title: "排程與草稿對話")
        conv.model = "agy:gemini-4-argon-high"
        conv.effort = "high"
        let dispatchMsgID = UUID().uuidString.lowercased()
        let dispatch = CommanderDispatch(
            messageID: dispatchMsgID,
            assignerID: UUID(),
            sequence: 1,
            started: false,
            state: .interruptedUnacked,
            createdAt: Date(),
            excerpt: "既有派工摘要",
            waitMode: false
        )
        conv.commanderDispatches = [dispatch]

        // 預置 schedules.json、outbox/<id>.json、drafts/<id>.json
        let sched = WakeSchedule(conversation: conv.id, text: "早安排程", frequency: "daily", times: ["09:00"], whenClosed: "open", runs: [
            ScheduleRun(at: Date().addingTimeInterval(-3600), due: Date().addingTimeInterval(-3600), result: "已送出")
        ])
        let schedURL = dir.appendingPathComponent("schedules.json")
        let schedBytes = try JSONEncoder().encode([sched])
        try schedBytes.write(to: schedURL)

        let outbox = OutboxPersistence(directory: dir, conversationID: conv.id)
        let outboxRec = OutboxPersistence.Record(
            id: UUID().uuidString.lowercased(),
            text: "未送出的寄件匣內容",
            wireText: "未送出的寄件匣內容",
            quotes: [],
            filePaths: [],
            images: [],
            transcriptOffsets: ["/tmp/fake.jsonl": 42],
            createdAt: Date()
        )
        try FileManager.default.createDirectory(at: outbox.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let outboxBytesBefore = try JSONEncoder().encode([outboxRec])
        try outboxBytesBefore.write(to: outbox.fileURL)

        let draft = DraftPersistence(directory: dir, conversationID: conv.id)
        try FileManager.default.createDirectory(at: draft.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let draftBytesBefore = try JSONEncoder().encode(DraftPersistence.Record(text: "打到一半的草稿", quotes: [], filePaths: [], images: []))
        try draftBytesBefore.write(to: draft.fileURL)

        _ = try writeStateJSON(in: dir, projects: [proj], conversations: [conv])
        let store = Store(directory: dir)

        let migrated = try XCTUnwrap(store.conversation(conv.id))
        XCTAssertEqual(migrated.model, "agy:gemini-4-carbon-high")
        XCTAssertEqual(store.displayModel(conv.id), "Gemini 4 Carbon", "排程頁動態讀 displayModel 應立刻反映 Carbon")
        XCTAssertEqual(migrated.commanderDispatches?.count, 1)
        XCTAssertEqual(migrated.commanderDispatches?.first?.messageID, dispatchMsgID)
        XCTAssertEqual(migrated.commanderDispatches?.first?.state, .interruptedUnacked)
        XCTAssertEqual(try Data(contentsOf: schedURL), schedBytes, "schedules.json 必須完整保留")
        XCTAssertEqual(try Data(contentsOf: outbox.fileURL), outboxBytesBefore, "outbox 檔必須完整保留")
        XCTAssertEqual(try Data(contentsOf: draft.fileURL), draftBytesBefore, "draft 檔必須完整保留")
    }

    // MARK: - 矩陣 6：封存中的 Argon 聊天室維持封存且未開前保留提示

    @MainActor
    func testMatrix6ArchivedArgonConversationMigratesWhileStayingArchived() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("m6")
        let proj = Project(name: "p6", path: dir.path)
        var archived = Conversation(projectID: proj.id, title: "封存的阿公")
        archived.model = "agy:gemini-4-argon-medium"
        archived.manualArchive = true
        let stateURL = try writeStateJSON(in: dir, projects: [proj], conversations: [archived])

        let store1 = Store(directory: dir)
        let c1 = try XCTUnwrap(store1.conversation(archived.id))
        XCTAssertEqual(c1.model, "agy:gemini-4-carbon-medium")
        XCTAssertEqual(c1.manualArchive, true, "遷移不得解除原本的手動封存狀態")
        XCTAssertNotNil(c1.pendingModelMigrationNotice, "未點開前應保留待顯示提示")

        // 沒點開就重啟一次 Store：仍封存、仍保留待顯示提示
        let store2 = Store(directory: dir)
        let c2 = try XCTUnwrap(store2.conversation(archived.id))
        XCTAssertEqual(c2.manualArchive, true)
        XCTAssertNotNil(store2.pendingMigrationNotice(for: archived.id), "未點開前重啟仍須保留提示待日後點開顯示")

        // 日後手動點開：提示恰一次並清除
        let ws = Workspace(store: store2, theme: makeTheme())
        let pane = try XCTUnwrap(ws.pane(for: c2) as? ChatPane)
        let win = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView?.addSubview(pane)
        XCTAssertTrue(pane.testDeliverPendingMigrationNoticeAssumingWebReady())
        XCTAssertNil(store2.pendingMigrationNotice(for: archived.id))
        let persisted = try decodeConversations(from: stateURL)
        XCTAssertEqual(persisted.first(where: { $0.id == archived.id })?.manualArchive, true)
        XCTAssertNil(persisted.first(where: { $0.id == archived.id })?.pendingModelMigrationNotice)
    }

    // MARK: - 矩陣 7：Prefs.defaultModel 自動遷移

    func testMatrix7PrefsDefaultModelMigratesFromArgonToCarbon() throws {
        let dir = try makeTempDir("m7")
        let proj = Project(name: "p7", path: dir.path)
        _ = try writeStateJSON(in: dir, projects: [proj], conversations: [])

        Prefs.shared.defaultModel = "agy:gemini-4-argon-high"
        let store = Store(directory: dir)
        XCTAssertEqual(Prefs.shared.defaultModel, "agy:gemini-4-carbon-high")

        let created = store.createConversation(in: proj.id)
        XCTAssertEqual(created.model, "agy:gemini-4-carbon-high", "新建對話不得再繼承 Argon")
    }

    // MARK: - 矩陣 8：唯讀保護不寫檔但執行期正規化＋還原舊備份仍會再遷移

    @MainActor
    func testMatrix8ReadOnlyProtectionAndBackupRestoreIdempotence() throws {
        // 8a：唯讀目錄 + 損壞 state.json + 有效 state.json.bak（含 Argon）→ protectOriginal == true
        let roDir = try makeTempDir("m8-ro")
        let proj = Project(name: "p8", path: roDir.path)
        var conv = Conversation(projectID: proj.id, title: "唯讀阿公")
        conv.model = "agy:gemini-4-argon-low"
        conv.effort = "low"
        let bakURL = try writeStateJSON(in: roDir, filename: "state.json.bak", projects: [proj], conversations: [conv])
        let badStateURL = roDir.appendingPathComponent("state.json")
        let corruptBytes = Data("{not-json".utf8)
        try corruptBytes.write(to: badStateURL)
        let bakBefore = try Data(contentsOf: bakURL)

        // 設目錄為唯讀（0555），觸發 Store.init 無法另存副本 → protectOriginal = true 且從 .bak 載入 conversations
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }

        let roStore = Store(directory: roDir)
        XCTAssertTrue(roStore.isSaveProtected, "唯讀壞檔情境必須進入 protectOriginal 保護模式")
        XCTAssertEqual(try Data(contentsOf: badStateURL), corruptBytes, "保護模式絕不覆寫原 state.json")
        XCTAssertEqual(try Data(contentsOf: bakURL), bakBefore, "保護模式絕不覆寫 state.json.bak")

        let loaded = try XCTUnwrap(roStore.conversation(conv.id))
        let ws = Workspace(store: roStore, theme: makeTheme())
        let pane = try XCTUnwrap(ws.pane(for: loaded) as? ChatPane)
        XCTAssertEqual(pane.session.agyModel, "gemini-4-carbon-low", "唯讀保護時執行期防禦仍須以 Carbon 開啟")
        XCTAssertEqual(pane.session.resolvedAgyLaunchModel, "gemini-4-carbon-low")

        // 唯讀保護模式下：首次顯示提示一次，同次啟動重開同一格不重複洗版
        _ = NSApplication.shared
        let win = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView?.addSubview(pane)
        XCTAssertTrue(pane.testDeliverPendingMigrationNoticeAssumingWebReady())
        pane.removeFromSuperview()
        ws.close(conv.id)
        let paneReopen = try XCTUnwrap(ws.pane(for: loaded) as? ChatPane)
        win.contentView?.addSubview(paneReopen)
        XCTAssertFalse(paneReopen.hasPendingMigrationNoticeForTest, "唯讀保護同次啟動重開格不得重複提示")
        XCTAssertFalse(paneReopen.testDeliverPendingMigrationNoticeAssumingWebReady())

        // 8b：還原舊備份後重開 Store，因不設全域跳過旗標，應再次自動遷移
        let dir2 = try makeTempDir("m8-restore")
        let proj2 = Project(name: "p8b", path: dir2.path)
        var c1 = Conversation(projectID: proj2.id, title: "第一輪")
        c1.model = "agy:gemini-4-argon-high"
        _ = try writeStateJSON(in: dir2, projects: [proj2], conversations: [c1])
        let s1 = Store(directory: dir2)
        XCTAssertEqual(s1.conversation(c1.id)?.model, "agy:gemini-4-carbon-high")

        // 手動放回含 Argon 的舊備份
        var cBackup = Conversation(projectID: proj2.id, title: "還原的舊備份")
        cBackup.model = "agy:gemini-4-argon-medium"
        _ = try writeStateJSON(in: dir2, projects: [proj2], conversations: [cBackup])
        let s2 = Store(directory: dir2)
        XCTAssertEqual(s2.conversation(cBackup.id)?.model, "agy:gemini-4-carbon-medium", "無全域跳過旗標，還原舊備份必能再次自動遷移")

        // 8c：agyEnabled == false（公版預設）時仍安全做純資料遷移，不啟動 agy；且 ChatSession 執行期最後防線也擋住 Argon
        let dir3 = try makeTempDir("m8-public")
        let proj3 = Project(name: "p8c", path: dir3.path)
        var cPub = Conversation(projectID: proj3.id, title: "公版舊阿公")
        cPub.model = "agy:gemini-4-argon-xhigh"
        cPub.effort = "xhigh"
        _ = try writeStateJSON(in: dir3, projects: [proj3], conversations: [cPub])
        Prefs.shared.agyEnabled = false
        let s3 = Store(directory: dir3)
        XCTAssertEqual(s3.conversation(cPub.id)?.model, "agy:gemini-4-carbon-high")
        XCTAssertNil(s3.conversation(cPub.id)?.effort)

        let directSession = ChatSession(claudeSession: UUID(), directory: dir3.path)
        directSession.agyModel = "gemini-4-argon-xhigh"
        directSession.effort = "xhigh"
        XCTAssertEqual(directSession.resolvedAgyLaunchModel, "gemini-4-carbon-high", "ChatSession 執行期防禦必將殘留 Argon 轉為合法 Carbon")
    }
}
