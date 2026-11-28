import Foundation
import XCTest
@testable import Workbench

final class UnattendedModeTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for d in tempDirs { try? FileManager.default.removeItem(at: d) }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let basePath = ProcessInfo.processInfo.environment["CODENV_STATE_DIR"]
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? "/private/tmp/claude-\(getuid())"
        let base = URL(fileURLWithPath: basePath, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testStateMachinePersistenceCorruptFailSafeAndAckLifecycle() throws {
        let dir = try makeTempDir("unattended-sm")
        let file = dir.appendingPathComponent("unattended.json")

        // 1. 首次無檔 → 預設 present，付費上限 0 USD
        let initial = try UnattendedModeStore.load(from: file).get()
        XCTAssertEqual(initial.mode, .present)
        XCTAssertEqual(initial.paidCapUSD, 0.0)

        // 2. 在 present 模式下寫入代決必拒
        let deniedRes = UnattendedModeStore.recordDecision(summary: "不該成功", reason: nil, by: "總指揮", file: file)
        if case .failure(.notUnattended) = deniedRes {} else {
            XCTFail("present 模式下寫入代決必拒，實際：\(deniedRes)")
        }

        // 3. 切進 unattended → 寫入代決 → 切回 present 產生 pendingSummary
        let onState = try UnattendedModeStore.setMode(.unattended, file: file).get()
        XCTAssertEqual(onState.mode, .unattended)
        let (dec, _) = try UnattendedModeStore.recordDecision(summary: "選用 LRU 快取", reason: "可逆小取捨", by: "總指揮", file: file).get()
        XCTAssertNil(dec.acknowledgedAt)

        let offState = try UnattendedModeStore.setMode(.present, file: file, waitingOnYouCount: 0).get()
        XCTAssertEqual(offState.mode, .present)
        XCTAssertNotNil(offState.pendingSummary)
        XCTAssertEqual(offState.pendingSummary?.decisionIDs, [dec.id])

        // 4. 模擬重開：未點「知道了」前仍保留未閱
        let reloadedBeforeAck = try UnattendedModeStore.load(from: file).get()
        XCTAssertNotNil(reloadedBeforeAck.pendingSummary)
        XCTAssertEqual(reloadedBeforeAck.decisions.count, 1)

        // 5. 點「知道了」→ 寫入 acknowledgedAt、歸檔至 history、清 pendingSummary；重開不重彈
        let acked = try UnattendedModeStore.acknowledgeSummary(file: file).get()
        XCTAssertNil(acked.pendingSummary)
        XCTAssertTrue(acked.decisions.isEmpty)
        XCTAssertEqual(acked.history.count, 1)
        XCTAssertNotNil(acked.history[0].acknowledgedAt)

        let reloadedAfterAck = try UnattendedModeStore.load(from: file).get()
        XCTAssertNil(reloadedAfterAck.pendingSummary)
        XCTAssertTrue(reloadedAfterAck.decisions.isEmpty)

        // 6. 損壞檔 fail-safe 退回 present 且絕不覆蓋原檔位元組
        let badFile = dir.appendingPathComponent("bad.json")
        let badBytes = Data("{corrupt-unattended".utf8)
        try badBytes.write(to: badFile)
        if case .failure(.corruptFile) = UnattendedModeStore.load(from: badFile) {} else {
            XCTFail("損壞檔應回 .corruptFile")
        }
        let ctrl = UnattendedModeController(stateFile: badFile, isTestIsolated: true, backend: MockIdleSleepBackend())
        XCTAssertEqual(ctrl.mode, .present)
        XCTAssertNotNil(ctrl.corruptWarning)
        XCTAssertEqual(try Data(contentsOf: badFile), badBytes)
    }

    func testStateDirGuardPreventsFormalPenetration() throws {
        let dir = try makeTempDir("unattended-guard")
        let formal = dir.appendingPathComponent("formal", isDirectory: true)
        let state = dir.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: formal, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)

        let env = [
            "CODENV_COLLAB_FILE": formal.appendingPathComponent("collab.json").path,
            "CODENV_UNATTENDED_FILE": formal.appendingPathComponent("unattended.json").path,
        ]
        let args = ["codenv", "--state-dir", state.path]
        let collab = UnattendedPathGuard.resolvedCollabFile(arguments: args, environment: env, formalSupportDir: formal)
        let unattended = UnattendedPathGuard.resolvedUnattendedFile(arguments: args, environment: env, formalSupportDir: formal)
        XCTAssertTrue(UnattendedPathGuard.isInsideDirectory(collab, root: state))
        XCTAssertTrue(UnattendedPathGuard.isInsideDirectory(unattended, root: state))
        XCTAssertFalse(UsageSnapshotWriter.isInsideFormalSupportDir(collab, formalSupportDir: formal))
        XCTAssertFalse(UsageSnapshotWriter.isInsideFormalSupportDir(unattended, formalSupportDir: formal))

        // /tmp（macOS 指向 /private/tmp）下尚未建立的新檔仍必須正確判為位於 state-dir 內
        let tmpAliasState = URL(fileURLWithPath: state.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/"), isDirectory: true)
        XCTAssertTrue(UnattendedPathGuard.isInsideDirectory(tmpAliasState.appendingPathComponent("brand-new.json"), root: tmpAliasState))

        // 無效 --state-dir（空字串、全空白、'-' 開頭、缺少值）必判為 .invalid 且絕不退回 formalSupportDir
        for badArgs in [
            ["codenv", "--state-dir", ""],
            ["codenv", "--state-dir", "   "],
            ["codenv", "--state-dir", "-bad"],
            ["codenv", "--state-dir"],
        ] {
            if case .invalid = UnattendedPathGuard.parseStateDirArgument(badArgs) {} else {
                XCTFail("無效 --state-dir 應回 .invalid：\(badArgs)")
            }
            let badUnattended = UnattendedPathGuard.resolvedUnattendedFile(arguments: badArgs, environment: [:], formalSupportDir: formal)
            let badCollab = UnattendedPathGuard.resolvedCollabFile(arguments: badArgs, environment: [:], formalSupportDir: formal)
            XCTAssertFalse(UsageSnapshotWriter.isInsideFormalSupportDir(badUnattended, formalSupportDir: formal))
            XCTAssertFalse(UsageSnapshotWriter.isInsideFormalSupportDir(badCollab, formalSupportDir: formal))
            if case .failure = UnattendedPathGuard.validateIsolatedTarget(badUnattended, arguments: badArgs, formalSupportDir: formal) {} else {
                XCTFail("無效 --state-dir 的讀寫驗證必拒絕：\(badArgs)")
            }
        }
        // 無效 CODENV_STATE_DIR（空字串、全空白、'-' 開頭）亦必判為 .invalid，絕不退回 formalSupportDir
        for badEnvVal in ["", "   ", "-bad"] {
            let envBad = ["CODENV_STATE_DIR": badEnvVal]
            if case .invalid = UnattendedPathGuard.parseStateDirArgument(["codenv"], environment: envBad) {} else {
                XCTFail("無效 CODENV_STATE_DIR 應回 .invalid：\(badEnvVal)")
            }
            let uBad = UnattendedPathGuard.resolvedUnattendedFile(arguments: ["codenv"], environment: envBad, formalSupportDir: formal)
            let cBad = UnattendedPathGuard.resolvedCollabFile(arguments: ["codenv"], environment: envBad, formalSupportDir: formal)
            XCTAssertFalse(UsageSnapshotWriter.isInsideFormalSupportDir(uBad, formalSupportDir: formal))
            XCTAssertFalse(UsageSnapshotWriter.isInsideFormalSupportDir(cBad, formalSupportDir: formal))
            if case .failure = UnattendedPathGuard.validateIsolatedTarget(uBad, arguments: ["codenv"], environment: envBad, formalSupportDir: formal) {} else {
                XCTFail("無效 CODENV_STATE_DIR 讀寫驗證必拒絕：\(badEnvVal)")
            }
        }
    }

    func testIdleSleepGuardLifecycleWithMockBackend() {
        let mock = MockIdleSleepBackend()
        let guardObj = IdleSleepGuard(backend: mock, graceInterval: 120)
        let t0 = Date()

        // 在 present 模式即使有活躍工作也不建立鎖
        XCTAssertFalse(guardObj.sync(mode: .present, activeWorkCount: 3, now: t0, scheduleTimer: false))
        XCTAssertEqual(mock.acquireCount, 0)

        // unattended 但活躍工作 == 0 不建立鎖
        XCTAssertFalse(guardObj.sync(mode: .unattended, activeWorkCount: 0, now: t0, scheduleTimer: false))
        XCTAssertEqual(mock.acquireCount, 0)

        // unattended + 活躍工作 > 0 → 建立鎖
        XCTAssertTrue(guardObj.sync(mode: .unattended, activeWorkCount: 2, now: t0, scheduleTimer: false))
        XCTAssertEqual(mock.acquireCount, 1)
        XCTAssertTrue(mock.currentlyHeld)

        // 工作歸零但在 2 分鐘寬限內 → 暫留
        XCTAssertTrue(guardObj.sync(mode: .unattended, activeWorkCount: 0, now: t0.addingTimeInterval(30), scheduleTimer: false))
        XCTAssertEqual(mock.releaseCount, 0)

        // 過寬限期 → 自動釋放
        XCTAssertFalse(guardObj.sync(mode: .unattended, activeWorkCount: 0, now: t0.addingTimeInterval(155), scheduleTimer: false))
        XCTAssertEqual(mock.releaseCount, 1)
        XCTAssertFalse(mock.currentlyHeld)

        // 系統拒絕建立鎖 → 記警告但不當機
        mock.shouldFailNextAcquire = true
        XCTAssertFalse(guardObj.sync(mode: .unattended, activeWorkCount: 1, now: t0.addingTimeInterval(200), scheduleTimer: false))
        XCTAssertNotNil(guardObj.lastWarning)

        // 再成功建鎖後切回 present → 立刻釋放
        XCTAssertTrue(guardObj.sync(mode: .unattended, activeWorkCount: 1, now: t0.addingTimeInterval(210), scheduleTimer: false))
        XCTAssertFalse(guardObj.sync(mode: .present, activeWorkCount: 1, now: t0.addingTimeInterval(215), scheduleTimer: false))
        XCTAssertFalse(mock.currentlyHeld)
    }

    func testSafeAskProposalIgnoresAutoApproveAndHasNoAgySteps() throws {
        let dir = try makeTempDir("unattended-ask")
        let collab = dir.appendingPathComponent("collab.json")
        let seed: [String: Any] = [
            "autoApprove": true,
            "items": [["id": "old01", "col": "done", "text": "十天前舊項", "doneAt": "2026-11-01T00:00:00Z"]],
            "goals": [],
        ]
        try JSONSerialization.data(withJSONObject: seed, options: [.prettyPrinted]).write(to: collab)

        let gid = try XCTUnwrap(CollabBoardModel.addUnattendedDecisionProposal(
            title: "是否要發版到 GitHub",
            reason: "公開發布屬紅線",
            by: "總指揮",
            collabFile: collab
        ))

        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: collab)) as? [String: Any])
        let items = saved["items"] as? [[String: Any]] ?? []
        XCTAssertEqual(items.count, 1, "必須無損保留既有舊完成項")
        let goals = saved["goals"] as? [[String: Any]] ?? []
        let added = try XCTUnwrap(goals.first { ($0["id"] as? String) == gid })
        XCTAssertEqual(added["status"] as? String, "proposed", "即使 autoApprove=true 仍必須強制 proposed")
        let steps = added["steps"] as? [[String: Any]] ?? []
        XCTAssertEqual(steps.count, 1)
        XCTAssertEqual(steps[0]["owner"] as? String, CollabBoardModel.user)
        XCTAssertTrue(((steps[0]["text"] as? String) ?? "").hasPrefix("決定："))
    }

    func testPermissionsRedLineUnaffectedByUnattendedMode() throws {
        let dir = try makeTempDir("unattended-perm")
        let file = dir.appendingPathComponent("unattended.json")
        let beforeArgs = ChatSession.claudePermissionArguments(permissionMode: nil, generalDefault: "default", extraArgs: [])
        let beforeBypass = ChatSession.claudePermissionArguments(permissionMode: "default", generalDefault: "auto", extraArgs: [])

        _ = try UnattendedModeStore.setMode(.unattended, file: file).get()

        let duringArgs = ChatSession.claudePermissionArguments(permissionMode: nil, generalDefault: "default", extraArgs: [])
        let duringBypass = ChatSession.claudePermissionArguments(permissionMode: "default", generalDefault: "auto", extraArgs: [])
        XCTAssertEqual(beforeArgs, duringArgs)
        XCTAssertEqual(beforeBypass, duringBypass)
    }

    func testSymlinkFilesRejectedAndBackupFailureIsFailClosed() throws {
        let dir = try makeTempDir("unattended-symlink")
        let ext = dir.appendingPathComponent("external", isDirectory: true)
        let state = dir.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)

        let extUnattended = ext.appendingPathComponent("unattended.json")
        let extBytes = Data("{\"version\":1,\"mode\":\"unattended\",\"since\":\"2026-11-27T00:00:00Z\",\"paidCapUSD\":0,\"decisions\":[],\"history\":[]}".utf8)
        try extBytes.write(to: extUnattended)
        let symUnattended = state.appendingPathComponent("unattended.json")
        try FileManager.default.createSymbolicLink(at: symUnattended, withDestinationURL: extUnattended)

        if case .failure = UnattendedModeStore.load(from: symUnattended) {} else {
            XCTFail("symlink unattended.json 必須拒絕讀取")
        }
        let symCtrl = UnattendedModeController(stateFile: symUnattended, isTestIsolated: true, backend: MockIdleSleepBackend())
        XCTAssertEqual(symCtrl.mode, .present)
        XCTAssertNotNil(symCtrl.corruptWarning)
        if case .failure = UnattendedModeStore.setMode(.present, file: symUnattended) {} else {
            XCTFail("symlink unattended.json 必須拒絕寫入")
        }
        XCTAssertEqual(try Data(contentsOf: extUnattended), extBytes)

        let extCollab = ext.appendingPathComponent("collab.json")
        let extCollabBytes = Data("{\"items\":[],\"goals\":[]}".utf8)
        try extCollabBytes.write(to: extCollab)
        let symCollab = state.appendingPathComponent("collab.json")
        try FileManager.default.createSymbolicLink(at: symCollab, withDestinationURL: extCollab)
        XCTAssertNil(CollabBoardModel.addUnattendedDecisionProposal(title: "不該穿透", reason: nil, by: "總指揮", collabFile: symCollab))
        XCTAssertEqual(try Data(contentsOf: extCollab), extCollabBytes)

        // 備份檔 .bak 為目錄（無法 rename 覆蓋）時必須 fail-closed，絕不覆蓋原本合法狀態檔
        let validFile = state.appendingPathComponent("valid-unattended.json")
        _ = try UnattendedModeStore.setMode(.unattended, file: validFile).get()
        let beforeBytes = try Data(contentsOf: validFile)
        let bakAsDir = validFile.appendingPathExtension("bak")
        try? FileManager.default.removeItem(at: bakAsDir)
        try FileManager.default.createDirectory(at: bakAsDir, withIntermediateDirectories: true)
        if case .failure = UnattendedModeStore.setMode(.present, file: validFile) {} else {
            XCTFail(".bak 寫入失敗時必須 fail-closed 中止覆蓋")
        }
        XCTAssertEqual(try Data(contentsOf: validFile), beforeBytes)
    }

    func testDeliverSwitchNoticeExternalReloadAndSummarySheetState() throws {
        let dir = try makeTempDir("unattended-ui-notice")
        let file = dir.appendingPathComponent("unattended.json")

        let chiefOnline = UUID(), chiefOffline = UUID(), chiefArchived = UUID(), workerOnline = UUID()
        let sessions = [
            SessionLayout(name: "ChiefOn", windows: [], current: nil, area: nil, groups: [UUID()], chief: chiefOnline),
            SessionLayout(name: "ChiefOff", windows: [], current: nil, area: nil, groups: [UUID()], chief: chiefOffline),
            SessionLayout(name: "ChiefArch", windows: [], current: nil, area: nil, groups: [UUID()], chief: chiefArchived),
            SessionLayout(name: "Worker", windows: [], current: nil, area: nil, groups: nil, chief: workerOnline),
        ]
        var delivered: [(UUID, Bool)] = []
        let ctrl = UnattendedModeController(stateFile: file, isTestIsolated: false, backend: MockIdleSleepBackend())
        ctrl.notifyOnlineChiefs = { text in
            UnattendedModeStore.deliverSwitchNotice(
                sessions: sessions,
                text: text,
                isArchived: { $0 == chiefArchived },
                isRunning: { $0 == chiefOnline || $0 == chiefArchived || $0 == workerOnline },
                deliver: { cid, _, nowFlag in
                    delivered.append((cid, nowFlag))
                    return true
                }
            )
        }

        _ = try ctrl.setMode(.unattended, notifyChiefs: true, presentSummaryIfNeeded: false).get()
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered[0].0, chiefOnline)
        XCTAssertFalse(delivered[0].1, "切換通知一律 now = false")

        _ = try ctrl.recordDecision(summary: "改用方案 A", reason: "可逆", by: "總指揮").get()
        _ = try ctrl.setMode(.present, notifyChiefs: true, presentSummaryIfNeeded: true).get()
        XCTAssertTrue(ctrl.showingSummarySheet, "切回人在且有代決時應打開彙整面板")
        XCTAssertEqual(delivered.count, 2)
        XCTAssertFalse(delivered[1].1)

        _ = try ctrl.acknowledgeSummary().get()
        XCTAssertFalse(ctrl.showingSummarySheet, "點「知道了」後應關閉彙整面板")
        XCTAssertFalse(ctrl.hasPendingSummary)

        // 模擬外部 CLI 直接寫檔切進 unattended → reloadIfChanged 應補送排隊通知給線上總指揮
        _ = try UnattendedModeStore.setMode(.unattended, file: file).get()
        ctrl.reloadIfChanged()
        XCTAssertEqual(ctrl.mode, .unattended)
        XCTAssertEqual(delivered.count, 3)
        XCTAssertEqual(delivered[2].0, chiefOnline)
        XCTAssertFalse(delivered[2].1)
    }

    func testSleepGuardGraceTimerRecheckWarningAndUnknownWaitingFailSafe() throws {
        let dir = try makeTempDir("unattended-r3-checks")
        let file = dir.appendingPathComponent("unattended.json")

        // 1. 寬限計時器到期瞬間若已有新工作啟動（模擬 debounce 視窗競態），不得釋放防休眠鎖
        let mock = MockIdleSleepBackend()
        let guardObj = IdleSleepGuard(backend: mock, graceInterval: 0.08)
        var liveActive = 1
        guardObj.recheckProvider = { (.unattended, liveActive) }

        XCTAssertTrue(guardObj.sync(mode: .unattended, activeWorkCount: 1, scheduleTimer: true))
        XCTAssertEqual(mock.acquireCount, 1)
        // 工作短暫歸零排程寬限計時器，接著在到期前新工作啟動但尚未 sync（模擬 2 秒 debounce）
        XCTAssertTrue(guardObj.sync(mode: .unattended, activeWorkCount: 0, scheduleTimer: true))
        liveActive = 1
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        XCTAssertTrue(guardObj.isHolding, "寬限到期時重查到活躍工作 > 0，絕不得誤釋放防休眠鎖")
        XCTAssertEqual(mock.releaseCount, 0)

        // 工作真正歸零後再次到期 → 應正常釋放
        liveActive = 0
        XCTAssertTrue(guardObj.sync(mode: .unattended, activeWorkCount: 0, scheduleTimer: true))
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        XCTAssertFalse(guardObj.isHolding)
        XCTAssertEqual(mock.releaseCount, 1)

        // 2. 防休眠建鎖失敗必須透過 controller.sleepGuardWarning 與 toastMessage 呈現給使用者，切回 present 後清除
        let failMock = MockIdleSleepBackend()
        failMock.shouldFailNextAcquire = true
        let ctrl = UnattendedModeController(stateFile: file, isTestIsolated: false, backend: failMock)
        ctrl.activeWorkCountProvider = { 1 }
        _ = try ctrl.setMode(.unattended, notifyChiefs: false, presentSummaryIfNeeded: false).get()
        XCTAssertNotNil(ctrl.sleepGuardWarning, "防休眠啟用失敗必須曝露於 sleepGuardWarning 供側欄顯示")
        XCTAssertEqual(ctrl.toastMessage, ctrl.sleepGuardWarning)

        // 3. 切回 present 時即使無代決，但 collab.json 無法讀取（waitingOnYouUnknown == true）→ fail-safe 保留 pendingSummary 並開彙整
        ctrl.waitingOnYouProvider = { 0 }
        ctrl.waitingOnYouUnknownProvider = { true }
        let off = try ctrl.setMode(.present, notifyChiefs: false, presentSummaryIfNeeded: true).get()
        XCTAssertNil(ctrl.sleepGuardWarning, "切回人在後應清除防休眠警告")
        XCTAssertNotNil(off.state.pendingSummary, "無法讀取 collab.json 時應 fail-safe 保留 pendingSummary")
        XCTAssertTrue(ctrl.showingSummarySheet, "無法讀取 collab.json 時應開啟彙整提示使用者")
    }
}
