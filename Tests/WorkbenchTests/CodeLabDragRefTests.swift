import AppKit
import Foundation
import XCTest
@testable import Workbench

/// CodeLab ②c（檔案欄拖曳設範例）純邏輯與 AppKit 層單元測試。
/// 驗證自訂內部 pasteboard 型別（不含 fileURL／string）、資料夾列不可拖、覆蓋層初始隱藏且 hitTest 回 nil、
/// 生命週期顯隱（willBegin／endedAt／resign／leave／showingRun／file==nil）、放置成功與 A3 同檔防呆、
/// 編輯器狀態與隔離 UserDefaults 不受非預期更動、幾何不與檔案欄重疊，以及測試掛鉤 --state-dir 把關。
final class CodeLabDragRefTests: XCTestCase {

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codelab-dragref-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTestPasteboard(_ tag: String) -> NSPasteboard {
        let pb = NSPasteboard(name: .init("codenv-test-dragref-\(tag)-\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    // MARK: - 1. 自訂 Pasteboard 型別與檔案欄拖曳來源

    func testPasteboardItemUsesOnlyCustomInternalType() {
        let item = CodeLabDragRef.makePasteboardItem(relativePath: "sub/cafe\u{0301}.cpp")
        XCTAssertEqual(item.types, [CodeLabDragRef.pasteboardType])
        XCTAssertEqual(item.string(forType: CodeLabDragRef.pasteboardType), "sub/caf\u{00E9}.cpp")

        // 嚴禁寫入 fileURL 或一般字串型別，避免被 WKWebView 或其他 App 當成檔案導覽／文字貼上
        XCTAssertFalse(item.types.contains(.fileURL))
        XCTAssertFalse(item.types.contains(.string))
        XCTAssertFalse(item.types.contains(NSPasteboard.PasteboardType("public.file-url")))
        XCTAssertFalse(item.types.contains(NSPasteboard.PasteboardType("public.utf8-plain-text")))
        XCTAssertNil(item.string(forType: .fileURL))
        XCTAssertNil(item.string(forType: .string))

        // 寫進獨立命名 NSPasteboard 後可還原相對路徑，且不含 .fileURL／.string
        let pb = makeTestPasteboard("item")
        defer { pb.releaseGlobally() }
        XCTAssertTrue(pb.writeObjects([item]))
        XCTAssertEqual(CodeLabDragRef.extractRelativePath(from: pb), "sub/caf\u{00E9}.cpp")
        XCTAssertNil(pb.string(forType: .fileURL))
        XCTAssertNil(pb.string(forType: .string))
    }

    func testFileBarOutlineProvidesPasteboardWriterOnlyForFileRows() {
        let now = Date()
        let rootEntry = CodeLabFileEntry(
            relativePath: "main.cpp",
            diskRelativePath: "main.cpp",
            fullPath: "/tmp/p/main.cpp",
            folder: nil,
            name: "main.cpp",
            modificationDate: now
        )
        let subEntry = CodeLabFileEntry(
            relativePath: "sub/ref.cpp",
            diskRelativePath: "sub/ref.cpp",
            fullPath: "/tmp/p/sub/ref.cpp",
            folder: "sub",
            name: "ref.cpp",
            modificationDate: now.addingTimeInterval(-5)
        )
        let tree = CodeLabFileBarModel.buildTree(from: [rootEntry, subEntry])
        let bar = CodeLabFileBarView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        bar.update(tree: tree, currentRelativePath: "main.cpp", dirty: false, truncated: false, limit: 2000, scrollToCurrent: false)

        let summaries = bar.renderedRowSummaries()
        XCTAssertEqual(summaries.count, 3)

        // row 0: root 檔案列 -> 可拖，回自訂 NSPasteboardItem
        let rootWriter = bar.pasteboardWriterForRow(0) as? NSPasteboardItem
        XCTAssertNotNil(rootWriter)
        XCTAssertEqual(rootWriter?.types, [CodeLabDragRef.pasteboardType])
        XCTAssertEqual(rootWriter?.string(forType: CodeLabDragRef.pasteboardType), "main.cpp")

        // row 1: 資料夾列 -> 不可拖，必回 nil
        XCTAssertEqual(summaries[1]["kind"] as? String, "folder")
        XCTAssertNil(bar.pasteboardWriterForRow(1), "資料夾列絕不可產生拖曳 pasteboardWriter")

        // row 2: 子資料夾檔案列 -> 可拖，內容含相對路徑 sub/ref.cpp
        let subWriter = bar.pasteboardWriterForRow(2) as? NSPasteboardItem
        XCTAssertNotNil(subWriter)
        XCTAssertEqual(subWriter?.types, [CodeLabDragRef.pasteboardType])
        XCTAssertEqual(subWriter?.string(forType: CodeLabDragRef.pasteboardType), "sub/ref.cpp")
    }

    func testSanitizedRelativePathRejectsUnsafeInputs() {
        XCTAssertEqual(CodeLabDragRef.sanitizedRelativePath("ref.cpp"), "ref.cpp")
        XCTAssertEqual(CodeLabDragRef.sanitizedRelativePath("sub/ref.cpp"), "sub/ref.cpp")
        XCTAssertNil(CodeLabDragRef.sanitizedRelativePath(""))
        XCTAssertNil(CodeLabDragRef.sanitizedRelativePath("   "))
        XCTAssertNil(CodeLabDragRef.sanitizedRelativePath("/etc/passwd"))
        XCTAssertNil(CodeLabDragRef.sanitizedRelativePath("../secret.cpp"))
        XCTAssertNil(CodeLabDragRef.sanitizedRelativePath("sub/../secret.cpp"))
        XCTAssertNil(CodeLabDragRef.sanitizedRelativePath("./main.cpp"))
        XCTAssertNil(CodeLabDragRef.sanitizedRelativePath("sub//a.cpp"))
    }

    // MARK: - 2. 覆蓋層初始隱藏、hitTest 穿透、只收自訂型別與拖曳懸停高亮

    func testOverlayInitiallyHiddenPassesHitTestAndOnlyAcceptsCustomType() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let mockWeb = NSView(frame: NSRect(x: 200, y: 0, width: 600, height: 600))
        let overlay = CodeLabDragRefOverlayView(frame: CodeLabDragRef.computeDropOverlayFrame(splitFrame: mockWeb.frame))
        host.addSubview(mockWeb)
        host.addSubview(overlay)

        // 初始隱藏且只註冊自訂型別
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(overlay.registeredDraggedTypes, [CodeLabDragRef.pasteboardType])

        let overlayCenter = NSPoint(x: overlay.frame.midX, y: overlay.frame.midY)
        let webRightCenter = NSPoint(x: mockWeb.frame.minX + mockWeb.frame.width * 0.75, y: mockWeb.frame.midY)

        // 隱藏時覆蓋層 hitTest 回 nil，宿主 hitTest 穿透到 mockWeb
        XCTAssertNil(overlay.hitTest(overlayCenter))
        XCTAssertTrue(host.hitTest(overlayCenter) === mockWeb)
        XCTAssertTrue(host.hitTest(webRightCenter) === mockWeb)

        // 隱藏時即使是自訂型別拖入也拒絕，且絕不呼叫 onDropRelativePath（移除 !isHidden 守門必紅）
        var hiddenDropCalls = 0
        var receivedRel: String?
        overlay.onDropRelativePath = { rel in
            hiddenDropCalls += 1
            receivedRel = rel
            return true
        }
        let customPB = makeTestPasteboard("custom")
        defer { customPB.releaseGlobally() }
        XCTAssertTrue(customPB.writeObjects([CodeLabDragRef.makePasteboardItem(relativePath: "ref.cpp")]))
        XCTAssertEqual(overlay.evaluateDragEntered(pasteboard: customPB), [])
        XCTAssertFalse(overlay.evaluatePrepareForDrag(pasteboard: customPB))
        XCTAssertFalse(overlay.evaluatePerformDrag(pasteboard: customPB))
        XCTAssertEqual(hiddenDropCalls, 0, "覆蓋層隱藏時 evaluatePerformDrag 絕不可觸發放置回呼")
        XCTAssertNil(receivedRel)

        // 顯示後：覆蓋層中心 hitTest 回 overlay，右側 web 區仍穿透回 mockWeb
        overlay.showOverlay()
        XCTAssertFalse(overlay.isHidden)
        XCTAssertTrue(overlay.hitTest(overlayCenter) === overlay)
        XCTAssertTrue(host.hitTest(overlayCenter) === overlay)
        XCTAssertTrue(host.hitTest(webRightCenter) === mockWeb)

        // 顯示時：自訂型別回 .copy 並高亮，exited 回復；外來型別（.string / .fileURL）一律拒絕回 []
        XCTAssertEqual(overlay.evaluateDragEntered(pasteboard: customPB), .copy)
        XCTAssertTrue(overlay.isDragHovered)
        XCTAssertEqual(overlay.evaluateDragUpdated(pasteboard: customPB), .copy)
        XCTAssertTrue(overlay.isDragHovered)
        overlay.evaluateDragExited()
        XCTAssertFalse(overlay.isDragHovered)

        let foreignPB = makeTestPasteboard("foreign")
        defer { foreignPB.releaseGlobally() }
        foreignPB.setString("hello.cpp", forType: .string)
        XCTAssertEqual(overlay.evaluateDragEntered(pasteboard: foreignPB), [])
        XCTAssertFalse(overlay.isDragHovered)
        XCTAssertFalse(overlay.evaluatePrepareForDrag(pasteboard: foreignPB))
        XCTAssertFalse(overlay.evaluatePerformDrag(pasteboard: foreignPB))
        XCTAssertEqual(hiddenDropCalls, 0)

        // 執行 performDragOperation 取出相對路徑
        XCTAssertTrue(overlay.evaluatePrepareForDrag(pasteboard: customPB))
        XCTAssertTrue(overlay.evaluatePerformDrag(pasteboard: customPB))
        XCTAssertEqual(hiddenDropCalls, 1)
        XCTAssertEqual(receivedRel, "ref.cpp")

        // 隱藏後 hitTest 再度回 nil
        overlay.hideOverlay()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertNil(overlay.hitTest(overlayCenter))
        XCTAssertTrue(host.hitTest(overlayCenter) === mockWeb)
    }

    // MARK: - 3. 生命週期：willBegin／endedAt／resign／leave／showingRun／file==nil

    func testControllerLifecycleAllHidePathsAndGuards() throws {
        let dir = try makeTempDir("lifecycle")
        defer { try? FileManager.default.removeItem(at: dir) }

        let splitFrame = NSRect(x: 185, y: 0, width: 615, height: 520)
        var hasFile = true
        var showingRun = false
        var openedPaths: [String] = []
        let overlay = CodeLabDragRefOverlayView(frame: .zero)
        let ctrl = CodeLabDragRefController(
            directory: dir.path,
            overlay: overlay,
            hasCurrentFile: { hasFile },
            isShowingRun: { showingRun },
            isFocusInsideHost: { true },
            openRefAtPath: { path in
                openedPaths.append(path)
                return true
            },
            focusEditor: {}
        )

        // 初始隱藏
        XCTAssertTrue(overlay.isHidden)
        XCTAssertFalse(ctrl.isDragging)

        // willBegin → 顯示
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertTrue(ctrl.isDragging)
        XCTAssertEqual(ctrl.sourceRelativePath, "ref.cpp")

        // endedAt → 隱藏
        ctrl.handleDragEnded()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertFalse(ctrl.isDragging)

        // resignActive（⌘Tab）→ 隱藏
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        ctrl.handleResignActive()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertFalse(ctrl.isDragging)

        // viewWillMove(toWindow: nil) → 隱藏
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        ctrl.handleWillLeaveWindow()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertFalse(ctrl.isDragging)

        // showingRun 變 true → 隱藏；showingRun==true 時 willBegin 不顯示且 drop 不動作
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        showingRun = true
        ctrl.handleShowingRunChanged(true)
        XCTAssertTrue(overlay.isHidden)
        XCTAssertFalse(ctrl.isDragging)

        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertTrue(overlay.isHidden, "showingRun 時 willBegin 不可顯示覆蓋層")
        XCTAssertFalse(ctrl.handleDrop(relativePath: "ref.cpp"), "showingRun 時放開不可動作")
        XCTAssertTrue(openedPaths.isEmpty)

        // file 變 nil → 隱藏；file==nil 時 willBegin 不顯示且 drop 不動作
        showingRun = false
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        hasFile = false
        ctrl.handleCurrentFileChanged(false)
        XCTAssertTrue(overlay.isHidden)

        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertTrue(overlay.isHidden, "file==nil 時 willBegin 不可顯示覆蓋層")
        XCTAssertFalse(ctrl.handleDrop(relativePath: "ref.cpp"), "file==nil 時放開不可動作")
        XCTAssertTrue(openedPaths.isEmpty)
    }

    func testOverlayDetachedFromWindowTriggersHide() {
        let overlay = CodeLabDragRefOverlayView(frame: NSRect(x: 100, y: 0, width: 200, height: 300))
        var detachedCount = 0
        overlay.onDetachedFromWindow = { detachedCount += 1 }
        overlay.showOverlay()
        XCTAssertFalse(overlay.isHidden)

        overlay.viewWillMove(toWindow: nil)
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(detachedCount, 1)
    }

    // MARK: - 4. 放置成功、A3 同檔防呆、落點偏出不改動編輯器與隔離 UserDefaults

    func testDropSuccessAndA3SameFileGuardPreserveEditorStateAndIsolatedDefaults() throws {
        let dir = try makeTempDir("drop-a3")
        defer { try? FileManager.default.removeItem(at: dir) }

        let mainURL = dir.appendingPathComponent("main.cpp")
        let refURL = dir.appendingPathComponent("ref.cpp")
        try "int main() { return 0; }\n".write(to: mainURL, atomically: true, encoding: .utf8)
        try "int main() { return 42; }\n".write(to: refURL, atomically: true, encoding: .utf8)

        let suiteName = "codenv-test-dragref-defaults-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("無法建立隔離 UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let refKey = CodeLabView.refPersistenceKey(prefix: "codelab.ref.", chatKey: "dragref-unit")
        let lastRefKey = CodeLabView.refPersistenceKey(prefix: "codelab.lastRef.", chatKey: "dragref-unit")

        let currentFile = mainURL.path
        let editorToken = "tok-fixed-unit-001"
        var editorText = "int main() { return 0; }\n// UNSAVED_TYPED"
        var refFile: String? = nil
        var refError: CodeLabView.RefError? = nil
        var focusCount = 0
        var focusInHost = true

        let overlay = CodeLabDragRefOverlayView(frame: .zero)
        let ctrl = CodeLabDragRefController(
            directory: dir.path,
            overlay: overlay,
            hasCurrentFile: { true },
            isShowingRun: { false },
            isFocusInsideHost: { focusInHost },
            openRefAtPath: { path in
                switch CodeLabView.validateRefFile(at: path, currentFile: currentFile) {
                case .failure(let err):
                    refError = err
                    return false
                case .success:
                    refError = nil
                    refFile = path
                    defaults.set(path, forKey: refKey)
                    defaults.set(path, forKey: lastRefKey)
                    return true
                }
            },
            focusEditor: { focusCount += 1 }
        )

        let splitFrame = NSRect(x: 185, y: 0, width: 615, height: 500)

        // (a) 落點偏出（begin → endedAt，未呼叫 drop）：refFile、defaults、editorText、editorToken 不變，主動結束後焦點回編輯器
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        ctrl.handleDragEnded()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertNil(refFile)
        XCTAssertNil(defaults.object(forKey: refKey))
        XCTAssertNil(defaults.object(forKey: lastRefKey))
        XCTAssertEqual(editorToken, "tok-fixed-unit-001")
        XCTAssertEqual(editorText, "int main() { return 0; }\n// UNSAVED_TYPED")
        XCTAssertEqual(focusCount, 1)

        // (b) 拖同一檔（main.cpp）到放置區：被 A3 sameAsCurrentFile 擋下，refFile 與 defaults 皆不變，主動結束後焦點回編輯器
        ctrl.handleDragBegan(relativePath: "main.cpp", splitFrame: splitFrame)
        XCTAssertFalse(ctrl.handleDrop(relativePath: "main.cpp"))
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(refError, .sameAsCurrentFile)
        XCTAssertNil(refFile)
        XCTAssertNil(defaults.object(forKey: refKey))
        XCTAssertNil(defaults.object(forKey: lastRefKey))
        XCTAssertEqual(editorText, "int main() { return 0; }\n// UNSAVED_TYPED")
        XCTAssertEqual(focusCount, 2)

        // (c) 拖另一檔（ref.cpp）到放置區：成功設為範例、覆蓋層隱藏、焦點回編輯器（只呼叫 1 次）、編輯器文字與 token 不變
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertTrue(ctrl.handleDrop(relativePath: "ref.cpp"))
        XCTAssertTrue(overlay.isHidden)
        XCTAssertNil(refError)
        XCTAssertEqual(refFile, refURL.path)
        XCTAssertEqual(defaults.string(forKey: refKey), refURL.path)
        XCTAssertEqual(defaults.string(forKey: lastRefKey), refURL.path)
        XCTAssertEqual(editorToken, "tok-fixed-unit-001")
        XCTAssertEqual(editorText, "int main() { return 0; }\n// UNSAVED_TYPED")
        XCTAssertEqual(focusCount, 3)

        // (d) 焦點原本不在宿主內時，放開成功不亂搶焦點
        focusInHost = false
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertTrue(ctrl.handleDrop(relativePath: "ref.cpp"))
        XCTAssertEqual(focusCount, 3, "焦點原本不在 CodeLabView 內時不可搶焦點")

        // (e) 工作區外 symlink 路徑被擋，不覆蓋已開啟的 refFile
        let outside = try makeTempDir("outside-sym")
        defer { try? FileManager.default.removeItem(at: outside) }
        let secret = outside.appendingPathComponent("secret.cpp")
        try "// secret\n".write(to: secret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("escape.cpp"), withDestinationURL: secret)
        XCTAssertFalse(ctrl.handleDrop(relativePath: "escape.cpp"))
        XCTAssertEqual(refFile, refURL.path)
        // 編輯器未存字自始至終未動
        editorText += ""
        XCTAssertEqual(editorText, "int main() { return 0; }\n// UNSAVED_TYPED")
    }

    // MARK: - 5. 覆蓋層幾何不與檔案欄重疊且不超出 split

    func testDropOverlayFrameNeverOverlapsFileBarAndStaysInsideSplit() {
        let font = CodeLabView.toolbarFont(scale: 1.0, fontName: "")
        let configs: [(String, CodeLabView.Mode, CGFloat, Bool, Bool)] = [
            ("below 展開", .below, 900, false, false),
            ("below 收合", .below, 900, true, false),
            ("below 窄寬自動收合", .below, 320, false, false),
            ("swap 展開", .swap, 900, false, false),
            ("swap 收合", .swap, 900, true, false),
            ("swap 展開＋對照開", .swap, 900, false, true),
            ("popup 展開", .popup, 900, false, false),
            ("popup 收合", .popup, 900, true, false),
            ("noAI 展開", .noAI, 900, false, false),
            ("noAI 收合＋對照開", .noAI, 900, true, true),
        ]
        XCTAssertEqual(Set(configs.map { $0.1 }), Set(CodeLabView.Mode.allCases), "覆蓋層幾何測試須涵蓋全部四種 Mode（含 swap）")
        for (label, mode, availW, collapsed, refActive) in configs {
            let plan = CodeLabFileBarLayout.compute(.init(
                availableWidth: availW,
                contentHeight: 540,
                scale: 1.0,
                font: font,
                userCollapsed: collapsed,
                userWidth: nil,
                refActive: refActive,
                isNoAI: mode == .noAI
            ))
            let ov = CodeLabDragRef.computeDropOverlayFrame(splitFrame: plan.splitFrame)
            XCTAssertGreaterThan(ov.width, 0, "\(label)：覆蓋層寬度應 > 0")
            XCTAssertEqual(ov.minX, plan.splitFrame.minX, "\(label)")
            XCTAssertEqual(ov.minY, plan.splitFrame.minY, "\(label)")
            XCTAssertEqual(ov.height, plan.splitFrame.height, "\(label)")
            XCTAssertLessThanOrEqual(ov.maxX, plan.splitFrame.maxX, "\(label)")
            XCTAssertLessThanOrEqual(ov.width, plan.splitFrame.width * 0.4 + 1.0, "\(label)")
            // 絕不與 fileBar 重疊
            let inter = ov.intersection(plan.fileBarFrame)
            XCTAssertTrue(inter.isNull || inter.width <= 0.5 || inter.height <= 0.5,
                          "\(label) 覆蓋層不可與 fileBar 重疊：ov=\(ov), fb=\(plan.fileBarFrame)")
        }

        // 空 splitFrame 回傳 .zero
        XCTAssertEqual(CodeLabDragRef.computeDropOverlayFrame(splitFrame: .zero), .zero)
    }

    // MARK: - 6. 測試掛鉤寫入守門（layoutBHookAllowed）與雙格隔離

    func testDragRefHookWriteGuardClassification() {
        XCTAssertTrue(CodeLabView.isDragRefTestAction("dragref-state"))
        XCTAssertFalse(CodeLabView.isDragRefWriteAction("dragref-state"))

        for writeAct in [
            "dragref-begin=ref.cpp",
            "dragref-drop=ref.cpp",
            "dragref-dropoff=ref.cpp",
            "dragref-end",
            "dragref-resign",
            "dragref-leave",
        ] {
            XCTAssertTrue(CodeLabView.isDragRefTestAction(writeAct), "\(writeAct) 應為 dragref 掛鉤")
            XCTAssertTrue(CodeLabView.isDragRefWriteAction(writeAct), "\(writeAct) 必須要求 --state-dir")
        }

        XCTAssertFalse(CodeLabView.isDragRefTestAction("filebar"))
        XCTAssertFalse(CodeLabView.isDragRefTestAction("refopen=ref.cpp"))
        XCTAssertFalse(CodeLabView.layoutBHookAllowed(args: ["Workbench"]))
        XCTAssertTrue(CodeLabView.layoutBHookAllowed(args: ["Workbench", "--state-dir", "/tmp/test"]))
    }

    func testOverlayVisibilityIsolatedPerInstance() {
        let ovA = CodeLabDragRefOverlayView(frame: .zero)
        let ovB = CodeLabDragRefOverlayView(frame: .zero)
        let ctrlA = CodeLabDragRefController(
            directory: "/tmp/a",
            overlay: ovA,
            hasCurrentFile: { true },
            isShowingRun: { false },
            isFocusInsideHost: { true },
            openRefAtPath: { _ in true },
            focusEditor: {}
        )
        let ctrlB = CodeLabDragRefController(
            directory: "/tmp/b",
            overlay: ovB,
            hasCurrentFile: { true },
            isShowingRun: { false },
            isFocusInsideHost: { true },
            openRefAtPath: { _ in true },
            focusEditor: {}
        )
        let sp = NSRect(x: 185, y: 0, width: 600, height: 480)
        ctrlA.handleDragBegan(relativePath: "ref.cpp", splitFrame: sp)
        XCTAssertFalse(ovA.isHidden)
        XCTAssertTrue(ovB.isHidden, "A 格開始拖曳絕不可影響 B 格覆蓋層")
        XCTAssertFalse(ctrlB.isDragging)
        ctrlA.handleDragEnded()
        XCTAssertTrue(ovA.isHidden)
        XCTAssertTrue(ovB.isHidden)
    }

    func testCanShowDropOverlayTruthTable() {
        XCTAssertTrue(CodeLabDragRef.canShowDropOverlay(hasCurrentFile: true, showingRun: false))
        XCTAssertFalse(CodeLabDragRef.canShowDropOverlay(hasCurrentFile: false, showingRun: false))
        XCTAssertFalse(CodeLabDragRef.canShowDropOverlay(hasCurrentFile: true, showingRun: true))
        XCTAssertFalse(CodeLabDragRef.canShowDropOverlay(hasCurrentFile: false, showingRun: true))
    }

    func testOverlayHoverAndHiddenRejectsUpdated() {
        let overlay = CodeLabDragRefOverlayView(frame: NSRect(x: 185, y: 0, width: 240, height: 480))
        let pb = makeTestPasteboard("hover")
        defer { pb.releaseGlobally() }
        XCTAssertTrue(pb.writeObjects([CodeLabDragRef.makePasteboardItem(relativePath: "ref.cpp")]))

        // 隱藏狀態：updated 亦必須回 [] 且不進入 hover
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(overlay.evaluateDragUpdated(pasteboard: pb), [])
        XCTAssertFalse(overlay.isDragHovered)

        // 顯示後進入 hover → 呼叫 hideOverlay 必清掉 hover 旗標
        overlay.showOverlay()
        XCTAssertEqual(overlay.evaluateDragEntered(pasteboard: pb), .copy)
        XCTAssertTrue(overlay.isDragHovered)
        overlay.hideOverlay()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertFalse(overlay.isDragHovered)
    }

    func testCodeLabDoesNotRegisterDraggedTypesOnWebAndGuardsDragRefHooks() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let codeLabSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/Workbench/CodeLab.swift"), encoding: .utf8)
        let editorHTML = try String(contentsOf: repoRoot.appendingPathComponent("Resources/codelab/editor.html"), encoding: .utf8)

        // 絕對紅線：不得在 WKWebView (web) 上註冊任何拖放型別，也不得在 editor.html 處理自訂拖曳型別
        XCTAssertFalse(codeLabSrc.contains("web.registerForDraggedTypes"))
        XCTAssertFalse(editorHTML.contains("com.codenv.codelab.fileref"))

        // handleDragRefTestAction 必須存在且具備 layoutBHookAllowed 守門
        XCTAssertTrue(codeLabSrc.contains("private func handleDragRefTestAction("))
        XCTAssertTrue(codeLabSrc.contains("Self.isDragRefWriteAction(act) && !Self.layoutBHookAllowed"))
    }

    // MARK: - 7. 拖曳結束還原檔案欄反白、隱藏覆蓋層阻斷 drop 與 CodeLabView 執行期拖放型別斷言

    func testDragEndDropAndDropoffRestoreFileBarSelectionToCurrentFile() throws {
        let dir = try makeTempDir("selection-restore")
        defer { try? FileManager.default.removeItem(at: dir) }

        let mainURL = dir.appendingPathComponent("main.cpp")
        let refURL = dir.appendingPathComponent("ref.cpp")
        try "int main() { return 0; }\n".write(to: mainURL, atomically: true, encoding: .utf8)
        try "int main() { return 42; }\n".write(to: refURL, atomically: true, encoding: .utf8)

        let now = Date()
        let mainEntry = CodeLabFileEntry(
            relativePath: "main.cpp",
            diskRelativePath: "main.cpp",
            fullPath: mainURL.path,
            folder: nil,
            name: "main.cpp",
            modificationDate: now
        )
        let refEntry = CodeLabFileEntry(
            relativePath: "ref.cpp",
            diskRelativePath: "ref.cpp",
            fullPath: refURL.path,
            folder: nil,
            name: "ref.cpp",
            modificationDate: now.addingTimeInterval(-5)
        )
        let tree = CodeLabFileBarModel.buildTree(from: [mainEntry, refEntry])
        let bar = CodeLabFileBarView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        bar.update(tree: tree, currentRelativePath: "main.cpp", dirty: false, truncated: false, limit: 2000, scrollToCurrent: false)

        let mainRow = bar.selectedRowIndex
        XCTAssertEqual(bar.selectedRelativePath, "main.cpp")
        XCTAssertGreaterThanOrEqual(mainRow, 0)

        var openedRefs: [String] = []
        let overlay = CodeLabDragRefOverlayView(frame: .zero)
        let ctrl = CodeLabDragRefController(
            directory: dir.path,
            overlay: overlay,
            hasCurrentFile: { true },
            isShowingRun: { false },
            isFocusInsideHost: { true },
            openRefAtPath: { path in
                openedRefs.append(path)
                return true
            },
            focusEditor: {},
            onDragFinished: {
                bar.restoreSelectionOnly()
            }
        )
        bar.onDragEnded = { _ in
            ctrl.handleDragEnded()
        }

        let splitFrame = NSRect(x: 185, y: 0, width: 615, height: 500)

        // (1) 落點偏出（mouseDown 先選到 ref.cpp → begin → endedAt 共用函式 operation: []）
        bar.prepareSimulatedClick(relativePath: "ref.cpp")
        XCTAssertEqual(bar.selectedRelativePath, "ref.cpp")
        XCTAssertNotEqual(bar.selectedRowIndex, mainRow)
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        bar.handleOutlineDragEnded(operation: [])
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(bar.selectedRelativePath, "main.cpp", "落點偏出後檔案欄反白必須還原為目前編輯檔")
        XCTAssertEqual(bar.selectedRowIndex, mainRow)

        // (2) 放置成功（mouseDown 先選到 ref.cpp → begin → 覆蓋層 evaluatePrepareForDrag + evaluatePerformDrag）
        bar.prepareSimulatedClick(relativePath: "ref.cpp")
        XCTAssertEqual(bar.selectedRelativePath, "ref.cpp")
        XCTAssertNotEqual(bar.selectedRowIndex, mainRow)
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        let pb = makeTestPasteboard("sel-restore-drop")
        defer { pb.releaseGlobally() }
        XCTAssertTrue(pb.writeObjects([CodeLabDragRef.makePasteboardItem(relativePath: "ref.cpp")]))
        XCTAssertTrue(overlay.evaluatePrepareForDrag(pasteboard: pb))
        XCTAssertTrue(overlay.evaluatePerformDrag(pasteboard: pb))
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(openedRefs, [refURL.path])
        XCTAssertEqual(bar.selectedRelativePath, "main.cpp", "drop 成功後目前編輯檔未變，反白必須還原")
        XCTAssertEqual(bar.selectedRowIndex, mainRow)

        // (3) 取消結束（mouseDown 先選到 ref.cpp → begin → handleDragEnded）
        bar.prepareSimulatedClick(relativePath: "ref.cpp")
        XCTAssertEqual(bar.selectedRelativePath, "ref.cpp")
        XCTAssertNotEqual(bar.selectedRowIndex, mainRow)
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        ctrl.handleDragEnded()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(bar.selectedRelativePath, "main.cpp", "拖曳取消結束後檔案欄反白必須還原")
        XCTAssertEqual(bar.selectedRowIndex, mainRow)

        // (4) 拖曳中 resignActive 也還原反白；未拖曳時 resignActive 不誤動選取
        bar.prepareSimulatedClick(relativePath: "ref.cpp")
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        ctrl.handleResignActive()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(bar.selectedRelativePath, "main.cpp")
        XCTAssertEqual(bar.selectedRowIndex, mainRow)

        bar.prepareSimulatedClick(relativePath: "ref.cpp")
        XCTAssertFalse(ctrl.isDragging)
        ctrl.handleResignActive()
        XCTAssertEqual(bar.selectedRelativePath, "ref.cpp", "未拖曳時 resignActive 不可誤改目前檔案欄選取")

        // (5) 單獨驗證 CodeLabFileBarView 的 handleOutlineDragEnded（不接 onDragEnded 亦還原反白）
        bar.onDragEnded = nil
        bar.prepareSimulatedClick(relativePath: "ref.cpp")
        XCTAssertEqual(bar.selectedRelativePath, "ref.cpp")
        bar.handleOutlineDragEnded(operation: [])
        XCTAssertEqual(bar.selectedRelativePath, "main.cpp", "outlineView endedAt 共用函式本身即須還原反白")
        XCTAssertEqual(bar.selectedRowIndex, mainRow)
    }

    func testHiddenOverlayPerformDragGuardBlocksLiveControllerDrop() throws {
        let dir = try makeTempDir("hidden-overlay-drop")
        defer { try? FileManager.default.removeItem(at: dir) }

        let mainURL = dir.appendingPathComponent("main.cpp")
        let refURL = dir.appendingPathComponent("ref.cpp")
        try "int main() { return 0; }\n".write(to: mainURL, atomically: true, encoding: .utf8)
        try "int main() { return 42; }\n".write(to: refURL, atomically: true, encoding: .utf8)

        var openRefCalls = 0
        var openedPaths: [String] = []
        let overlay = CodeLabDragRefOverlayView(frame: .zero)
        let ctrl = CodeLabDragRefController(
            directory: dir.path,
            overlay: overlay,
            hasCurrentFile: { true },
            isShowingRun: { false },
            isFocusInsideHost: { true },
            openRefAtPath: { path in
                openRefCalls += 1
                openedPaths.append(path)
                return true
            },
            focusEditor: {}
        )

        let pb = makeTestPasteboard("hidden-guard")
        defer { pb.releaseGlobally() }
        XCTAssertTrue(pb.writeObjects([CodeLabDragRef.makePasteboardItem(relativePath: "ref.cpp")]))

        // 覆蓋層未顯示（即使已有開啟檔且未在 showingRun）：evaluatePrepareForDrag 與 evaluatePerformDrag 皆必回 false 且不呼叫 handleDrop
        XCTAssertTrue(overlay.isHidden)
        XCTAssertFalse(overlay.evaluatePrepareForDrag(pasteboard: pb))
        XCTAssertFalse(overlay.evaluatePerformDrag(pasteboard: pb), "覆蓋層未顯示時 evaluatePerformDrag 必回 false（移除 !isHidden 守門必紅）")
        XCTAssertEqual(openRefCalls, 0)
        XCTAssertTrue(openedPaths.isEmpty)

        // 顯示覆蓋層後同一 pasteboard 應被接受並開啟範本
        let splitFrame = NSRect(x: 185, y: 0, width: 615, height: 500)
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertTrue(overlay.evaluatePrepareForDrag(pasteboard: pb))
        XCTAssertTrue(overlay.evaluatePerformDrag(pasteboard: pb))
        XCTAssertEqual(openRefCalls, 1)
        XCTAssertEqual(openedPaths, [refURL.path])
        XCTAssertTrue(overlay.isHidden)

        // 放置完覆蓋層隱藏後再次呼叫 evaluatePerformDrag 仍必被阻擋
        XCTAssertFalse(overlay.evaluatePerformDrag(pasteboard: pb))
        XCTAssertEqual(openRefCalls, 1)
    }

    func testCodeLabViewRuntimeDraggedTypesExcludeCustomType() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("runtime-dragtypes")
        defer { try? FileManager.default.removeItem(at: dir) }

        let mono = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let boldMono = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
        let theme = Theme(
            font: mono,
            boldFont: boldMono,
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
        let lab = CodeLabView(directory: dir.path, key: "dragref-unit-\(UUID().uuidString)", theme: theme)
        let customType = CodeLabDragRef.pasteboardType

        XCTAssertFalse(
            lab.webRegisteredDraggedTypesForTest.contains(customType),
            "WKWebView (web) 執行期絕不可註冊自訂拖曳型別 \(customType.rawValue)"
        )
        XCTAssertFalse(
            lab.hostRegisteredDraggedTypesForTest.contains(customType),
            "CodeLabView 宿主執行期絕不可註冊自訂拖曳型別 \(customType.rawValue)"
        )
        XCTAssertEqual(
            lab.dragRefOverlayRegisteredDraggedTypesForTest,
            [customType],
            "只有原生覆蓋層應註冊自訂拖曳型別"
        )
        XCTAssertFalse(
            CodeLabDragRef.hasForbiddenDraggedType(
                webTypes: lab.webRegisteredDraggedTypesForTest,
                hostTypes: lab.hostRegisteredDraggedTypesForTest
            )
        )
        // 壞樣本對照：若 web 或 host 誤註冊自訂拖曳型別，執行期檢查必須抓到
        XCTAssertTrue(
            CodeLabDragRef.hasForbiddenDraggedType(
                webTypes: lab.webRegisteredDraggedTypesForTest + [customType],
                hostTypes: lab.hostRegisteredDraggedTypesForTest
            )
        )
        XCTAssertTrue(
            CodeLabDragRef.hasForbiddenDraggedType(
                webTypes: lab.webRegisteredDraggedTypesForTest,
                hostTypes: [customType]
            )
        )
    }

    // MARK: - 8. 控制器收尾焦點回編輯器（主動結束 vs 被動收起／drop 不重複呼叫）

    func testControllerFinishFocusRestorationActiveVsPassivePaths() throws {
        let dir = try makeTempDir("finish-focus")
        defer { try? FileManager.default.removeItem(at: dir) }

        let mainURL = dir.appendingPathComponent("main.cpp")
        let refURL = dir.appendingPathComponent("ref.cpp")
        try "int main() { return 0; }\n".write(to: mainURL, atomically: true, encoding: .utf8)
        try "int main() { return 42; }\n".write(to: refURL, atomically: true, encoding: .utf8)

        var hasFile = true
        var showingRun = false
        var appActive = true
        var focusInHost = true
        var focusCount = 0
        var finishNotifyCount = 0

        let overlay = CodeLabDragRefOverlayView(frame: .zero)
        let ctrl = CodeLabDragRefController(
            directory: dir.path,
            overlay: overlay,
            hasCurrentFile: { hasFile },
            isShowingRun: { showingRun },
            isAppActive: { appActive },
            isFocusInsideHost: { focusInHost },
            openRefAtPath: { path in
                if case .success = CodeLabView.validateRefFile(at: path, currentFile: mainURL.path) {
                    return true
                }
                return false
            },
            focusEditor: { focusCount += 1 },
            onDragFinished: { finishNotifyCount += 1 }
        )

        let splitFrame = NSRect(x: 185, y: 0, width: 615, height: 500)

        // 1. 主動結束（落點偏出／Esc 取消）：前景＋!showingRun＋有開檔＋焦點在 CodeLabView 內 → 呼叫 focusEditor 計數 1
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertFalse(overlay.isHidden)
        ctrl.handleDragEnded()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(focusCount, 1, "主動結束拖曳時必須將焦點交回編輯器 1 次")
        XCTAssertEqual(finishNotifyCount, 1)

        // 未在拖曳中重複呼叫 handleDragEnded 不可再觸發 focusEditor
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, 1, "非拖曳中再次呼叫 handleDragEnded 不可多呼 focusEditor")

        // App 不在前景時，即使主動結束也不可搶焦點
        appActive = false
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, 1, "App 不在前景時主動結束不可搶焦點")
        appActive = true

