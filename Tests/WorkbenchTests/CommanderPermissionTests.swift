import Foundation
import XCTest
@testable import Workbench

final class CommanderPermissionTests: XCTestCase {
    // MARK: - Helpers

    private func makeIsolatedDefaults() -> (suite: UserDefaults, name: String) {
        let name = "codenv-test-perm-\(UUID().uuidString.lowercased())"
        let suite = UserDefaults(suiteName: name)!
        suite.removePersistentDomain(forName: name)
        addTeardownBlock {
            suite.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            suite.removePersistentDomain(forName: name)
        }
        return (suite, name)
    }

    private func makeStoreFixture(multi: Bool = false) throws -> (
        store: Store,
        dir: URL,
        commanderA: SessionLayout,
        commanderB: SessionLayout,
        chiefA: Conversation,
        chiefB: Conversation,
        area1: ConvGroup,
        area2: ConvGroup,
        lead1: Conversation,
        project1: Project,
        project2: Project
    ) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-perm-store-\(UUID().uuidString)", isDirectory: true)
        let dirSub1 = dir.appendingPathComponent("sub1", isDirectory: true)
        let dirSub2 = dir.appendingPathComponent("sub2", isDirectory: true)
        let dirB = dir.appendingPathComponent("cmdB", isDirectory: true)
        for d in [dir, dirSub1, dirSub2, dirB] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let store = Store(directory: dir)
        store.projects = []
        store.conversations = []
        store.sessions = []
        store.groups = []
        store.status = [:]

        let rootA = ConvGroup(name: "總指揮A組")
        let area1 = ConvGroup(name: "第一區", parentID: rootA.id)
        let area2 = ConvGroup(name: "第二區", parentID: rootA.id)
        let rootB = ConvGroup(name: "總指揮B組")
        store.groups = [rootA, area1, area2, rootB]

        let project1 = Project(name: "sub1", path: dirSub1.path, groupID: multi ? area1.id : rootA.id)
        let project2 = Project(name: "sub2", path: dirSub2.path, groupID: multi ? area2.id : rootA.id)
        let projectB = Project(name: "cmdB", path: dirB.path, groupID: rootB.id)
        store.projects = [project1, project2, projectB]

        var chiefA = Conversation(projectID: project1.id, title: "總指揮A")
        chiefA.groupID = rootA.id
        var chiefB = Conversation(projectID: projectB.id, title: "總指揮B")
        chiefB.groupID = rootB.id

        var lead1 = Conversation(projectID: project1.id, title: "第一區長")
        lead1.groupID = area1.id
        lead1.model = "sonnet"
        if let idx = store.groups.firstIndex(where: { $0.id == area1.id }) {
            store.groups[idx].areaLeadID = lead1.id
        }

        store.conversations = [chiefA, chiefB, lead1]
        var sessionA = SessionLayout(name: "指揮A", windows: [], groups: [rootA.id], chief: chiefA.id)
        sessionA.commanderKind = multi ? "multi" : "single"
        var sessionB = SessionLayout(name: "指揮B", windows: [], groups: [rootB.id], chief: chiefB.id)
        sessionB.commanderKind = "single"
        store.sessions = [sessionA, sessionB]

