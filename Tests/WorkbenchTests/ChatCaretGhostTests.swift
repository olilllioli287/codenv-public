import AppKit
import XCTest
@testable import Workbench

private final class FakeInsertionIndicatorView: NSView {}

final class ChatCaretGhostTests: XCTestCase {
    // MARK: - expandedCaretDirtyRect 純邏輯

    func testExpandedCaretDirtyRectUnionsOriginalShiftedAndLastDrawn() {
        let bounds = NSRect(x: 0, y: 0, width: 320, height: 40) // midY = 20
        let raw = NSRect(x: 12, y: 4, width: 2, height: 16)     // midY = 12, dy = +8 -> shifted y = 12..28
        let last = NSRect(x: 40, y: 24, width: 2, height: 14)   // x: 40..42, y: 24..38

        let expanded = ChatTextView.expandedCaretDirtyRect(raw, in: bounds, lastDrawnCaretRect: last)
        // union: x 12..42 (w=30), y 4..38 (h=34); insetBy(-2, -2) -> x 10..44 (w=34), y 2..40 (h=38)
        XCTAssertEqual(expanded, NSRect(x: 10, y: 2, width: 34, height: 38))
    }

    func testExpandedCaretDirtyRectWithoutLastDrawn() {
        let bounds = NSRect(x: 0, y: 0, width: 300, height: 36) // midY = 18
        let raw = NSRect(x: 8, y: 6, width: 1, height: 16)      // midY = 14, dy = +4 -> shifted y = 10..26

        let expanded = ChatTextView.expandedCaretDirtyRect(raw, in: bounds, lastDrawnCaretRect: nil)
        // union: x 8..9 (w=1), y 6..26 (h=20); insetBy(-2, -2) -> x 6..11 (w=5), y 4..28 (h=24)
        XCTAssertEqual(expanded, NSRect(x: 6, y: 4, width: 5, height: 24))
    }

    func testExpandedCaretDirtyRectWidthBoundary() {
        let bounds = NSRect(x: 0, y: 0, width: 300, height: 40)
        let width6 = NSRect(x: 10, y: 5, width: 6, height: 18)
        let width7 = NSRect(x: 10, y: 5, width: 7, height: 18)
        let empty = NSRect(x: 10, y: 5, width: 0, height: 18)

        XCTAssertNotEqual(ChatTextView.expandedCaretDirtyRect(width6, in: bounds, lastDrawnCaretRect: nil), width6)
        XCTAssertEqual(ChatTextView.expandedCaretDirtyRect(width7, in: bounds, lastDrawnCaretRect: nil), width7)
        XCTAssertEqual(ChatTextView.expandedCaretDirtyRect(empty, in: bounds, lastDrawnCaretRect: nil), empty)
    }

    // MARK: - ChatTextView 狀態與診斷

    func testCaretPaintClearedByDirtyRect() {
        let bounds = NSRect(x: 0, y: 0, width: 200, height: 36)
        let paint = NSRect(x: 14, y: 10, width: 2, height: 16)

        XCTAssertFalse(ChatTextView.isCaretPaintCleared(paintRect: paint, by: NSRect(x: 14, y: 4, width: 2, height: 14), in: bounds))
        XCTAssertTrue(ChatTextView.isCaretPaintCleared(paintRect: paint, by: NSRect(x: 12, y: 8, width: 6, height: 20), in: bounds))
        XCTAssertTrue(ChatTextView.isCaretPaintCleared(paintRect: paint, by: bounds, in: bounds))
        // 若舊矩形已完全落在目前 bounds 外，不視為未擦除殘影
        XCTAssertTrue(ChatTextView.isCaretPaintCleared(paintRect: NSRect(x: 14, y: 80, width: 2, height: 16), by: NSRect(x: 0, y: 0, width: 10, height: 10), in: bounds))
    }

