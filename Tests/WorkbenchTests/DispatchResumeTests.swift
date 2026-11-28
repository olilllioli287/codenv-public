import Foundation
import XCTest
@testable import Workbench

final class DispatchResumeTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private struct TeamFixture {
        let dir: URL
        let store: Store
        let rootA: ConvGroup
        let areaA1: ConvGroup
        let areaA2: ConvGroup
        let rootB: ConvGroup
        let orphanGroup: ConvGroup
        let codeLabGroup: ConvGroup
        let sessionA: SessionLayout
        let sessionB: SessionLayout
        let chiefA: Conversation
        let leadA1: Conversation
        let leadA2: Conversation
        let workerA1: Conversation
        let workerA2: Conversation
        let chiefB: Conversation
        let workerB: Conversation
        let orphanChat: Conversation
        let codeLabChat: Conversation
    }

    private func makeFixture() throws -> TeamFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dispatch-resume-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)

        let store = Store(directory: dir)
        store.projects = []
        store.conversations = []
        store.sessions = []
        store.groups = []
        store.status = [:]

        let rootA = ConvGroup(name: "codenv")
        var areaA1 = ConvGroup(name: "施工一區", parentID: rootA.id)
        var areaA2 = ConvGroup(name: "施工二區", parentID: rootA.id)
        let rootB = ConvGroup(name: "工具")
        let orphanGroup = ConvGroup(name: "孤立組")
        let codeLabGroup = ConvGroup(name: Store.codeLabGroupName)

        let projA = Project(name: "projA", path: dir.path, groupID: rootA.id)
        let projB = Project(name: "projB", path: dir.path, groupID: rootB.id)
        let projOrphan = Project(name: "projOrphan", path: dir.path, groupID: orphanGroup.id)
        let projLab = Project(name: "projLab", path: dir.path, groupID: codeLabGroup.id)

        var chiefA = Conversation(projectID: projA.id, title: "總指揮A")
        chiefA.groupID = rootA.id

        var leadA1 = Conversation(projectID: projA.id, title: "區長A1")
        leadA1.groupID = areaA1.id
        areaA1.areaLeadID = leadA1.id

        var leadA2 = Conversation(projectID: projA.id, title: "區長A2")
        leadA2.groupID = areaA2.id
        areaA2.areaLeadID = leadA2.id

        var workerA1 = Conversation(projectID: projA.id, title: "施工CodexA1")
        workerA1.groupID = areaA1.id
        workerA1.model = "codex:gpt-6-luna"

        var workerA2 = Conversation(projectID: projA.id, title: "施工AgyA2")
        workerA2.groupID = areaA2.id
        workerA2.model = "agy:gemini-4-hydrogen-high"

        var chiefB = Conversation(projectID: projB.id, title: "總指揮B")
        chiefB.groupID = rootB.id

        var workerB = Conversation(projectID: projB.id, title: "施工B")
        workerB.groupID = rootB.id
        workerB.model = "codex:gpt-6-luna"

        var orphanChat = Conversation(projectID: projOrphan.id, title: "孤立聊天室")
        orphanChat.groupID = orphanGroup.id

        var codeLabChat = Conversation(projectID: projLab.id, title: "學習聊天室")
        codeLabChat.groupID = codeLabGroup.id

        store.groups = [rootA, areaA1, areaA2, rootB, orphanGroup, codeLabGroup]
        store.projects = [projA, projB, projOrphan, projLab]
        store.conversations = [chiefA, leadA1, leadA2, workerA1, workerA2, chiefB, workerB, orphanChat, codeLabChat]

        let sessionA = SessionLayout(name: "codenv", windows: [], groups: [rootA.id], chief: chiefA.id)
        let sessionB = SessionLayout(name: "工具", windows: [], groups: [rootB.id], chief: chiefB.id)
        store.sessions = [sessionA, sessionB]
        XCTAssertTrue(store.saveNow())

        return TeamFixture(
            dir: dir,
            store: store,
            rootA: rootA,
            areaA1: areaA1,
            areaA2: areaA2,
            rootB: rootB,
            orphanGroup: orphanGroup,
            codeLabGroup: codeLabGroup,
            sessionA: sessionA,
            sessionB: sessionB,
            chiefA: chiefA,
            leadA1: leadA1,
            leadA2: leadA2,
            workerA1: workerA1,
            workerA2: workerA2,
            chiefB: chiefB,
            workerB: workerB,
            orphanChat: orphanChat,
            codeLabChat: codeLabChat
        )
    }

    private func writeJSONLine(_ obj: [String: Any], to url: URL, newline: Bool = true) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = try JSONSerialization.data(withJSONObject: obj)
        if newline { data.append(0x0a) }
        if FileManager.default.fileExists(atPath: url.path) {
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            _ = try h.seekToEnd()
            try h.write(contentsOf: data)
        } else {
            try data.write(to: url)
        }
    }

    private func seedDispatch(
        in store: Store,
        targetID: UUID,
        assignerID: UUID,
        messageID: String = UUID().uuidString.lowercased(),
        sequence: Int = 1,
        state: CommanderDispatchState?,
        started: Bool = false,
        text: String = "原始派工內容：請修改檔案 Foo.swift",
        wireText: String? = nil,
        transcriptURL: URL? = nil,
        writeOutbox: Bool = true,
        createdAt: Date = Date(),
        parentMessageID: String? = nil,
        resumeMessageID: String? = nil,
        preResumeState: CommanderDispatchState? = nil
    ) throws -> (messageID: String, outbox: OutboxPersistence, offsets: [String: UInt64]?) {
        let outbox = OutboxPersistence(directory: store.directory, conversationID: targetID)
        let wire = wireText ?? ChatPane.assembleAutomatedMessage(
            header: "〔來自總指揮「codenv」〕\n",
            body: text,
            worktreePath: nil,
            automatedSource: "來自「總指揮A」",
            noticeID: "fixed-notice-\(messageID.prefix(8))"
        ).wireText
        var offsets: [String: UInt64]? = nil
        if writeOutbox {
            offsets = try outbox.append(
                id: messageID,
                text: text,
                wireText: wire,
                quotes: [],
                filePaths: [],
                images: [],
                transcriptURLs: transcriptURL.map { [$0] } ?? [],
                isCommanderDispatch: true,
                assignerID: assignerID,
                waitMode: false,
                createdAt: createdAt
            )
        } else if let transcriptURL {
            let size = ((try? FileManager.default.attributesOfItem(atPath: transcriptURL.path))?[.size] as? NSNumber)?.uint64Value ?? 0
            offsets = [transcriptURL.path: size]
        }
        guard let idx = store.conversations.firstIndex(where: { $0.id == targetID }) else {
            throw NSError(domain: "DispatchResumeTests", code: 1)
        }
        var rows = store.conversations[idx].commanderDispatches ?? []
        rows.append(CommanderDispatch(
            messageID: messageID.lowercased(),
            assignerID: assignerID,
            sequence: sequence,
            started: started,
            state: state,
            createdAt: createdAt,
            finishedAt: nil,
            excerpt: CommanderDispatch.makeExcerpt(text),
            waitMode: false,
            transcriptOffsets: offsets,
            parentMessageID: parentMessageID,
            resumeMessageID: resumeMessageID,
            preResumeState: preResumeState
        ))
        store.conversations[idx].commanderDispatches = rows
        store.conversations[idx].commanderDispatchSequence = max(store.conversations[idx].commanderDispatchSequence ?? 0, sequence)
        XCTAssertTrue(store.saveNow())
        return (messageID.lowercased(), outbox, offsets)
    }

    // MARK: - 1. 冒用 conv 續跑收窄考卷（總指揮必須新增）

    func testSpoofedConvResumeNarrowingRejectsExtraFieldsAndPreservesOriginalPayload() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("worker-a1.jsonl")
        try Data().write(to: transcript)
        let originalWire = "⟦codenv-auto-notice:n1:src:begin⟧\n〔來自總指揮「codenv」〕\n唯一合法原文-VERBATIM-12345\n⟦codenv-auto-notice:n1:end⟧"
        let seeded = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            state: .interruptedUnacked,
            text: "唯一合法原文-VERBATIM-12345",
            wireText: originalWire,
            transcriptURL: transcript
        )

        let stateURL = fx.dir.appendingPathComponent("state.json")
        let outboxBytesBefore = try Data(contentsOf: seeded.outbox.fileURL)
        let stateBytesBefore = try Data(contentsOf: stateURL)

        var deliveredCalls: [(targetID: UUID, messageID: String, wireText: String)] = []
        let runtime = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            send: { target, childID, _, wireText, _, onBeforeWrite, _ in
                XCTAssertTrue(onBeforeWrite())
                deliveredCalls.append((target.id, childID, wireText))
                return (true, true, nil)
            }
        )

        let server = BrowserServer()
        server.dispatchResume = { conv, id, forceUncertain, discard, done in
            fx.store.executeDispatchResume(
                auth: .socket(caller: conv),
                idPrefix: id,
                forceUncertain: forceUncertain,
                discard: discard,
                runtime: runtime,
                done: done
            )
        }

        // (a) 夾帶不同內容、(b) 夾帶不同目標、(c) 夾帶新增派工欄位 → 全部整筆拒絕且零副作用
        let maliciousPayloads: [[String: Any]] = [
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "text": "竄改內容"],
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "message": "竄改內容"],
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "content": "竄改內容"],
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "target": fx.workerB.title],
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "team": true],
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "targetID": fx.workerB.id.uuidString],
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "dispatchID": UUID().uuidString.lowercased()],
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "parentMessageID": "fake-parent"],
            ["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": seeded.messageID, "worktree": "evil-branch"],
        ]

        for req in maliciousPayloads {
            var reply: [String: Any]?
            server.handleRequestForTest(req) { reply = $0 }
            XCTAssertEqual(reply?["ok"] as? Bool, false, "夾帶未授權欄位必須拒絕：\(req.keys)")
            let err = reply?["error"] as? String ?? ""
            XCTAssertTrue(err.contains("續跑只能重送原派工，不能改內容或目標"), "錯誤訊息須指明續跑收窄：\(err)")
        }
        XCTAssertEqual(deliveredCalls.count, 0, "被拒請求不得送出任何訊息")
        XCTAssertEqual(try Data(contentsOf: seeded.outbox.fileURL), outboxBytesBefore, "被拒請求不得改動 outbox 位元組")
        XCTAssertEqual(try Data(contentsOf: stateURL), stateBytesBefore, "被拒請求不得改動 state.json 位元組")

        // 同一請求不帶額外欄位 → 僅重送原文給原目標且逐字相同
        var cleanReply: [String: Any]?
        server.handleRequestForTest([
            "cmd": "dispatch_resume",
            "conv": fx.chiefA.id.uuidString,
            "id": seeded.messageID,
            "discard": false,
            "forceUncertain": false,
        ]) { cleanReply = $0 }

        XCTAssertEqual(cleanReply?["ok"] as? Bool, true)
        XCTAssertEqual(deliveredCalls.count, 1)
        XCTAssertEqual(deliveredCalls.first?.targetID, fx.workerA1.id)
        XCTAssertEqual(deliveredCalls.first?.wireText, originalWire, "續跑送出內容必須與原派工逐字相同")
    }

    // MARK: - 2. 三階段原子寫入順序、回滾與重複 dispatchID 冪等防重送

    func testThreeStageWriteOrderRollbackAndIdempotentDuplicateRejection() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("order.jsonl")
        try Data().write(to: transcript)
        let outbox = OutboxPersistence(directory: fx.store.directory, conversationID: fx.workerA1.id)
        let dispatchID = UUID().uuidString.lowercased()
        var steps: [String] = []
        var engineCalls = 0

        let res = fx.store.executeThreeStageSend(
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            dispatchID: dispatchID,
            displayText: "三階段順序測試",
            wireText: "WIRE-三階段順序測試",
            waitMode: true,
            transcriptURLs: [transcript],
            precheck: {
                // 此時 Step 1 outbox 已落盤、Step 2 帳本已為 queued（尚未 sending）
                let hasOutbox = ((try? outbox.read()) ?? []).contains { $0.id == dispatchID && $0.isCommanderDispatch == true }
                let ledgerState = fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == dispatchID }?.effectiveState
                if hasOutbox { steps.append("outbox_persisted") }
                if ledgerState == .queued { steps.append("ledger_queued") }
                steps.append("precheck")
                return nil
            },
            writeToEngine: { mid, wire in
                let ledgerState = fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == mid }?.effectiveState
                if ledgerState == .sending { steps.append("ledger_sending") }
                steps.append("engine_write")
                engineCalls += 1
                XCTAssertEqual(wire, "WIRE-三階段順序測試")
                return true
            }
        )

        XCTAssertEqual(res["ok"] as? Bool, true)
        XCTAssertEqual(res["messageID"] as? String, dispatchID)
        XCTAssertEqual(steps, ["outbox_persisted", "ledger_queued", "precheck", "ledger_sending", "engine_write"])
        XCTAssertEqual(engineCalls, 1)

        // 重複帶同一 dispatchID 送出（sending 狀態）→ 必回 duplicate=true 且引擎呼叫維持 1
        let dupSending = fx.store.executeThreeStageSend(
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            dispatchID: dispatchID,
            displayText: "重複送出",
            wireText: "WIRE-重複",
            waitMode: false,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in engineCalls += 1; return true }
        )
        XCTAssertEqual(dupSending["ok"] as? Bool, false)
        XCTAssertEqual(dupSending["duplicate"] as? Bool, true)
        XCTAssertEqual(dupSending["state"] as? String, "sending")
        XCTAssertEqual(engineCalls, 1)

        // 透過真實 user(isReplay) → result 事件流程完成派工，驗證終結紀錄實際保留在帳本與磁碟上，且重複同 dispatchID 仍必回 duplicate=true
        let startedFinished = fx.store.applyCommanderDispatchEvent(
            conversationID: fx.workerA1.id,
            messageID: dispatchID,
            event: ["type": "user", "isReplay": true, "uuid": dispatchID]
        )
        XCTAssertTrue(startedFinished.isEmpty)
        let runningRow = fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == dispatchID }
        XCTAssertEqual(runningRow?.started, true)
        XCTAssertEqual(runningRow?.effectiveState, .running)
        XCTAssertFalse(fx.store.isDispatchConsumed(conversationID: fx.workerA1.id, messageID: dispatchID))

        let completedFinished = fx.store.applyCommanderDispatchEvent(
            conversationID: fx.workerA1.id,
            messageID: "",
            event: ["type": "result", "subtype": "success", "is_error": false, "result": "已完成"]
        )
        XCTAssertEqual(completedFinished.count, 1)
        XCTAssertEqual(completedFinished.first?.messageID, dispatchID)

        // 斷言 result 事件後終結冪等紀錄實際保留（started=false, state=.completed, finishedAt!=nil, 輕量欄位已清）
        let retainedRow = fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == dispatchID }
        XCTAssertNotNil(retainedRow, "result 事件後終結紀錄必須實際保留於 commanderDispatches")
        XCTAssertEqual(retainedRow?.started, false)
        XCTAssertEqual(retainedRow?.effectiveState, .completed)
        XCTAssertEqual(retainedRow?.isTerminal, true)
        XCTAssertNotNil(retainedRow?.finishedAt)
        XCTAssertNil(retainedRow?.excerpt)
        XCTAssertNil(retainedRow?.transcriptOffsets)
        XCTAssertTrue(fx.store.isDispatchConsumed(conversationID: fx.workerA1.id, messageID: dispatchID))

        // 重複 result 事件不得再回報完成，且終結紀錄仍保留
        let dupResultFinished = fx.store.applyCommanderDispatchEvent(
            conversationID: fx.workerA1.id,
            messageID: "",
            event: ["type": "result", "subtype": "success", "is_error": false, "result": "重複結果"]
        )
        XCTAssertTrue(dupResultFinished.isEmpty)
        XCTAssertTrue(fx.store.isDispatchConsumed(conversationID: fx.workerA1.id, messageID: dispatchID))

        // 確認 state.json 磁碟檔也確實保留終結紀錄
        let reloadedStore = Store(directory: fx.dir)
        XCTAssertTrue(reloadedStore.isDispatchConsumed(conversationID: fx.workerA1.id, messageID: dispatchID))

        let dupCompleted = fx.store.executeThreeStageSend(
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            dispatchID: dispatchID,
            displayText: "完成後重送",
            wireText: "WIRE-完成後重送",
            waitMode: false,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in engineCalls += 1; return true }
        )
        XCTAssertEqual(dupCompleted["ok"] as? Bool, false)
        XCTAssertEqual(dupCompleted["duplicate"] as? Bool, true)
        XCTAssertEqual(dupCompleted["state"] as? String, "completed")
        XCTAssertEqual(engineCalls, 1)

        // 驗證 isDispatchConsumed 在終結紀錄消失（nil 或空陣列）時必回 false，不得誤報已消耗
        if let ti = fx.store.conversations.firstIndex(where: { $0.id == fx.workerA1.id }) {
            let savedDispatches = fx.store.conversations[ti].commanderDispatches
            fx.store.conversations[ti].commanderDispatches = nil
            XCTAssertFalse(fx.store.isDispatchConsumed(conversationID: fx.workerA1.id, messageID: dispatchID), "commanderDispatches 為 nil 時不得回 true")
            fx.store.conversations[ti].commanderDispatches = []
            XCTAssertFalse(fx.store.isDispatchConsumed(conversationID: fx.workerA1.id, messageID: dispatchID), "終結紀錄消失為空陣列時不得回 true")
            fx.store.conversations[ti].commanderDispatches = savedDispatches
        }

        // Step 3a 同步預檢失敗 → 完整回滾刪除 outbox 與帳本
        let precheckFailID = UUID().uuidString.lowercased()
        let blockedRes = fx.store.executeThreeStageSend(
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            dispatchID: precheckFailID,
            displayText: "預檢失敗",
            wireText: "WIRE-預檢失敗",
            waitMode: false,
            transcriptURLs: [transcript],
            precheck: { "離線擋下" },
            writeToEngine: { _, _ in engineCalls += 1; return true }
        )
        XCTAssertEqual(blockedRes["ok"] as? Bool, false)
        XCTAssertFalse(((try? outbox.read()) ?? []).contains { $0.id == precheckFailID })
        XCTAssertNil(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == precheckFailID })
        XCTAssertEqual(engineCalls, 1)

        // Step 3c 寫管線途中失敗 → 絕不刪除 outbox 與帳本，維持 sending 待對帳
        let pipeFailID = UUID().uuidString.lowercased()
        let pipeRes = fx.store.executeThreeStageSend(
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            dispatchID: pipeFailID,
            displayText: "寫管線失敗",
            wireText: "WIRE-寫管線失敗",
            waitMode: false,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in false }
        )
        XCTAssertEqual(pipeRes["ok"] as? Bool, false)
        XCTAssertTrue(((try? outbox.read()) ?? []).contains { $0.id == pipeFailID })
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == pipeFailID }?.effectiveState, .sending)
    }

    // MARK: - 3. 崩潰點 2（孤兒 outbox）、3（queued）、4（sending 全四引擎未證明→interrupted_uncertain）與空集合

    func testCrashPoints2_3_4AcrossAllFourEnginesAndEmptyStoreNoOp() throws {
        let fx = try makeFixture()

        // 空集合對帳不得寫檔
        let emptyReport = DispatchReconciler.reconcile(store: fx.store)
        XCTAssertFalse(emptyReport.didSave)
        XCTAssertTrue(emptyReport.transitions.isEmpty)

        // 崩潰點 2：孤兒派工 outbox（state.json 尚無帳本）
        let orphanID = UUID().uuidString.lowercased()
        let tOrphan = fx.dir.appendingPathComponent("orphan.jsonl")
        try Data().write(to: tOrphan)
        let outboxA1 = OutboxPersistence(directory: fx.store.directory, conversationID: fx.workerA1.id)
        try outboxA1.append(
            id: orphanID,
            text: "孤兒派工原文",
            wireText: "WIRE-孤兒派工原文",
            quotes: [],
            filePaths: [],
            images: [],
            transcriptURLs: [tOrphan],
            isCommanderDispatch: true,
            assignerID: fx.chiefA.id,
            waitMode: false
        )
        // 對帳前同 ID 重送也必被 outbox 攔截
        XCTAssertEqual(fx.store.existingDispatchState(messageID: orphanID, preferredTargetID: fx.workerA1.id), "queued")

        // 崩潰點 3：queued（寫帳本後、未進 sending）
        let tQueued = fx.dir.appendingPathComponent("queued.jsonl")
        try Data().write(to: tQueued)
        let queuedSeed = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            state: .queued,
            text: "崩潰點3原文",
            transcriptURL: tQueued
        )

        var notices: [(UUID, String)] = []
        let report1 = DispatchReconciler.reconcile(
            store: fx.store,
            transcriptURLsProvider: { conv in
                conv.id == fx.workerA1.id ? [tOrphan] : conv.id == fx.workerA2.id ? [tQueued] : []
            },
            notify: { notices.append(($0, $1)) }
        )
        XCTAssertTrue(report1.rehydratedIDs.contains(orphanID))
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == orphanID }?.effectiveState, .interruptedUnacked)
        XCTAssertEqual(fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == queuedSeed.messageID }?.effectiveState, .interruptedUnacked)
        // 孤兒與 queued 的 outbox 原文均須保留
        XCTAssertTrue(((try? outboxA1.read()) ?? []).contains { $0.id == orphanID })
        XCTAssertTrue(((try? queuedSeed.outbox.read()) ?? []).contains { $0.id == queuedSeed.messageID })
        XCTAssertFalse(notices.isEmpty)

        // 崩潰點 4：四種引擎（claude / codex / agy / copilot）均為未證明，transcript 完整可讀但無 user 行 → 全數必須歸為 interrupted_uncertain（絕不歸為 interrupted_unacked）
        let engineModels: [(category: String, model: String?)] = [
            ("claude", nil),
            ("codex", "codex:gpt-6-luna"),
            ("agy", "agy:gemini-4-hydrogen-high"),
            ("copilot", "copilot:auto"),
        ]
        for (idx, item) in engineModels.enumerated() {
            XCTAssertFalse(DispatchEngineProof.isUserLineDurableBeforeSideEffects(modelCategory: item.category), "\(item.category) 目前必須為未證明")
            var worker = Conversation(projectID: fx.store.projects[0].id, title: "引擎測試-\(item.category)")
            worker.groupID = fx.areaA1.id
            worker.model = item.model
            fx.store.conversations.append(worker)
            let tURL = fx.dir.appendingPathComponent("engine-\(item.category)-\(idx).jsonl")
            try Data().write(to: tURL)
            let s4 = try seedDispatch(
                in: fx.store,
                targetID: worker.id,
                assignerID: fx.chiefA.id,
                state: .sending,
                text: "崩潰點4-\(item.category)",
                transcriptURL: tURL
            )
            var engineNotices: [String] = []
            _ = DispatchReconciler.reconcile(
                store: fx.store,
                transcriptURLsProvider: { c in c.id == worker.id ? [tURL] : [] },
                notify: { _, text in engineNotices.append(text) }
            )
            let updatedConv = fx.store.conversation(worker.id)
            let updatedRow = updatedConv?.commanderDispatches?.first { $0.messageID == s4.messageID }
            XCTAssertEqual(updatedRow?.effectiveState, .interruptedUncertain, "\(item.category) 崩潰點 4 無 user 行不得歸為 interrupted_unacked")
            XCTAssertEqual(updatedRow?.started, false)
            XCTAssertNotNil(updatedConv?.interruptedAt, "\(item.category) 必須亮琥珀旗標")
            XCTAssertTrue(((try? s4.outbox.read()) ?? []).contains { $0.id == s4.messageID }, "outbox 原文必須保留")
            XCTAssertTrue(engineNotices.contains { $0.contains("--force-uncertain") }, "通知應提醒使用 --force-uncertain")
        }
    }

    // MARK: - 4. 崩潰點 4 子情境（已回覆→completed、有 user 無回覆→mid_turn、半行／舊檔無 offset→mid_turn）與 running 中斷

    func testCrashPoint4SubcasesRunningInterruptedAndLegacyRecords() throws {
        let fx = try makeFixture()

        // (4a) sending 但重啟前已有 user + assistant 回覆 → completed + 刪 outbox + 補送完成通知
        let tReplied = fx.dir.appendingPathComponent("replied.jsonl")
        try Data().write(to: tReplied)
        let sReplied = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            sequence: 1,
            state: .sending,
            text: "已完成派工",
            wireText: "WIRE-已完成",
            transcriptURL: tReplied
        )
        try writeJSONLine(["type": "user", "uuid": sReplied.messageID, "message": ["role": "user", "content": "WIRE-已完成"]], to: tReplied)
        try writeJSONLine(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "工作全部完成了"]]]], to: tReplied)

        // (4b) sending 且有 user 無回覆 → interrupted_mid_turn + 刪 outbox
        let tUserOnly = fx.dir.appendingPathComponent("user-only.jsonl")
        try Data().write(to: tUserOnly)
        let sUserOnly = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA2.id,
            assignerID: fx.leadA2.id,
            sequence: 2,
            state: .sending,
            text: "做到一半",
            wireText: "WIRE-做到一半",
            transcriptURL: tUserOnly
        )
        try writeJSONLine(["type": "user", "uuid": sUserOnly.messageID, "message": ["role": "user", "content": "WIRE-做到一半"]], to: tUserOnly)
        try writeJSONLine(["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "name": "Bash", "input": ["command": "ls"]]]]], to: tUserOnly)

        // (4c) sending 且半行 JSONL → 保守轉 interrupted_mid_turn
        var workerPartial = Conversation(projectID: fx.store.projects[0].id, title: "半行目標")
        workerPartial.groupID = fx.areaA1.id
        workerPartial.model = "codex:gpt-6-luna"
        fx.store.conversations.append(workerPartial)
        let tPartial = fx.dir.appendingPathComponent("partial.jsonl")
        try Data().write(to: tPartial)
        let sPartial = try seedDispatch(
            in: fx.store,
            targetID: workerPartial.id,
            assignerID: fx.chiefA.id,
            sequence: 3,
            state: .sending,
            text: "半行派工",
            transcriptURL: tPartial
        )
        try writeJSONLine(["type": "user", "message": ["role": "user", "content": "截斷"]], to: tPartial, newline: false)

        // 舊版存檔（state == nil, started == true, transcriptOffsets == nil）→ 解碼相容並保守轉 interrupted_mid_turn，清 started=false
        let legacyJSON = """
        {"messageID":"legacy-0001","assignerID":"\(fx.chiefA.id.uuidString)","sequence":9,"started":true}
        """
        let decodedLegacy = try JSONDecoder().decode(CommanderDispatch.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.state)
        XCTAssertEqual(decodedLegacy.effectiveState, .running)
        XCTAssertNil(decodedLegacy.transcriptOffsets)

        var workerLegacy = Conversation(projectID: fx.store.projects[0].id, title: "舊檔目標")
        workerLegacy.groupID = fx.areaA1.id
        workerLegacy.commanderDispatches = [decodedLegacy]
        fx.store.conversations.append(workerLegacy)
        XCTAssertTrue(fx.store.saveNow())

        var notices: [(UUID, String)] = []
        _ = DispatchReconciler.reconcile(
            store: fx.store,
            transcriptURLsProvider: { conv in
                switch conv.id {
                case fx.workerA1.id: return [tReplied]
                case fx.workerA2.id: return [tUserOnly]
                case workerPartial.id: return [tPartial]
                default: return []
                }
            },
            notify: { notices.append(($0, $1)) }
        )

        // 驗證 4a
        let rReplied = fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == sReplied.messageID }
        XCTAssertEqual(rReplied?.effectiveState, .completed)
        XCTAssertEqual(rReplied?.started, false)
        XCTAssertFalse(((try? sReplied.outbox.read()) ?? []).contains { $0.id == sReplied.messageID })
        XCTAssertTrue(notices.contains { $0.0 == fx.chiefA.id && $0.1.contains("施工完成通知") && $0.1.contains("工作全部完成了") })

        // 驗證 4b
        let rUserOnly = fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == sUserOnly.messageID }
        XCTAssertEqual(rUserOnly?.effectiveState, .interruptedMidTurn)
        XCTAssertEqual(rUserOnly?.started, false)
        XCTAssertNotNil(fx.store.conversation(fx.workerA2.id)?.interruptedAt)
        XCTAssertFalse(((try? sUserOnly.outbox.read()) ?? []).contains { $0.id == sUserOnly.messageID })

        // 驗證 4c
        let rPartial = fx.store.conversation(workerPartial.id)?.commanderDispatches?.first { $0.messageID == sPartial.messageID }
        XCTAssertEqual(rPartial?.effectiveState, .interruptedMidTurn)
        XCTAssertEqual(rPartial?.started, false)

        // 驗證舊檔
        let rLegacy = fx.store.conversation(workerLegacy.id)?.commanderDispatches?.first { $0.messageID == "legacy-0001" }
        XCTAssertEqual(rLegacy?.effectiveState, .interruptedMidTurn)
        XCTAssertEqual(rLegacy?.started, false, "重啟後必須降 started=false 避免日後張冠李戴")
    }

    // MARK: - 5. 續跑本身冪等（並發兩次只送一次）與續跑崩潰點 R-A / R-B

    func testConcurrentResumeIdempotencyAndCrashPointsRAAndRB() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("resume.jsonl")
        try Data().write(to: transcript)

        // 情境 1：並發兩次續跑（在父單已持久化為 resuming 尚未標 superseded 期間重入第二次續跑）→ 只送出 1 次，第二次回 idempotent=true 同 childID
        let seeded = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            state: .interruptedUncertain,
            text: "不確定派工原文",
            transcriptURL: transcript
        )

        var engineSendCount = 0
        var secondReplyDuringResuming: [String: Any]?
        var runtimeBox: DispatchResumeDeliveryRuntime!
        runtimeBox = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            send: { target, childID, _, _, _, onBeforeWrite, _ in
                XCTAssertTrue(onBeforeWrite())
                // 此時父單已在磁碟為 resuming 且 resumeMessageID == childID
                let parentNow = fx.store.conversation(target.id)?.commanderDispatches?.first { $0.messageID == seeded.messageID }
                XCTAssertEqual(parentNow?.effectiveState, .resuming)
                XCTAssertEqual(parentNow?.resumeMessageID, childID)
                // 模擬並發第二個請求進入同一父單續跑
                fx.store.executeDispatchResume(
                    auth: .socket(caller: fx.chiefA.id.uuidString),
                    idPrefix: seeded.messageID,
                    forceUncertain: true,
                    discard: false,
                    runtime: runtimeBox
                ) { secondReplyDuringResuming = $0 }
                engineSendCount += 1
                return (true, true, nil)
            }
        )

        var firstReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: seeded.messageID,
            forceUncertain: true,
            discard: false,
            runtime: runtimeBox
        ) { firstReply = $0 }

        XCTAssertEqual(engineSendCount, 1, "並發兩次續跑引擎實際收到訊息數必為 1")
        XCTAssertEqual(firstReply?["ok"] as? Bool, true)
        XCTAssertEqual(firstReply?["forcedUncertain"] as? Bool, true)
        XCTAssertTrue((firstReply?["warning"] as? String ?? "").contains("可能重複執行"))
        let childID = try XCTUnwrap(firstReply?["messageID"] as? String)
        XCTAssertEqual(secondReplyDuringResuming?["ok"] as? Bool, true)
        XCTAssertEqual(secondReplyDuringResuming?["idempotent"] as? Bool, true)
        XCTAssertEqual(secondReplyDuringResuming?["alreadyResumed"] as? Bool, true)
        XCTAssertEqual(secondReplyDuringResuming?["messageID"] as? String, childID)
        // 完成 R3 後父單變 superseded，父單舊 outbox 已刪、子單 outbox 存在
        let parentAfter = fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == seeded.messageID }
        XCTAssertEqual(parentAfter?.effectiveState, .superseded)
        XCTAssertEqual(parentAfter?.resumeMessageID, childID)
        let outboxIDs = ((try? seeded.outbox.read()) ?? []).map(\.id)
        XCTAssertFalse(outboxIDs.contains(seeded.messageID))
        XCTAssertTrue(outboxIDs.contains(childID))

        // 情境 2：崩潰點 R-A（父單 resuming + resumeMessageID，但子單從未建 outbox／帳本）→ 對帳還原 preResumeState 並可正常續跑 1 次
        let raChildID = UUID().uuidString.lowercased()
        let raSeed = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            sequence: 10,
            state: .resuming,
            text: "RA 預約後送出前崩潰",
            transcriptURL: transcript,
            resumeMessageID: raChildID,
            preResumeState: .interruptedUnacked
        )
        _ = DispatchReconciler.reconcile(store: fx.store, transcriptURLsProvider: { _ in [transcript] })
        let raRestored = fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == raSeed.messageID }
        XCTAssertEqual(raRestored?.effectiveState, .interruptedUnacked)
        XCTAssertNil(raRestored?.resumeMessageID)
        XCTAssertNil(raRestored?.preResumeState)
        XCTAssertTrue(((try? raSeed.outbox.read()) ?? []).contains { $0.id == raSeed.messageID })

        var raSendCount = 0
        var raReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: raSeed.messageID,
            forceUncertain: false,
            discard: false,
            runtime: DispatchResumeDeliveryRuntime(
                transcriptURLs: { _ in [transcript] },
                send: { _, _, _, _, _, onBeforeWrite, _ in
                    XCTAssertTrue(onBeforeWrite())
                    raSendCount += 1
                    return (true, true, nil)
                }
            )
        ) { raReply = $0 }
        XCTAssertEqual(raReply?["ok"] as? Bool, true)
        XCTAssertEqual(raSendCount, 1)

        // 情境 3：崩潰點 R-B（父單 resuming + resumeMessageID，子單已寫入並進入 sending，但父單未落盤 superseded 即重啟）
        // → 對帳將父單定案為 superseded、刪父單舊 outbox、對帳子單；重啟後再對父單 dispatch resume 必回 idempotent=true 且假引擎 0 次新呼叫
        var workerRB = Conversation(projectID: fx.store.projects[0].id, title: "RB目標")
        workerRB.groupID = fx.areaA1.id
        workerRB.model = "codex:gpt-6-luna"
        fx.store.conversations.append(workerRB)
        let rbChildID = UUID().uuidString.lowercased()
        let rbParent = try seedDispatch(
            in: fx.store,
            targetID: workerRB.id,
            assignerID: fx.chiefA.id,
            sequence: 1,
            state: .resuming,
            text: "RB 父單原文",
            transcriptURL: transcript,
            resumeMessageID: rbChildID,
            preResumeState: .interruptedUnacked
        )
        _ = try seedDispatch(
            in: fx.store,
            targetID: workerRB.id,
            assignerID: fx.chiefA.id,
            messageID: rbChildID,
            sequence: 2,
            state: .sending,
            text: "RB 父單原文",
            transcriptURL: transcript,
            parentMessageID: rbParent.messageID
        )
        _ = DispatchReconciler.reconcile(store: fx.store, transcriptURLsProvider: { _ in [transcript] })
        let rbParentAfter = fx.store.conversation(workerRB.id)?.commanderDispatches?.first { $0.messageID == rbParent.messageID }
        let rbChildAfter = fx.store.conversation(workerRB.id)?.commanderDispatches?.first { $0.messageID == rbChildID }
        XCTAssertEqual(rbParentAfter?.effectiveState, .superseded)
        XCTAssertEqual(rbParentAfter?.resumeMessageID, rbChildID)
        XCTAssertEqual(rbChildAfter?.effectiveState, .interruptedUncertain)
        XCTAssertFalse(((try? rbParent.outbox.read()) ?? []).contains { $0.id == rbParent.messageID }, "R-B 父單舊 outbox 應在 superseded 落盤後刪除")

        var rbResendCalls = 0
        var rbRetryReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: rbParent.messageID,
            forceUncertain: false,
            discard: false,
            runtime: DispatchResumeDeliveryRuntime(
                transcriptURLs: { _ in [transcript] },
                send: { _, _, _, _, _, _, _ in rbResendCalls += 1; return (true, true, nil) }
            )
        ) { rbRetryReply = $0 }
        XCTAssertEqual(rbRetryReply?["ok"] as? Bool, true)
        XCTAssertEqual(rbRetryReply?["idempotent"] as? Bool, true)
        XCTAssertEqual(rbRetryReply?["messageID"] as? String, rbChildID)
        XCTAssertEqual(rbResendCalls, 0, "R-B 重啟後再對父單續跑絕不可重送")

        // 情境 4：interrupted_mid_turn 絕不送出任何內容（既不重送原件也不合成新提示，假引擎收到訊息數 == 0），只允許 --discard 標為已處理
        let midSeed = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            sequence: 20,
            state: .interruptedMidTurn,
            text: "危險原指令 rm 測試",
            writeOutbox: false
        )
        var midEngineCalls = 0
        let midRuntime = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            send: { _, _, _, _, _, _, _ in
                midEngineCalls += 1
                return (true, true, nil)
            }
        )
        var midReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: midSeed.messageID,
            forceUncertain: false,
            discard: false,
            runtime: midRuntime
        ) { midReply = $0 }
        XCTAssertEqual(midReply?["ok"] as? Bool, false)
        XCTAssertEqual(midReply?["midTurn"] as? Bool, true)
        XCTAssertTrue((midReply?["error"] as? String ?? "").contains("--discard"))
        XCTAssertEqual(midEngineCalls, 0, "interrupted_mid_turn 續跑不得送出任何內容（假引擎訊息數 == 0）")
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == midSeed.messageID }?.effectiveState, .interruptedMidTurn)

        // 即使帶 --force-uncertain 也一樣拒絕且不送出任何內容
        var midForceReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: midSeed.messageID,
            forceUncertain: true,
            discard: false,
            runtime: midRuntime
        ) { midForceReply = $0 }
        XCTAssertEqual(midForceReply?["ok"] as? Bool, false)
        XCTAssertEqual(midForceReply?["midTurn"] as? Bool, true)
        XCTAssertEqual(midEngineCalls, 0, "interrupted_mid_turn 帶 --force-uncertain 也不得送出任何內容")

        // 僅允許 --discard 標為已處理（cancelled），假引擎仍為 0
        var midDiscardReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: midSeed.messageID,
            forceUncertain: false,
            discard: true,
            runtime: midRuntime
        ) { midDiscardReply = $0 }
        XCTAssertEqual(midDiscardReply?["ok"] as? Bool, true)
        XCTAssertEqual(midDiscardReply?["discarded"] as? Bool, true)
        XCTAssertEqual(midEngineCalls, 0)
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == midSeed.messageID }?.effectiveState, .cancelled)
    }

    // MARK: - 6. interrupted_uncertain 守門、參數互斥與 24 小時明文過期／scrubbedAt 防重送

    func testUncertainGateMutualExclusionAnd24HourExpiryProtection() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("ttl.jsonl")
        try Data().write(to: transcript)
        let fakeKey = "nvapi-" + "Zq8Lm3Xv9Tk2Rb7Wd4Hs6Yc1Nf5Gp0Ja"
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let uncertainSeed = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            sequence: 1,
            state: .interruptedUncertain,
            text: "帶金鑰樣式 \(fakeKey) 的不確定派工",
            transcriptURL: transcript,
            createdAt: t0
        )

        var sends = 0
        let runtime = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            send: { _, _, _, _, _, onBeforeWrite, _ in
                XCTAssertTrue(onBeforeWrite())
                sends += 1
                return (true, true, nil)
            }
        )

        // (1) --force-uncertain 與 --discard 互斥拒絕
        var conflictReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: uncertainSeed.messageID,
            forceUncertain: true,
            discard: true,
            now: t0.addingTimeInterval(60),
            runtime: runtime
        ) { conflictReply = $0 }
        XCTAssertEqual(conflictReply?["ok"] as? Bool, false)
        XCTAssertEqual(sends, 0)

        // (2) interrupted_uncertain 未帶 forceUncertain → 拒絕且回 uncertain=true
        var plainReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: uncertainSeed.messageID,
            forceUncertain: false,
            discard: false,
            now: t0.addingTimeInterval(60),
            runtime: runtime
        ) { plainReply = $0 }
        XCTAssertEqual(plainReply?["ok"] as? Bool, false)
        XCTAssertEqual(plainReply?["uncertain"] as? Bool, true)
        XCTAssertEqual(sends, 0)

        // (3) 逾 24h 明文期限並觸發 scrubExpired → scrubbedAt != nil、對帳轉 expired、即使帶 --force-uncertain 也一律拒絕
        let afterTTL = t0.addingTimeInterval(OutboxPersistence.plaintextTTL + 120)
        _ = DispatchReconciler.reconcile(
            store: fx.store,
            now: afterTTL,
            ttl: OutboxPersistence.plaintextTTL,
            transcriptURLsProvider: { _ in [transcript] }
        )
        let scrubbedRecord = try XCTUnwrap(uncertainSeed.outbox.read().first { $0.id == uncertainSeed.messageID })
        XCTAssertNotNil(scrubbedRecord.scrubbedAt, "scrubExpired 實際遮罩後必須寫入 scrubbedAt")
        XCTAssertFalse(scrubbedRecord.wireText.contains(fakeKey), "遮罩後不得殘留金鑰明文")
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == uncertainSeed.messageID }?.effectiveState, .expired)

        var expPlain: [String: Any]?
        var expForce: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: uncertainSeed.messageID,
            forceUncertain: false,
            discard: false,
            now: afterTTL,
            ttl: OutboxPersistence.plaintextTTL,
            runtime: runtime
        ) { expPlain = $0 }
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: uncertainSeed.messageID,
            forceUncertain: true,
            discard: false,
            now: afterTTL,
            ttl: OutboxPersistence.plaintextTTL,
            runtime: runtime
        ) { expForce = $0 }
        XCTAssertEqual(expPlain?["ok"] as? Bool, false)
        XCTAssertEqual(expPlain?["expired"] as? Bool, true)
        XCTAssertEqual(expForce?["ok"] as? Bool, false)
        XCTAssertEqual(expForce?["expired"] as? Bool, true)
        XCTAssertEqual(sends, 0, "已過期／遮罩派工即使帶 --force-uncertain 也絕不可送出")

        // (4) 唯有 --discard 清除 outbox 並標 cancelled
        var discardReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: uncertainSeed.messageID,
            forceUncertain: false,
            discard: true,
            now: afterTTL,
            ttl: OutboxPersistence.plaintextTTL,
            runtime: runtime
        ) { discardReply = $0 }
        XCTAssertEqual(discardReply?["ok"] as? Bool, true)
        XCTAssertEqual(discardReply?["discarded"] as? Bool, true)
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == uncertainSeed.messageID }?.effectiveState, .cancelled)
        XCTAssertTrue(((try? uncertainSeed.outbox.read()) ?? []).isEmpty)
    }

    // MARK: - 7. 封存保護（只 --discard 才刪 outbox）與永久刪除隔離

    func testArchivePreservesOutboxOnlyDiscardDeletesAndPermanentDeleteQuarantines() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("archive.jsonl")
        try Data().write(to: transcript)
        let seeded = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            state: .interruptedUncertain,
            text: "封存保留原文測試",
            transcriptURL: transcript
        )
        fx.store.markInterrupted(fx.workerA1.id)

        // 封存目標 → outbox 與完整原文必須保留未刪
        var archiveNotices: [(UUID, String)] = []
        fx.store.preserveDispatchesOnArchive(conversationID: fx.workerA1.id) { archiveNotices.append(($0, $1)) }
        fx.store.setArchived(fx.workerA1.id, true)
        XCTAssertTrue(fx.store.isArchived(try XCTUnwrap(fx.store.conversation(fx.workerA1.id))))
        XCTAssertNil(fx.store.conversation(fx.workerA1.id)?.interruptedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: seeded.outbox.fileURL.path), "封存絕不可刪除未送達派工 outbox")
        XCTAssertEqual((try? seeded.outbox.read())?.first?.text, "封存保留原文測試")
        XCTAssertFalse(archiveNotices.isEmpty)

        // 封存中續跑（含 --force-uncertain）一律拒絕
        var sends = 0
        let runtime = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            send: { _, _, _, _, _, _, _ in sends += 1; return (true, true, nil) }
        )
        var resumeArchivedReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: seeded.messageID,
            forceUncertain: true,
            discard: false,
            runtime: runtime
        ) { resumeArchivedReply = $0 }
        XCTAssertEqual(resumeArchivedReply?["ok"] as? Bool, false)
        XCTAssertEqual(resumeArchivedReply?["archived"] as? Bool, true)
        XCTAssertEqual(sends, 0)

        // 取消封存後原文仍在；再次封存後以 --discard 明確放棄才刪除 outbox 並標 cancelled
        fx.store.setArchived(fx.workerA1.id, false)
        XCTAssertEqual((try? seeded.outbox.read())?.first?.text, "封存保留原文測試")
        fx.store.setArchived(fx.workerA1.id, true)
        var discardArchived: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: seeded.messageID,
            forceUncertain: false,
            discard: true,
            runtime: runtime
        ) { discardArchived = $0 }
        XCTAssertEqual(discardArchived?["ok"] as? Bool, true)
        XCTAssertEqual(discardArchived?["discarded"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: seeded.outbox.fileURL.path), "只有 --discard 才刪 outbox")
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == seeded.messageID }?.effectiveState, .cancelled)

        // 永久刪除前改名隔離 .deleted-<時間>.json 並通知派工者，不靜默蒸發
        let delSeed = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA2.id,
            assignerID: fx.leadA2.id,
            state: .interruptedUnacked,
            text: "刪除隔離原文測試",
            transcriptURL: transcript
        )
        var deleteNotices: [(UUID, String)] = []
        let isolatedURL = fx.store.preserveDispatchOutboxBeforeDelete(conversationID: fx.workerA2.id) { deleteNotices.append(($0, $1)) }
        let isolated = try XCTUnwrap(isolatedURL)
        XCTAssertTrue(isolated.lastPathComponent.contains(".deleted-"))
        XCTAssertTrue(isolated.lastPathComponent.hasSuffix(".json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: isolated.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: delSeed.outbox.fileURL.path))
        XCTAssertTrue(String(decoding: try Data(contentsOf: isolated), as: UTF8.self).contains("刪除隔離原文測試"))
        XCTAssertTrue(deleteNotices.contains { $0.0 == fx.leadA2.id })
    }

    // MARK: - 8. 伺服器端授權與範圍隔離（複用 resolveWakeCommanderSession、沙盒拒、零跨組洩漏、被搬離分組之舊 chief 拒）

    func testServerAuthorizationAndScopeIsolation() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("auth.jsonl")
        try Data().write(to: transcript)

        let leadA1Dispatch = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.leadA1.id,
            sequence: 1,
            state: .interruptedUnacked,
            text: "A1專屬任務秘密摘錄",
            transcriptURL: transcript
        )
        let chiefBDispatch = try seedDispatch(
            in: fx.store,
            targetID: fx.workerB.id,
            assignerID: fx.chiefB.id,
            sequence: 1,
            state: .interruptedUnacked,
            text: "B組秘密摘錄",
            transcriptURL: transcript
        )

        var sends = 0
        let runtime = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            send: { _, _, _, _, _, onBeforeWrite, _ in
                XCTAssertTrue(onBeforeWrite())
                sends += 1
                return (true, true, nil)
            }
        )

        let server = BrowserServer()
        server.dispatchList = { conv, target, team, done in
            done(fx.store.executeDispatchList(caller: conv, target: target, team: team))
        }
        server.dispatchResume = { conv, id, forceUncertain, discard, done in
            fx.store.executeDispatchResume(
                auth: .socket(caller: conv),
                idPrefix: id,
                forceUncertain: forceUncertain,
                discard: discard,
                runtime: runtime,
                done: done
            )
        }

        // 1) 沙盒專屬 token（scoped: true）呼叫 dispatch_ls / dispatch_resume → 必拒
        var scopedLs: [String: Any]?
        var scopedResume: [String: Any]?
        server.handleRequestForTest(["cmd": "dispatch_ls", "conv": fx.chiefA.id.uuidString], scoped: true) { scopedLs = $0 }
        server.handleRequestForTest(["cmd": "dispatch_resume", "conv": fx.chiefA.id.uuidString, "id": leadA1Dispatch.messageID], scoped: true) { scopedResume = $0 }
        XCTAssertEqual(scopedLs?["ok"] as? Bool, false)
        XCTAssertEqual(scopedResume?["ok"] as? Bool, false)

        // 2) 缺 conv、孤立組、學習專區 → fail-closed 拒絕
        for badCaller in [nil, "", "short", fx.orphanChat.id.uuidString, fx.codeLabChat.id.uuidString] as [String?] {
            let ls = fx.store.executeDispatchList(caller: badCaller)
            XCTAssertEqual(ls["ok"] as? Bool, false, "無效／孤立呼叫者 \(String(describing: badCaller)) 必須拒絕")
            var res: [String: Any]?
            fx.store.executeDispatchResume(auth: .socket(caller: badCaller), idPrefix: leadA1Dispatch.messageID, forceUncertain: false, discard: false, runtime: runtime) { res = $0 }
            XCTAssertEqual(res?["ok"] as? Bool, false)
        }

        // 3) 歧義組（兩個總指揮在同深度涵蓋同分組）→ fail-closed 拒絕
        let dupSession = SessionLayout(name: "重複總指揮", windows: [], groups: [fx.rootA.id], chief: fx.chiefA.id)
        fx.store.sessions.append(dupSession)
        XCTAssertEqual(fx.store.executeDispatchList(caller: fx.chiefA.id.uuidString)["ok"] as? Bool, false)
        fx.store.sessions.removeLast()

        // 4) 同組他區區長(leadA2)、下層施工(workerA1)、他組總指揮(chiefB) → dispatch_ls 零洩漏，dispatch_resume 回統一錯誤
        for unauthorized in [fx.leadA2, fx.workerA1, fx.chiefB] {
            let ls = fx.store.executeDispatchList(caller: unauthorized.id.uuidString)
            XCTAssertEqual(ls["ok"] as? Bool, true)
            let rows = ls["dispatches"] as? [[String: Any]] ?? []
            XCTAssertFalse(rows.contains { ($0["messageID"] as? String) == leadA1Dispatch.messageID }, "\(unauthorized.title) 不得看到他人的派工與遮罩摘要")
            var rNormal: [String: Any]?
            var rDiscard: [String: Any]?
            fx.store.executeDispatchResume(auth: .socket(caller: unauthorized.id.uuidString), idPrefix: leadA1Dispatch.messageID, forceUncertain: false, discard: false, runtime: runtime) { rNormal = $0 }
            fx.store.executeDispatchResume(auth: .socket(caller: unauthorized.id.uuidString), idPrefix: leadA1Dispatch.messageID, forceUncertain: false, discard: true, runtime: runtime) { rDiscard = $0 }
            XCTAssertEqual(rNormal?["ok"] as? Bool, false)
            XCTAssertTrue((rNormal?["error"] as? String ?? "").contains("找不到你有權限操作的派工"))
            XCTAssertEqual(rDiscard?["ok"] as? Bool, false)
            XCTAssertTrue((rDiscard?["error"] as? String ?? "").contains("找不到你有權限操作的派工"))
        }

        // 非總指揮用 --team → 拒絕
        XCTAssertEqual(fx.store.executeDispatchList(caller: fx.leadA1.id.uuidString, team: true)["ok"] as? Bool, false)

        // 總指揮預設不加 --team 只看自己派出的（不含 leadA1 的）；加 --team 才看到同 team 的 leadA1（絕不含 chiefB 的）
        let chiefDefault = fx.store.executeDispatchList(caller: fx.chiefA.id.uuidString, team: false)
        XCTAssertEqual((chiefDefault["dispatches"] as? [[String: Any]])?.count, 0)
        let chiefTeam = fx.store.executeDispatchList(caller: fx.chiefA.id.uuidString, team: true)
        let chiefTeamIDs = (chiefTeam["dispatches"] as? [[String: Any]] ?? []).compactMap { $0["messageID"] as? String }
        XCTAssertEqual(chiefTeamIDs, [leadA1Dispatch.messageID])
        XCTAssertFalse(chiefTeamIDs.contains(chiefBDispatch.messageID))

        // 5) 總指揮被搬離原分組（即使 session.chief 未清）→ 拒絕
        if let idx = fx.store.conversations.firstIndex(where: { $0.id == fx.chiefA.id }) {
            fx.store.conversations[idx].groupID = fx.orphanGroup.id
        }
        XCTAssertEqual(fx.store.executeDispatchList(caller: fx.chiefA.id.uuidString, team: true)["ok"] as? Bool, false)
        var movedOutReply: [String: Any]?
        fx.store.executeDispatchResume(auth: .socket(caller: fx.chiefA.id.uuidString), idPrefix: leadA1Dispatch.messageID, forceUncertain: false, discard: false, runtime: runtime) { movedOutReply = $0 }
        XCTAssertEqual(movedOutReply?["ok"] as? Bool, false)
        XCTAssertEqual(sends, 0)

        // 搬回原分組後，現任總指揮 chiefA 放行續跑；assignerID 本人(leadA1) 亦放行
        if let idx = fx.store.conversations.firstIndex(where: { $0.id == fx.chiefA.id }) {
            fx.store.conversations[idx].groupID = fx.rootA.id
        }
        var chiefAllowed: [String: Any]?
        fx.store.executeDispatchResume(auth: .socket(caller: fx.chiefA.id.uuidString), idPrefix: leadA1Dispatch.messageID, forceUncertain: false, discard: false, runtime: runtime) { chiefAllowed = $0 }
        XCTAssertEqual(chiefAllowed?["ok"] as? Bool, true)
        XCTAssertEqual(sends, 1)

        // assigner 本人 (leadA1) 續跑自己派出的另一筆 → 放行
        let leadSelfSeed = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.leadA1.id,
            sequence: 5,
            state: .interruptedUnacked,
            text: "區長自己續跑",
            transcriptURL: transcript
        )
        var leadAllowed: [String: Any]?
        fx.store.executeDispatchResume(auth: .socket(caller: fx.leadA1.id.uuidString), idPrefix: leadSelfSeed.messageID, forceUncertain: false, discard: false, runtime: runtime) { leadAllowed = $0 }
        XCTAssertEqual(leadAllowed?["ok"] as? Bool, true)
        XCTAssertEqual(sends, 2)
    }

    // MARK: - 9. ChatPane 頂部提示列模型、終結保留視窗裁切與收件人備援

    func testBannerModelsTerminalWindowPruningAndRecipientFallback() throws {
        let fx = try makeFixture()
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // 提示列四種狀態
        let unacked = CommanderDispatch(messageID: "m1", assignerID: fx.chiefA.id, sequence: 1, started: false, state: .interruptedUnacked, createdAt: base)
        let mUnacked = try XCTUnwrap(ChatPane.dispatchBannerModel(for: [unacked], isArchived: false))
        XCTAssertEqual(mUnacked.resumeButtonTitle, L("續跑"))
        XCTAssertFalse(mUnacked.requiresForceConfirm)

        let uncertain = CommanderDispatch(messageID: "m2", assignerID: fx.chiefA.id, sequence: 2, started: false, state: .interruptedUncertain, createdAt: base)
        let mUncertain = try XCTUnwrap(ChatPane.dispatchBannerModel(for: [uncertain], isArchived: false))
        XCTAssertEqual(mUncertain.resumeButtonTitle, L("強制續跑"))
        XCTAssertTrue(mUncertain.requiresForceConfirm)

        let expired = CommanderDispatch(messageID: "m3", assignerID: fx.chiefA.id, sequence: 3, started: false, state: .expired, createdAt: base)
        let mExpired = try XCTUnwrap(ChatPane.dispatchBannerModel(for: [expired], isArchived: false))
        XCTAssertNil(mExpired.resumeButtonTitle)
        XCTAssertEqual(mExpired.discardButtonTitle, L("已過期・放棄"))

        // mid_turn 嚴禁提供續跑按鈕，按鈕須為「標為已處理」
        let midTurn = CommanderDispatch(messageID: "m-mid", assignerID: fx.chiefA.id, sequence: 3, started: false, state: .interruptedMidTurn, createdAt: base)
        let mMidTurn = try XCTUnwrap(ChatPane.dispatchBannerModel(for: [midTurn], isArchived: false))
        XCTAssertNil(mMidTurn.resumeButtonTitle, "interrupted_mid_turn 不得提供續跑按鈕")
        XCTAssertFalse(mMidTurn.requiresForceConfirm)
        XCTAssertEqual(mMidTurn.discardButtonTitle, L("標為已處理"))
        let mMidTurnArchived = try XCTUnwrap(ChatPane.dispatchBannerModel(for: [midTurn], isArchived: true))
        XCTAssertNil(mMidTurnArchived.resumeButtonTitle)
        XCTAssertEqual(mMidTurnArchived.discardButtonTitle, L("標為已處理"))

        let completed = CommanderDispatch(messageID: "m4", assignerID: fx.chiefA.id, sequence: 4, started: false, state: .completed, createdAt: base, finishedAt: base)
        XCTAssertNil(ChatPane.dispatchBannerModel(for: [completed], isArchived: false))

        // 終結視窗裁切：超過 7 天被清、超過 100 筆只留最新 100 筆，非終結一律保留
        var many: [CommanderDispatch] = [
            CommanderDispatch(messageID: "old-term", assignerID: fx.chiefA.id, sequence: 0, started: false, state: .completed, createdAt: base.addingTimeInterval(-9 * 86400), finishedAt: base.addingTimeInterval(-8 * 86400)),
            CommanderDispatch(messageID: "active-one", assignerID: fx.chiefA.id, sequence: 1, started: false, state: .interruptedUnacked, createdAt: base.addingTimeInterval(-10 * 86400)),
        ]
        for i in 1...120 {
            many.append(CommanderDispatch(messageID: "term-\(i)", assignerID: fx.chiefA.id, sequence: i + 1, started: false, state: .completed, createdAt: base.addingTimeInterval(Double(i)), finishedAt: base.addingTimeInterval(Double(i))))
        }
        let pruned = CommanderDispatch.pruned(many, now: base.addingTimeInterval(200))
        XCTAssertTrue(pruned.contains { $0.messageID == "active-one" })
        XCTAssertFalse(pruned.contains { $0.messageID == "old-term" })
        XCTAssertEqual(pruned.filter(\.isTerminal).count, 100)
        XCTAssertTrue(pruned.contains { $0.messageID == "term-120" })
        XCTAssertFalse(pruned.contains { $0.messageID == "term-1" })

        // 收件人備援：assigner 封存後改通知同 team 總指揮；總指揮也封存回 nil
        fx.store.setArchived(fx.leadA1.id, true)
        XCTAssertEqual(fx.store.resolveDispatchNoticeRecipient(assignerID: fx.leadA1.id, targetID: fx.workerA1.id), fx.chiefA.id)
        fx.store.setArchived(fx.chiefA.id, true)
        XCTAssertNil(fx.store.resolveDispatchNoticeRecipient(assignerID: fx.leadA1.id, targetID: fx.workerA1.id))
    }

    // MARK: - 10. --discard 混合寄件匣精準移除、刪除失敗重試、unreadable 檔一律不刪（fail-closed）與 superseded 父單清理不吞錯

    func testDiscardAndOutboxRemovalFailuresUnreadableAndRetry() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("discard-fail.jsonl")
        try Data().write(to: transcript)
        let outboxDir = fx.dir.appendingPathComponent("outbox", isDirectory: true)
        let defaultRuntime = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            send: { _, _, _, _, _, _, _ in (true, true, nil) }
        )

        // (1) 注入 removeOutbox 失敗 → 不回 discarded: true，帳本維持原狀態，解除失敗後重試可補刪並轉 cancelled
        let injectedSeed = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA1.id,
            assignerID: fx.chiefA.id,
            sequence: 1,
            state: .interruptedUnacked,
            text: "注入刪除失敗測試原文",
            transcriptURL: transcript
        )
        var failRemoveOnce = true
        let injectedRuntime = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            removeOutbox: { outbox, ids in
                if failRemoveOnce {
                    failRemoveOnce = false
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "模擬刪除權限不足"])
                }
                try outbox.removeDispatchRecords(ids: ids)
            },
            send: { _, _, _, _, _, _, _ in (true, true, nil) }
        )
        var failReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: injectedSeed.messageID,
            forceUncertain: false,
            discard: true,
            runtime: injectedRuntime
        ) { failReply = $0 }
        XCTAssertEqual(failReply?["ok"] as? Bool, false, "寄件匣刪除失敗不得回成功")
        XCTAssertEqual(failReply?["discarded"] as? Bool, false)
        let failErr = failReply?["error"] as? String ?? ""
        XCTAssertTrue(failErr.contains("無法刪除寄件匣原文"), "錯誤訊息應明確指出無法刪除寄件匣原文：\(failErr)")
        XCTAssertTrue(failErr.contains(injectedSeed.outbox.fileURL.lastPathComponent), "錯誤訊息應列出檔名：\(failErr)")
        // 帳本必須維持原狀態（不得先存成 cancelled），磁碟檔仍存在
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == injectedSeed.messageID }?.effectiveState, .interruptedUnacked)
        XCTAssertTrue(FileManager.default.fileExists(atPath: injectedSeed.outbox.fileURL.path))

        // 重試 --discard → 補刪成功並轉為 cancelled
        var retryReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: injectedSeed.messageID,
            forceUncertain: false,
            discard: true,
            runtime: injectedRuntime
        ) { retryReply = $0 }
        XCTAssertEqual(retryReply?["ok"] as? Bool, true)
        XCTAssertEqual(retryReply?["discarded"] as? Bool, true)
        XCTAssertEqual(fx.store.conversation(fx.workerA1.id)?.commanderDispatches?.first { $0.messageID == injectedSeed.messageID }?.effectiveState, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: injectedSeed.outbox.fileURL.path), "重試補刪後 outbox 檔應已刪除")

        // (1b) 可讀混合 outbox（同聊天室含 1 筆一般使用者待送訊息＋1 筆要放棄的派工＋1 筆其他待送派工）
        //      → 唯讀目錄時寫刪失敗不改帳本；恢復可寫後 --discard 指定派工只移除該 ID，其餘 2 筆仍在且內容完全不變
        var mixedWorker = Conversation(projectID: fx.store.projects[0].id, title: "混合寄件匣保護測試")
        mixedWorker.groupID = fx.areaA1.id
        mixedWorker.model = "codex:gpt-6-luna"
        fx.store.conversations.append(mixedWorker)
        let mixedOutbox = OutboxPersistence(directory: fx.store.directory, conversationID: mixedWorker.id)
        let userPendingID = "user-pending-\(UUID().uuidString.lowercased())"
        let userQuote = MessageQuote(qid: "q-keep-1", role: "assistant", text: "引用的回覆內容")
        let userCreatedAt = Date(timeIntervalSince1970: 1_760_000_100)
        try mixedOutbox.append(
            id: userPendingID,
            text: "使用者待送訊息原文",
            wireText: "使用者待送訊息原文\n\n[名稱附註]",
            quotes: [userQuote],
            filePaths: ["/tmp/keep-attachment.txt"],
            images: [],
            transcriptURLs: [transcript],
            isCommanderDispatch: nil,
            assignerID: nil,
            waitMode: nil,
            createdAt: userCreatedAt
        )
        let discardTargetSeed = try seedDispatch(
            in: fx.store,
            targetID: mixedWorker.id,
            assignerID: fx.chiefA.id,
            sequence: 1,
            state: .interruptedUncertain,
            text: "要被放棄的單一派工",
            transcriptURL: transcript
        )
        let siblingDispatchSeed = try seedDispatch(
            in: fx.store,
            targetID: mixedWorker.id,
            assignerID: fx.chiefA.id,
            sequence: 2,
            state: .interruptedUnacked,
            text: "同聊天室另一筆待送派工",
            transcriptURL: transcript
        )
        let mixedBefore = try mixedOutbox.read()
        XCTAssertEqual(mixedBefore.count, 3)
        let expectedUserRec = try XCTUnwrap(mixedBefore.first { $0.id == userPendingID })
        let expectedSiblingRec = try XCTUnwrap(mixedBefore.first { $0.id == siblingDispatchSeed.messageID })

        if geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outboxDir.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outboxDir.path) }

            var roMixedReply: [String: Any]?
            fx.store.executeDispatchResume(
                auth: .socket(caller: fx.chiefA.id.uuidString),
                idPrefix: discardTargetSeed.messageID,
                forceUncertain: false,
                discard: true,
                runtime: defaultRuntime
            ) { roMixedReply = $0 }
            XCTAssertEqual(roMixedReply?["ok"] as? Bool, false, "唯讀目錄下移除可讀寄件匣紀錄不得回成功")
            XCTAssertEqual(roMixedReply?["discarded"] as? Bool, false)
            let roMixedErr = roMixedReply?["error"] as? String ?? ""
            XCTAssertTrue(roMixedErr.contains("無法刪除寄件匣原文"), roMixedErr)
            XCTAssertTrue(roMixedErr.contains(mixedOutbox.fileURL.lastPathComponent), roMixedErr)
            XCTAssertEqual(fx.store.conversation(mixedWorker.id)?.commanderDispatches?.first { $0.messageID == discardTargetSeed.messageID }?.effectiveState, .interruptedUncertain)
            XCTAssertEqual((try mixedOutbox.read()).count, 3)

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outboxDir.path)
        }

        var mixedDiscardReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: discardTargetSeed.messageID,
            forceUncertain: false,
            discard: true,
            runtime: defaultRuntime
        ) { mixedDiscardReply = $0 }
        XCTAssertEqual(mixedDiscardReply?["ok"] as? Bool, true)
        XCTAssertEqual(mixedDiscardReply?["discarded"] as? Bool, true)
        XCTAssertEqual(fx.store.conversation(mixedWorker.id)?.commanderDispatches?.first { $0.messageID == discardTargetSeed.messageID }?.effectiveState, .cancelled)
        XCTAssertEqual(fx.store.conversation(mixedWorker.id)?.commanderDispatches?.first { $0.messageID == siblingDispatchSeed.messageID }?.effectiveState, .interruptedUnacked, "放棄一筆派工不可改動同聊天室其他派工帳本狀態")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixedOutbox.fileURL.path), "仍有其餘 2 筆紀錄時不得刪掉整份寄件匣檔")
        let mixedAfter = try mixedOutbox.read()
        XCTAssertEqual(mixedAfter.count, 2, "可讀混合 outbox 只應移除指定派工，其餘 2 筆須原樣保留")
        XCTAssertFalse(mixedAfter.contains { $0.id == discardTargetSeed.messageID })
        let keptUser = try XCTUnwrap(mixedAfter.first { $0.id == userPendingID })
        XCTAssertEqual(keptUser.text, expectedUserRec.text)
        XCTAssertEqual(keptUser.wireText, expectedUserRec.wireText)
        XCTAssertEqual(keptUser.quotes, expectedUserRec.quotes)
        XCTAssertEqual(keptUser.filePaths, expectedUserRec.filePaths)
        XCTAssertEqual(keptUser.transcriptOffsets, expectedUserRec.transcriptOffsets)
        XCTAssertNil(keptUser.isCommanderDispatch)
        XCTAssertNil(keptUser.assignerID)
        XCTAssertNil(keptUser.waitMode)
        let keptSibling = try XCTUnwrap(mixedAfter.first { $0.id == siblingDispatchSeed.messageID })
        XCTAssertEqual(keptSibling.text, expectedSiblingRec.text)
        XCTAssertEqual(keptSibling.wireText, expectedSiblingRec.wireText)
        XCTAssertEqual(keptSibling.quotes, expectedSiblingRec.quotes)
        XCTAssertEqual(keptSibling.filePaths, expectedSiblingRec.filePaths)
        XCTAssertEqual(keptSibling.transcriptOffsets, expectedSiblingRec.transcriptOffsets)
        XCTAssertEqual(keptSibling.isCommanderDispatch, true)
        XCTAssertEqual(keptSibling.assignerID, fx.chiefA.id)
        XCTAssertEqual(keptSibling.waitMode, expectedSiblingRec.waitMode)

        // (2) 損壞 unreadable 寄件匣檔（即使目錄可寫 0o755）→ --discard 一律 fail-closed 不刪檔，
        //     stat（inode／大小／mtime／權限）與內容位元組完全相同、帳本維持原狀態、可重複重試；
        //     人工修復／還原可讀 JSON 後重試 --discard 可成功移除指定派工並保留修復後的其他待送訊息。
        let corruptSeed = try seedDispatch(
            in: fx.store,
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            sequence: 2,
            state: .interruptedUncertain,
            text: "損壞前原文",
            transcriptURL: transcript
        )
        let corruptBytes = Data("{corrupt-json-with-other-pending-messages".utf8)
        try corruptBytes.write(to: corruptSeed.outbox.fileURL)
        XCTAssertTrue(corruptSeed.outbox.isUnreadable)
        let corruptPath = corruptSeed.outbox.fileURL.path
        var statBefore = stat()
        XCTAssertEqual(lstat(corruptPath, &statBefore), 0)
        let expectedUnreadableErr = "寄件匣檔案損壞無法讀取，為避免丟失同一聊天室的其他待送訊息，未刪除；檔案：\(corruptPath)（請人工檢查／備份後處理）"

        // 連續兩次 --discard 皆必 fail-closed、原檔原封不動、帳本不變
        for attempt in 1...2 {
            var corruptReply: [String: Any]?
            fx.store.executeDispatchResume(
                auth: .socket(caller: fx.chiefA.id.uuidString),
                idPrefix: corruptSeed.messageID,
                forceUncertain: false,
                discard: true,
                runtime: defaultRuntime
            ) { corruptReply = $0 }
            XCTAssertEqual(corruptReply?["ok"] as? Bool, false, "第 \(attempt) 次：unreadable 寄件匣檔一律不可刪除並須 fail-closed")
            XCTAssertEqual(corruptReply?["discarded"] as? Bool, false)
            XCTAssertEqual(corruptReply?["unreadableOutbox"] as? Bool, true)
            XCTAssertEqual(corruptReply?["error"] as? String, expectedUnreadableErr)
            XCTAssertEqual(fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == corruptSeed.messageID }?.effectiveState, .interruptedUncertain, "帳本狀態必須維持不變")
            var statAfter = stat()
            XCTAssertEqual(lstat(corruptPath, &statAfter), 0, "unreadable 檔必須原封不動留在磁碟")
            XCTAssertEqual(statAfter.st_ino, statBefore.st_ino, "inode 不得變動")
            XCTAssertEqual(statAfter.st_size, statBefore.st_size, "檔案大小不得變動")
            XCTAssertEqual(statAfter.st_mtimespec.tv_sec, statBefore.st_mtimespec.tv_sec, "mtime 秒不得變動")
            XCTAssertEqual(statAfter.st_mtimespec.tv_nsec, statBefore.st_mtimespec.tv_nsec, "mtime 奈秒不得變動")
            XCTAssertEqual(statAfter.st_mode, statBefore.st_mode, "檔案權限不得變動")
            XCTAssertEqual(try Data(contentsOf: corruptSeed.outbox.fileURL), corruptBytes, "檔案內容位元組必須完全相同")
        }

        // 模擬人工檢查／修復回合法 JSON（含該筆派工＋1 筆救回的待送訊息）後重試 --discard → 成功結案並保留救回訊息
        let rescuedID = "rescued-user-\(UUID().uuidString.lowercased())"
        let repairedRecords: [OutboxPersistence.Record] = [
            OutboxPersistence.Record(
                id: rescuedID,
                text: "人工救回的待送訊息",
                wireText: "人工救回的待送訊息",
                quotes: [],
                filePaths: [],
                images: [],
                transcriptOffsets: [transcript.path: 0],
                createdAt: Date(),
                isCommanderDispatch: nil,
                assignerID: nil,
                waitMode: nil,
                scrubbedAt: nil
            ),
            OutboxPersistence.Record(
                id: corruptSeed.messageID,
                text: "損壞前原文",
                wireText: "損壞前原文",
                quotes: [],
                filePaths: [],
                images: [],
                transcriptOffsets: [transcript.path: 0],
                createdAt: Date(),
                isCommanderDispatch: true,
                assignerID: fx.chiefA.id,
                waitMode: false,
                scrubbedAt: nil
            ),
        ]
        try JSONEncoder().encode(repairedRecords).write(to: corruptSeed.outbox.fileURL)
        var repairedRetryReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: corruptSeed.messageID,
            forceUncertain: false,
            discard: true,
            runtime: defaultRuntime
        ) { repairedRetryReply = $0 }
        XCTAssertEqual(repairedRetryReply?["ok"] as? Bool, true, "人工修復後重試 --discard 應成功：\(String(describing: repairedRetryReply))")
        XCTAssertEqual(repairedRetryReply?["discarded"] as? Bool, true)
        XCTAssertEqual(fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == corruptSeed.messageID }?.effectiveState, .cancelled)
        let afterRepair = try corruptSeed.outbox.read()
        XCTAssertEqual(afterRepair.map(\.id), [rescuedID])
        XCTAssertEqual(afterRepair.first?.text, "人工救回的待送訊息")

        // (3) unreadable 目標若被替換成資料夾 → 安全拒絕刪除、列出檔名且維持帳本原狀態
        var dirWorker = Conversation(projectID: fx.store.projects[0].id, title: "資料夾保護測試")
        dirWorker.groupID = fx.areaA1.id
        dirWorker.model = "codex:gpt-6-luna"
        fx.store.conversations.append(dirWorker)
        let dirSeed = try seedDispatch(
            in: fx.store,
            targetID: dirWorker.id,
            assignerID: fx.chiefA.id,
            sequence: 1,
            state: .interruptedUnacked,
            text: "資料夾保護",
            writeOutbox: false
        )
        try FileManager.default.createDirectory(at: dirSeed.outbox.fileURL, withIntermediateDirectories: true)
        var dirReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: dirSeed.messageID,
            forceUncertain: false,
            discard: true,
            runtime: defaultRuntime
        ) { dirReply = $0 }
        XCTAssertEqual(dirReply?["ok"] as? Bool, false)
        XCTAssertTrue((dirReply?["error"] as? String ?? "").contains(dirSeed.outbox.fileURL.lastPathComponent))
        XCTAssertEqual(fx.store.conversation(dirWorker.id)?.commanderDispatches?.first { $0.messageID == dirSeed.messageID }?.effectiveState, .interruptedUnacked)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirSeed.outbox.fileURL.path))
        try FileManager.default.removeItem(at: dirSeed.outbox.fileURL)

        // (4) 孤兒 unreadable 寄件匣啟動對帳不得靜默排除 → 上報檔名、補建紀錄、續跑與 --discard 皆 fail-closed 不刪壞檔；
        //     待人工備份移走壞檔後重試 --discard 才可結案為 cancelled
        var orphanCorruptWorker = Conversation(projectID: fx.store.projects[0].id, title: "孤兒壞檔目標")
        orphanCorruptWorker.groupID = fx.areaA1.id
        orphanCorruptWorker.model = "codex:gpt-6-luna"
        fx.store.conversations.append(orphanCorruptWorker)
        XCTAssertTrue(fx.store.saveNow())
        let orphanCorruptOutbox = OutboxPersistence(directory: fx.store.directory, conversationID: orphanCorruptWorker.id)
        try FileManager.default.createDirectory(at: outboxDir, withIntermediateDirectories: true)
        let orphanCorruptBytes = Data("not-json-at-all".utf8)
        try orphanCorruptBytes.write(to: orphanCorruptOutbox.fileURL)
        var orphanStatBefore = stat()
        XCTAssertEqual(lstat(orphanCorruptOutbox.fileURL.path, &orphanStatBefore), 0)

        var orphanNotices: [(UUID, String)] = []
        let orphanReport = DispatchReconciler.reconcile(
            store: fx.store,
            transcriptURLsProvider: { _ in [transcript] },
            notify: { orphanNotices.append(($0, $1)) }
        )
        XCTAssertTrue(orphanReport.unreadableOutboxFiles.contains(orphanCorruptOutbox.fileURL.lastPathComponent), "啟動對帳不得忽略 unreadable 孤兒寄件匣")
        let rehydratedOrphan = try XCTUnwrap(fx.store.conversation(orphanCorruptWorker.id)?.commanderDispatches?.first)
        XCTAssertEqual(rehydratedOrphan.effectiveState, .interruptedUnacked)
        XCTAssertTrue(orphanNotices.contains { $0.0 == fx.chiefA.id && $0.1.contains(orphanCorruptOutbox.fileURL.lastPathComponent) && $0.1.contains(orphanCorruptOutbox.fileURL.path) })

        // 一般續跑必拒，且 --discard 對未處理的 unreadable 檔同樣 fail-closed 不刪檔、帳本不變
        var orphanResumeReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: rehydratedOrphan.messageID,
            forceUncertain: false,
            discard: false,
            runtime: defaultRuntime
        ) { orphanResumeReply = $0 }
        XCTAssertEqual(orphanResumeReply?["ok"] as? Bool, false)

        var orphanDiscardFailReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: rehydratedOrphan.messageID,
            forceUncertain: false,
            discard: true,
            runtime: defaultRuntime
        ) { orphanDiscardFailReply = $0 }
        XCTAssertEqual(orphanDiscardFailReply?["ok"] as? Bool, false)
        XCTAssertEqual(orphanDiscardFailReply?["discarded"] as? Bool, false)
        XCTAssertEqual(
            orphanDiscardFailReply?["error"] as? String,
            "寄件匣檔案損壞無法讀取，為避免丟失同一聊天室的其他待送訊息，未刪除；檔案：\(orphanCorruptOutbox.fileURL.path)（請人工檢查／備份後處理）"
        )
        XCTAssertEqual(fx.store.conversation(orphanCorruptWorker.id)?.commanderDispatches?.first?.effectiveState, .interruptedUnacked)
        var orphanStatAfter = stat()
        XCTAssertEqual(lstat(orphanCorruptOutbox.fileURL.path, &orphanStatAfter), 0)
        XCTAssertEqual(orphanStatAfter.st_ino, orphanStatBefore.st_ino)
        XCTAssertEqual(orphanStatAfter.st_size, orphanStatBefore.st_size)
        XCTAssertEqual(orphanStatAfter.st_mtimespec.tv_sec, orphanStatBefore.st_mtimespec.tv_sec)
        XCTAssertEqual(orphanStatAfter.st_mtimespec.tv_nsec, orphanStatBefore.st_mtimespec.tv_nsec)
        XCTAssertEqual(try Data(contentsOf: orphanCorruptOutbox.fileURL), orphanCorruptBytes)

        // 人工備份移走壞檔後重試 --discard → 成功標為 cancelled
        let backupURL = fx.dir.appendingPathComponent("orphan-corrupt-backup.json")
        try FileManager.default.moveItem(at: orphanCorruptOutbox.fileURL, to: backupURL)
        var orphanDiscardRetryReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: rehydratedOrphan.messageID,
            forceUncertain: false,
            discard: true,
            runtime: defaultRuntime
        ) { orphanDiscardRetryReply = $0 }
        XCTAssertEqual(orphanDiscardRetryReply?["ok"] as? Bool, true)
        XCTAssertEqual(orphanDiscardRetryReply?["discarded"] as? Bool, true)
        XCTAssertEqual(fx.store.conversation(orphanCorruptWorker.id)?.commanderDispatches?.first?.effectiveState, .cancelled)
        XCTAssertEqual(try Data(contentsOf: backupURL), orphanCorruptBytes)

        // (5) superseded 父單刪舊 outbox 失敗時不得吞錯：回報 outboxCleanupFailed 與檔名，後續對帳可補清且保留子單
        var supWorker = Conversation(projectID: fx.store.projects[0].id, title: "父單清理測試")
        supWorker.groupID = fx.areaA1.id
        supWorker.model = "codex:gpt-6-luna"
        fx.store.conversations.append(supWorker)
        let supSeed = try seedDispatch(
            in: fx.store,
            targetID: supWorker.id,
            assignerID: fx.chiefA.id,
            sequence: 1,
            state: .interruptedUnacked,
            text: "父單待續跑原文",
            transcriptURL: transcript
        )
        var supReply: [String: Any]?
        fx.store.executeDispatchResume(
            auth: .socket(caller: fx.chiefA.id.uuidString),
            idPrefix: supSeed.messageID,
            forceUncertain: false,
            discard: false,
            runtime: DispatchResumeDeliveryRuntime(
                transcriptURLs: { _ in [transcript] },
                removeOutbox: { _, _ in
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "模擬父單舊檔刪除 I/O 失敗"])
                },
                send: { _, _, _, _, _, onBeforeWrite, _ in
                    XCTAssertTrue(onBeforeWrite())
                    return (true, true, nil)
                }
            )
        ) { supReply = $0 }
        XCTAssertEqual(supReply?["ok"] as? Bool, true)
        XCTAssertEqual(supReply?["outboxCleanupFailed"] as? Bool, true, "superseded 父單刪舊檔失敗不得吞錯")
        let cleanupErr = supReply?["outboxCleanupError"] as? String ?? ""
        XCTAssertTrue(cleanupErr.contains(supSeed.outbox.fileURL.lastPathComponent), "父單刪舊檔錯誤須列出檔名：\(cleanupErr)")
        XCTAssertTrue((supReply?["warning"] as? String ?? "").contains(supSeed.outbox.fileURL.lastPathComponent))
        let supChildID = try XCTUnwrap(supReply?["messageID"] as? String)
        // 此時父單舊 outbox 尚在磁碟，後續啟動對帳會自動補清已終結父單 outbox 並保留子單 outbox
        XCTAssertTrue(((try? supSeed.outbox.read()) ?? []).contains { $0.id == supSeed.messageID })
        _ = DispatchReconciler.reconcile(store: fx.store, transcriptURLsProvider: { _ in [transcript] })
        let remainingIDs = ((try? supSeed.outbox.read()) ?? []).map(\.id)
        XCTAssertFalse(remainingIDs.contains(supSeed.messageID), "後續對帳應補清已 superseded 的殘留父單 outbox")
        XCTAssertTrue(remainingIDs.contains(supChildID), "補清父單不得誤刪子單 outbox")
    }

    // MARK: - 11. agy 失敗／中斷通知回歸（C134）：send --wait 與終結冪等紀錄不得吞掉失敗通知，也不得重複通知

    func testAgyFailureNoticeWithWaitModeAndRetainedTerminalRecords() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("agy-c134.jsonl")
        try Data().write(to: transcript)

        var queuedNotices: [(conv: UUID, text: String)] = []
        let stuck = CommanderStuck.makeForTest(store: fx.store) { conv, text in
            queuedNotices.append((conv, text))
        }

        // 1) 重現 C134 exit 流程：send --wait (waitMode=true) → agy user_input replay → 部分輸出 → exit 3 (429 quota exceeded)
        let waitDispatchID = UUID().uuidString.lowercased()
        var engineWrites = 0
        let sendReply = fx.store.executeThreeStageSend(
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            dispatchID: waitDispatchID,
            displayText: "假 agy 失敗測試",
            wireText: "WIRE-假 agy 失敗測試",
            waitMode: true,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in
                engineWrites += 1
                return true
            }
        )
        XCTAssertEqual(sendReply["ok"] as? Bool, true)
        XCTAssertEqual(engineWrites, 1)

        // 用真實 AgyBridge 走完整 init → user_input(DONE) → agent_response(DONE) → processExitFailure(code: 3, stderr: 429)
        let bridge = AgyBridge(session: fx.workerA2.claudeSession, model: "gemini-4-hydrogen-high")
        let wireOut = bridge.outgoing([
            "type": "user",
            "uuid": waitDispatchID,
            "message": ["role": "user", "content": "假 agy 失敗測試"],
        ])
        XCTAssertNotNil(wireOut)
        _ = bridge.incoming(["event": "init", "conversation_id": "fake-conversation", "init": ["cwd": "/tmp"]])
        let replayEvents = bridge.incoming([
            "event": "step_update",
            "step_update": ["step_index": 0, "step_type": "user_input", "state": "DONE"],
        ])
        let replay = try XCTUnwrap(replayEvents.first { $0["type"] as? String == "user" && $0["isReplay"] as? Bool == true })
        let replayUUID = try XCTUnwrap(replay["uuid"] as? String).lowercased()
        XCTAssertEqual(replayUUID, waitDispatchID)

        // 依 ChatPane.swift:826 → 845 實際事件順序送進 CommanderStuck 與 applyCommanderDispatchEvent
        stuck.output(fx.workerA2.id, event: replay)
        _ = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: replayUUID, event: replay)
        let runningRow = try XCTUnwrap(fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == waitDispatchID })
        XCTAssertTrue(runningRow.started)
        XCTAssertEqual(runningRow.effectiveState, .running)
        XCTAssertEqual(runningRow.waitMode, true)
        XCTAssertTrue(
            CommanderStuck.activeSupervisedDispatches(in: try XCTUnwrap(fx.store.conversation(fx.workerA2.id))).isEmpty,
            "waitMode=true 的進行中派工不得列入 activeSupervisedDispatches，以免吞掉失敗通知或誤觸發卡住自動重送"
        )

        let partialEvents = bridge.incoming([
            "event": "step_update",
            "step_update": ["step_index": 1, "step_type": "agent_response", "state": "DONE", "text_delta": "只做了一半"],
        ])
        for ev in partialEvents {
            stuck.output(fx.workerA2.id, event: ev)
        }

        let exitResult = try XCTUnwrap(bridge.processExitFailure(code: 3, stderr: "429 quota exceeded"))
        XCTAssertEqual(exitResult["type"] as? String, "result")
        XCTAssertEqual(exitResult["is_error"] as? Bool, true)

        // 依 ChatPane.swift:826 → 855 實際順序：先 CommanderStuck.output，再 commanderDispatchEvent
        stuck.output(fx.workerA2.id, event: exitResult)
        let finishedWait = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: "", event: exitResult)
        let notifiableWait = CommanderDispatch.notifiableAfterResult(finishedWait)

        // (a) 派工者（總指揮）恰收一則失敗通知（CommanderStuck 1 則 + commanderDispatchEvent 0 則）
        XCTAssertEqual(queuedNotices.count, 1, "send --wait 的 agy 中斷失敗後總指揮必須恰收一則失敗通知")
        XCTAssertEqual(queuedNotices.first?.conv, fx.chiefA.id)
        XCTAssertTrue(queuedNotices.first?.text.contains("引擎回報失敗") == true, "通知文字需含引擎回報失敗：\(queuedNotices.first?.text ?? "")")
        XCTAssertTrue(queuedNotices.first?.text.contains("429 quota exceeded") == true)
        XCTAssertEqual(notifiableWait.count, 0, "waitMode=true 完成後不得再從 commanderDispatchEvent 補送重複通知")

        // (b) 終結冪等紀錄仍保留於帳本與 state.json
        XCTAssertEqual(finishedWait.count, 1)
        XCTAssertTrue(fx.store.isDispatchConsumed(conversationID: fx.workerA2.id, messageID: waitDispatchID))
        let retainedWait = try XCTUnwrap(fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == waitDispatchID })
        XCTAssertEqual(retainedWait.started, false)
        XCTAssertEqual(retainedWait.effectiveState, .completed)
        XCTAssertTrue(retainedWait.isTerminal)
        XCTAssertNotNil(retainedWait.finishedAt)
        let reloadedStore = Store(directory: fx.dir)
        XCTAssertTrue(reloadedStore.isDispatchConsumed(conversationID: fx.workerA2.id, messageID: waitDispatchID))

        // (c) 同 dispatchID 重送仍被拒（duplicate=true, state=completed），引擎不會再被呼叫
        let dupAfterFailure = fx.store.executeThreeStageSend(
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            dispatchID: waitDispatchID,
            displayText: "重送同一 dispatchID",
            wireText: "WIRE-重送",
            waitMode: true,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in
                engineWrites += 1
                return true
            }
        )
        XCTAssertEqual(dupAfterFailure["ok"] as? Bool, false)
        XCTAssertEqual(dupAfterFailure["duplicate"] as? Bool, true)
        XCTAssertEqual(dupAfterFailure["state"] as? String, "completed")
        XCTAssertEqual(engineWrites, 1)

        // 2) 終結紀錄殘留（包含防禦性地混入一筆壞狀態 started=true + completed）不得吞掉後續失敗通知，且 replay 不得復活終結紀錄
        if let wi = fx.store.conversations.firstIndex(where: { $0.id == fx.workerA2.id }) {
            let corruptTerminal = CommanderDispatch(
                messageID: "corrupt-terminal-0001",
                assignerID: fx.chiefA.id,
                sequence: 99,
                started: true,
                state: .completed,
                createdAt: Date(),
                finishedAt: Date(),
                waitMode: false
            )
            fx.store.conversations[wi].commanderDispatches?.append(corruptTerminal)
        }
        // 對已終結紀錄重送 user replay 不得復活為 running/started
        _ = fx.store.applyCommanderDispatchEvent(
            conversationID: fx.workerA2.id,
            messageID: waitDispatchID,
            event: ["type": "user", "isReplay": true, "uuid": waitDispatchID]
        )
        let afterStaleReplay = try XCTUnwrap(fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == waitDispatchID })
        XCTAssertEqual(afterStaleReplay.effectiveState, .completed)
        XCTAssertFalse(afterStaleReplay.started)

        queuedNotices.removeAll()
        let secondError: [String: Any] = [
            "type": "result",
            "subtype": "error_during_execution",
            "is_error": true,
            "result": "agy 錯誤：rate limit after terminal record",
        ]
        stuck.output(fx.workerA2.id, event: secondError)
        let secondFinished = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: "", event: secondError)
        XCTAssertEqual(queuedNotices.count, 1, "終結冪等紀錄殘留（含異常 started=true）絕不得吞掉後續失敗通知")
        XCTAssertEqual(queuedNotices.first?.conv, fx.chiefA.id)
        XCTAssertTrue(secondFinished.isEmpty, "終結紀錄絕不得在後續 result 被重複消耗")

        // 3) 非 --wait 派工（waitMode=false）失敗時：由 commanderDispatchEvent 送一則通知，CommanderStuck 不重複送；終結紀錄保留且同 ID 重送被拒
        queuedNotices.removeAll()
        let asyncDispatchID = UUID().uuidString.lowercased()
        let asyncSend = fx.store.executeThreeStageSend(
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            dispatchID: asyncDispatchID,
            displayText: "非同步 agy 派工",
            wireText: "WIRE-非同步 agy 派工",
            waitMode: false,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in engineWrites += 1; return true }
        )
        XCTAssertEqual(asyncSend["ok"] as? Bool, true)
        let asyncReplay: [String: Any] = ["type": "user", "isReplay": true, "uuid": asyncDispatchID]
        stuck.output(fx.workerA2.id, event: asyncReplay)
        _ = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: asyncDispatchID, event: asyncReplay)
        XCTAssertEqual(
            CommanderStuck.activeSupervisedDispatches(in: try XCTUnwrap(fx.store.conversation(fx.workerA2.id))).map(\.messageID),
            [asyncDispatchID]
        )

        let asyncError: [String: Any] = [
            "type": "result",
            "subtype": "error_during_execution",
            "is_error": true,
            "result": "agy 錯誤：async failure",
        ]
        stuck.output(fx.workerA2.id, event: asyncError)
        let finishedAsync = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: "", event: asyncError)
        let notifiableAsync = CommanderDispatch.notifiableAfterResult(finishedAsync)
        XCTAssertEqual(queuedNotices.count, 0, "非 --wait 進行中派工失敗時 CommanderStuck 不得另送重複通知")
        XCTAssertEqual(notifiableAsync.map(\.messageID), [asyncDispatchID], "非 --wait 派工失敗應由 commanderDispatchEvent 恰通知一次")
        let retainedAsync = try XCTUnwrap(fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == asyncDispatchID })
        XCTAssertEqual(retainedAsync.effectiveState, .completed)
        XCTAssertFalse(retainedAsync.started)

        // 重複 result 不會再度通知
        let dupAsyncResult = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: "", event: asyncError)
        XCTAssertTrue(dupAsyncResult.isEmpty)

        // 同 asyncDispatchID 重送仍被拒
        let dupAsyncSend = fx.store.executeThreeStageSend(
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            dispatchID: asyncDispatchID,
            displayText: "重複非同步派工",
            wireText: "WIRE-重複非同步",
            waitMode: false,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in engineWrites += 1; return true }
        )
        XCTAssertEqual(dupAsyncSend["ok"] as? Bool, false)
        XCTAssertEqual(dupAsyncSend["duplicate"] as? Bool, true)
        XCTAssertEqual(dupAsyncSend["state"] as? String, "completed")
        XCTAssertEqual(engineWrites, 2)

        // 4) 混合回合：同一輪同時有非 --wait 與 --wait 進行中派工 → 失敗時只由 commanderDispatchEvent 通知 1 次（不重複），兩筆皆保留終結紀錄並拒重送
        queuedNotices.removeAll()
        let mixAsyncID = UUID().uuidString.lowercased()
        let mixWaitID = UUID().uuidString.lowercased()
        _ = fx.store.executeThreeStageSend(
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            dispatchID: mixAsyncID,
            displayText: "混合非同步",
            wireText: "WIRE-混合非同步",
            waitMode: false,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in engineWrites += 1; return true }
        )
        _ = fx.store.executeThreeStageSend(
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            dispatchID: mixWaitID,
            displayText: "混合等待",
            wireText: "WIRE-混合等待",
            waitMode: true,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in engineWrites += 1; return true }
        )
        for mid in [mixAsyncID, mixWaitID] {
            let ev: [String: Any] = ["type": "user", "isReplay": true, "uuid": mid]
            stuck.output(fx.workerA2.id, event: ev)
            _ = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: mid, event: ev)
        }
        let mixError: [String: Any] = ["type": "result", "subtype": "error_during_execution", "is_error": true, "result": "agy 錯誤：mixed turn error"]
        stuck.output(fx.workerA2.id, event: mixError)
        let finishedMix = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: "", event: mixError)
        let notifiableMix = CommanderDispatch.notifiableAfterResult(finishedMix)
        XCTAssertEqual(queuedNotices.count, 0, "同輪存在非 --wait 派工時 CommanderStuck 不得另送重複通知")
        XCTAssertEqual(Set(finishedMix.map(\.messageID)), Set([mixAsyncID, mixWaitID]))
        XCTAssertEqual(notifiableMix.map(\.messageID), [mixAsyncID], "只應對非 --wait 派工通知一次")
        for mid in [mixAsyncID, mixWaitID] {
            let row = try XCTUnwrap(fx.store.conversation(fx.workerA2.id)?.commanderDispatches?.first { $0.messageID == mid })
            XCTAssertEqual(row.effectiveState, .completed)
            XCTAssertFalse(row.started)
            let dup = fx.store.executeThreeStageSend(
                targetID: fx.workerA2.id,
                assignerID: fx.chiefA.id,
                dispatchID: mid,
                displayText: "混合重送",
                wireText: "WIRE-混合重送",
                waitMode: false,
                transcriptURLs: [transcript],
                writeToEngine: { _, _ in engineWrites += 1; return true }
            )
            XCTAssertEqual(dup["duplicate"] as? Bool, true)
            XCTAssertEqual(dup["state"] as? String, "completed")
        }

        // 5) 尚未收到 user_input replay 就先收 agy error 事件（C134 error／resume 路徑）→ 總指揮恰收 1 則失敗通知，且同 dispatchID 重送仍被拒
        queuedNotices.removeAll()
        let earlyErrID = UUID().uuidString.lowercased()
        let earlySend = fx.store.executeThreeStageSend(
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            dispatchID: earlyErrID,
            displayText: "早期錯誤測試",
            wireText: "WIRE-早期錯誤測試",
            waitMode: true,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in engineWrites += 1; return true }
        )
        XCTAssertEqual(earlySend["ok"] as? Bool, true)
        let earlyBridge = AgyBridge(session: fx.workerA2.claudeSession, model: "gemini-4-hydrogen-high")
        _ = earlyBridge.outgoing(["type": "user", "uuid": earlyErrID, "message": ["role": "user", "content": "早期錯誤測試"]])
        let earlyEvents = earlyBridge.incoming(["event": "error", "error": ["message": "fake API error JSON"]])
        let earlyResult = try XCTUnwrap(earlyEvents.first { $0["type"] as? String == "result" })
        stuck.output(fx.workerA2.id, event: earlyResult)
        let finishedEarly = fx.store.applyCommanderDispatchEvent(conversationID: fx.workerA2.id, messageID: "", event: earlyResult)
        XCTAssertEqual(queuedNotices.count, 1)
        XCTAssertTrue(queuedNotices.first?.text.contains("fake API error JSON") == true)
        XCTAssertTrue(finishedEarly.isEmpty)
        let dupEarly = fx.store.executeThreeStageSend(
            targetID: fx.workerA2.id,
            assignerID: fx.chiefA.id,
            dispatchID: earlyErrID,
            displayText: "重送早期錯誤",
            wireText: "WIRE-重送早期錯誤",
            waitMode: true,
            transcriptURLs: [transcript],
            writeToEngine: { _, _ in engineWrites += 1; return true }
        )
        XCTAssertEqual(dupEarly["duplicate"] as? Bool, true)
        XCTAssertEqual(dupEarly["state"] as? String, "sending")
        XCTAssertEqual(engineWrites, 5)
    }
}