        return (store, dir, sessionA, sessionB, chiefA, chiefB, area1, area2, lead1, project1, project2)
    }

    // MARK: - 1. Rank ordering & full-bypass semantics (§10.2)

    func testEngineSpecificRankOrdering() {
        for engine: PermissionMode.Engine in [.claude, .codex] {
            let plan = PermissionMode.rank(engine: engine, mode: "plan")!
            let def = PermissionMode.rank(engine: engine, mode: "default")!
            let accept = PermissionMode.rank(engine: engine, mode: "acceptEdits")!
            let auto = PermissionMode.rank(engine: engine, mode: "auto")!
            let bypass = PermissionMode.rank(engine: engine, mode: "bypassPermissions")!
            XCTAssertTrue(plan < def && def < accept && accept < auto && auto < bypass,
                          "\(engine.rawValue) 應滿足 plan < default < acceptEdits < auto < bypassPermissions")
            XCTAssertFalse(PermissionMode.isFullBypass(engine: engine, mode: "auto"))
            XCTAssertTrue(PermissionMode.isFullBypass(engine: engine, mode: "bypassPermissions"))
        }

        for engine: PermissionMode.Engine in [.copilot, .agy] {
            let plan = PermissionMode.rank(engine: engine, mode: "plan")!
            let def = PermissionMode.rank(engine: engine, mode: "default")!
            let accept = PermissionMode.rank(engine: engine, mode: "acceptEdits")!
            let auto = PermissionMode.rank(engine: engine, mode: "auto")!
            let bypass = PermissionMode.rank(engine: engine, mode: "bypassPermissions")!
            XCTAssertTrue(plan < def && def < accept && accept < auto && auto == bypass,
                          "\(engine.rawValue) 應滿足 plan < default < acceptEdits < auto == bypassPermissions")
            XCTAssertTrue(PermissionMode.isFullBypass(engine: engine, mode: "auto"))
            XCTAssertTrue(PermissionMode.isFullBypass(engine: engine, mode: "bypassPermissions"))
            XCTAssertFalse(PermissionMode.isFullBypass(engine: engine, mode: "default"))
            XCTAssertFalse(PermissionMode.isFullBypass(engine: engine, mode: "acceptEdits"))
            XCTAssertFalse(PermissionMode.isFullBypass(engine: engine, mode: "plan"))
        }

        XCTAssertNil(PermissionMode.rank(engine: .claude, mode: "bogus"))
        XCTAssertNil(PermissionMode.rank(engine: .codex, mode: ""))
    }

    // MARK: - 2. Full Matrix for resolveNewChatPermission (§8 + §10)

    func testResolveMatrixAllFourEnginesDefaultNoneAndSameEngineInherit() {
        // 四引擎各補齊：預設（bypass／auto）、無（default）、同引擎沿用（不放寬、沿用高權限、plan／acceptEdits、舊格 nil、壞值）
        for engine in PermissionMode.Engine.settingOrder {
            // (1) 預設 bypass，無舊格
            let rBypass = resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: "bypassPermissions", generalDefault: "auto")
            XCTAssertEqual(rBypass.mode, "bypassPermissions")
            XCTAssertEqual(rBypass.source, "預設")

            // (2) 預設 auto，無舊格
            let rAuto = resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: "auto", generalDefault: "default")
            XCTAssertEqual(rAuto.mode, "auto")
            XCTAssertEqual(rAuto.source, "預設")

            // (3) 明確預設 default，即使 Prefs.permissionMode == "auto" 仍是 default／每次都問
            let rDefault = resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: "default", generalDefault: "auto")
            XCTAssertEqual(rDefault.mode, "default")
            XCTAssertEqual(rDefault.source, "每次都問")

            // (4) 跟一般新聊天室一樣（nil）：吃 generalDefault
            let rFollowAuto = resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: nil, generalDefault: "auto")
            XCTAssertEqual(rFollowAuto.mode, "auto")
            XCTAssertEqual(rFollowAuto.source, "預設（跟一般新聊天室）")

            let rFollowDefault = resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: nil, generalDefault: "default")
            XCTAssertEqual(rFollowDefault.mode, "default")
            XCTAssertEqual(rFollowDefault.source, "每次都問")

            let rFollowNil = resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: nil, generalDefault: nil)
            XCTAssertEqual(rFollowNil.mode, "default")
            XCTAssertEqual(rFollowNil.source, "每次都問")

            // (5) 同引擎沿用：預設 bypass、舊格 default → 仍是 default（絕不取 max）
            let oldDef = PermissionPredecessor(title: "舊任務", modelCategory: engine.rawValue, permissionMode: "default")
            let rInheritDef = resolveNewChatPermission(engine: engine, predecessor: oldDef, engineDefault: "bypassPermissions", generalDefault: "auto")
            XCTAssertEqual(rInheritDef.mode, "default")
            XCTAssertEqual(rInheritDef.source, "沿用舊格（舊任務）")

            // (6) 同引擎沿用：預設 default、舊格 bypass → 沿用 bypass
            let oldBypass = PermissionPredecessor(title: "舊高權", modelCategory: engine.rawValue, permissionMode: "bypassPermissions")
            let rInheritBypass = resolveNewChatPermission(engine: engine, predecessor: oldBypass, engineDefault: "default", generalDefault: "default")
            XCTAssertEqual(rInheritBypass.mode, "bypassPermissions")
            XCTAssertEqual(rInheritBypass.source, "沿用舊格（舊高權）")

            // (7) 同引擎沿用：舊格 auto（Claude／Codex 顯示沿用舊格；Copilot／agy 另標「全都不問」）
            let oldAuto = PermissionPredecessor(title: "舊自動", modelCategory: engine.rawValue, permissionMode: "auto")
            let rInheritAuto = resolveNewChatPermission(engine: engine, predecessor: oldAuto, engineDefault: "bypassPermissions", generalDefault: "default")
            XCTAssertEqual(rInheritAuto.mode, "auto")
            XCTAssertTrue(rInheritAuto.source.contains("沿用舊格"))
            XCTAssertTrue(rInheritAuto.source.contains("舊自動"))
            if engine == .copilot || engine == .agy {
                XCTAssertTrue(rInheritAuto.source.contains("全都不問"))
            } else {
                XCTAssertFalse(rInheritAuto.source.contains("全都不問"))
            }

            // (8) 同引擎沿用：舊格 plan 與 acceptEdits 原樣沿用（預設 bypass 也不升）
            for strictMode in ["plan", "acceptEdits"] {
                let oldStrict = PermissionPredecessor(title: "手動切換", modelCategory: engine.rawValue, permissionMode: strictMode)
                let rStrict = resolveNewChatPermission(engine: engine, predecessor: oldStrict, engineDefault: "bypassPermissions", generalDefault: "auto")
                XCTAssertEqual(rStrict.mode, strictMode)
                XCTAssertEqual(rStrict.source, "沿用舊格（手動切換）")
            }

            // (9) 同引擎沿用：舊格 nil（舊資料）→ 先轉有效值（吃 generalDefault）再明確寫入
            let oldNil = PermissionPredecessor(title: "歷史格", modelCategory: engine.rawValue, permissionMode: nil)
            let rOldNilAuto = resolveNewChatPermission(engine: engine, predecessor: oldNil, engineDefault: "bypassPermissions", generalDefault: "auto")
            XCTAssertEqual(rOldNilAuto.mode, "auto")
            XCTAssertTrue(rOldNilAuto.source.contains("沿用舊格"))
            XCTAssertTrue(rOldNilAuto.source.contains("歷史格"))

            let rOldNilDefault = resolveNewChatPermission(engine: engine, predecessor: oldNil, engineDefault: "bypassPermissions", generalDefault: "default")
            XCTAssertEqual(rOldNilDefault.mode, "default")
            XCTAssertEqual(rOldNilDefault.source, "沿用舊格（歷史格）")

            // (10) 同引擎沿用：舊格值壞掉 → 收緊為 default，標示值無法辨識
            for badMode in ["bogus", "", "yolo", "root"] {
                let oldBad = PermissionPredecessor(title: "壞格", modelCategory: engine.rawValue, permissionMode: badMode)
                let rBad = resolveNewChatPermission(engine: engine, predecessor: oldBad, engineDefault: "bypassPermissions", generalDefault: "auto")
                XCTAssertEqual(rBad.mode, "default")
                XCTAssertTrue(rBad.source.contains("沿用舊格"))
                XCTAssertTrue(rBad.source.contains("壞格"))
                XCTAssertTrue(rBad.source.contains("值無法辨識"))
            }

            // (11) 舊格是 local／apple → 視為無舊格，用新引擎預設
            for nonFour in ["local", "apple"] {
                let oldLocal = PermissionPredecessor(title: "本機格", modelCategory: nonFour, permissionMode: "bypassPermissions")
                let rLocal = resolveNewChatPermission(engine: engine, predecessor: oldLocal, engineDefault: "default", generalDefault: "auto")
                XCTAssertEqual(rLocal.mode, "default")
                XCTAssertEqual(rLocal.source, "每次都問")

                let rLocalBypass = resolveNewChatPermission(engine: engine, predecessor: oldLocal, engineDefault: "bypassPermissions", generalDefault: "auto")
                XCTAssertEqual(rLocalBypass.mode, "bypassPermissions")
                XCTAssertEqual(rLocalBypass.source, "預設")
            }
        }
    }

    func testSameEngineInheritNeverWidensRankInvariant() {
        let allOldModes: [String?] = [nil, "plan", "default", "acceptEdits", "auto", "bypassPermissions"]
        let allDefaults: [String?] = [nil, "default", "auto", "bypassPermissions"]
        let allGenerals: [String?] = [nil, "default", "acceptEdits", "plan", "auto"]

        for engine in PermissionMode.Engine.settingOrder {
            for oldMode in allOldModes {
                for engDef in allDefaults {
                    for genDef in allGenerals {
                        let pred = PermissionPredecessor(title: "審查", modelCategory: engine.rawValue, permissionMode: oldMode)
                        let resolved = resolveNewChatPermission(engine: engine, predecessor: pred, engineDefault: engDef, generalDefault: genDef)
                        let effectiveOld = PermissionMode.effectiveMode(stored: oldMode, generalDefault: genDef)
                        let newRank = try! XCTUnwrap(PermissionMode.rank(engine: engine, mode: resolved.mode))
                        let oldRank = try! XCTUnwrap(PermissionMode.rank(engine: engine, mode: effectiveOld))
                        XCTAssertLessThanOrEqual(
                            newRank,
                            oldRank,
                            "同引擎沿用不得比舊格寬：engine=\(engine.rawValue) old=\(String(describing: oldMode)) engDef=\(String(describing: engDef)) genDef=\(String(describing: genDef)) -> \(resolved.mode)"
                        )
                    }
                }
            }
        }
    }

    func testCrossEngineUsesNewEngineDefaultAndMarksSource() {
        // Claude→Codex（Codex 預設 bypass，Claude 舊格 default）→ bypass／引擎不同，用預設
        let claudeDefault = PermissionPredecessor(title: "審查", modelCategory: "claude", permissionMode: "default")
        let r1 = resolveNewChatPermission(engine: .codex, predecessor: claudeDefault, engineDefault: "bypassPermissions", generalDefault: "auto")
        XCTAssertEqual(r1.mode, "bypassPermissions")
        XCTAssertEqual(r1.source, "引擎不同，用預設")

        // Claude→Codex（Codex 預設 default，Claude 舊格 bypass）→ default／引擎不同，用預設
        let claudeBypass = PermissionPredecessor(title: "審查", modelCategory: "claude", permissionMode: "bypassPermissions")
        let r2 = resolveNewChatPermission(engine: .codex, predecessor: claudeBypass, engineDefault: "default", generalDefault: "auto")
        XCTAssertEqual(r2.mode, "default")
        XCTAssertEqual(r2.source, "引擎不同，用預設")

        // Codex→agy（agy 設為跟一般一樣、generalDefault=auto）→ auto／引擎不同，用預設
        let codexPlan = PermissionPredecessor(title: "審查", modelCategory: "codex", permissionMode: "plan")
        let r3 = resolveNewChatPermission(engine: .agy, predecessor: codexPlan, engineDefault: nil, generalDefault: "auto")
        XCTAssertEqual(r3.mode, "auto")
        XCTAssertEqual(r3.source, "引擎不同，用預設")
    }

    // MARK: - 3. Predecessor Lookup & Store Integration (§10.3, §10.4)

    func testSameNameMultipleArchivedPicksMostRecentlyTouchedInBothOrdersAndDeterministicTieBreak() throws {
        // 順序 1：陣列裡先放 bypass（舊時間），再放 default（新時間）→ 必選 default（改取 .first 會失敗）
        do {
            let fx = try makeStoreFixture()
            let t1 = Date(timeIntervalSince1970: 1_700_000_100)
            let t2 = Date(timeIntervalSince1970: 1_700_000_200)

            var older = Conversation(projectID: fx.project1.id, title: "審查")
            older.groupID = fx.area1.id
            older.model = "codex:gpt-6-luna"
            older.permissionMode = "bypassPermissions"
            older.manualArchive = true
            older.lastOpened = t1

            var newer = Conversation(projectID: fx.project1.id, title: "審查")
            newer.groupID = fx.area1.id
            newer.model = "codex:gpt-6-luna"
            newer.permissionMode = "default"
            newer.manualArchive = true
            newer.lastOpened = t2

            fx.store.conversations.append(contentsOf: [older, newer])
            let picked = fx.store.findArchivedPredecessor(named: "審查", in: fx.commanderA)
            XCTAssertEqual(picked?.id, newer.id)
            XCTAssertEqual(picked?.permissionMode, "default")
        }

        // 順序 2：陣列裡先放 default（舊時間），再放 bypass（新時間）→ 必選 bypass
        do {
            let fx = try makeStoreFixture()
            let t1 = Date(timeIntervalSince1970: 1_700_000_100)
            let t2 = Date(timeIntervalSince1970: 1_700_000_200)

            var older = Conversation(projectID: fx.project1.id, title: "審查")
            older.groupID = fx.area1.id
            older.model = "codex:gpt-6-luna"
            older.permissionMode = "default"
            older.manualArchive = true
            older.lastOpened = t1

            var newer = Conversation(projectID: fx.project1.id, title: "審查")
            newer.groupID = fx.area1.id
            newer.model = "codex:gpt-6-luna"
            newer.permissionMode = "bypassPermissions"
            newer.manualArchive = true
            newer.lastOpened = t2

            fx.store.conversations.append(contentsOf: [older, newer])
            let picked = fx.store.findArchivedPredecessor(named: "審查", in: fx.commanderA)
            XCTAssertEqual(picked?.id, newer.id)
            XCTAssertEqual(picked?.permissionMode, "bypassPermissions")
        }

        // 平手：lastTouched 相同時按 UUID 字典序決定（不論陣列順序結果一致）
        do {
            let fx = try makeStoreFixture()
            let sameTime = Date(timeIntervalSince1970: 1_700_000_300)
            let idLow = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            let idHigh = UUID(uuidString: "ffffffff-ffff-ffff-ffff-ffffffffffff")!

            var cHigh = Conversation(id: idHigh, projectID: fx.project1.id, title: "平手格")
            cHigh.groupID = fx.area1.id
            cHigh.permissionMode = "bypassPermissions"
            cHigh.manualArchive = true
            cHigh.lastOpened = sameTime

            var cLow = Conversation(id: idLow, projectID: fx.project1.id, title: "平手格")
            cLow.groupID = fx.area1.id
            cLow.permissionMode = "default"
            cLow.manualArchive = true
            cLow.lastOpened = sameTime

            fx.store.conversations.append(contentsOf: [cHigh, cLow])
            let picked1 = fx.store.findArchivedPredecessor(named: "平手格", in: fx.commanderA)
            XCTAssertEqual(picked1?.id, idLow)

            fx.store.conversations.removeAll { $0.id == idLow || $0.id == idHigh }
            fx.store.conversations.append(contentsOf: [cLow, cHigh])
            let picked2 = fx.store.findArchivedPredecessor(named: "平手格", in: fx.commanderA)
            XCTAssertEqual(picked2?.id, idLow)
        }
    }

    func testScopeIsolationAcrossCommanderAreaMultiProjectAndDeleted() throws {
        // 1. 絕不跨總指揮沿用
        do {
            let fx = try makeStoreFixture()
            var otherCmdArchived = Conversation(projectID: fx.chiefB.projectID, title: "跨總指揮同名")
            otherCmdArchived.groupID = fx.chiefB.groupID
            otherCmdArchived.model = "sonnet"
            otherCmdArchived.permissionMode = "bypassPermissions"
            otherCmdArchived.manualArchive = true
            fx.store.conversations.append(otherCmdArchived)

            let res = fx.store.commanderCreate(
                caller: fx.chiefA.id.uuidString,
                name: "跨總指揮同名",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "default"], generalDefault: "auto")
            )
            XCTAssertEqual(res.reply["ok"] as? Bool, true)
            XCTAssertEqual(res.conversation?.permissionMode, "default")
            XCTAssertEqual(res.reply["permissionSource"] as? String, "每次都問")
        }

        // 2. 區長絕不跨區沿用別區高權限舊格；但同區已封存舊格可沿用
        do {
            let fx = try makeStoreFixture()
            var area2Archived = Conversation(projectID: fx.project1.id, title: "別區同名")
            area2Archived.groupID = fx.area2.id
            area2Archived.model = "sonnet"
            area2Archived.permissionMode = "bypassPermissions"
            area2Archived.manualArchive = true
            fx.store.conversations.append(area2Archived)

            let rCrossArea = fx.store.commanderCreate(
                caller: fx.lead1.id.uuidString,
                name: "別區同名",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "default"], generalDefault: "auto")
            )
            XCTAssertEqual(rCrossArea.reply["ok"] as? Bool, true)
            XCTAssertEqual(rCrossArea.conversation?.permissionMode, "default")
            XCTAssertEqual(rCrossArea.reply["permissionSource"] as? String, "每次都問")

            var area1Archived = Conversation(projectID: fx.project1.id, title: "本區同名")
            area1Archived.groupID = fx.area1.id
            area1Archived.model = "sonnet"
            area1Archived.permissionMode = "plan"
            area1Archived.manualArchive = true
            fx.store.conversations.append(area1Archived)

            let rSameArea = fx.store.commanderCreate(
                caller: fx.lead1.id.uuidString,
                name: "本區同名",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
            )
            XCTAssertEqual(rSameArea.reply["ok"] as? Bool, true)
            XCTAssertEqual(rSameArea.conversation?.permissionMode, "plan")
            XCTAssertEqual(rSameArea.reply["permissionSource"] as? String, "沿用舊格（本區同名）")
        }

        // 3. 多子專案型（multi）：只在同 projectID 內沿用
        do {
            let fx = try makeStoreFixture(multi: true)
            var sub2Archived = Conversation(projectID: fx.project2.id, title: "子專案同名")
            sub2Archived.groupID = fx.area2.id
            sub2Archived.model = "sonnet"
            sub2Archived.permissionMode = "bypassPermissions"
            sub2Archived.manualArchive = true
            fx.store.conversations.append(sub2Archived)

            let rSub1 = fx.store.commanderCreate(
                caller: fx.chiefA.id.uuidString,
                name: "子專案同名",
                dir: nil,
                project: fx.area1.name,
                permissionOverrides: .init(engineDefaults: [.claude: "default"], generalDefault: "auto")
            )
            XCTAssertEqual(rSub1.reply["ok"] as? Bool, true)
            XCTAssertEqual(rSub1.conversation?.permissionMode, "default")
            XCTAssertEqual(rSub1.reply["permissionSource"] as? String, "每次都問")
        }

        // 4. 舊格已刪除 → 找不到舊格，用預設
        do {
            let fx = try makeStoreFixture()
            var archived = Conversation(projectID: fx.project1.id, title: "已刪舊格")
            archived.groupID = fx.area1.id
            archived.model = "sonnet"
            archived.permissionMode = "plan"
            archived.manualArchive = true
            fx.store.conversations.append(archived)
            fx.store.removeConversation(archived.id)

            let res = fx.store.commanderCreate(
                caller: fx.chiefA.id.uuidString,
                name: "已刪舊格",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
            )
            XCTAssertEqual(res.reply["ok"] as? Bool, true)
            XCTAssertEqual(res.conversation?.permissionMode, "bypassPermissions")
            XCTAssertEqual(res.reply["permissionSource"] as? String, "預設")
        }
    }

    func testHandoffCreateInheritsActiveOldChatDirectlyAndLogsSingleEvent() throws {
        let fx = try makeStoreFixture()
        var old = Conversation(projectID: fx.project1.id, title: "施工中分支")
        old.groupID = fx.area1.id
        old.model = "sonnet"
        old.permissionMode = "acceptEdits"
        fx.store.conversations.append(old)

        var logged: [(String, String)] = []
        EventLog.testSink = { cat, msg in logged.append((cat, msg)) }
        defer { EventLog.testSink = nil }

        let res = fx.store.commanderHandoffCreate(
            caller: fx.chiefA.id.uuidString,
            target: old.title,
            name: "施工中分支（交接中-abc123）",
            model: "sonnet",
            permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
        )

        XCTAssertEqual(res.reply["ok"] as? Bool, true)
        XCTAssertEqual(res.conversation?.permissionMode, "acceptEdits")
        XCTAssertEqual(res.reply["permissionMode"] as? String, "acceptEdits")
        XCTAssertEqual(res.reply["permissionSource"] as? String, "沿用舊格（施工中分支）")
        XCTAssertEqual(logged.count, 1, "handoff 建立應只記一筆 EventLog")
        XCTAssertTrue(logged[0].1.contains("權限 acceptEdits（沿用舊格（施工中分支））"))
    }

    func testNonClaudeCreationEmitsSingleEventLogWithoutClaudeDoubleWrite() throws {
        let fx = try makeStoreFixture()
        var logged: [(String, String)] = []
        EventLog.testSink = { cat, msg in logged.append((cat, msg)) }
        defer { EventLog.testSink = nil }

        let config = Store.CommanderCreateEngineConfig(
            engine: .codex,
            storedModel: "codex:gpt-6-luna",
            replyModel: "gpt-6-luna",
            effort: nil,
            mcp: .none,
            includeEngineInReply: true
        )
        let res = fx.store.commanderCreateInternal(
            caller: fx.chiefA.id.uuidString,
            name: "Codex審查",
            dir: nil,
            engineConfig: config,
            permissionOverrides: .init(
                engineDefaults: [.claude: "default", .codex: "bypassPermissions"],
                generalDefault: "auto"
            )
        )

        XCTAssertEqual(res.reply["ok"] as? Bool, true)
        XCTAssertEqual(res.conversation?.permissionMode, "bypassPermissions")
        XCTAssertEqual(res.reply["permissionMode"] as? String, "bypassPermissions")
        XCTAssertEqual(res.reply["permissionSource"] as? String, "預設")
        XCTAssertEqual(res.reply["engine"] as? String, "codex")
        XCTAssertEqual(logged.count, 1, "非 Claude 建格絕不可先以 Claude 記一筆再以 Codex 記第二筆（§10.3）")
        XCTAssertTrue(logged[0].1.contains("權限 bypassPermissions（預設）"))
    }

    func testSandboxedScopedPathFollowsSamePermissionAndScopeRules() throws {
        let fx = try makeStoreFixture()
        // 沙盒呼叫者（例如沙盒總指揮或區長）經 BrowserServer scopedGate 進 new：
        // 不允許 --dir／--worktree，且仍走同一套範圍與沿用規則，不開後門。
        var req: [String: Any] = ["cmd": "new", "conv": fx.chiefA.id.uuidString, "name": "沙盒格", "dir": "/tmp"]
        XCTAssertNotNil(BrowserServer.shared.scopedGate(&req), "沙盒 new 不得指定 --dir")

        var reqNewEngine: [String: Any] = ["cmd": "new_engine", "conv": fx.chiefA.id.uuidString, "name": "沙盒Codex", "engine": "codex"]
        XCTAssertNotNil(BrowserServer.shared.scopedGate(&reqNewEngine), "沙盒不得呼叫 new_engine")

        // 同區已封存舊格為 default，預設為 bypass → 沙盒呼叫者沿用後仍是 default（不得升權）
        var archived = Conversation(projectID: fx.project1.id, title: "沙盒接替")
        archived.groupID = fx.area1.id
        archived.model = "sonnet"
        archived.permissionMode = "default"
        archived.manualArchive = true
        fx.store.conversations.append(archived)

        let res = fx.store.commanderCreate(
            caller: fx.lead1.id.uuidString,
            name: "沙盒接替",
            dir: nil,
            permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
        )
        XCTAssertEqual(res.reply["ok"] as? Bool, true)
        XCTAssertEqual(res.conversation?.permissionMode, "default")
        XCTAssertEqual(res.reply["permissionSource"] as? String, "沿用舊格（沙盒接替）")
    }

    // MARK: - 4. Prefs Migration Matrix & NSArgumentDomain Defense (§10.5c, §10.6, 總指揮補充)

    func testLegacyMigrationFullMatrixAndIdempotence() {
        let cases: [(legacy: String?, expected: String?)] = [
            (nil, nil),
            ("", nil),
            ("default", nil),
            ("auto", "auto"),
            ("bypassPermissions", "bypassPermissions"), // 總指揮補充：使用者現已設 bypassPermissions，必原樣搬到四格
            ("bogus", nil),
            ("plan", nil),
        ]

        for row in cases {
            let (suite, name) = makeIsolatedDefaults()
            if let legacy = row.legacy {
                suite.set(legacy, forKey: Prefs.legacyCommanderChatPermissionKey)
            }
            let first = Prefs.loadAndMigrateCommanderChatPermissions(
                defaults: suite,
                persistentDomainName: name,
                allowArgumentDomain: false
            )
            for engine in PermissionMode.Engine.settingOrder {
                XCTAssertEqual(first[engine] ?? nil, row.expected, "legacy=\(String(describing: row.legacy)) engine=\(engine.rawValue)")
            }
            // 舊 key 已從持久網域刪除，遷移旗標已立起
            let persisted = suite.persistentDomain(forName: name) ?? [:]
            XCTAssertNil(persisted[Prefs.legacyCommanderChatPermissionKey], "遷移完須刪除舊 key")
            XCTAssertEqual(persisted[Prefs.commanderChatPermissionMigrationDoneKey] as? Bool, true)

            // 使用者事後修改 Codex 為 "default"，即使舊 key 殘留或二次啟動也不得覆寫新值
            suite.set("default", forKey: Prefs.commanderChatPermissionKey(for: .codex))
            suite.set("bypassPermissions", forKey: Prefs.legacyCommanderChatPermissionKey)
            let second = Prefs.loadAndMigrateCommanderChatPermissions(
                defaults: suite,
                persistentDomainName: name,
                allowArgumentDomain: false
            )
            XCTAssertEqual(second[.codex] ?? nil, "default", "二次啟動不得覆寫使用者已修改的新 key")
            XCTAssertEqual(second[.claude] ?? nil, row.expected)
        }
    }

    func testMigrationDoesNotOverwritePreExistingNewKey() {
        let (suite, name) = makeIsolatedDefaults()
        suite.set("bypassPermissions", forKey: Prefs.legacyCommanderChatPermissionKey)
        suite.set("default", forKey: Prefs.commanderChatPermissionKey(for: .codex))

        let loaded = Prefs.loadAndMigrateCommanderChatPermissions(
            defaults: suite,
            persistentDomainName: name,
            allowArgumentDomain: false
        )
        XCTAssertEqual(loaded[.codex] ?? nil, "default", "已存在的新 key 不得被遷移覆寫")
        XCTAssertEqual(loaded[.claude] ?? nil, "bypassPermissions")
        XCTAssertEqual(loaded[.copilot] ?? nil, "bypassPermissions")
        XCTAssertEqual(loaded[.agy] ?? nil, "bypassPermissions")
    }

    func testFormalModeIgnoresNSArgumentDomainInjection() {
        let (suite, name) = makeIsolatedDefaults()
        // 持久網域：已遷移，Codex 明確設為 "default"，Claude 未放寬（""＝跟一般）
        suite.set(true, forKey: Prefs.commanderChatPermissionMigrationDoneKey)
        suite.set("default", forKey: Prefs.commanderChatPermissionKey(for: .codex))
        suite.set("", forKey: Prefs.commanderChatPermissionKey(for: .claude))
        suite.set("default", forKey: Prefs.commanderChatPermissionKey(for: .copilot))
        suite.set("default", forKey: Prefs.commanderChatPermissionKey(for: .agy))

        // 模擬啟動參數 `-commanderChatPermission.codex bypassPermissions` 寫進 NSArgumentDomain
        suite.setVolatileDomain([
            Prefs.commanderChatPermissionKey(for: .codex): "bypassPermissions",
            Prefs.commanderChatPermissionKey(for: .claude): "bypassPermissions",
            Prefs.legacyCommanderChatPermissionKey: "bypassPermissions",
        ], forName: UserDefaults.argumentDomain)

        // 先驗證一般 d.string(forKey:) 確實會被 NSArgumentDomain 蓋掉（對照組）
        XCTAssertEqual(suite.string(forKey: Prefs.commanderChatPermissionKey(for: .codex)), "bypassPermissions")

        // 正式模式（allowArgumentDomain: false）：完全忽略 NSArgumentDomain，只讀持久網域
        let formal = Prefs.loadAndMigrateCommanderChatPermissions(
            defaults: suite,
            persistentDomainName: name,
            allowArgumentDomain: false
        )
        XCTAssertEqual(formal[.codex] ?? nil, "default", "正式模式必忽略 -commanderChatPermission.codex bypassPermissions")
        XCTAssertNil(formal[.claude] ?? nil, "正式模式必忽略 -commanderChatPermission.claude bypassPermissions")

        // 測試模式（allowArgumentDomain: true，即帶 --state-dir）：仍可讀覆寫
        let testMode = Prefs.loadAndMigrateCommanderChatPermissions(
            defaults: suite,
            persistentDomainName: name,
            allowArgumentDomain: true
        )
        XCTAssertEqual(testMode[.codex] ?? nil, "bypassPermissions")
    }

    func testFormalModeIgnoresSetCommanderChatPermissionForTest() {
        let original = Prefs.shared.commanderChatPermission(for: .codex)
        // 不帶 --state-dir 的參數清單 → 必須直接忽略
        let attempted = original == "bypassPermissions" ? "default" : "bypassPermissions"
        Prefs.shared.setCommanderChatPermissionForTest(attempted, for: .codex, arguments: ["Workbench"])
        XCTAssertEqual(Prefs.shared.commanderChatPermission(for: .codex), original, "無 --state-dir 時測試寫入入口必為 no-op")
    }

    // MARK: - 5. Settings UI Confirmation & Cancel Restore (§4, §6, §10.7)

    func testSettingsConfirmationRequiredForAllFullBypassValuesAndCancelLeavesPrefsAndEventLogUnchanged() {
        var events: [(String, String)] = []
        EventLog.testSink = { cat, msg in events.append((cat, msg)) }
        defer { EventLog.testSink = nil }

        let mustConfirm: [(PermissionMode.Engine, String)] = [
            (.claude, "bypassPermissions"),
            (.codex, "bypassPermissions"),
            (.copilot, "auto"),
            (.copilot, "bypassPermissions"),
            (.agy, "auto"),
            (.agy, "bypassPermissions"),
        ]

        for (engine, dangerousMode) in mustConfirm {
            var stored: [PermissionMode.Engine: String?] = [
                .claude: "default", .codex: "default", .copilot: "default", .agy: "default"
            ]
            var confirmCalls = 0
            // 取消 → 回傳 false、不寫入、不記 EventLog
            let cancelled = ChatPrefsPage.applyCommanderPermissionSelection(
                engine: engine,
                newMode: dangerousMode,
                currentMode: stored[engine] ?? nil,
                write: { mode, target in stored[target] = mode },
                confirm: { e, m in
                    confirmCalls += 1
                    XCTAssertEqual(e, engine)
                    XCTAssertEqual(m, dangerousMode)
                    if PermissionMode.isSilentAuto(engine: e, mode: m) {
                        XCTAssertEqual(PermissionMode.confirmMessage(engine: e, mode: m), PermissionMode.confirmText)
                    } else {
                        XCTAssertEqual(PermissionMode.confirmMessage(engine: e, mode: m), PermissionMode.bypassConfirmText(engineName: e.displayName))
                    }
                    return false
                }
            )
            XCTAssertFalse(cancelled)
            XCTAssertEqual(confirmCalls, 1)
            XCTAssertEqual(stored[engine] ?? nil, "default", "取消後該格應還原不變")
            XCTAssertTrue(events.isEmpty, "取消後不可寫入 EventLog")

            // 確認 → 回傳 true、只改該引擎 key、不動其他三引擎
            let confirmed = ChatPrefsPage.applyCommanderPermissionSelection(
                engine: engine,
                newMode: dangerousMode,
                currentMode: stored[engine] ?? nil,
                write: { mode, target in stored[target] = mode },
                confirm: { _, _ in true }
            )
            XCTAssertTrue(confirmed)
            XCTAssertEqual(stored[engine] ?? nil, dangerousMode)
            for other in PermissionMode.Engine.settingOrder where other != engine {
                XCTAssertEqual(stored[other] ?? nil, "default", "確認後只可改動 \(engine.rawValue)，不可動 \(other.rawValue)")
            }
        }

        // 不需確認的安全值（Claude／Codex 的 auto、任一引擎的 default 與 nil）
        let noConfirm: [(PermissionMode.Engine, String?)] = [
            (.claude, "auto"), (.codex, "auto"),
            (.claude, "default"), (.codex, "default"), (.copilot, "default"), (.agy, "default"),
            (.claude, nil), (.codex, nil), (.copilot, nil), (.agy, nil),
        ]
        for (engine, safeMode) in noConfirm {
            var confirmCalls = 0
            var written: String?? = nil
            let ok = ChatPrefsPage.applyCommanderPermissionSelection(
                engine: engine,
                newMode: safeMode,
                currentMode: "bypassPermissions",
                write: { mode, _ in written = .some(mode) },
                confirm: { _, _ in confirmCalls += 1; return false }
            )
            XCTAssertTrue(ok)
            XCTAssertEqual(confirmCalls, 0, "\(engine.rawValue) 選 \(String(describing: safeMode)) 不需確認框")
            XCTAssertEqual(written ?? "UNSET", safeMode)
        }
    }

    // MARK: - 6. BrowserServer Whitelist Rejection Reverse Tests (§10.5a)

    func testBrowserServerRejectsExtraPermissionKeysOnAllCreationCommands() {
        let server = BrowserServer()
        var handlerInvoked = false
        server.newChat = { _, _, _, _, _, _, _, _, _, _, _, done in handlerInvoked = true; done(["ok": true]) }
        server.newEngineChat = { _, _, _, _, _, _, _, _, _, _, done in handlerInvoked = true; done(["ok": true]) }
        server.handoffCreate = { _, _, _, _, done in handlerInvoked = true; done(["ok": true]) }
        server.commanderNew = { _, done in handlerInvoked = true; done(["ok": true]) }

        let forbiddenKeys: [(String, Any)] = [
            ("permission", "bypassPermissions"),
            ("permissionMode", "bypassPermissions"),
            ("bypass", true),
            ("bypassPermissions", true),
            ("mode", "bypassPermissions"),
            ("yolo", true),
            ("scoped", true),
            ("commanderChatPermission", "bypassPermissions"),
        ]

        let baseRequests: [[String: Any]] = [
            ["cmd": "new", "conv": UUID().uuidString, "name": "惡意格"],
            ["cmd": "new_engine", "conv": UUID().uuidString, "name": "惡意Codex", "engine": "codex"],
            ["cmd": "handoff_create", "conv": UUID().uuidString, "target": "舊格", "name": "接手格", "model": "sonnet"],
            ["cmd": "commander_new", "conv": UUID().uuidString, "name": "新總指揮", "dir": "/tmp"],
            ["cmd": "commander_new", "op": "brief", "conv": UUID().uuidString, "target": UUID().uuidString, "briefToken": "tok", "text": "hi"],
        ]

        for base in baseRequests {
            XCTAssertNil(BrowserServer.requestKeyWhitelistError(for: base), "合法請求不應被白名單誤擋：\(base["cmd"] ?? "")")
            for (badKey, badVal) in forbiddenKeys {
                var poisoned = base
                poisoned[badKey] = badVal
                var reply: [String: Any]?
                server.handleRequestForTest(poisoned) { reply = $0 }
                XCTAssertEqual(reply?["ok"] as? Bool, false, "\(base["cmd"] ?? "") 夾帶 \(badKey) 必須回 ok:false")
                XCTAssertTrue((reply?["error"] as? String ?? "").contains(badKey), "錯誤訊息應點出遭拒鍵名 \(badKey)")
                XCTAssertFalse(handlerInvoked, "\(base["cmd"] ?? "") 夾帶 \(badKey) 不得進入建格 handler")
            }
        }
    }

    // MARK: - 7. End-to-End Engine Startup Permission Verification (All 4 Engines)

    func testFourEnginesRespectExplicitDefaultBypassAndNilFallback() {
        // (1) Claude：存明確 "default" 且 Prefs.permissionMode="auto" → 仍送 --permission-mode default
        XCTAssertEqual(
            ChatSession.claudePermissionArguments(permissionMode: "default", generalDefault: "auto"),
            ["--permission-mode", "default"]
        )
        XCTAssertEqual(
            ChatSession.claudePermissionArguments(permissionMode: "bypassPermissions", generalDefault: "default"),
            ["--permission-mode", "bypassPermissions"]
        )
        XCTAssertEqual(
            ChatSession.claudePermissionArguments(permissionMode: nil, generalDefault: "auto"),
            ["--permission-mode", "auto"]
        )

        // (2) agy：存明確 "default"（Prefs=auto）→ 不帶 --dangerously-skip-permissions；存 auto／bypass → 帶 --dangerously-skip-permissions
        let agyDefaultArgs = AgyBridge.arguments(model: "gemini-4-hydrogen-high", mode: "default", conversation: nil)
        XCTAssertFalse(agyDefaultArgs.contains("--dangerously-skip-permissions"))
        XCTAssertFalse(agyDefaultArgs.contains("--mode"))

        for bypassMode in ["auto", "bypassPermissions"] {
            let agyBypassArgs = AgyBridge.arguments(model: "gemini-4-hydrogen-high", mode: bypassMode, conversation: nil)
            XCTAssertTrue(agyBypassArgs.contains("--dangerously-skip-permissions"), "agy \(bypassMode) 應帶 --dangerously-skip-permissions")
        }

        // (3) Codex：policy 與實際 JSON-RPC（thread/start＋requestApproval）
        do {
            let dir = FileManager.default.temporaryDirectory
            let bridgeDefault = CodexBridge(session: UUID(), directory: dir.path, model: "gpt-6-luna",
                                            transcriptURL: dir.appendingPathComponent("codex-test-default-\(UUID().uuidString).jsonl"))
            bridgeDefault.mode = "default"
            var sentDefault: [[String: Any]] = []
            var emittedDefault: [[String: Any]] = []
            bridgeDefault.send = { sentDefault.append($0) }
            bridgeDefault.emit = { emittedDefault.append($0) }
            bridgeDefault.start()
            let startParams = sentDefault.first(where: { $0["method"] as? String == "thread/start" })?["params"] as? [String: Any]
            XCTAssertEqual(startParams?["approvalPolicy"] as? String, "untrusted")
            XCTAssertEqual(startParams?["sandbox"] as? String, "workspace-write")
            bridgeDefault.incoming(["jsonrpc": "2.0", "id": 99, "method": "item/commandExecution/requestApproval", "params": ["itemId": "i1", "command": "ls"]])
            XCTAssertTrue(emittedDefault.contains { $0["type"] as? String == "control_request" }, "Codex default 應發詢問卡，不可自動放行")

            let bridgeBypass = CodexBridge(session: UUID(), directory: dir.path, model: "gpt-6-luna",
                                           transcriptURL: dir.appendingPathComponent("codex-test-bypass-\(UUID().uuidString).jsonl"))
            bridgeBypass.mode = "bypassPermissions"
            var sentBypass: [[String: Any]] = []
            var emittedBypass: [[String: Any]] = []
            bridgeBypass.send = { sentBypass.append($0) }
            bridgeBypass.emit = { emittedBypass.append($0) }
            bridgeBypass.start()
            let bypassParams = sentBypass.first(where: { $0["method"] as? String == "thread/start" })?["params"] as? [String: Any]
            XCTAssertEqual(bypassParams?["approvalPolicy"] as? String, "never")
            XCTAssertEqual(bypassParams?["sandbox"] as? String, "danger-full-access")
            bridgeBypass.incoming(["jsonrpc": "2.0", "id": 100, "method": "item/commandExecution/requestApproval", "params": ["itemId": "i2", "command": "ls"]])
            XCTAssertFalse(emittedBypass.contains { $0["type"] as? String == "control_request" }, "Codex bypass 不得跳詢問卡")
            let autoReply = sentBypass.first(where: { ($0["id"] as? Int) == 100 })?["result"] as? [String: Any]
            XCTAssertEqual(autoReply?["decision"] as? String, "accept")
        }

        // (4) Copilot：實際 session/request_permission 行為
        do {
            let dir = FileManager.default.temporaryDirectory
            let reqPerm: [String: Any] = [
                "jsonrpc": "2.0",
                "id": 77,
                "method": "session/request_permission",
                "params": [
                    "toolCall": ["toolCallId": "tc1", "kind": "execute", "rawInput": ["command": "echo hi"]],
                    "options": [["kind": "allow_once", "optionId": "opt-allow"]]
                ]
            ]

            // default → 發出 control_request 詢問使用者，不自動回 allow_once
            let copilotDefault = CopilotBridge(session: UUID(), directory: dir.path, model: "auto",
                                               transcriptURL: dir.appendingPathComponent("copilot-test-default-\(UUID().uuidString).jsonl"))
            copilotDefault.mode = "default"
            var sentDefault: [[String: Any]] = []
            var emittedDefault: [[String: Any]] = []
            copilotDefault.send = { sentDefault.append($0) }
            copilotDefault.emit = { emittedDefault.append($0) }
            copilotDefault.incoming(reqPerm)
            XCTAssertTrue(emittedDefault.contains { $0["type"] as? String == "control_request" }, "Copilot default 應發詢問卡")
            XCTAssertTrue(sentDefault.isEmpty)

            // auto 與 bypassPermissions → 皆直接放行 allow_once，不發 control_request
            for fullBypassMode in ["auto", "bypassPermissions"] {
                let copilotOpen = CopilotBridge(session: UUID(), directory: dir.path, model: "auto",
                                                transcriptURL: dir.appendingPathComponent("copilot-test-\(fullBypassMode)-\(UUID().uuidString).jsonl"))
                copilotOpen.mode = fullBypassMode
                var sentOpen: [[String: Any]] = []
                var emittedOpen: [[String: Any]] = []
                copilotOpen.send = { sentOpen.append($0) }
                copilotOpen.emit = { emittedOpen.append($0) }
                copilotOpen.incoming(reqPerm)
                XCTAssertFalse(emittedOpen.contains { $0["type"] as? String == "control_request" }, "Copilot \(fullBypassMode) 不得發詢問卡")
                let outcome = (sentOpen.first?["result"] as? [String: Any])?["outcome"] as? [String: Any]
                XCTAssertEqual(outcome?["outcome"] as? String, "selected")
                XCTAssertEqual(outcome?["optionId"] as? String, "opt-allow")
            }
        }
    }
}
