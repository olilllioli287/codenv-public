import AppKit
import Foundation
import XCTest
@testable import Workbench

final class CodeLabFileBarTests: XCTestCase {

    private func makeTempDir(_ name: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("codelab-filebar-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func writeFile(_ url: URL, content: String = "int main(){return 0;}\n", mtime: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        if let mtime {
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }
    }

    // MARK: - 1. 掃描修洞（demo.cpp/ 目錄、外部 symlink、NFD/NFC、2000 筆上限、空資料夾與 bin）

    func testScanExcludesDirectoriesHiddenBinAndExternalSymlinks() throws {
        let root = try makeTempDir("scan-safety")
        let outside = try makeTempDir("outside")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let now = Date()
        try writeFile(root.appendingPathComponent("main.cpp"), mtime: now)
        try writeFile(root.appendingPathComponent("sub/helper.py"), mtime: now.addingTimeInterval(-10))
        try writeFile(root.appendingPathComponent("bin/compiled.cpp"), mtime: now)
        try writeFile(root.appendingPathComponent(".hidden.cpp"), mtime: now)
        try writeFile(root.appendingPathComponent("sub/.secret.cpp"), mtime: now)
        try writeFile(root.appendingPathComponent("readme.md"), mtime: now)

        // 洞 ①：副檔名為 .cpp 的空目錄與含檔案目錄，目錄本身絕不可列成檔案
        try FileManager.default.createDirectory(at: root.appendingPathComponent("demo.cpp"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub/nested.cpp"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("empty_folder"), withIntermediateDirectories: true)

        // 洞 ②：外部檔案與外部目錄的符號連結絕不可列出，也不可被遞迴掃描
        let secretFile = outside.appendingPathComponent("secret.cpp")
        try writeFile(secretFile, content: "// outside\n", mtime: now)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape_file.cpp"),
            withDestinationURL: secretFile
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape_dir"),
            withDestinationURL: outside
        )
        // 壞掉的符號連結
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("broken.cpp").path,
            withDestinationPath: outside.appendingPathComponent("missing.cpp").path
        )

        let result = CodeLabFileBarModel.scanSourceFiles(
            in: root.path,
            extensions: CodeLabView.supportedExtensions
        )
        let rels = Set(result.entries.map(\.relativePath))
        XCTAssertEqual(rels, ["main.cpp", "sub/helper.py"])
        XCTAssertFalse(rels.contains("demo.cpp"))
        XCTAssertFalse(rels.contains("sub/nested.cpp"))
        XCTAssertFalse(rels.contains("escape_file.cpp"))
        XCTAssertFalse(rels.contains("escape_dir/secret.cpp"))
        XCTAssertFalse(rels.contains("broken.cpp"))
        XCTAssertFalse(rels.contains("bin/compiled.cpp"))
        XCTAssertFalse(rels.contains(".hidden.cpp"))
        XCTAssertFalse(result.truncated)

        // 空資料夾不會出現在分組樹中
        let tree = CodeLabFileBarModel.buildTree(from: result.entries)
        XCTAssertEqual(tree.rootFiles.map(\.relativePath), ["main.cpp"])
        XCTAssertEqual(tree.folders.map(\.name), ["sub"])
        XCTAssertFalse(tree.folders.contains { $0.name == "empty_folder" || $0.name == "demo.cpp" })
    }

