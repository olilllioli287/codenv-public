import AppKit
import Foundation
import XCTest
@testable import Workbench

final class CodeLabToolbarTests: XCTestCase {
    private func makeInput(
        width: CGFloat,
        scale: CGFloat,
        fontName: String? = nil,
        runTitle: String = "執行 F10",
        inputTitle: String = "輸入資料：打字",
        refTitle: String = "對照範例",
        showBack: Bool = false,
        showAsk: Bool = false
    ) -> CodeLabView.ToolbarLayoutInput {
        let font = CodeLabView.toolbarFont(scale: scale, fontName: fontName)
        return CodeLabView.ToolbarLayoutInput(
            availableWidth: width,
            scale: scale,
            font: font,
            runTitle: runTitle,
            checkTitle: "檢查 F9",
            backTitle: "返回程式碼",
            askTitle: "問 AI",
            inputTitle: inputTitle,
            refTitle: refTitle,
            modeTitle: "版面",
            showBack: showBack,
            showAsk: showAsk
        )
    }

    private func assertNoOverlapAndRightmost(
        _ result: CodeLabView.ToolbarLayoutResult,
        availableWidth: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let sorted = result.items.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertFalse(sorted.isEmpty, file: file, line: line)
        XCTAssertEqual(sorted.first?.id, .file, "檔案下拉應在最左", file: file, line: line)
        let expectedRightmost: CodeLabView.ToolbarControlID = result.barLevel < 2 ? .mode : .more
        XCTAssertEqual(sorted.last?.id, expectedRightmost, "版面或「⋯」應在最右", file: file, line: line)

        for i in 0..<(sorted.count - 1) {
            let a = sorted[i]
            let b = sorted[i + 1]
            XCTAssertLessThanOrEqual(
                a.frame.maxX,
                b.frame.minX,
                "按鈕重疊：\(a.id) maxX=\(a.frame.maxX) > \(b.id) minX=\(b.frame.minX) (width=\(availableWidth), level=\(result.barLevel))",
                file: file,
                line: line
            )
        }
        if let first = sorted.first, let last = sorted.last {
            XCTAssertGreaterThanOrEqual(first.frame.minX, 0, file: file, line: line)
            if first.frame.width > 0 {
                XCTAssertLessThanOrEqual(
                    last.frame.maxX,
                    availableWidth,
                    "工具列超出右界：maxX=\(last.frame.maxX) > availableWidth=\(availableWidth) (level=\(result.barLevel))",
                    file: file,
                    line: line
                )
            }
        }
    }

    func testCollapseLevelsAcrossScalesAndFonts() {
        let fontNames: [String?] = ["", "Sarasa-Term-TC-Regular"]
        let scales: [CGFloat] = [1.0, 1.55]

        for fontName in fontNames {
            for scale in scales {
                var seenLevels: Set<Int> = []
                var prevLevel = 0
                // 從寬掃到窄：確認 barLevel 單調遞增（0→1→2→3）、每一寬度皆無重疊無超界
                for width in stride(from: CGFloat(1500), through: CGFloat(240), by: -20) {
                    let input = makeInput(width: width, scale: scale, fontName: fontName)
                    let res = CodeLabView.computeToolbarLayout(input)
                    seenLevels.insert(res.barLevel)
                    XCTAssertGreaterThanOrEqual(
                        res.barLevel,
                        prevLevel,
                        "寬度變窄時 barLevel 不應倒退：scale=\(scale), font=\(fontName ?? "sys"), w=\(width), prev=\(prevLevel), cur=\(res.barLevel)"
                    )
                    prevLevel = res.barLevel
                    assertNoOverlapAndRightmost(res, availableWidth: width)

                    // 驗證各級可見項目與圖示模式
                    XCTAssertEqual(res.iconOnly, res.barLevel >= 1)
                    XCTAssertNotNil(res.item(.file))
                    XCTAssertNotNil(res.item(.run))
                    XCTAssertNotNil(res.item(.check))
                    XCTAssertEqual(res.item(.mode) != nil, res.barLevel < 2)
                    XCTAssertEqual(res.item(.more) != nil, res.barLevel >= 2)
                    XCTAssertEqual(res.item(.input) != nil, res.barLevel < 3)
                    XCTAssertEqual(res.item(.ref) != nil, res.barLevel < 3)
                }
                XCTAssertEqual(
                    seenLevels,
                    [0, 1, 2, 3],
                    "從 1500 縮到 240 應完整經過 0/1/2/3 四級（scale=\(scale), font=\(fontName ?? "sys")，實際=\(seenLevels.sorted())）"
                )
            }
        }
    }

