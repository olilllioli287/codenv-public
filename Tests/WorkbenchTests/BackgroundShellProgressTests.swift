import AppKit
import SwiftUI
import XCTest
@testable import Workbench

final class BackgroundShellProgressTests: XCTestCase {
    // MARK: - Timeout 解析（毫秒 → 秒，異常值退回預設 30 分鐘 = 1800 秒）

    func testParseTimeoutDefaultsWhenMissingOrInvalid() {
        XCTAssertEqual(BackgroundShellProgress.defaultTimeoutMs, 1_800_000)
        XCTAssertEqual(BackgroundShellProgress.defaultTimeoutSeconds, 1_800)

        // 沒給 timeout
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(nil), 1_800)
        XCTAssertNil(BackgroundShellProgress.parseOptionalTimeoutSeconds(nil))
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(NSNull()), 1_800)

        // 0 與負數
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(0), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(0.0), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(-1), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(-60_000.0), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(NSNumber(value: -500)), 1_800)

        // 非數字（字串、布林、陣列、字典）與非有限數
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds("abc"), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds("60000"), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(""), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(true), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(false), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(NSNumber(value: true)), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds([60_000]), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(["ms": 60_000]), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(Double.nan), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(Double.infinity), 1_800)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(-Double.infinity), 1_800)
    }

    func testParseTimeoutValidMilliseconds() {
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(600_000), 600, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(120_000.0), 120, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(NSNumber(value: 1_800_000)), 1_800, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.parseTimeoutSeconds(500), 0.5, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.parseOptionalTimeoutSeconds(300_000), 300)
    }

    // MARK: - 進度比例與夾限（0%～100%）

    func testRatioClampingAndFallback() {
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 0, timeout: 1_800), 0.0, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: -15, timeout: 1_800), 0.0, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: Double.nan, timeout: 1_800), 0.0, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 900, timeout: 1_800), 0.5, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 1_620, timeout: 1_800), 0.9, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 1_800, timeout: 1_800), 1.0, accuracy: 1e-9)

        // 超過 100% 夾在 1.0
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 2_400, timeout: 1_800), 1.0, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 999_999, timeout: 60), 1.0, accuracy: 1e-9)

        // 無效 timeout 退回預設 1800 秒
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 900, timeout: 0), 0.5, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 900, timeout: -100), 0.5, accuracy: 1e-9)
        XCTAssertEqual(BackgroundShellProgress.ratio(elapsed: 900, timeout: .nan), 0.5, accuracy: 1e-9)
    }

    // MARK: - 橘色門檻（剩不到 10%＝已跑 ≥ 90%）

    func testWarningThresholdExact90Percent() {
        // 低於 90%：非橘色
        XCTAssertFalse(BackgroundShellProgress.isWarning(ratio: 0.0))
        XCTAssertFalse(BackgroundShellProgress.isWarning(ratio: 0.5))
        XCTAssertFalse(BackgroundShellProgress.isWarning(ratio: 0.8999))
        XCTAssertFalse(BackgroundShellProgress.isWarning(elapsed: 1_619, timeout: 1_800))
        XCTAssertFalse(BackgroundShellProgress.isWarning(ratio: .nan))

        // 剛好 90%：變橘色（含 IEEE-754 浮點數邊界 0.63 / 0.7）
        XCTAssertTrue(BackgroundShellProgress.isWarning(ratio: 0.9))
        XCTAssertTrue(BackgroundShellProgress.isWarning(elapsed: 1_620, timeout: 1_800))
        XCTAssertTrue(BackgroundShellProgress.isWarning(elapsed: 54, timeout: 60))
        XCTAssertTrue(BackgroundShellProgress.isWarning(elapsed: 0.63, timeout: 0.7))

        // 超過 90% 與超過 100%：變橘色
        XCTAssertTrue(BackgroundShellProgress.isWarning(elapsed: 1_750, timeout: 1_800))
        XCTAssertTrue(BackgroundShellProgress.isWarning(elapsed: 2_500, timeout: 1_800))
    }

    // MARK: - 分鐘文字與 Snapshot

    func testSnapshotFormattingAndOverrun() {
        let mid = BackgroundShellProgress.snapshot(elapsed: 900, timeout: nil)
        XCTAssertEqual(mid.timeoutSeconds, 1_800)
        XCTAssertEqual(mid.ratio, 0.5, accuracy: 1e-9)
        XCTAssertFalse(mid.isWarning)
        XCTAssertEqual(mid.elapsedMinutes, 15)
        XCTAssertEqual(mid.timeoutMinutes, 30)
        XCTAssertEqual(mid.label, L("已跑 15 分／上限 30 分"))

        let warn = BackgroundShellProgress.snapshot(elapsed: 540, timeout: 600)
        XCTAssertEqual(warn.ratio, 0.9, accuracy: 1e-9)
        XCTAssertTrue(warn.isWarning)
        XCTAssertEqual(warn.elapsedMinutes, 9)
        XCTAssertEqual(warn.timeoutMinutes, 10)
        XCTAssertEqual(warn.label, L("已跑 9 分／上限 10 分"))

        // 超過 100%：進度條夾 1.0，但已跑分鐘照實顯示
        let over = BackgroundShellProgress.snapshot(elapsed: 2_400, timeout: 1_800)
        XCTAssertEqual(over.ratio, 1.0, accuracy: 1e-9)
        XCTAssertTrue(over.isWarning)
        XCTAssertEqual(over.elapsedMinutes, 40)
        XCTAssertEqual(over.timeoutMinutes, 30)
        XCTAssertEqual(over.label, L("已跑 40 分／上限 30 分"))

        // 短於 1 分鐘的 timeout：上限至少顯示 1 分，不顯示 0 分
        let shortTimeout = BackgroundShellProgress.snapshot(elapsed: 15, timeout: 30)
        XCTAssertEqual(shortTimeout.ratio, 0.5, accuracy: 1e-9)
        XCTAssertEqual(shortTimeout.elapsedMinutes, 0)
        XCTAssertEqual(shortTimeout.timeoutMinutes, 1)
    }

    // MARK: - 光環顯示資格判斷

    func testHaloEligibility() {
        let bgShell = RunningItem(id: "b1", text: "sleep 600", since: Date(), background: true, kind: "bash")
        let bgAgy = RunningItem(id: "b2", text: "agyp --model gemini-4-neon-high -p hi", since: Date(), background: true, kind: "bash", pid: 42, tag: "Gemini 4 Neon・high")
        let fgShell = RunningItem(id: "f1", text: "swift build", since: Date(), background: false, kind: "bash")
        let bgAgent = RunningItem(id: "a1", text: "search codebase", since: Date(), background: true, kind: "agent", tag: "Haiku 5.5")

        XCTAssertTrue(BackgroundShellProgress.shouldShowHalo(item: bgShell, stopping: []))
        XCTAssertTrue(BackgroundShellProgress.shouldShowHalo(item: bgAgy, stopping: []))
        XCTAssertFalse(BackgroundShellProgress.shouldShowHalo(item: bgShell, stopping: ["b1"]))
        XCTAssertFalse(BackgroundShellProgress.shouldShowHalo(item: fgShell, stopping: []))
        XCTAssertFalse(BackgroundShellProgress.shouldShowHalo(item: bgAgent, stopping: []))
        XCTAssertFalse(BackgroundShellProgress.shouldShowHalo(item: nil, stopping: []))
    }

    // MARK: - SessionActivity tool_use → background_tasks_changed timeout 對接

    func testObserveMatchesTimeoutByDescriptionAndPrefixAndFallback() {
        let activity = SessionActivity()
        let convID = UUID()

        // 1. 有 description 且帶 timeout=600000ms (10 分)
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tu-1",
                    "name": "Bash",
                    "input": [
                        "command": "swift build --release",
                        "description": "編譯釋出版",
                        "timeout": 600_000,
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)

        // 2. 沒寫 description，靠指令開頭前綴配對，timeout=300000ms (5 分)
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tu-2",
                    "name": "Bash",
                    "input": [
                        "command": "agyp --model gemini-4-neon-high -p review-all-files",
                        "timeout": 300_000,
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)

        // 3. 非法 timeout="bad" → 退回預設 1800s
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tu-3",
                    "name": "Bash",
                    "input": [
                        "command": "sleep 120",
                        "description": "壞 timeout 測試",
                        "timeout": "bad",
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)

        // background_tasks_changed 送來四個任務（含一個對不上紀錄的＋一個子代理）
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                ["task_id": "t1", "task_type": "local_bash", "description": "編譯釋出版"],
                ["task_id": "t2", "task_type": "local_bash", "description": "agyp --model gemini-4-neon-high…"],
                ["task_id": "t3", "task_type": "local_bash", "description": "壞 timeout 測試"],
                ["task_id": "t4", "task_type": "local_bash", "description": "對不上的任務"],
                ["task_id": "t5", "task_type": "local_agent", "description": "背景子代理"]
            ]
        ], conversation: convID, directory: nil)

        let items = Dictionary(uniqueKeysWithValues: activity.running(convID).map { ($0.id, $0) })
        XCTAssertEqual(items["t1"]?.timeoutSeconds, 600)
        XCTAssertEqual(items["t2"]?.timeoutSeconds, 300)
        XCTAssertEqual(items["t2"]?.tag, "Gemini 4 Neon・high")
        XCTAssertEqual(items["t3"]?.timeoutSeconds, 1_800)
        XCTAssertEqual(items["t4"]?.timeoutSeconds, 1_800)
        XCTAssertNil(items["t5"]?.timeoutSeconds)

        // 同一個 description 下次沒給 timeout：應覆蓋成預設 1800s，不沿用上次的 600s
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tu-4",
                    "name": "Bash",
                    "input": [
                        "command": "swift build",
                        "description": "編譯釋出版",
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)

        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                ["task_id": "t1", "task_type": "local_bash", "description": "編譯釋出版"],
                ["task_id": "t1-new", "task_type": "local_bash", "description": "編譯釋出版"]
            ]
        ], conversation: convID, directory: nil)

        let updated = Dictionary(uniqueKeysWithValues: activity.running(convID).map { ($0.id, $0) })
        // 還在跑的舊 task_id 保留原本 600s；新 task_id 拿到覆寫後的預設 1800s
        XCTAssertEqual(updated["t1"]?.timeoutSeconds, 600)
        XCTAssertEqual(updated["t1-new"]?.timeoutSeconds, 1_800)
    }

    func testParallelSameDescriptionBackgroundBashPreservesDistinctTimeoutsAndClearsOnExit() {
        let activity = SessionActivity()
        let convID = UUID()

        // 先跑一筆同描述的前景 Bash（timeout=60s），不該誤配給後面的背景 Bash
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "fg-same",
                    "name": "Bash",
                    "input": [
                        "command": "echo quick",
                        "description": "跑測試",
                        "timeout": 60_000
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)

        // 兩個相同描述的並行背景 Bash：先 10 分、後 30 分（並重複 observe 第一筆測去重）
        let bg1Event: [String: Any] = [
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "bg-same-1",
                    "name": "Bash",
                    "input": [
                        "command": "swift test --filter A",
                        "description": "跑測試",
                        "timeout": 600_000,
                        "run_in_background": true
                    ]
                ]]
            ]
        ]
        activity.observe(bg1Event, conversation: convID, directory: nil)
        activity.observe(bg1Event, conversation: convID, directory: nil)

        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "bg-same-2",
                    "name": "Bash",
                    "input": [
                        "command": "swift test --filter B",
                        "description": "跑測試",
                        "timeout": 1_800_000,
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)

        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                ["task_id": "par-1", "task_type": "local_bash", "description": "跑測試"],
                ["task_id": "par-2", "task_type": "local_bash", "description": "跑測試"]
            ]
        ], conversation: convID, directory: nil)

        let parallel = Dictionary(uniqueKeysWithValues: activity.running(convID).map { ($0.id, $0) })
        XCTAssertEqual(parallel["par-1"]?.timeoutSeconds, 600, "第一筆並行同描述任務應保留自己的 10 分上限")
        XCTAssertEqual(parallel["par-2"]?.timeoutSeconds, 1_800, "第二筆並行同描述任務應拿到自己的 30 分上限")

        // clear(_:) 清掉 timeout 暫存後，新任務同描述不再沿用舊程序的 600s，退回預設 1800s
        activity.clear(convID)
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                ["task_id": "after-clear", "task_type": "local_bash", "description": "跑測試"]
            ]
        ], conversation: convID, directory: nil)
        XCTAssertEqual(activity.running(convID).first(where: { $0.id == "after-clear" })?.timeoutSeconds, 1_800)

        // unregister(_:) 同樣清掉暫存表
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "bg-before-unreg",
                    "name": "Bash",
                    "input": [
                        "command": "sleep 99",
                        "description": "待解除註冊",
                        "timeout": 300_000,
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)
        activity.unregister(convID)
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                ["task_id": "after-unreg", "task_type": "local_bash", "description": "待解除註冊"]
            ]
        ], conversation: convID, directory: nil)
        XCTAssertEqual(activity.running(convID).first(where: { $0.id == "after-unreg" })?.timeoutSeconds, 1_800)
    }

    func testConsumeScannedTimeoutMatchesParallelSameCommandFIFO() {
        var recs: [SessionActivity.BackgroundTimeoutRecord] = [
            .init(toolUseID: "s1", key: "agy-job", command: "agyp --model gemini-4-neon-high -p task", timeout: 600, isBackground: true),
            .init(toolUseID: "s2", key: "agy-job", command: "agyp --model gemini-4-neon-high -p task", timeout: 1_800, isBackground: true),
        ]
        // ProcessScan 兩筆同指令程序依啟動順序各拿到 600s 與 1800s
        let first = SessionActivity.consumeScannedTimeout("agyp --model gemini-4-neon-high -p task", command: "agyp --model gemini-4-neon-high -p task", from: &recs)
        let second = SessionActivity.consumeScannedTimeout("agyp --model gemini-4-neon-high -p task", command: "agyp --model gemini-4-neon-high -p task", from: &recs)
        XCTAssertEqual(first, 600)
        XCTAssertEqual(second, 1_800)
        // 不影響 background_tasks_changed 各自的 FIFO 消費
        let evt1 = SessionActivity.consumeTimeout("agy-job", command: "agyp --model gemini-4-neon-high -p task", from: &recs)
        let evt2 = SessionActivity.consumeTimeout("agy-job", command: "agyp --model gemini-4-neon-high -p task", from: &recs)
        XCTAssertEqual(evt1, 600)
        XCTAssertEqual(evt2, 1_800)
    }

    // MARK: - 假背景項目測試掛鉤參數解析

    func testFakeSpecParserAndInjection() {
        let specs = SessionActivity.parseFakeSpecs("900/1800000,1620/1800000/agy,120/default/sleep 999")
        XCTAssertEqual(specs?.count, 3)
        XCTAssertEqual(specs?[0].elapsedSeconds, 900)
        XCTAssertEqual(specs?[0].timeoutSeconds, 1_800)
        XCTAssertEqual(specs?[1].elapsedSeconds, 1_620)
        XCTAssertEqual(specs?[1].timeoutSeconds, 1_800)
        XCTAssertEqual(specs?[1].tag, "Gemini 4 Carbon・high")
        XCTAssertEqual(specs?[2].elapsedSeconds, 120)
        XCTAssertNil(specs?[2].timeoutSeconds)
        XCTAssertEqual(specs?[2].text, "sleep 999")
        XCTAssertNil(SessionActivity.parseFakeSpecs("bad"))

        let activity = SessionActivity()
        let id = UUID()
        activity.injectFakeForTest(id, count: 2, elapsedSeconds: 540, timeoutSeconds: 600)
        let injected = activity.running(id)
        XCTAssertEqual(injected.count, 2)
        XCTAssertEqual(injected[0].timeoutSeconds, 600)
        XCTAssertEqual(injected[1].timeoutSeconds, 600)
        XCTAssertEqual(injected[1].tag, "Gemini 4 Carbon・high")
        XCTAssertEqual(Date().timeIntervalSince(injected[0].since), 540, accuracy: 2.0)
    }

    // MARK: - i18n 對照表驗證

    func testEnJsonContainsProgressLabel() throws {
        let enURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/i18n/en.json")
        let data = try Data(contentsOf: enURL)
        let table = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        let value = try XCTUnwrap(table["已跑 %@ 分／上限 %@ 分"])
        XCTAssertFalse(value.isEmpty)
        XCTAssertTrue(value.contains("%1$@") && value.contains("%2$@"))
    }

    // MARK: - 版面高度零位移與雙幀光環渲染驗證

    @MainActor
    func testBackgroundShellRowHeightUnchangedAndHaloAnimatesOverHalfSecond() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bg-shell-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = Store(directory: tmpDir)
        let proj = store.addProject(path: "/tmp")
        let conv = store.createConversation(in: proj.id)
        store.rename(conv.id, to: "測試格", byUser: true)
        store.show(conv.id)
        store.status[conv.id] = .working

        // 對照組：只有前景 shell（無光環、無進度條）
        let fgActivity = SessionActivity()
        fgActivity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "fg-1",
                    "name": "Bash",
                    "input": ["command": "sleep 600 # 0"]
                ]]
            ]
        ], conversation: conv.id, directory: nil)

        // 實驗組：背景 shell（有光環＋進度條＋已跑/上限文字）
        let bgActivity = SessionActivity()
        bgActivity.injectFakeBackgroundShellsForTest(conv.id, specs: [
            .init(text: "sleep 600 # 0", elapsedSeconds: 900, timeoutSeconds: 1_800)
        ])

        let prevProbe = ActivityBlock.probeEnabled
        let prevForce = PulseClock.forceAnimateForTest
        let usersBefore = PulseClock.shared.users
        ActivityBlock.probeEnabled = true
        PulseClock.forceAnimateForTest = true
        defer {
            ActivityBlock.probeEnabled = prevProbe
            PulseClock.forceAnimateForTest = prevForce
        }

        func measureHeight(_ activity: SessionActivity) -> (total: CGFloat, metrics: [String: ActivityBlock.BackgroundShellLayoutMetric]) {
            final class Box { var metrics: [String: ActivityBlock.BackgroundShellLayoutMetric] = [:] }
            let box = Box()
            let view = ZStack(alignment: .topLeading) {
                Color(white: 0.13)
                ActivityBlock(store: store, activity: activity).padding(12)
            }
            .frame(width: 300)
            .environment(\.uiScale, 1)
            .environment(\.colorScheme, .dark)
            .coordinateSpace(name: ActivityBlock.probeCoordinateSpace)
            .onPreferenceChange(ActivityBlock.ActivityProbePreferenceKey.self) { box.metrics = $0 }
            let host = NSHostingView(rootView: view)
            let h = max(40, host.fittingSize.height)
            let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 300, height: h),
                               styleMask: [.borderless], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = host
            host.frame = NSRect(origin: .zero, size: NSSize(width: 300, height: h))
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            let finalH = host.fittingSize.height
            win.contentView = nil
            win.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            return (finalH, box.metrics)
        }

        let fgResult = measureHeight(fgActivity)
        let bgResult = measureHeight(bgActivity)

        // 總高度與第一行行高必須完全一致（零版面位移）
        XCTAssertEqual(bgResult.total, fgResult.total, accuracy: 0.5, "加入光環與進度條不應改變 ActivityBlock 總高度")
        if let fgRow = fgResult.metrics["fg-1"]?.rowFrame, let bgRow = bgResult.metrics["fake-bg-0"]?.rowFrame {
            XCTAssertEqual(bgRow.height, fgRow.height, accuracy: 0.5, "背景 shell 列高應與前景 shell 列高完全一致")
        } else {
            XCTFail("未能取得前景或背景列座標（fg=\(fgResult.metrics.keys), bg=\(bgResult.metrics.keys)）")
        }

        // 驗證進度條寬度比例（900s / 1800s = 0.5）與光環座標存在
        if let bgMetric = bgResult.metrics["fake-bg-0"],
           let halo = bgMetric.haloFrame,
           let track = bgMetric.barTrackFrame,
           let fill = bgMetric.barFillFrame {
            XCTAssertGreaterThan(halo.width, 8)
            XCTAssertLessThanOrEqual(halo.height, 14)
            XCTAssertGreaterThan(track.width, 25)
            XCTAssertEqual(fill.width / track.width, 0.5, accuracy: 0.03)
        } else {
            XCTFail("背景 shell 應回報 haloFrame／barTrackFrame／barFillFrame")
        }

        // 驗證同一個掛載視圖相隔 0.5 秒拍兩張，光環區像素有實際變化；結束後釋放 PulseClock
        final class LiveBox { var metrics: [String: ActivityBlock.BackgroundShellLayoutMetric] = [:] }
        let liveBox = LiveBox()
        let liveView = ZStack(alignment: .topLeading) {
            Color(white: 0.13)
            ActivityBlock(store: store, activity: bgActivity).padding(12)
        }
        .frame(width: 300)
        .environment(\.uiScale, 1)
        .environment(\.colorScheme, .dark)
        .coordinateSpace(name: ActivityBlock.probeCoordinateSpace)
        .onPreferenceChange(ActivityBlock.ActivityProbePreferenceKey.self) { liveBox.metrics = $0 }

        let host = NSHostingView(rootView: liveView)
        host.appearance = NSAppearance(named: .darkAqua)
        let h = max(40, host.fittingSize.height)
        let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 300, height: h),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = host
        host.frame = NSRect(origin: .zero, size: NSSize(width: 300, height: h))
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))

        func renderPNG() -> Data? {
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep.representation(using: .png, properties: [:])
        }

        let png1 = renderPNG()
        let phase1 = PulseClock.shared.phase
        let usersWhileRunning = PulseClock.shared.users
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let png2 = renderPNG()
        let phase2 = PulseClock.shared.phase

        XCTAssertGreaterThan(usersWhileRunning, usersBefore, "背景 shell 執行期間應向 PulseClock 登記")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertNotEqual(phase1, phase2, "0.5 秒後 PulseClock.phase 應推進")
            XCTAssertNotNil(png1)
            XCTAssertNotNil(png2)
            XCTAssertNotEqual(png1, png2, "相隔 0.5 秒的兩張截圖應有實際像素差異")
        }

        // 背景 shell 結束（清空）後應立刻放掉 PulseClock
        bgActivity.injectFakeForTest(conv.id, count: 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(PulseClock.shared.users, usersBefore, "背景 shell 結束後應釋放 PulseClock")

        win.contentView = nil
        win.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }

    @MainActor
    func testIdlePaneWithOnlyBackgroundAgentHasNoHaloOrClockUsers() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bg-shell-idle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = Store(directory: tmpDir)
        let proj = store.addProject(path: "/tmp")
        let conv = store.createConversation(in: proj.id)
        store.rename(conv.id, to: "閒置格", byUser: true)
        store.show(conv.id)
        store.status[conv.id] = .idle

        let agentOnly = SessionActivity()
        agentOnly.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                ["task_id": "agent-1", "task_type": "local_agent", "description": "背景子代理"]
            ]
        ], conversation: conv.id, directory: nil)

        let prevProbe = ActivityBlock.probeEnabled
        let prevForce = PulseClock.forceAnimateForTest
        let usersBefore = PulseClock.shared.users
        ActivityBlock.probeEnabled = true
        PulseClock.forceAnimateForTest = true
        defer {
            ActivityBlock.probeEnabled = prevProbe
            PulseClock.forceAnimateForTest = prevForce
        }

        final class Box { var metrics: [String: ActivityBlock.BackgroundShellLayoutMetric] = [:] }
        let box = Box()
        let view = ZStack(alignment: .topLeading) {
            Color(white: 0.13)
            ActivityBlock(store: store, activity: agentOnly).padding(12)
        }
        .frame(width: 300)
        .environment(\.uiScale, 1)
        .environment(\.colorScheme, .dark)
        .coordinateSpace(name: ActivityBlock.probeCoordinateSpace)
        .onPreferenceChange(ActivityBlock.ActivityProbePreferenceKey.self) { box.metrics = $0 }

        let host = NSHostingView(rootView: view)
        let h = max(40, host.fittingSize.height)
        let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 300, height: h),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = host
        host.frame = NSRect(origin: .zero, size: NSSize(width: 300, height: h))
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertEqual(box.metrics["agent-1"]?.hasHalo, false)
        XCTAssertNil(box.metrics["agent-1"]?.haloFrame)
        XCTAssertNil(box.metrics["agent-1"]?.barTrackFrame)
        XCTAssertEqual(PulseClock.shared.users, usersBefore, "閒置格無背景 shell 時不應登記 PulseClock")

        win.contentView = nil
        win.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }
}