    func testScanAndNormalizationHandleNFDAndNFC() throws {
        let root = try makeTempDir("nfd-nfc")
        defer { try? FileManager.default.removeItem(at: root) }

        // 建立 NFD 分解形式檔名（café = cafe + U+0301）
        let nfdName = "cafe\u{0301}.cpp"
        let nfcName = "caf\u{00E9}.cpp"
        XCTAssertNotEqual(Array(nfdName.unicodeScalars), Array(nfcName.unicodeScalars))

        try writeFile(root.appendingPathComponent(nfdName))
        let result = CodeLabFileBarModel.scanSourceFiles(
            in: root.path,
            extensions: CodeLabView.supportedExtensions
        )
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(
            Array(result.entries[0].relativePath.unicodeScalars),
            Array(nfcName.unicodeScalars),
            "掃描結果應正規化為 NFC，避免 APFS NFD 造成反白或跨層比對失敗"
        )
        XCTAssertTrue(CodeLabFileBarModel.isSameRelativePath(nfdName, nfcName))
        let relFromNFD = CodeLabFileBarModel.relativePath(of: root.appendingPathComponent(nfdName).path, in: root.path)
        let relFromNFC = CodeLabFileBarModel.relativePath(of: root.appendingPathComponent(nfcName).path, in: root.path)
        XCTAssertEqual(Array(relFromNFD.unicodeScalars), Array(nfcName.unicodeScalars))
        XCTAssertEqual(Array(relFromNFC.unicodeScalars), Array(nfcName.unicodeScalars))
        XCTAssertTrue(CodeLabFileBarModel.isSameNormalizedPath(
            root.appendingPathComponent(nfdName).path,
            root.appendingPathComponent(nfcName).path
        ))
    }

    func testScanRespectsFileCountLimitAndMarksTruncated() throws {
        let root = try makeTempDir("scan-limit")
        defer { try? FileManager.default.removeItem(at: root) }

        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<25 {
            let name = String(format: "f_%03d.cpp", i)
            try writeFile(root.appendingPathComponent(name), mtime: baseTime.addingTimeInterval(Double(i)))
        }
        let limited = CodeLabFileBarModel.scanSourceFiles(
            in: root.path,
            extensions: CodeLabView.supportedExtensions,
            limit: 10
        )
        XCTAssertEqual(limited.entries.count, 10)
        XCTAssertTrue(limited.truncated)
        XCTAssertFalse(limited.sawMoreThanScanCap)
        XCTAssertEqual(limited.limit, 10)
        // 應保留最新的 10 筆（由新到舊）
        XCTAssertEqual(limited.entries.first?.relativePath, "f_024.cpp")
        XCTAssertEqual(limited.entries.last?.relativePath, "f_015.cpp")
    }