    func testThresholdsScaleDynamicallyWithScaleAndTextLength() {
        func minWidthForLevel0(scale: CGFloat, fontName: String?, inputTitle: String = "輸入資料：打字") -> CGFloat {
            for w in stride(from: CGFloat(400), through: CGFloat(1600), by: 5) {
                let res = CodeLabView.computeToolbarLayout(makeInput(width: w, scale: scale, fontName: fontName, inputTitle: inputTitle))
                if res.barLevel == 0 { return w }
            }
            return 9999
        }

        let w10Sys = minWidthForLevel0(scale: 1.0, fontName: "")
        let w155Sys = minWidthForLevel0(scale: 1.55, fontName: "")
        let w10Sarasa = minWidthForLevel0(scale: 1.0, fontName: "Sarasa-Term-TC-Regular")
        let w155Sarasa = minWidthForLevel0(scale: 1.55, fontName: "Sarasa-Term-TC-Regular")
        let w155LongInput = minWidthForLevel0(scale: 1.55, fontName: "Sarasa-Term-TC-Regular", inputTitle: "輸入資料：contest_testcase_01.in")

        XCTAssertGreaterThan(w155Sys, w10Sys + 150, "uiScale 1.55 門檻必須明顯高於 1.0（非寫死像素）")
        XCTAssertGreaterThan(w155Sarasa, w10Sarasa + 150, "Sarasa 1.55 門檻必須明顯高於 1.0")
        XCTAssertGreaterThan(w155LongInput, w155Sarasa, "輸入檔名較長時，level 0 門檻應隨實際字串寬度上升")
    }