    func testIsChatBlinkingWindow() {
        // 聊天框持有焦點（isFirstResponder == true）時恆為 false，避免停頓／選取超過 1.2s 時狀態列反覆寫入
        XCTAssertFalse(ChatTextView.isChatBlinking(isFirstResponder: true, lastPaintUptime: nil, now: 100.0))
        XCTAssertFalse(ChatTextView.isChatBlinking(isFirstResponder: true, lastPaintUptime: 100.0, now: 100.0))
        XCTAssertFalse(ChatTextView.isChatBlinking(isFirstResponder: true, lastPaintUptime: 100.0, now: 100.5))
        XCTAssertFalse(ChatTextView.isChatBlinking(isFirstResponder: true, lastPaintUptime: 100.0, now: 101.19))

        // 非 firstResponder 時才依 1.2s 時間窗判定失焦未停閃爍
        XCTAssertFalse(ChatTextView.isChatBlinking(isFirstResponder: false, lastPaintUptime: nil, now: 100.0))
        XCTAssertTrue(ChatTextView.isChatBlinking(isFirstResponder: false, lastPaintUptime: 100.0, now: 100.0))
        XCTAssertTrue(ChatTextView.isChatBlinking(isFirstResponder: false, lastPaintUptime: 100.0, now: 101.19))
        XCTAssertFalse(ChatTextView.isChatBlinking(isFirstResponder: false, lastPaintUptime: 100.0, now: 101.2))
        XCTAssertFalse(ChatTextView.isChatBlinking(isFirstResponder: false, lastPaintUptime: 100.0, now: 99.5))
    }

    func testHasVisibleInsertionIndicatorDetection() {
        let plain = NSView(frame: NSRect(x: 0, y: 0, width: 2, height: 18))
        let hiddenInd = FakeInsertionIndicatorView(frame: NSRect(x: 0, y: 0, width: 2, height: 18))
        hiddenInd.isHidden = true
        let transparentInd = FakeInsertionIndicatorView(frame: NSRect(x: 0, y: 0, width: 2, height: 18))
        transparentInd.alphaValue = 0
        let visibleInd = FakeInsertionIndicatorView(frame: NSRect(x: 0, y: 0, width: 2, height: 18))

        XCTAssertFalse(ChatTextView.hasVisibleInsertionIndicator(in: [plain, hiddenInd, transparentInd]))
        XCTAssertTrue(ChatTextView.hasVisibleInsertionIndicator(in: [plain, visibleInd]))
    }