    func testScanCapExceededSetsSawMoreThanScanCapUpdatesNoticeAndIncludesCurrentFile() throws {
        let root = try makeTempDir("scan-cap")
        defer { try? FileManager.default.removeItem(at: root) }

        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<25 {
            let name = String(format: "f_%03d.cpp", i)
            try writeFile(root.appendingPathComponent(name), mtime: baseTime.addingTimeInterval(Double(i)))
        }
        let oldestPath = root.appendingPathComponent("f_000.cpp").path

        // 跨過 scanCap（25 > scanCap=15）：標記 truncated 與 sawMoreThanScanCap，且保證目前開著的最舊檔仍在清單內
        let overCap = CodeLabFileBarModel.scanSourceFiles(
            in: root.path,
            extensions: CodeLabView.supportedExtensions,
            limit: 10,
            scanCap: 15,
            currentFilePath: oldestPath
        )
        XCTAssertTrue(overCap.truncated)
        XCTAssertTrue(overCap.sawMoreThanScanCap)
        XCTAssertEqual(overCap.limit, 10)
        XCTAssertEqual(overCap.entries.count, 10)
        XCTAssertTrue(
            overCap.entries.contains { $0.relativePath == "f_000.cpp" },
            "超過 scanCap 截斷時，目前開著的檔必須保證在清單內"
        )
        let capNotice = CodeLabFileBarModel.truncationNotice(
            truncated: overCap.truncated,
            sawMoreThanScanCap: overCap.sawMoreThanScanCap,
            limit: overCap.limit
        )
        XCTAssertEqual(capNotice, "檔案太多，只列部分（最多 10 個），可能不含最新的檔")

        // 驗證檔案欄 UI 提示列在 sawMoreThanScanCap=true 時顯示誠實文案
        let view = CodeLabFileBarView(frame: NSRect(x: 0, y: 0, width: 220, height: 400))
        view.update(
            tree: CodeLabFileBarModel.buildTree(from: overCap.entries),
            currentRelativePath: "f_000.cpp",
            dirty: false,
            truncated: overCap.truncated,
            sawMoreThanScanCap: overCap.sawMoreThanScanCap,
            limit: overCap.limit,
            scrollToCurrent: true
        )
        XCTAssertTrue(view.isTruncationBannerVisible)
        XCTAssertEqual(view.truncationNoticeText, "檔案太多，只列部分（最多 10 個），可能不含最新的檔")

        // 對照：未超過 scanCap（25 <= scanCap=100）但超過 limit=10 → sawMoreThanScanCap 為 false，仍保證含目前開著的最舊檔
        let withinCap = CodeLabFileBarModel.scanSourceFiles(
            in: root.path,
            extensions: CodeLabView.supportedExtensions,
            limit: 10,
            scanCap: 100,
            currentFilePath: oldestPath
        )
        XCTAssertTrue(withinCap.truncated)
        XCTAssertFalse(withinCap.sawMoreThanScanCap)
        XCTAssertEqual(withinCap.entries.count, 10)
        XCTAssertTrue(withinCap.entries.contains { $0.relativePath == "f_000.cpp" })
        let limitNotice = CodeLabFileBarModel.truncationNotice(
            truncated: withinCap.truncated,
            sawMoreThanScanCap: withinCap.sawMoreThanScanCap,
            limit: withinCap.limit
        )
        XCTAssertEqual(limitNotice, "檔案太多，只列前 10 個")
    }

    func testShouldReloadAfterSaveDecision() throws {
        let root = try makeTempDir("save-reload-decision")
        defer { try? FileManager.default.removeItem(at: root) }

        let existing = root.appendingPathComponent("a.cpp")
        let nfdFile = root.appendingPathComponent("cafe\u{0301}.cpp")
        let brandNew = root.appendingPathComponent("brand_new.cpp")
        try writeFile(existing)
        try writeFile(nfdFile)

        let listed: Set<String> = ["a.cpp", "caf\u{00E9}.cpp"]
        // 已在既有清單中的檔案（含 NFD/NFC 路徑）：存檔後不需重掃
        XCTAssertFalse(CodeLabFileBarModel.shouldReloadAfterSave(
            savedPath: existing.path,
            directory: root.path,
            existingRelativePaths: listed
        ))
        XCTAssertFalse(CodeLabFileBarModel.shouldReloadAfterSave(
            savedPath: nfdFile.path,
            directory: root.path,
            existingRelativePaths: listed
        ))
        // 不在清單的新檔：存檔後需要重掃
        XCTAssertTrue(CodeLabFileBarModel.shouldReloadAfterSave(
            savedPath: brandNew.path,
            directory: root.path,
            existingRelativePaths: listed
        ))
    }

    func testScanDefault2000LimitTruncates2005Files() throws {
        let root = try makeTempDir("scan-2005")
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 0..<2005 {
            let path = root.appendingPathComponent(String(format: "p_%04d.cpp", i)).path
            FileManager.default.createFile(atPath: path, contents: Data(), attributes: nil)
        }
        let result = CodeLabFileBarModel.scanSourceFiles(
            in: root.path,
            extensions: CodeLabView.supportedExtensions
        )
        XCTAssertEqual(result.limit, 2000)
        XCTAssertEqual(result.entries.count, 2000)
        XCTAssertTrue(result.truncated)
    }

    // MARK: - 2. 分組與排序純邏輯（根目錄最上、子資料夾按名、組內修改時間新到舊）