    func testAppKitControlsDoNotTruncateAtScale10And155WithSarasa() {
        let fontNames: [String?] = ["", "Sarasa-Term-TC-Regular"]
        let scales: [CGFloat] = [1.0, 1.55]

        for fontName in fontNames {
            for scale in scales {
                let font = CodeLabView.toolbarFont(scale: scale, fontName: fontName)
                // 同時驗證 level 0（全文字）與 level 1（去文字留圖示）
                let fullRes = CodeLabView.computeToolbarLayout(makeInput(width: 1500, scale: scale, fontName: fontName))
                XCTAssertEqual(fullRes.barLevel, 0)

                // 1) 實心執行鈕（isBordered = false）
                let runBtn = NSButton()
                runBtn.isBordered = false
                runBtn.image = CodeLabView.symbolImage("play.fill", size: 12.5 * scale, weight: .semibold)
                runBtn.imagePosition = .imageLeading
                runBtn.attributedTitle = NSAttributedString(string: "執行 F10", attributes: [.font: font, .foregroundColor: NSColor.white])
                XCTAssertEqual(runBtn.title, "執行 F10")
                let runIntrinsic = runBtn.intrinsicContentSize
                let runFrame = fullRes.item(.run)!.frame
                XCTAssertGreaterThanOrEqual(runFrame.width, runIntrinsic.width, "runButton 截字：scale=\(scale), font=\(fontName ?? "sys"), frameW=\(runFrame.width) < intrinsicW=\(runIntrinsic.width)")
                XCTAssertGreaterThanOrEqual(runFrame.height, runIntrinsic.height, "runButton 垂直裁切：scale=\(scale), frameH=\(runFrame.height) < intrinsicH=\(runIntrinsic.height)")

                // 2) 次要按鈕（檢查 F9）
                let checkBtn = NSButton()
                checkBtn.bezelStyle = .inline
                checkBtn.font = font
                checkBtn.title = "檢查 F9"
                checkBtn.image = CodeLabView.symbolImage("checkmark.circle", size: 12.5 * scale)
                checkBtn.imagePosition = .imageLeading
                let checkIntrinsic = checkBtn.intrinsicContentSize
                let checkFrame = fullRes.item(.check)!.frame
                XCTAssertGreaterThanOrEqual(checkFrame.width, checkIntrinsic.width, "checkButton 截字：scale=\(scale), font=\(fontName ?? "sys"), frameW=\(checkFrame.width) < intrinsicW=\(checkIntrinsic.width)")
                XCTAssertGreaterThanOrEqual(checkFrame.height, checkIntrinsic.height, "checkButton 垂直裁切：scale=\(scale)")

                // 3) 三個 pullsDown 下拉選單（輸入資料／對照範例／版面）
                let popupSpecs: [(CodeLabView.ToolbarControlID, String, String)] = [
                    (.input, "輸入資料：打字", "keyboard"),
                    (.ref, "對照範例", "arrow.left.arrow.right"),
                    (.mode, "版面", "square.on.square"),
                ]
                for (id, title, sym) in popupSpecs {
                    let pop = NSPopUpButton(frame: .zero, pullsDown: true)
                    pop.bezelStyle = .inline
                    pop.font = font
                    pop.imagePosition = .imageLeading
                    pop.addItem(withTitle: title)
                    pop.item(at: 0)?.image = CodeLabView.symbolImage(sym, size: 12.5 * scale)
                    pop.addItem(withTitle: "選項")
                    let intrinsic = pop.intrinsicContentSize
                    let frame = fullRes.item(id)!.frame
                    XCTAssertGreaterThanOrEqual(
                        frame.width,
                        intrinsic.width,
                        "\(id) 截字：scale=\(scale), font=\(fontName ?? "sys"), frameW=\(frame.width) < intrinsicW=\(intrinsic.width)"
                    )
                    XCTAssertGreaterThanOrEqual(
                        frame.height,
                        intrinsic.height,
                        "\(id) 垂直裁切：scale=\(scale), font=\(fontName ?? "sys"), frameH=\(frame.height) < intrinsicH=\(intrinsic.height)"
                    )
                }

                // 4) Icon-only level 1 也不裁切圖示
                var iconRes: CodeLabView.ToolbarLayoutResult?
                for w in stride(from: CGFloat(1400), through: CGFloat(300), by: -10) {
                    let r = CodeLabView.computeToolbarLayout(makeInput(width: w, scale: scale, fontName: fontName))
                    if r.barLevel == 1 { iconRes = r; break }
                }
                let lvl1 = try! XCTUnwrap(iconRes, "應能進入 level 1（scale=\(scale), font=\(fontName ?? "sys")）")
                for (id, _, sym) in popupSpecs {
                    let pop = NSPopUpButton(frame: .zero, pullsDown: true)
                    pop.bezelStyle = .inline
                    pop.font = font
                    pop.imagePosition = .imageOnly
                    pop.addItem(withTitle: "")
                    pop.item(at: 0)?.image = CodeLabView.symbolImage(sym, size: 12.5 * scale)
                    pop.addItem(withTitle: "選項")
                    let intrinsic = pop.intrinsicContentSize
                    let frame = lvl1.item(id)!.frame
                    XCTAssertGreaterThanOrEqual(
                        frame.width,
                        intrinsic.width,
                        "\(id) iconOnly 寬度不足：scale=\(scale), frameW=\(frame.width) < intrinsicW=\(intrinsic.width)"
                    )
                }
            }
        }
    }

    func testAllToolbarSymbolsLoad() {
        let symbols = [
            "play.fill", "stop.fill", "checkmark.circle", "keyboard", "doc.text",
            "arrow.left.arrow.right", "square.on.square", "doc.badge.plus",
            "ellipsis.circle", "chevron.backward", "questionmark.bubble",
        ]
        for s in symbols {
            XCTAssertNotNil(CodeLabView.symbolImage(s, size: 13), "SF Symbol 無法載入：\(s)")
        }
    }

