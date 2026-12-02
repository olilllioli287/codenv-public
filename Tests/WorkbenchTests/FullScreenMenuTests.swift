import AppKit
import XCTest
@testable import Workbench

final class FullScreenMenuTests: XCTestCase {
    func testTitleIsEnterFullScreen() {
        XCTAssertEqual(FullScreenMenu.makeItem().title, L("進入全螢幕"))
    }

    func testKeyEquivalentIsF() {
        XCTAssertEqual(FullScreenMenu.makeItem().keyEquivalent, "f")
    }

    func testModifierMaskIsCommandControl() {
        XCTAssertEqual(FullScreenMenu.makeItem().keyEquivalentModifierMask, [.command, .control])
    }

    func testActionIsToggleFullScreen() {
        XCTAssertEqual(FullScreenMenu.makeItem().action, #selector(NSWindow.toggleFullScreen(_:)))
    }
}