    func testBuildTreeGroupingAndSorting() {
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let t3 = Date(timeIntervalSince1970: 3000)

        func makeEntry(_ rel: String, folder: String?, name: String, date: Date) -> CodeLabFileEntry {
            CodeLabFileEntry(
                relativePath: rel,
                diskRelativePath: rel,
                fullPath: "/tmp/proj/" + rel,
                folder: folder,
                name: name,
                modificationDate: date
            )
        }

        let entries = [
            makeEntry("old_root.cpp", folder: nil, name: "old_root.cpp", date: t1),
            makeEntry("new_root.cpp", folder: nil, name: "new_root.cpp", date: t3),
            makeEntry("py/a.py", folder: "py", name: "a.py", date: t1),
            makeEntry("py/b.py", folder: "py", name: "b.py", date: t2),
            makeEntry("cpp/x.cpp", folder: "cpp", name: "x.cpp", date: t2),
            makeEntry("cpp/y.cpp", folder: "cpp", name: "y.cpp", date: t3),
        ]
        let tree = CodeLabFileBarModel.buildTree(from: entries)
        XCTAssertEqual(tree.rootFiles.map(\.name), ["new_root.cpp", "old_root.cpp"])
        XCTAssertEqual(tree.folders.map(\.name), ["cpp", "py"])
        XCTAssertEqual(tree.folders[0].files.map(\.name), ["y.cpp", "x.cpp"])
        XCTAssertEqual(tree.folders[1].files.map(\.name), ["b.py", "a.py"])
    }

    func testCleanFilePopupItemsStripsNoiseAndDirtyPrefix() {
        let raw = [
            "● main.cpp",
            "sub/hw1.cpp",
            "---",
            "新檔案…",
        ]
        XCTAssertEqual(CodeLabFileBarModel.cleanFilePopupItems(raw), ["main.cpp", "sub/hw1.cpp"])

        let emptyRaw = [
            "（還沒有程式檔，點此開新檔案）",
            "---",
            "新檔案…",
        ]
        XCTAssertEqual(CodeLabFileBarModel.cleanFilePopupItems(emptyRaw), [])
    }

    // MARK: - 3. 偏好鍵讀寫與隔離（全新無鍵＝展開、寫入只碰指定 suite）

    func testPrefsDefaultsAndRoundTrip() {
        let suite = "codenv-test-filebar-prefs-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("無法建立暫存 UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        // 全新 state：預設展開、寬度 nil，讀取本身絕不寫入任何 key
        XCTAssertFalse(CodeLabFileBarPrefs.readCollapsed(defaults: defaults))
        XCTAssertNil(CodeLabFileBarPrefs.readWidth(defaults: defaults))
        XCTAssertNil(defaults.object(forKey: CodeLabFileBarPrefs.collapsedKey))
        XCTAssertNil(defaults.object(forKey: CodeLabFileBarPrefs.widthKey))

        // 寫入與讀回
        CodeLabFileBarPrefs.writeCollapsed(true, defaults: defaults)
        CodeLabFileBarPrefs.writeWidth(240, defaults: defaults)
        XCTAssertTrue(CodeLabFileBarPrefs.readCollapsed(defaults: defaults))
        XCTAssertEqual(CodeLabFileBarPrefs.readWidth(defaults: defaults), 240)

        // 命令列字串型別也能正確解析
        defaults.set("NO", forKey: CodeLabFileBarPrefs.collapsedKey)
        defaults.set("215", forKey: CodeLabFileBarPrefs.widthKey)
        XCTAssertFalse(CodeLabFileBarPrefs.readCollapsed(defaults: defaults))
        XCTAssertEqual(CodeLabFileBarPrefs.readWidth(defaults: defaults), 215)

        // 無效寬度回傳 nil
        defaults.set(-10, forKey: CodeLabFileBarPrefs.widthKey)
        XCTAssertNil(CodeLabFileBarPrefs.readWidth(defaults: defaults))
    }

