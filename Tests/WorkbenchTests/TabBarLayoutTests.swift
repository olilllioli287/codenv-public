import AppKit
import XCTest
@testable import Workbench

final class TabBarLayoutTests: XCTestCase {
    func testTopTabLabelFrameCoversTextHeightAtDefaultAndScaledSizes() {
        let tabBounds = NSRect(x: 0, y: 0, width: 180, height: WindowHost.barHeight - 8)
        for scale in [1.0, 1.15, 1.35, 1.5] as [CGFloat] {
            for weight in [NSFont.Weight.regular, .semibold] {
                let font = NSFont.systemFont(ofSize: 12 * scale, weight: weight)
                let label = NSTextField(labelWithString: "施工-sonnet 副把手 出題員 gyjpq")
                label.font = font
                label.lineBreakMode = .byTruncatingTail
                label.maximumNumberOfLines = 1
                label.cell?.usesSingleLineMode = true
                let fittingHeight = label.fittingSize.height
                let fontLineHeight = font.ascender - font.descender + font.leading

                let frame = TabBar.tabLabelFrame(in: tabBounds, fittingHeight: fittingHeight, font: font)
                XCTAssertGreaterThanOrEqual(frame.height, ceil(fittingHeight) + 2, "scale=\(scale)")
                XCTAssertGreaterThanOrEqual(frame.height, ceil(fontLineHeight) + 2, "scale=\(scale)")
                XCTAssertGreaterThanOrEqual(frame.minY, 0, "scale=\(scale)")
                XCTAssertLessThanOrEqual(frame.maxY, tabBounds.height, "scale=\(scale)")
                XCTAssertEqual(frame.minX, 10)
                XCTAssertEqual(frame.width, tabBounds.width - 32)
            }
        }
    }

    func testTopTabLabelFrameClampsWidthAndHeightInCompactBounds() {
        let chiefBounds = NSRect(x: 0, y: 0, width: 28, height: 28)
        let hugeFont = NSFont.systemFont(ofSize: 24, weight: .semibold)
        let frame = TabBar.tabLabelFrame(in: chiefBounds, fittingHeight: 34, font: hugeFont)
        XCTAssertEqual(frame.width, 0)
        XCTAssertEqual(frame.height, chiefBounds.height)
        XCTAssertEqual(frame.minY, 0)
    }

    func testRightTabBarHidesLabelsAtMinimumWidthAndShowsWhenWide() {
        for scale in [1.0, 1.15] as [CGFloat] {
            let font = NSFont.systemFont(ofSize: 11 * scale, weight: .semibold)
            // 最小拖拉寬度 240 與視窗擠壓最小寬度 190：皆切為純圖示
            XCTAssertFalse(RightTabBarLayout.showsLabels(barWidth: 190, uiScale: scale, font: font), "w=190 scale=\(scale)")
            XCTAssertFalse(RightTabBarLayout.showsLabels(barWidth: 240, uiScale: scale, font: font), "w=240 scale=\(scale)")
            XCTAssertFalse(RightTabBarLayout.showsLabels(barWidth: 0, uiScale: scale, font: font), "w=0 scale=\(scale)")

            // 臨界點精確切換
            let threshold = RightTabBarLayout.minimumWidthForLabels(uiScale: scale, font: font)
            XCTAssertFalse(RightTabBarLayout.showsLabels(barWidth: threshold - 1, uiScale: scale, font: font))
            XCTAssertTrue(RightTabBarLayout.showsLabels(barWidth: threshold, uiScale: scale, font: font))

            // 預設寬 330 在 scale 1.0 下維持圖示＋文字（scale 1.15 不強制 330）
            if scale == 1.0 {
                XCTAssertTrue(
                    RightTabBarLayout.showsLabels(barWidth: 330, uiScale: scale, font: font),
                    "w=330 scale=\(scale) threshold=\(threshold)"
                )
            }
        }
    }

    func testRightTabBarMinimumWidthGrowsWithScale() {
        let w100 = RightTabBarLayout.minimumWidthForLabels(uiScale: 1.0, font: .systemFont(ofSize: 11, weight: .semibold))
        let w115 = RightTabBarLayout.minimumWidthForLabels(uiScale: 1.15, font: .systemFont(ofSize: 11 * 1.15, weight: .semibold))
        let w150 = RightTabBarLayout.minimumWidthForLabels(uiScale: 1.5, font: .systemFont(ofSize: 11 * 1.5, weight: .semibold))
        XCTAssertLessThan(w100, w115)
        XCTAssertLessThan(w115, w150)
    }
}
