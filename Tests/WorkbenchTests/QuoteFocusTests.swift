import AppKit
import XCTest
@testable import Workbench

final class QuoteFocusTests: XCTestCase {
    @MainActor
    private func makePaneInHiddenWindow() -> (NSWindow, ChatPane, NSTextView) {
        _ = NSApplication.shared
        let win = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let theme = Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
        let session = ChatSession(claudeSession: UUID(), directory: "/tmp")
        let pane = ChatPane(session: session, theme: theme)
        pane.frame = NSRect(x: 0, y: 0, width: 320, height: 320)
        let otherView = NSTextView(frame: NSRect(x: 330, y: 0, width: 140, height: 40))
        otherView.isEditable = true
        win.contentView?.addSubview(pane)
        win.contentView?.addSubview(otherView)
        XCTAssertTrue(win.makeFirstResponder(otherView))
        return (win, pane, otherView)
    }

    func testAddingQuoteShouldFocusInput() {
        XCTAssertTrue(ChatPane.shouldFocusInputAfterQuoteChange(
            previousCount: 0, nextCount: 1, sourceIsUserClick: true, inputLocked: false
        ))
    }

    func testRemovingQuoteShouldNotFocusInput() {
        XCTAssertFalse(ChatPane.shouldFocusInputAfterQuoteChange(
            previousCount: 1, nextCount: 0, sourceIsUserClick: true, inputLocked: false
        ))
    }

    func testLockedInputShouldNotFocusInput() {
        XCTAssertFalse(ChatPane.shouldFocusInputAfterQuoteChange(
            previousCount: 0, nextCount: 1, sourceIsUserClick: true, inputLocked: true
        ))
    }

    func testSyncAndNonUserSourcesShouldNotFocusInput() {
        XCTAssertFalse(ChatPane.shouldFocusInputAfterQuoteChange(
            previousCount: 0, nextCount: 1, sourceIsUserClick: false, inputLocked: false
        ))
    }

    @MainActor
    func testAddingQuoteWhenPlainClickFocusAllowedFocusesInput() {
        let prevAllow = ChatPane.allowPlainClickFocus
        defer { ChatPane.allowPlainClickFocus = prevAllow }
        ChatPane.allowPlainClickFocus = { _, _ in true }

        let (win, pane, otherView) = makePaneInHiddenWindow()
        let genBefore = pane.clickGeneration
        XCTAssertTrue(win.firstResponder === otherView)

        pane.testApplyQuoteMessage(
            items: [MessageQuote(qid: "q-allow", role: "assistant", text: "")],
            sourceIsUserClick: true
        )

        XCTAssertEqual(pane.quoteCount, 1)
        XCTAssertTrue(win.firstResponder === pane.inputBar.textView,
                      "allowPlainClickFocus 放行時，加入引用應聚焦到聊天輸入框")
        XCTAssertEqual(pane.clickGeneration, genBefore + 1,
                       "聚焦成功時應遞增 clickGeneration 以取消排定的失焦")
    }

    @MainActor
    func testAddingQuoteWhenPlainClickFocusDisallowedDoesNotFocusInput() {
        let prevAllow = ChatPane.allowPlainClickFocus
        defer { ChatPane.allowPlainClickFocus = prevAllow }
        XCTAssertFalse(prevAllow(false, true), "預設守門在 App 非活躍時應回 false")
        XCTAssertFalse(prevAllow(true, false), "預設守門在視窗非 key 時應回 false")
        XCTAssertTrue(prevAllow(true, true), "預設守門在 App 活躍且視窗為 key 時應回 true")
        ChatPane.allowPlainClickFocus = { _, _ in false }

        let (win, pane, otherView) = makePaneInHiddenWindow()
        let genBefore = pane.clickGeneration
        XCTAssertTrue(win.firstResponder === otherView)

        pane.testApplyQuoteMessage(
            items: [MessageQuote(qid: "q-disallowed", role: "assistant", text: "")],
            sourceIsUserClick: true
        )

        XCTAssertEqual(pane.quoteCount, 1, "守門擋下聚焦時，引用本身仍應寫入")
        XCTAssertTrue(win.firstResponder === otherView,
                      "allowPlainClickFocus 回 false 時，延遲到達的引用訊息不得搶走 first responder")
        XCTAssertEqual(pane.clickGeneration, genBefore,
                       "守門不過時不得遞增 clickGeneration")
    }
}