    // MARK: - 4. 動態窄收合純邏輯（正反兩趟、隨 uiScale／字型／refActive／noAI 動態變動）

    func testNarrowAutoCollapseTwoPassesAndNoOverlap() {
        let font10 = CodeLabView.toolbarFont(scale: 1.0, fontName: "")
        let font155 = CodeLabView.toolbarFont(scale: 1.55, fontName: "Sarasa-Term-TC-Regular")

        // 1.0 寬度夠（700）＋全新偏好（userCollapsed=false）→ 展開，不重疊
        let wide10 = CodeLabFileBarLayout.compute(.init(
            availableWidth: 700,
            contentHeight: 500,
            scale: 1.0,
            font: font10,
            userCollapsed: false,
            userWidth: nil,
            refActive: false,
            isNoAI: false
        ))
        XCTAssertFalse(wide10.effectiveCollapsed)
        XCTAssertFalse(wide10.autoCollapsed)
        XCTAssertEqual(wide10.fileBarFrame.maxX, wide10.dividerFrame.minX)
        XCTAssertEqual(wide10.dividerFrame.maxX, wide10.splitFrame.minX)
        XCTAssertEqual(wide10.splitFrame.maxX, 700)

        // 第一趟：展開 → 縮窄（300）→ 自動收合 → 拉寬（700）→ 恢復展開
        let narrow10 = CodeLabFileBarLayout.compute(.init(
            availableWidth: 300,
            contentHeight: 500,
            scale: 1.0,
            font: font10,
            userCollapsed: false,
            userWidth: nil,
            refActive: false,
            isNoAI: false
        ))
        XCTAssertTrue(narrow10.effectiveCollapsed)
        XCTAssertTrue(narrow10.autoCollapsed)
        XCTAssertEqual(narrow10.dividerFrame, .zero)
        XCTAssertEqual(narrow10.fileBarFrame.width, CodeLabFileBarLayout.collapsedStripWidth(scale: 1.0))
        XCTAssertEqual(narrow10.fileBarFrame.maxX, narrow10.splitFrame.minX)
        XCTAssertEqual(narrow10.splitFrame.maxX, 300)

        let backWide10 = CodeLabFileBarLayout.compute(.init(
            availableWidth: 700,
            contentHeight: 500,
            scale: 1.0,
            font: font10,
            userCollapsed: false,
            userWidth: nil,
            refActive: false,
            isNoAI: false
        ))
        XCTAssertFalse(backWide10.effectiveCollapsed)
        XCTAssertFalse(backWide10.autoCollapsed)

        // 第二趟：使用者手動收合（userCollapsed=true）→ 縮窄 → 拉寬 → 仍維持收合
        let manualNarrow = CodeLabFileBarLayout.compute(.init(
            availableWidth: 300,
            contentHeight: 500,
            scale: 1.0,
            font: font10,
            userCollapsed: true,
            userWidth: nil,
            refActive: false,
            isNoAI: false
        ))
        let manualWide = CodeLabFileBarLayout.compute(.init(
            availableWidth: 900,
            contentHeight: 500,
            scale: 1.0,
            font: font10,
            userCollapsed: true,
            userWidth: nil,
            refActive: false,
            isNoAI: false
        ))
        XCTAssertTrue(manualNarrow.effectiveCollapsed)
        XCTAssertFalse(manualNarrow.autoCollapsed)
        XCTAssertTrue(manualWide.effectiveCollapsed)
        XCTAssertFalse(manualWide.autoCollapsed)

        // 門檻必須隨 uiScale 1.55、refActive、noAI 動態提高（非寫死像素）
        let wide155 = CodeLabFileBarLayout.compute(.init(
            availableWidth: 1000,
            contentHeight: 600,
            scale: 1.55,
            font: font155,
            userCollapsed: false,
            userWidth: nil,
            refActive: false,
            isNoAI: false
        ))
        let refOpen10 = CodeLabFileBarLayout.compute(.init(
            availableWidth: 700,
            contentHeight: 500,
            scale: 1.0,
            font: font10,
            userCollapsed: false,
            userWidth: nil,
            refActive: true,
            isNoAI: false
        ))
        let noAI10 = CodeLabFileBarLayout.compute(.init(
            availableWidth: 700,
            contentHeight: 500,
            scale: 1.0,
            font: font10,
            userCollapsed: false,
            userWidth: nil,
            refActive: false,
            isNoAI: true
        ))
        XCTAssertGreaterThan(wide155.thresholdWidth, wide10.thresholdWidth + 150)
        XCTAssertGreaterThan(refOpen10.thresholdWidth, wide10.thresholdWidth + 100)
        XCTAssertGreaterThan(noAI10.thresholdWidth, wide10.thresholdWidth + 100)
    }

