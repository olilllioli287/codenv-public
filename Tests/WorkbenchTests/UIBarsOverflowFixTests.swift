import AppKit
import SwiftUI
import XCTest
@testable import Workbench

final class UIBarsOverflowFixTests: XCTestCase {
    func testRightPanelColumnHeadersShownAtDefaultScaleAndCollapsedAtHighScaleOrNarrowWidth() {
        let fonts: [(String, (CGFloat) -> NSFont)] = [
            ("system", { NSFont.systemFont(ofSize: 10.5 * $0, weight: .semibold) }),
            ("sarasa", { NSFont(name: "Sarasa-Term-TC-Regular", size: 10.5 * $0) ?? NSFont.systemFont(ofSize: 10.5 * $0, weight: .semibold) }),
        ]

        for (label, makeFont) in fonts {
            // uiScale 1.0 與 1.15、預設寬 330 下維持顯示欄標題（不改 1.0 外觀）
            XCTAssertTrue(RightPanelLayout.showsColumnHeaders(panelWidth: 330, uiScale: 1.0, font: makeFont(1.0)), "\(label) 1.0 w=330")
            XCTAssertTrue(RightPanelLayout.showsColumnHeaders(panelWidth: 330, uiScale: 1.15, font: makeFont(1.15)), "\(label) 1.15 w=330")

            // uiScale 1.55、預設寬 330 下改收起欄標題（避免壓擠／雙行）
            XCTAssertFalse(RightPanelLayout.showsColumnHeaders(panelWidth: 330, uiScale: 1.55, font: makeFont(1.55)), "\(label) 1.55 w=330")

            // 拉窄到最小拖拉寬 240 或寬度 0 皆收起
            XCTAssertFalse(RightPanelLayout.showsColumnHeaders(panelWidth: 240, uiScale: 1.0, font: makeFont(1.0)), "\(label) 1.0 w=240")
            XCTAssertFalse(RightPanelLayout.showsColumnHeaders(panelWidth: 240, uiScale: 1.55, font: makeFont(1.55)), "\(label) 1.55 w=240")
            XCTAssertFalse(RightPanelLayout.showsColumnHeaders(panelWidth: 0, uiScale: 1.0, font: makeFont(1.0)), "\(label) w=0")

            // 臨界點精確切換，拉寬後會恢復顯示
            let threshold155 = RightPanelLayout.minimumWidthForColumnHeaders(uiScale: 1.55, font: makeFont(1.55))
            XCTAssertFalse(RightPanelLayout.showsColumnHeaders(panelWidth: threshold155 - 1, uiScale: 1.55, font: makeFont(1.55)))
            XCTAssertTrue(RightPanelLayout.showsColumnHeaders(panelWidth: threshold155, uiScale: 1.55, font: makeFont(1.55)))
        }
    }

    func testRightPanelColumnHeaderMinimumWidthGrowsWithScale() {
        let w100 = RightPanelLayout.minimumWidthForColumnHeaders(uiScale: 1.0, font: .systemFont(ofSize: 10.5, weight: .semibold))
        let w115 = RightPanelLayout.minimumWidthForColumnHeaders(uiScale: 1.15, font: .systemFont(ofSize: 10.5 * 1.15, weight: .semibold))
        let w155 = RightPanelLayout.minimumWidthForColumnHeaders(uiScale: 1.55, font: .systemFont(ofSize: 10.5 * 1.55, weight: .semibold))
        XCTAssertLessThan(w100, w115)
        XCTAssertLessThan(w115, w155)
    }

    @MainActor
    func testPetPrefsPageStaysWithinGroupedFormBoundsWithoutClipping() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 900, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = TabView {
            PetPrefsPage()
                .tabItem { Label(L("桌寵與用量"), systemImage: "pawprint") }
        }
        .frame(width: 860, height: 580)
        .padding()

        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        hosting.layoutSubtreeIfNeeded()

        let rootBounds = hosting.bounds
        var steppersFound = 0
        func verify(_ view: NSView) {
            let rect = view.convert(view.bounds, to: hosting)
            if view is NSStepper {
                steppersFound += 1
                XCTAssertGreaterThanOrEqual(rect.minX, rootBounds.minX, "Stepper clipped on left: \(rect)")
                XCTAssertLessThanOrEqual(rect.maxX, rootBounds.maxX, "Stepper clipped on right: \(rect)")
            }
            if rect.width > 0 && rect.height > 0 {
                XCTAssertGreaterThanOrEqual(rect.minX, rootBounds.minX - 1, "\(type(of: view)) overflows left: \(rect) vs \(rootBounds)")
                XCTAssertLessThanOrEqual(rect.maxX, rootBounds.maxX + 1, "\(type(of: view)) overflows right: \(rect) vs \(rootBounds)")
            }
            for sub in view.subviews { verify(sub) }
        }
        verify(hosting)
        XCTAssertEqual(steppersFound, 5, "Expected 2 width + 2 height + 1 usageMinutes steppers")
        window.contentView = nil
    }
}