    func testLastDrawnCaretRectClearedOnResignAndHeightChange() {
        let tv = ChatTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 36))
        tv.applyInputFont(.systemFont(ofSize: 15))
        let raw = NSRect(x: 10, y: 4, width: 1, height: 18)

        tv.drawInsertionPoint(in: raw, color: .labelColor, turnedOn: true)
        XCTAssertNotNil(tv.lastDrawnCaretRect)
        XCTAssertNotNil(tv.lastCaretPaintRect)
        let painted = tv.lastCaretPaintRect!
        // 單行應已置中於 bounds.midY (18)
        XCTAssertEqual(painted.midY, tv.bounds.midY, accuracy: 0.01)

        // 高度未變（只改寬度）：不清空 lastDrawnCaretRect
        tv.setFrameSize(NSSize(width: 260, height: 36.2))
        XCTAssertNotNil(tv.lastDrawnCaretRect)

        // 高度變動 > 0.5：清空 lastDrawnCaretRect（延後至下個 main runloop 重設游標計時器）
        tv.setFrameSize(NSSize(width: 260, height: 60))
        XCTAssertNil(tv.lastDrawnCaretRect)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        XCTAssertNil(tv.lastDrawnCaretRect)

        // 再畫一次後 resignFirstResponder：清空 lastDrawnCaretRect 與 chatBlinking，保留 lastCaretPaintRect 待 draw 驗證
        tv.drawInsertionPoint(in: raw, color: .labelColor, turnedOn: true)
        XCTAssertNotNil(tv.lastDrawnCaretRect)
        XCTAssertTrue(tv.caretDiagnostics().chatBlinking)
        XCTAssertTrue(tv.resignFirstResponder())
        XCTAssertNil(tv.lastDrawnCaretRect)
        XCTAssertFalse(tv.caretDiagnostics().chatBlinking)
        XCTAssertTrue(tv.caretDiagnostics().chatUncleaned)

        // 失焦後局部 draw 未涵蓋 painted：仍為 chatUncleaned
        tv.draw(NSRect(x: 0, y: 0, width: 5, height: 5))
        XCTAssertTrue(tv.caretDiagnostics().chatUncleaned)

        // 整塊 draw 涵蓋 bounds：清除 lastCaretPaintRect
        tv.draw(tv.bounds)
        XCTAssertFalse(tv.caretDiagnostics().chatUncleaned)
    }

    func testDrawInsertionPointTurnedOffClearsLastDrawnCaretRect() {
        let tv = ChatTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 36))
        tv.applyInputFont(.systemFont(ofSize: 15))
        let raw = NSRect(x: 10, y: 4, width: 1, height: 18)

        tv.drawInsertionPoint(in: raw, color: .labelColor, turnedOn: true)
        XCTAssertNotNil(tv.lastDrawnCaretRect)

        tv.drawInsertionPoint(in: raw, color: .labelColor, turnedOn: false)
        XCTAssertNil(tv.lastDrawnCaretRect)
    }

    // MARK: - CodeLabFocusDiag 純邏輯

    func testParseSnapshotJSResult() {
        XCTAssertEqual(
            CodeLabFocusDiag.parseSnapshotJSResult("1,1,1"),
            CodeLabFocusDiag.SnapshotJSResult(editorTextFocus: true, documentHasFocus: true, visibleCursors: 1)
        )
        XCTAssertEqual(
            CodeLabFocusDiag.parseSnapshotJSResult("0,0,2"),
            CodeLabFocusDiag.SnapshotJSResult(editorTextFocus: false, documentHasFocus: false, visibleCursors: 2)
        )
        XCTAssertEqual(
            CodeLabFocusDiag.parseSnapshotJSResult("1,0"),
            CodeLabFocusDiag.SnapshotJSResult(editorTextFocus: true, documentHasFocus: false, visibleCursors: 0)
        )
        XCTAssertEqual(
            CodeLabFocusDiag.parseSnapshotJSResult("x"),
            CodeLabFocusDiag.SnapshotJSResult(editorTextFocus: false, documentHasFocus: false, visibleCursors: 0)
        )
        XCTAssertEqual(
            CodeLabFocusDiag.parseSnapshotJSResult(nil),
            CodeLabFocusDiag.SnapshotJSResult(editorTextFocus: false, documentHasFocus: false, visibleCursors: 0)
        )
    }

    func testEvaluateSnapshotSuspiciousAndStateString() {
        let cleanChat = ChatTextView.CaretDiagnostics(chatBlinking: false, chatUncleaned: false, indicatorVisible: false)

        // 1. 正常：焦點在編輯器、無聊天殘影
        let normalEditor = CodeLabFocusDiag.evaluateSnapshot(
            native: "編輯器網頁", nativeIsEditor: true,
            js: .init(editorTextFocus: true, documentHasFocus: true, visibleCursors: 1),
            appActive: true, windowKey: true, chatDiag: cleanChat
        )
        XCTAssertFalse(normalEditor.suspicious)
        XCTAssertTrue(normalEditor.state.contains("編輯器可見游標=1"))
        XCTAssertTrue(normalEditor.state.contains("聊天閃爍=否"))
        XCTAssertTrue(normalEditor.state.contains("聊天未擦除=否"))
        XCTAssertTrue(normalEditor.state.contains("系統游標層=否"))

        // 2. 靜態殘影：焦點在編輯器、聊天未擦除=是
        let ghost = CodeLabFocusDiag.evaluateSnapshot(
            native: "編輯器網頁", nativeIsEditor: true,
            js: .init(editorTextFocus: true, documentHasFocus: true, visibleCursors: 1),
            appActive: true, windowKey: true,
            chatDiag: .init(chatBlinking: false, chatUncleaned: true, indicatorVisible: false)
        )
        XCTAssertTrue(ghost.suspicious)
        XCTAssertTrue(ghost.chatSuspicious)
        XCTAssertFalse(ghost.editorSuspicious)
        XCTAssertTrue(ghost.state.contains("聊天未擦除=是"))

        // 3. 系統游標層未隱藏
        let indicator = CodeLabFocusDiag.evaluateSnapshot(
            native: "編輯器網頁", nativeIsEditor: true,
            js: .init(editorTextFocus: true, documentHasFocus: true, visibleCursors: 1),
            appActive: true, windowKey: true,
            chatDiag: .init(chatBlinking: false, chatUncleaned: false, indicatorVisible: true)
        )
        XCTAssertTrue(indicator.suspicious)
        XCTAssertTrue(indicator.chatSuspicious)
        XCTAssertTrue(indicator.state.contains("系統游標層=是"))

        // 4. 編輯器漏網可見游標（hasTextFocus=無 但 visibleCursors=1，原生在聊天輸入框）
        let visualLeak = CodeLabFocusDiag.evaluateSnapshot(
            native: "聊天輸入框", nativeIsEditor: false,
            js: .init(editorTextFocus: false, documentHasFocus: false, visibleCursors: 1),
            appActive: true, windowKey: true, chatDiag: cleanChat
        )
        XCTAssertTrue(visualLeak.suspicious)
        XCTAssertTrue(visualLeak.editorSuspicious)
        XCTAssertFalse(visualLeak.chatSuspicious)
        XCTAssertTrue(visualLeak.state.contains("編輯器可見游標=1"))
    }

    /// chatBlinking=true 單獨（未擦除=否、系統游標層=否）就足以讓焦點在編輯器時判為聊天殘影疑似。
    func testEvaluateSnapshotChatBlinkingAloneIsSuspicious() {
        let blinkingOnly = CodeLabFocusDiag.evaluateSnapshot(
            native: "編輯器網頁", nativeIsEditor: true,
            js: .init(editorTextFocus: true, documentHasFocus: true, visibleCursors: 1),
            appActive: true, windowKey: true,
            chatDiag: .init(chatBlinking: true, chatUncleaned: false, indicatorVisible: false)
        )
        XCTAssertTrue(blinkingOnly.suspicious)
        XCTAssertTrue(blinkingOnly.chatSuspicious)
        XCTAssertFalse(blinkingOnly.editorSuspicious)
        XCTAssertTrue(blinkingOnly.state.contains("聊天閃爍=是"))
        XCTAssertTrue(blinkingOnly.state.contains("聊天未擦除=否"))
        XCTAssertTrue(blinkingOnly.state.contains("系統游標層=否"))
    }

    func testDedupHealStateRetriesUpToCapThenStopsUntilStateChanges() {
        var dedup = CodeLabFocusDiag.DedupHealState()
        let bad = "原生=聊天輸入框 編輯器文字焦點=有 ... 編輯器可見游標=1"
        let ok = "原生=聊天輸入框 編輯器文字焦點=無 ... 編輯器可見游標=0"

        // 第 1 次進入異常
        let r1 = dedup.record(state: bad, editorSuspicious: true)
        XCTAssertTrue(r1.shouldLog && r1.shouldHeal)
        // 第 1 次 blur 失敗：清 last 允許重試
        XCTAssertFalse(dedup.markHealFailed(maxRetries: 3))
        XCTAssertEqual(dedup.last, "")
        XCTAssertEqual(dedup.healFailureCount, 1)

        // 第 2 次巡檢重試
        let r2 = dedup.record(state: bad, editorSuspicious: true)
        XCTAssertTrue(r2.shouldLog && r2.shouldHeal)
        XCTAssertFalse(dedup.markHealFailed(maxRetries: 3))
        XCTAssertEqual(dedup.last, "")
        XCTAssertEqual(dedup.healFailureCount, 2)

        // 第 3 次巡檢重試 -> 失敗達上限，保留 last 不再重試
        let r3 = dedup.record(state: bad, editorSuspicious: true)
        XCTAssertTrue(r3.shouldLog && r3.shouldHeal)
        XCTAssertTrue(dedup.markHealFailed(maxRetries: 3))
        XCTAssertEqual(dedup.last, bad)
        XCTAssertEqual(dedup.healFailureCount, 3)

        // 第 4 次巡檢：被去重擋住，不再洗紀錄
        let r4 = dedup.record(state: bad, editorSuspicious: true)
        XCTAssertFalse(r4.shouldLog)
        XCTAssertFalse(r4.shouldHeal)

        // 狀態恢復正常：歸零計數
        let r5 = dedup.record(state: ok, editorSuspicious: false)
        XCTAssertTrue(r5.shouldLog && !r5.shouldHeal)
        XCTAssertEqual(dedup.healFailureCount, 0)

        // 再次進入異常並成功自癒
        let r6 = dedup.record(state: bad, editorSuspicious: true)
        XCTAssertTrue(r6.shouldLog && r6.shouldHeal)
        dedup.markHealSucceeded()
        XCTAssertEqual(dedup.last, "")
        XCTAssertEqual(dedup.healFailureCount, 0)
    }
}
