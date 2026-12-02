import XCTest
import AppKit
@testable import Workbench

/// 換螢幕後重提交視窗幀：只驗「frame 最後完全相同、不改 alpha、去重、全螢幕／拖曳中跳過、其他視窗不動」。
/// 不能證明半透明消失，那要使用者用 Rectangle 實機驗。
@MainActor
final class WindowResubmitTests: XCTestCase {
    final class ClockBox { var t = Date(timeIntervalSince1970: 1_000_000) }
    final class LogBox { var lines: [String] = [] }

    private func makeWindow(_ x: CGFloat = 100) -> NSWindow {
        NSWindow(contentRect: NSRect(x: x, y: 200, width: 500, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
    }

    private func makeResubmitter(_ w: NSWindow, clock: ClockBox, logs: LogBox) -> WindowResubmitter {
        let r = WindowResubmitter(window: w)
        r.now = { clock.t }
        r.schedule = { _, work in work() }   // 立刻執行
        r.isFullScreen = { _ in false }
        r.isDragging = { false }
        r.log = { logs.lines.append($0) }
        return r
    }

    func testNudgeRestoresExactFrameAndDoesNotTouchAlpha() {
        let w = makeWindow(); w.alphaValue = 1
        let other = makeWindow(900); let otherFrame = other.frame; other.alphaValue = 0.5
        let frame = w.frame
        let r = makeResubmitter(w, clock: ClockBox(), logs: LogBox())
        w.orderBack(nil)
        XCTAssertTrue(r.screenChanged())
        XCTAssertEqual(r.nudgeCount, 2, "0.05 與 0.6 秒各一次")
        XCTAssertEqual(w.frame, frame, "微移後 frame 必須與原來完全相同")
        XCTAssertEqual(w.alphaValue, 1)
        XCTAssertEqual(other.frame, otherFrame, "其他視窗不受影響")
        XCTAssertEqual(other.alphaValue, 0.5, "不改別的視窗的 alpha")
        w.orderOut(nil)
    }

    func testDuplicateNotificationsAreDedupedThenAllowedAfterWindow() {
        let w = makeWindow(); w.orderBack(nil)
        let clock = ClockBox()
        let r = makeResubmitter(w, clock: clock, logs: LogBox())
        XCTAssertTrue(r.screenChanged())
        clock.t = clock.t.addingTimeInterval(0.2)
        XCTAssertFalse(r.screenChanged(), "同一次換螢幕連發的通知要去重")
        XCTAssertEqual(r.nudgeCount, 2)
        clock.t = clock.t.addingTimeInterval(WindowResubmitter.dedupeWindow + 0.1)
        XCTAssertTrue(r.screenChanged(), "隔夠久的下一次換螢幕要再做")
        XCTAssertEqual(r.nudgeCount, 4)
        w.orderOut(nil)
    }

    func testSkipsWhenFullScreenOrDraggingOrInvisible() {
        let w = makeWindow(); w.orderBack(nil)
        let logs = LogBox()
        let r = makeResubmitter(w, clock: ClockBox(), logs: logs)
        r.isFullScreen = { _ in true }
        _ = r.screenChanged()
        XCTAssertEqual(r.nudgeCount, 0, "全螢幕不動 frame")
        let r2 = makeResubmitter(w, clock: ClockBox(), logs: logs)
        r2.isDragging = { true }
        _ = r2.screenChanged()
        XCTAssertEqual(r2.nudgeCount, 0, "正在拖視窗不動 frame")
        w.orderOut(nil)
        let r3 = makeResubmitter(w, clock: ClockBox(), logs: logs)
        _ = r3.screenChanged()
        XCTAssertEqual(r3.nudgeCount, 0, "不可見的視窗不動")
        XCTAssertTrue(logs.lines.contains { $0.contains("跳過（全螢幕）") })
        XCTAssertTrue(logs.lines.contains { $0.contains("跳過（正在拖視窗）") })
    }

    func testRealNotificationsTriggerOnceForBurst() {
        let w = makeWindow(); w.orderBack(nil)
        let r = makeResubmitter(w, clock: ClockBox(), logs: LogBox())
        r.install()
        for n in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification, NSWindow.didChangeScreenProfileNotification] {
            NotificationCenter.default.post(name: n, object: w)
        }
        let exp = expectation(description: "main queue drained"); DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 2)
        XCTAssertEqual(r.nudgeCount, 2, "三種通知連發只做一輪（兩次微移）")
        w.orderOut(nil)
    }

    func testTwoPhaseMoveStaysOnePointUntilRestoreAndSkipsRestoreWhileDragging() {
        let w = makeWindow(); w.orderBack(nil)
        let frame = w.frame
        let r = makeResubmitter(w, clock: ClockBox(), logs: LogBox())
        var pending: [@MainActor () -> Void] = []
        r.schedule = { _, work in pending.append(work) }
        XCTAssertTrue(r.screenChanged())
        XCTAssertEqual(pending.count, 2)
        pending.removeFirst()()                       // 第一個時間點：移 1 點，移回排在後面
        XCTAssertEqual(w.frame, frame.offsetBy(dx: 1, dy: 0), "移回之前視窗真的停在新位置")
        XCTAssertTrue(r.isNudging, "整段都算微移中")
        XCTAssertFalse(r.screenChanged(), "微移中的通知忽略")
        pending.remove(at: 1)()                       // 移回（排在 0.6 秒那段之後）
        XCTAssertEqual(w.frame, frame)
        XCTAssertFalse(r.isNudging)
        // 移回前使用者開始拖：不硬移回
        pending.removeFirst()()                       // 第二個時間點（0.6s）：移 1 點
        r.isDragging = { true }
        pending.removeFirst()()
        XCTAssertEqual(w.frame, frame.offsetBy(dx: 1, dy: 0), "拖曳中不移回，交給拖曳")
        XCTAssertFalse(r.isNudging)
        w.orderOut(nil)
    }
}
