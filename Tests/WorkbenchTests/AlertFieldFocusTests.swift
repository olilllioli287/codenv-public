import AppKit
import XCTest
@testable import Workbench

final class AlertFieldFocusTests: XCTestCase {

    private func makeTextFieldAlert(text: String) -> (NSAlert, NSTextField) {
        let a = NSAlert()
        a.addButton(withTitle: "OK")
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        tf.stringValue = text
        a.accessoryView = tf
        a.window.initialFirstResponder = tf
        a.layout()
        _ = a.window
        return (a, tf)
    }

    func testRestoresFocusAndKeepsTextWithCursorAtEnd() {
        let (a, tf) = makeTextFieldAlert(text: "hello")
        let keeper = AlertFieldFocus(alert: a, field: tf)
        defer { keeper.stop() }
        XCTAssertTrue(a.window.makeFirstResponder(tf))
        keeper.noteResign()
        XCTAssertTrue(a.window.makeFirstResponder(nil), "模擬切回後游標掉了")
        XCTAssertFalse(AlertFieldFocus.isEditing(tf, in: a.window))
        XCTAssertTrue(keeper.restoreIfNeeded())
        XCTAssertTrue(AlertFieldFocus.isEditing(tf, in: a.window))
        let ed = tf.currentEditor()
        XCTAssertEqual(ed?.string, "hello")
        XCTAssertEqual(ed?.selectedRange.location, 5)
        XCTAssertEqual(ed?.selectedRange.length, 0)
    }

    func testDoesNotTouchWhenNotEditingAtResign() {
        let (a, tf) = makeTextFieldAlert(text: "x")
        let keeper = AlertFieldFocus(alert: a, field: tf, initiallyFocused: false)
        defer { keeper.stop() }
        keeper.noteResign()
        XCTAssertFalse(keeper.restoreIfNeeded())
        XCTAssertFalse(AlertFieldFocus.isEditing(tf, in: a.window))
    }

    func testHiddenFieldIsNotFocused() {
        let (a, tf) = makeTextFieldAlert(text: "")
        let keeper = AlertFieldFocus(alert: a, field: tf)
        defer { keeper.stop() }
        tf.isHidden = true
        XCTAssertFalse(keeper.restoreIfNeeded())
    }

    func testNoActionWhenStillEditing() {
        let (a, tf) = makeTextFieldAlert(text: "abc")
        let keeper = AlertFieldFocus(alert: a, field: tf)
        defer { keeper.stop() }
        XCTAssertTrue(a.window.makeFirstResponder(tf))
        tf.currentEditor()?.selectedRange = NSRange(location: 1, length: 0)
        keeper.noteResign()
        XCTAssertFalse(keeper.restoreIfNeeded(), "游標還在欄位上就不動，插入點留在原處")
        XCTAssertEqual(tf.currentEditor()?.selectedRange.location, 1)
    }

    func testNotificationPathRestoresAfterBecomeActive() {
        let (a, tf) = makeTextFieldAlert(text: "abc")
        let keeper = AlertFieldFocus(alert: a, field: tf)
        defer { keeper.stop() }
        XCTAssertTrue(a.window.makeFirstResponder(tf))
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: nil)
        XCTAssertTrue(a.window.makeFirstResponder(nil))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        let exp = expectation(description: "restored")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exp.fulfill() }
        wait(for: [exp], timeout: 2)
        XCTAssertTrue(AlertFieldFocus.isEditing(tf, in: a.window))
        XCTAssertEqual(tf.currentEditor()?.string, "abc")
    }

    func testTextViewInScrollViewRestores() {
        let a = NSAlert()
        a.addButton(withTitle: "OK")
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
        let sc = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
        sc.documentView = tv
        a.accessoryView = sc
        a.layout()
        _ = a.window
        tv.string = "說明"
        let keeper = AlertFieldFocus(alert: a, field: tv)
        defer { keeper.stop() }
        XCTAssertTrue(a.window.makeFirstResponder(tv))
        keeper.noteResign()
        _ = a.window.makeFirstResponder(nil)
        XCTAssertTrue(keeper.restoreIfNeeded())
        XCTAssertTrue(a.window.firstResponder === tv)
        XCTAssertEqual(tv.string, "說明")
        XCTAssertEqual(tv.selectedRange.location, 2)
    }
}