    func testShowBackAndShowAskNeverOverlap() {
        for scale in [CGFloat(1.0), CGFloat(1.55)] {
            for w in stride(from: CGFloat(1600), through: CGFloat(240), by: -40) {
                let res = CodeLabView.computeToolbarLayout(
                    makeInput(width: w, scale: scale, fontName: "Sarasa-Term-TC-Regular", runTitle: "停止", showBack: true, showAsk: true)
                )
                assertNoOverlapAndRightmost(res, availableWidth: w)
                let fileItem = try! XCTUnwrap(res.item(.file))
                XCTAssertGreaterThanOrEqual(fileItem.frame.width, CodeLabView.minToolbarFileWidth)
                XCTAssertEqual(res.item(.back) != nil, res.barLevel < 3)
                XCTAssertEqual(res.item(.ask) != nil, res.barLevel < 3)
            }
        }
    }

    func testToolbarReportJSONIsStructuredAndSingleLine() {
        let report = CodeLabView.ToolbarReport(
            width: 900,
            scale: 1.55,
            font: "Sarasa-Term-TC-Regular",
            barLevel: 2,
            iconOnly: true,
            runState: CodeLabView.ToolbarReportRunState(
                running: false,
                title: "",
                fullTitle: "執行 F10",
                solidColor: "green",
                layerBackgroundColor: "#1F8F42"
            ),
            refBorderActive: false,
            hasOverlap: false,
            hasOverflow: false,
            rightmostId: "codelab.more",
            controls: [
                CodeLabView.ToolbarReportControl(
                    id: "codelab.file",
                    hidden: false,
                    title: "main.cpp",
                    frame: ["x": 8, "y": 6, "w": 252, "h": 40]
                )
            ],
            filePopupItems: ["main.cpp", "---", "新檔案…"],
            moreMenuItems: [
                CodeLabView.ToolbarReportMenuItem(
                    title: "版面",
                    checked: false,
                    items: [
                        CodeLabView.ToolbarReportMenuItem(title: "上下分", checked: true, items: nil)
                    ]
                )
            ],
            modeTitle: "上下分",
            showBack: false,
            showAsk: false
        )

        let json = CodeLabView.toolbarReportJSON(report)
        XCTAssertFalse(json.contains("\n"))
        let data = try! XCTUnwrap(json.data(using: .utf8))
        let decoded = try! XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(decoded["width"] as? Double, 900)
        XCTAssertEqual(decoded["barLevel"] as? Int, 2)
        XCTAssertEqual(decoded["rightmostId"] as? String, "codelab.more")
        XCTAssertEqual(decoded["modeTitle"] as? String, "上下分")
        let fileItems = try! XCTUnwrap(decoded["filePopupItems"] as? [String])
        XCTAssertTrue(fileItems.contains("新檔案…"))
        let runState = try! XCTUnwrap(decoded["runState"] as? [String: Any])
        XCTAssertEqual(runState["solidColor"] as? String, "green")
        XCTAssertEqual(runState["layerBackgroundColor"] as? String, "#1F8F42")
    }

    func testDescribeLayerColorClassifiesRealCGColors() {
        let idleDark = NSColor(srgbRed: 0.14, green: 0.56, blue: 0.27, alpha: 1).cgColor
        let idleLight = NSColor(srgbRed: 0.12, green: 0.56, blue: 0.26, alpha: 1).cgColor
        let runningDark = NSColor(srgbRed: 0.82, green: 0.22, blue: 0.22, alpha: 1).cgColor
        let runningLight = NSColor(srgbRed: 0.84, green: 0.20, blue: 0.18, alpha: 1).cgColor
        let clear = NSColor.clear.cgColor
        let gray = NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1).cgColor

