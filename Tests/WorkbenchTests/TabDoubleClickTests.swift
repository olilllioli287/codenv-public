import AppKit
import XCTest
@testable import Workbench

final class TabDoubleClickTests: XCTestCase {
    func testInactiveAtFirstDownDoesNotRenameOnDoubleClick() {
        XCTAssertFalse(TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: false, clickCount: 2))
    }

    func testActiveAtFirstDownRenamesOnDoubleClick() {
        XCTAssertTrue(TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: true, clickCount: 2))
    }

    func testSingleClickNeverRenames() {
        XCTAssertFalse(TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: false, clickCount: 1))
        XCTAssertFalse(TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: true, clickCount: 1))
    }

    func testTripleAndBoundaryClickCountsNeverRename() {
        for count in [-1, 0, 3, 4, 10] {
            XCTAssertFalse(
                TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: false, clickCount: count),
                "inactive count=\(count)"
            )
            XCTAssertFalse(
                TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: true, clickCount: count),
                "active count=\(count)"
            )
        }
    }

    func testClickSequenceStateSwitchThenSubsequentDoubleClick() {
        var state = TabClickSequenceState()

        // 原本在 A（0），對非現用的 B（1）點兩下：只切換不改名，連點三下亦不改名
        state.recordFirstDown(tabIndex: 1, wasActive: false)
        XCTAssertFalse(state.shouldRename(tabIndex: 1, clickCount: 1))
        XCTAssertFalse(state.shouldRename(tabIndex: 1, clickCount: 2))
        XCTAssertFalse(state.shouldRename(tabIndex: 1, clickCount: 3))

        // 切換完成後已是現用的 B（1），再起新一組點兩下：照舊改名，第三下不重複改名
        state.recordFirstDown(tabIndex: 1, wasActive: true)
        XCTAssertFalse(state.shouldRename(tabIndex: 1, clickCount: 1))
        XCTAssertTrue(state.shouldRename(tabIndex: 1, clickCount: 2))
        XCTAssertFalse(state.shouldRename(tabIndex: 1, clickCount: 3))
    }

    func testClickSequenceStateRejectsCrossTabAndReset() {
        var state = TabClickSequenceState()

        // 第一下在現用分頁 A（0），第二下落在別的分頁 B（1）：不應誤觸 B 改名
        state.recordFirstDown(tabIndex: 0, wasActive: true)
        XCTAssertFalse(state.shouldRename(tabIndex: 1, clickCount: 2))

        // 拖曳或外部切換重置後：單獨的 clickCount == 2 不改名
        state.reset()
        XCTAssertFalse(state.shouldRename(tabIndex: 0, clickCount: 2))
        XCTAssertFalse(state.shouldRename(tabIndex: 1, clickCount: 2))
    }

    func testTripleClickDoesNotRenameAndPreservesTabBarClickPath() throws {
        // 純函式：無論起始是否現用，clickCount == 3 皆不觸發改名
        XCTAssertFalse(TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: false, clickCount: 3))
        XCTAssertFalse(TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: true, clickCount: 3))

        var state = TabClickSequenceState()
        state.recordFirstDown(tabIndex: 1, wasActive: true)
        XCTAssertFalse(state.shouldRename(tabIndex: 1, clickCount: 3))

        // TabBar 實際點擊路徑：三擊不被 clickCount == 2 分支攔截，仍會觸發 onSelect 且不誤觸 onRename
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: WindowHost.barHeight))
        let bar = TabBar(frame: container.bounds)
        container.addSubview(bar)

        var current = 0
        var selectedEvents: [Int] = []
        var renamedEvents: [Int] = []
        bar.onSelect = { idx in
            selectedEvents.append(idx)
            current = idx
            bar.update(session: "S1", tabs: ["A", "B"], current: current, accent: .controlAccentColor)
            bar.layoutSubtreeIfNeeded()
        }
        bar.onRename = { idx in
            renamedEvents.append(idx)
        }

        bar.update(session: "S1", tabs: ["A", "B"], current: current, accent: .controlAccentColor)
        bar.layoutSubtreeIfNeeded()

        func clickTab(_ index: Int, clickCount: Int) throws {
            let pt = try XCTUnwrap(bar.tabCenter(index), "找不到分頁 \(index) 的中心點")
            let btn = try XCTUnwrap(bar.hitTest(pt), "找不到分頁 \(index) 的按鈕")
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: pt,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: clickCount,
                pressure: 1
            ))
            btn.mouseDown(with: event)
        }

        // 情境 1：從 A(0) 對非現用分頁 B(1) 連點 3 下
        // 第 1 下切分頁（onSelect），第 2 下不改名也不重觸 onSelect，第 3 下不改名且照原行為走 onSelect
        try clickTab(1, clickCount: 1)
        XCTAssertEqual(selectedEvents, [1])
        XCTAssertEqual(renamedEvents, [])

        try clickTab(1, clickCount: 2)
        XCTAssertEqual(selectedEvents, [1])
        XCTAssertEqual(renamedEvents, [])

        try clickTab(1, clickCount: 3)
        XCTAssertEqual(selectedEvents, [1, 1])
        XCTAssertEqual(renamedEvents, [])

        // 情境 2：已在現用分頁 B(1) 上連點 3 下
        // 第 1 下觸發 onSelect，第 2 下觸發 onRename，第 3 下不重複改名且照原行為走 onSelect
        selectedEvents.removeAll()
        renamedEvents.removeAll()

        try clickTab(1, clickCount: 1)
        XCTAssertEqual(selectedEvents, [1])
        XCTAssertEqual(renamedEvents, [])

        try clickTab(1, clickCount: 2)
        XCTAssertEqual(selectedEvents, [1])
        XCTAssertEqual(renamedEvents, [1])

        try clickTab(1, clickCount: 3)
        XCTAssertEqual(selectedEvents, [1, 1])
        XCTAssertEqual(renamedEvents, [1])
    }
}