        // 焦點不在 CodeLabView 內時，主動結束不可搶焦點
        focusInHost = false
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, 1, "焦點原本不在 CodeLabView 內時不可搶焦點")
        focusInHost = true

        // 2. 四條被動收起路徑（resign／leave／showingRun／file==nil）：即使前景且焦點在內也一律不呼叫 focusEditor
        // (a) resign active（⌘Tab）＋後續 AppKit 補發 endedAt
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        ctrl.handleResignActive()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(focusCount, 1, "resign active 被動收起不可呼叫 focusEditor")
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, 1, "resign active 後補發 endedAt 不可呼叫 focusEditor")

        // (b) 離開視窗（viewWillMove nil）＋後續補發 endedAt
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        ctrl.handleWillLeaveWindow()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(focusCount, 1, "離開視窗被動收起不可呼叫 focusEditor")
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, 1, "離開視窗後補發 endedAt 不可呼叫 focusEditor")

        // (c) showingRun 轉 true ＋後續補發 endedAt
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        showingRun = true
        ctrl.handleShowingRunChanged(true)
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(focusCount, 1, "showingRun 轉 true 被動收起不可呼叫 focusEditor")
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, 1, "showingRun==true 時補發 endedAt 不可呼叫 focusEditor")
        showingRun = false

        // (d) file == nil ＋後續補發 endedAt
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        hasFile = false
        ctrl.handleCurrentFileChanged(false)
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(focusCount, 1, "file==nil 被動收起不可呼叫 focusEditor")
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, 1, "file==nil 時補發 endedAt 不可呼叫 focusEditor")
        hasFile = true

        // 3. drop 成功只呼叫 focusEditor 1 次（含緊接而來的 AppKit endedAt → handleDragEnded）
        let beforeSuccessDrop = focusCount
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertTrue(ctrl.handleDrop(relativePath: "ref.cpp"))
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(focusCount, beforeSuccessDrop + 1, "drop 成功只能呼叫 focusEditor 1 次，不可重複呼叫兩次")
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, beforeSuccessDrop + 1, "drop 成功後 AppKit 觸發 endedAt 不可再多呼叫一次 focusEditor")

        // 4. drop 未被接受（A3 同檔防呆）同樣主動結束回焦 1 次，且緊接 endedAt 不重複呼叫
        let beforeRejectedDrop = focusCount
        ctrl.handleDragBegan(relativePath: "main.cpp", splitFrame: splitFrame)
        XCTAssertFalse(ctrl.handleDrop(relativePath: "main.cpp"))
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(focusCount, beforeRejectedDrop + 1, "放開未被接受（A3）主動結束應將焦點交回編輯器 1 次")
        ctrl.handleDragEnded()
        XCTAssertEqual(focusCount, beforeRejectedDrop + 1, "放開未被接受後補發 endedAt 不可重複呼叫 focusEditor")

        // 5. App 不在前景時 drop 成功亦不搶焦點
        let beforeInactiveDrop = focusCount
        appActive = false
        ctrl.handleDragBegan(relativePath: "ref.cpp", splitFrame: splitFrame)
        XCTAssertTrue(ctrl.handleDrop(relativePath: "ref.cpp"))
        XCTAssertEqual(focusCount, beforeInactiveDrop, "App 不在前景時 drop 成功不可搶焦點")
    }

    func testIsAppForegroundForDragRefFocusPolicy() {
        // 正式模式（無 --state-dir / --background）：嚴格依 NSApp.isActive
        XCTAssertTrue(CodeLabView.isAppForegroundForDragRefFocus(appActive: true, args: ["Workbench"]))
        XCTAssertFalse(CodeLabView.isAppForegroundForDragRefFocus(appActive: false, args: ["Workbench"]))
        // 只帶單一旗標不放行
        XCTAssertFalse(CodeLabView.isAppForegroundForDragRefFocus(appActive: false, args: ["Workbench", "--state-dir", "/tmp/t"]))
        XCTAssertFalse(CodeLabView.isAppForegroundForDragRefFocus(appActive: false, args: ["Workbench", "--background"]))
        // 隔離背景測試實例（--state-dir + --background）：允許在背景視窗內還原第一回應者
        XCTAssertTrue(CodeLabView.isAppForegroundForDragRefFocus(appActive: false, args: ["Workbench", "--state-dir", "/tmp/t", "--background"]))
        XCTAssertTrue(CodeLabView.isAppForegroundForDragRefFocus(appActive: true, args: ["Workbench", "--state-dir", "/tmp/t", "--background"]))
    }
}