        XCTAssertEqual(CodeLabView.describeLayerColor(idleDark).name, "green")
        XCTAssertEqual(CodeLabView.describeLayerColor(idleLight).name, "green")
        XCTAssertEqual(CodeLabView.describeLayerColor(runningDark).name, "red")
        XCTAssertEqual(CodeLabView.describeLayerColor(runningLight).name, "red")
        XCTAssertEqual(CodeLabView.describeLayerColor(nil).name, "none")
        XCTAssertEqual(CodeLabView.describeLayerColor(clear).name, "none")
        XCTAssertEqual(CodeLabView.describeLayerColor(gray).name, "other")
    }

    func testSarasaFontIsInstalledForToolbarTests() throws {
        let fontName = "Sarasa-Term-TC-Regular"
        try XCTSkipIf(
            NSFont(name: fontName, size: 12) == nil,
            "測試機未安裝 \(fontName) 字型，略過 Sarasa 字型存在性斷言（需安裝 Sarasa Gothic 才能驗證 1.55＋Sarasa 實際字寬）"
        )
        XCTAssertNotNil(NSFont(name: fontName, size: 12))
    }

    func testFullMatrixNoOverflowMinimumFileWidthAndMonotonicLevel() {
        let minFileWidth = CodeLabView.minToolbarFileWidth
        let fontNames: [String?] = ["", "Sarasa-Term-TC-Regular"]
        let scales: [CGFloat] = [1.0, 1.55]
        let bools = [false, true]

        for fontName in fontNames {
            for scale in scales {
                for showBack in bools {
                    for showAsk in bools {
                        for running in bools {
                            let runTitle = running ? "停止" : "執行 F10"
                            var prevLevel = 0
                            for w in stride(from: CGFloat(1600), through: CGFloat(240), by: -20) {
                                let res = CodeLabView.computeToolbarLayout(
                                    makeInput(
                                        width: w,
                                        scale: scale,
                                        fontName: fontName,
                                        runTitle: runTitle,
                                        showBack: showBack,
                                        showAsk: showAsk
                                    )
                                )
                                let ctx = "w=\(Int(w)), scale=\(scale), font=\(fontName ?? "sys"), back=\(showBack), ask=\(showAsk), running=\(running), level=\(res.barLevel)"
                                XCTAssertGreaterThanOrEqual(res.barLevel, prevLevel, "級別隨變窄應單調不減（\(ctx), prev=\(prevLevel)）")
                                prevLevel = res.barLevel

                                let sorted = res.items.sorted { $0.frame.minX < $1.frame.minX }
                                XCTAssertEqual(sorted.first?.id, .file, "檔案下拉應在最左（\(ctx)）")
                                let fileItem = try! XCTUnwrap(res.item(.file))
                                XCTAssertGreaterThanOrEqual(fileItem.frame.width, minFileWidth, "檔案下拉寬度不足最小可用值 \(minFileWidth)：實際=\(fileItem.frame.width)（\(ctx)）")

                                for i in 0..<(sorted.count - 1) {
                                    XCTAssertLessThanOrEqual(sorted[i].frame.maxX, sorted[i + 1].frame.minX, "控制項重疊：\(sorted[i].id) 與 \(sorted[i + 1].id)（\(ctx)）")
                                }
                                if let first = sorted.first, let last = sorted.last {
                                    XCTAssertGreaterThanOrEqual(first.frame.minX, 0, "超出左界（\(ctx)）")
                                    XCTAssertLessThanOrEqual(last.frame.maxX, w, "超出右界：maxX=\(last.frame.maxX) > \(w)（\(ctx)）")
                                }
                                if res.barLevel >= 2 {
                                    let more = try! XCTUnwrap(res.item(.more), "level>=2 應顯示「⋯」（\(ctx)）")
                                    XCTAssertGreaterThan(more.frame.width, 0, "「⋯」寬度應 > 0（\(ctx)）")
                                    XCTAssertLessThanOrEqual(more.frame.maxX, w, "「⋯」超出右界（\(ctx)）")
                                }
                                // level 3 時 back/ask/input/ref 皆收進「⋯」選單；level < 3 時依狀態留在主列
                                XCTAssertEqual(res.item(.back) != nil, showBack && res.barLevel < 3, "back 顯示狀態不符（\(ctx)）")
                                XCTAssertEqual(res.item(.ask) != nil, showAsk && res.barLevel < 3, "ask 顯示狀態不符（\(ctx)）")
                                XCTAssertEqual(res.item(.input) != nil, res.barLevel < 3, "input 顯示狀態不符（\(ctx)）")
                                XCTAssertEqual(res.item(.ref) != nil, res.barLevel < 3, "ref 顯示狀態不符（\(ctx)）")
                            }
                        }
                    }
                }
            }
        }
    }

    @objc private func dummyMenuAction(_ sender: Any?) {}

    func testMoreMenuDisabledWithoutFileAndInPlaceRefresh() throws {
        let font = CodeLabView.toolbarFont(scale: 1.0, fontName: "")
        let menu = NSMenu()

        // 1) file == nil（hasFile = false）、level == 3：「輸入資料」應禁用且無子選單，menu.update() 後仍保持禁用
        let noFileState = CodeLabView.MoreMenuState(
            level: 3,
            mode: .below,
            showingRun: false,
            canAskAI: false,
            hasFile: false,
            refEnabled: true,
            scale: 1.0,
            font: font,
            backToolTip: nil,
            askToolTip: nil
        )
        let disabledClose = NSMenuItem(title: "關閉對照", action: #selector(dummyMenuAction(_:)), keyEquivalent: "")
        disabledClose.target = self
        disabledClose.isEnabled = false

        CodeLabView.populateMoreMenu(
            menu,
            state: noFileState,
            target: nil,
            inputItems: {
                XCTFail("file == nil 時不應建立輸入資料子選單")
                return []
            },
            refItems: { [disabledClose] }
        )
        menu.update()

        XCTAssertFalse(menu.autoenablesItems, "moreMenu 應關閉 autoenablesItems 以保留手動禁用狀態")
        let inputItemNoFile = try XCTUnwrap(menu.items.first { $0.title == L("輸入資料") })
        XCTAssertFalse(inputItemNoFile.isEnabled, "file == nil 時「⋯」裡的「輸入資料」應與主列 inputPopup 同樣禁用")
        XCTAssertNil(inputItemNoFile.submenu, "file == nil 時「輸入資料」不應附空子選單")

        let refItemNoFile = try XCTUnwrap(menu.items.first { $0.title == L("對照範例") })
        XCTAssertTrue(refItemNoFile.isEnabled, "對照範例與主列 refPopup 條件一致，file == nil 時保持可用")
        let refSubNoFile = try XCTUnwrap(refItemNoFile.submenu)
        XCTAssertFalse(refSubNoFile.autoenablesItems)
        refSubNoFile.update()
        XCTAssertFalse(refSubNoFile.items[0].isEnabled, "對照子選單裡的禁用項目經 update() 後應保持禁用")

        // 2) file != nil（hasFile = true）原地重填同一份 NSMenu（模擬 menuNeedsUpdate 外部增刪檔案後強制重建）
        let withFileState = CodeLabView.MoreMenuState(
            level: 3,
            mode: .swap,
            showingRun: true,
            canAskAI: true,
            hasFile: true,
            refEnabled: true,
            scale: 1.0,
            font: font,
            backToolTip: "返回",
            askToolTip: "問 AI"
        )
        let makeItem: (String, Bool) -> NSMenuItem = { title, enabled in
            let item = NSMenuItem(title: title, action: #selector(CodeLabToolbarTests.dummyMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            return item
        }
        CodeLabView.populateMoreMenu(
            menu,
            state: withFileState,
            target: nil,
            inputItems: { [makeItem("自己打字", true), makeItem("用 sample.in 當輸入", true)] },
            refItems: { [makeItem("關閉對照", false), makeItem("example2.cpp", true)] }
        )
        menu.update()

        let inputItemWithFile = try XCTUnwrap(menu.items.first { $0.title == L("輸入資料") })
        XCTAssertTrue(inputItemWithFile.isEnabled, "file != nil 時「輸入資料」應啟用")
        let inputSub = try XCTUnwrap(inputItemWithFile.submenu)
        XCTAssertFalse(inputSub.autoenablesItems)
        XCTAssertEqual(inputSub.items.map(\.title), ["自己打字", "用 sample.in 當輸入"])

        let refSubWithFile = try XCTUnwrap(menu.items.first { $0.title == L("對照範例") }?.submenu)
        refSubWithFile.update()
        XCTAssertEqual(refSubWithFile.items.map(\.title), ["關閉對照", "example2.cpp"])
        XCTAssertFalse(refSubWithFile.items[0].isEnabled)

        let layoutSub = try XCTUnwrap(menu.items.first { $0.title == L("版面") }?.submenu)
        XCTAssertEqual(layoutSub.items.count, CodeLabView.Mode.allCases.count)
        let checkedModes = layoutSub.items.filter { $0.state == .on }.map(\.title)
        XCTAssertEqual(checkedModes, [CodeLabView.Mode.swap.title])
    }
}