    // MARK: - 5. ⌃A moveFocus 與 firstResponder 分類（含檔案欄站點）

    func testMoveFocusWithFileBarStation() {
        // 焦點在檔案欄時按 →：一律先進編輯器（不跳過編輯器去執行區或聊天框）
        for aiOnRight in [true, false] {
            for (splitVertical, chatShown) in [(false, true), (true, false)] {
                XCTAssertEqual(
                    CodeLabView.resolveFocusMove(
                        dx: 1, dy: 0,
                        inCodeLab: true, inChat: true, inRun: false,
                        runShown: true, splitIsVertical: splitVertical,
                        chatShown: chatShown, aiOnRight: aiOnRight,
                        inFiles: true, filesShown: true
                    ),
                    .focusEditor,
                    "焦點在檔案欄按 → 必須先進編輯器（aiOnRight=\(aiOnRight), vertical=\(splitVertical)）"
                )
            }
        }

        // AI 在右：編輯器按 ← 且檔案欄展開 → 進檔案欄；檔案欄按 ← → 離開格（.none）
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(
                dx: -1, dy: 0,
                inCodeLab: true, inChat: true, inRun: false,
                runShown: true, splitIsVertical: false,
                chatShown: true, aiOnRight: true,
                inFiles: false, filesShown: true
            ),
            .focusFiles
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(
                dx: -1, dy: 0,
                inCodeLab: true, inChat: true, inRun: false,
                runShown: true, splitIsVertical: false,
                chatShown: true, aiOnRight: true,
                inFiles: false, filesShown: false
            ),
            .none,
            "檔案欄收合時編輯器按 ← 應直接離開格"
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(
                dx: -1, dy: 0,
                inCodeLab: true, inChat: true, inRun: false,
                runShown: true, splitIsVertical: false,
                chatShown: true, aiOnRight: true,
                inFiles: true, filesShown: true
            ),
            .none
        )

        // noAI：編輯器按 ← 且檔案欄展開 → 進檔案欄；檔案欄按 → → 進編輯器
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(
                dx: -1, dy: 0,
                inCodeLab: true, inChat: true, inRun: false,
                runShown: true, splitIsVertical: true,
                chatShown: false, aiOnRight: true,
                inFiles: false, filesShown: true
            ),
            .focusFiles
        )

        // AI 在左：檔案欄按 ← → 回聊天輸入框；編輯器按 ← 維持回聊天輸入框（相容 C520 S5）
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(
                dx: -1, dy: 0,
                inCodeLab: true, inChat: true, inRun: false,
                runShown: true, splitIsVertical: false,
                chatShown: true, aiOnRight: false,
                inFiles: true, filesShown: true
            ),
            .focusChatInput
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(
                dx: -1, dy: 0,
                inCodeLab: true, inChat: true, inRun: false,
                runShown: true, splitIsVertical: false,
                chatShown: true, aiOnRight: false,
                inFiles: false, filesShown: true
            ),
            .focusChatInput
        )
    }

    func testClassifyFirstResponderIncludesFiles() {
        XCTAssertEqual(
            CodeLabView.classifyFirstResponder(isChatInput: false, inEditor: false, inRun: false, inFiles: true),
            "files"
        )
        XCTAssertEqual(
            CodeLabView.classifyFirstResponder(isChatInput: false, inEditor: true, inRun: false, inFiles: true),
            "editor"
        )
        XCTAssertEqual(
            CodeLabView.classifyFirstResponder(isChatInput: false, inEditor: false, inRun: false, inFiles: false),
            "other"
        )
    }

    // MARK: - 6. CodeLabFileBarView 實際渲染列、資料夾收合保留與寫入掛鉤守門

    func testOutlineViewRenderedRowsAndFolderCollapsePersistence() {
        let now = Date()
        let e1 = CodeLabFileEntry(relativePath: "a.cpp", diskRelativePath: "a.cpp", fullPath: "/tmp/p/a.cpp", folder: nil, name: "a.cpp", modificationDate: now)
        let e2 = CodeLabFileEntry(relativePath: "sub/b.cpp", diskRelativePath: "sub/b.cpp", fullPath: "/tmp/p/sub/b.cpp", folder: "sub", name: "b.cpp", modificationDate: now.addingTimeInterval(-5))
        let tree = CodeLabFileBarModel.buildTree(from: [e1, e2])

        let view = CodeLabFileBarView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        view.update(tree: tree, currentRelativePath: "a.cpp", dirty: false, truncated: false, limit: 2000, scrollToCurrent: true)

        // 預設子資料夾展開：renderedFilePaths 應包含根目錄與子資料夾內所有檔案
        XCTAssertEqual(view.renderedFilePaths(), ["a.cpp", "sub/b.cpp"])
        XCTAssertEqual(view.selectedRelativePath, "a.cpp")

        // 手動收合子資料夾後重掃（同檔）：收合狀態應保留
        XCTAssertTrue(view.simulateToggleFolder(named: "sub"))
        XCTAssertEqual(view.collapsedFolderNames, ["sub"])
        XCTAssertEqual(view.renderedFilePaths(), ["a.cpp"])

        view.update(tree: tree, currentRelativePath: "a.cpp", dirty: false, truncated: false, limit: 2000, scrollToCurrent: false)
        XCTAssertEqual(view.collapsedFolderNames, ["sub"])
        XCTAssertEqual(view.renderedFilePaths(), ["a.cpp"])

        // 筆數上限提示列顯示
        view.update(tree: tree, currentRelativePath: "a.cpp", dirty: false, truncated: true, limit: 2000, scrollToCurrent: false)
        XCTAssertTrue(view.isTruncationBannerVisible)
        XCTAssertTrue(view.truncationNoticeText.contains("2000"))
    }

    func testFileBarWriteHookGateClassification() {
        XCTAssertFalse(CodeLabView.fileBarTestActionRequiresStateDir("filebar"))
        for writeAct in [
            "fbtoggle", "fbrefresh", "fbactivate", "fbfocus", "fbf10", "fbsave",
            "fbclick=a.cpp", "fbreentry=a.cpp;b.cpp", "fbwidth=220", "fbresize=300",
            "fbcollapsefolder=sub", "fbextwrite=a.cpp;hi", "fbextdel=a.cpp",
            "fbdisk=a.cpp", "fbsnap=/private/tmp/codenv-test/x.png",
        ] {
            XCTAssertTrue(
                CodeLabView.fileBarTestActionRequiresStateDir(writeAct),
                "\(writeAct) 必須受 --state-dir（layoutBHookAllowed）把關"
            )
        }
    }

    // (a) 不存在的新檔、父目錄也不存在的新檔，與已存在檔得到同一個 canonical 前綴；
    // (b) 工作區內指向區外資料夾的 symlink，isInsideWorkspace(symlink/newsub/x.cpp) 為 false；
    // (c) 壞 symlink 維持現狀行為。
    func testCanonicalPathPrefixConsistentForNewAndExistingFiles() throws {
        let root = try makeTempDir("canon-prefix")
        let outside = try makeTempDir("canon-outside")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let existing = root.appendingPathComponent("a.cpp")
        try writeFile(existing)
        let fresh = root.appendingPathComponent("new_file.cpp")
        let nestedFresh = root.appendingPathComponent("missing_dir/nested_sub/deep_file.cpp")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedFresh.deletingLastPathComponent().path))

        let rootCanon = CodeLabFileBarModel.canonicalPath(root.path)
        let existingCanon = CodeLabFileBarModel.canonicalPath(existing.path)
        let freshCanon = CodeLabFileBarModel.canonicalPath(fresh.path)
        let nestedFreshCanon = CodeLabFileBarModel.canonicalPath(nestedFresh.path)
        XCTAssertEqual((existingCanon as NSString).deletingLastPathComponent, rootCanon)
        XCTAssertEqual((freshCanon as NSString).deletingLastPathComponent, rootCanon)
        XCTAssertEqual((freshCanon as NSString).lastPathComponent, "new_file.cpp")
        XCTAssertEqual(nestedFreshCanon, (rootCanon as NSString).appendingPathComponent("missing_dir/nested_sub/deep_file.cpp"))
        XCTAssertTrue(CodeLabFileBarModel.isInsideWorkspace(fresh.path, directory: root.path))
        XCTAssertTrue(CodeLabFileBarModel.isInsideWorkspace(nestedFresh.path, directory: root.path))
        XCTAssertEqual(CodeLabFileBarModel.relativePath(of: fresh.path, in: root.path), "new_file.cpp")
        XCTAssertEqual(CodeLabFileBarModel.relativePath(of: nestedFresh.path, in: root.path), "missing_dir/nested_sub/deep_file.cpp")

        // 確認 macOS /private/tmp 與 /tmp 對「父目錄也不存在」的路徑解出一致的 canonical 前綴
        let probeTag = "codelab-nonexist-\(UUID().uuidString)"
        let privTmpNested = CodeLabFileBarModel.canonicalPath("/private/tmp/\(probeTag)/sub/x.cpp")
        let tmpNested = CodeLabFileBarModel.canonicalPath("/tmp/\(probeTag)/sub/x.cpp")
        XCTAssertEqual(privTmpNested, tmpNested)

        // (b) 工作區內放指向區外暫存資料夾的 symlink：symlink/newsub/x.cpp（newsub 不存在）必判為不在工作區內
        let escapeLink = root.appendingPathComponent("escape_dir")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outside)
        let escapeTarget = escapeLink.appendingPathComponent("newsub/x.cpp").path
        XCTAssertFalse(
            CodeLabFileBarModel.isInsideWorkspace(escapeTarget, directory: root.path),
            "經由指向區外的 symlink 拼接不存在子目錄時，必須判定在工作區外"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: outside.appendingPathComponent("newsub").path),
            "檢查邊界不得在區外建立任何資料夾"
        )

        // (c) 壞 symlink 維持現狀行為
        let brokenLink = root.appendingPathComponent("broken.cpp")
        try FileManager.default.createSymbolicLink(
            atPath: brokenLink.path,
            withDestinationPath: outside.appendingPathComponent("missing.cpp").path
        )
        let expectedBrokenCanon = URL(fileURLWithPath: brokenLink.path).standardizedFileURL.resolvingSymlinksInPath().path
        XCTAssertEqual(CodeLabFileBarModel.canonicalPath(brokenLink.path), expectedBrokenCanon)
        let scanAfterBroken = CodeLabFileBarModel.scanSourceFiles(
            in: root.path,
            extensions: CodeLabView.supportedExtensions
        )
        XCTAssertFalse(scanAfterBroken.entries.contains { $0.relativePath == "broken.cpp" })
    }
}
