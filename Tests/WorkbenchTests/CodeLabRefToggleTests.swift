import XCTest
@testable import Workbench

/// CodeLab ②b（F7 開關範例與範例欄 ×）純邏輯單元測試。
/// 驗證狀態機轉換（資料夾範本／剪貼簿範本／關閉／重開／刪除／同檔自動關）、
/// 路徑正規化、以及測試掛鉤的 --state-dir 寫入守門，不啟動 App、不碰正式偏好。
final class CodeLabRefToggleTests: XCTestCase {

    // MARK: - Persistence Keys

    func testPersistenceKeysPerChatScope() {
        let refKey = CodeLabView.refPersistenceKey(prefix: "codelab.ref.", chatKey: "conv-123")
        let lastKey = CodeLabView.refPersistenceKey(prefix: "codelab.lastRef.", chatKey: "conv-123")
        XCTAssertEqual(refKey, "codelab.ref.conv-123")
        XCTAssertEqual(lastKey, "codelab.lastRef.conv-123")
        XCTAssertNotEqual(refKey, lastKey)
    }

    // MARK: - B1' 資料夾範本 F7 收合與叫回

    func testOpenFolderFileCloseAndToggleRecall() {
        let path = "/tmp/demo/ref.cpp"
        var state = CodeLabView.RefToggleState()

        // 開啟資料夾範本檔：savedOpenRefPath（refKey）與 lastRefFilePath（lastRefKey）同步寫入
        state = CodeLabView.refStateAfterOpenFile(state, path: path, persist: true)
        XCTAssertEqual(state.active, .file(path))
        XCTAssertTrue(state.isActive)
        XCTAssertEqual(state.savedOpenRefPath, path)
        XCTAssertEqual(state.lastRefFilePath, path)
        XCTAssertNil(state.lastClipboardText)

        // 按 F7（目前開著）→ 決定收合
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: state, hasCurrentFile: true),
            .closeCurrent
        )

        // 收合（clearSaved: true）：清 refKey、保留 lastRefKey
        state = CodeLabView.refStateAfterClose(state, clearSaved: true)
        XCTAssertEqual(state.active, .none)
        XCTAssertFalse(state.isActive)
        XCTAssertNil(state.savedOpenRefPath)
        XCTAssertEqual(state.lastRefFilePath, path)
        XCTAssertNil(state.lastClipboardText)

        // 再按 F7（目前關著）→ 叫回同一個資料夾範本檔
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: state, hasCurrentFile: true),
            .recallFile(path)
        )

        // 叫回成功後 refKey 與 lastRefKey 再度寫回
        state = CodeLabView.refStateAfterOpenFile(state, path: path, persist: true)
        XCTAssertEqual(state.active, .file(path))
        XCTAssertEqual(state.savedOpenRefPath, path)
        XCTAssertEqual(state.lastRefFilePath, path)
    }

    func testToggleWhenActiveAlwaysClosesCurrentEvenWithoutCurrentFile() {
        let fileState = CodeLabView.RefToggleState(
            active: .file("/tmp/a.cpp"),
            savedOpenRefPath: "/tmp/a.cpp",
            lastRefFilePath: "/tmp/a.cpp",
            lastClipboardText: nil
        )
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: fileState, hasCurrentFile: false),
            .closeCurrent
        )

        let clipState = CodeLabView.RefToggleState(
            active: .clipboard("int x = 1;"),
            savedOpenRefPath: nil,
            lastRefFilePath: nil,
            lastClipboardText: "int x = 1;"
        )
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: clipState, hasCurrentFile: false),
            .closeCurrent
        )
    }

    func testToggleWhenClosedAndNoCurrentFileReturnsNoCurrentFileError() {
        let state = CodeLabView.RefToggleState(
            active: .none,
            savedOpenRefPath: nil,
            lastRefFilePath: "/tmp/ref.cpp",
            lastClipboardText: nil
        )
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: state, hasCurrentFile: false),
            .errorNoCurrentFile
        )
    }

    // MARK: - B4' 同行程剪貼簿叫回 & 重開後資料夾叫回／剪貼簿叫不回

    func testOpenClipboardCloseAndSameSessionRecall() {
        let snippet = "int main() { return 0; }\n"
        var state = CodeLabView.RefToggleState()

        state = CodeLabView.refStateAfterOpenClipboard(state, text: snippet)
        XCTAssertEqual(state.active, .clipboard(snippet))
        XCTAssertNil(state.savedOpenRefPath)
        XCTAssertNil(state.lastRefFilePath)
        XCTAssertEqual(state.lastClipboardText, snippet)

        // F7 收合：記憶體內仍保留 lastClipboardText
        state = CodeLabView.refStateAfterClose(state, clearSaved: true)
        XCTAssertEqual(state.active, .none)
        XCTAssertNil(state.savedOpenRefPath)
        XCTAssertNil(state.lastRefFilePath)
        XCTAssertEqual(state.lastClipboardText, snippet)

        // 同行程內再按 F7：叫回剪貼簿範本
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: state, hasCurrentFile: true),
            .recallClipboard(snippet)
        )
    }

    func testFolderThenCloseThenRelaunchStaysClosedAndF7RecallsFile() {
        let path = "/tmp/demo/ref.cpp"
        var state = CodeLabView.RefToggleState()
        state = CodeLabView.refStateAfterOpenFile(state, path: path, persist: true)
        state = CodeLabView.refStateAfterClose(state, clearSaved: true)

        // 模擬重開 App：記憶體歸零，只讀回持久化鍵 savedOpenRefPath（refKey）與 lastRefFilePath（lastRefKey）
        let relaunched = CodeLabView.refStateAfterRelaunch(
            savedOpenRefPath: state.savedOpenRefPath,
            lastRefFilePath: state.lastRefFilePath
        )
        XCTAssertFalse(relaunched.isActive)
        XCTAssertNil(relaunched.savedOpenRefPath, "關閉後 refKey 必須已清除，重開才不會自動打開範例欄")
        XCTAssertEqual(relaunched.lastRefFilePath, path)
        XCTAssertNil(relaunched.lastClipboardText)

        // 重開後按 F7 可叫回上次資料夾範例檔
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: relaunched, hasCurrentFile: true),
            .recallFile(path)
        )
    }

    func testClipboardThenCloseThenRelaunchCannotRecall() {
        var state = CodeLabView.RefToggleState()
        state = CodeLabView.refStateAfterOpenClipboard(state, text: "print('hi')")
        state = CodeLabView.refStateAfterClose(state, clearSaved: true)

        let relaunched = CodeLabView.refStateAfterRelaunch(
            savedOpenRefPath: state.savedOpenRefPath,
            lastRefFilePath: state.lastRefFilePath
        )
        XCTAssertFalse(relaunched.isActive)
        XCTAssertNil(relaunched.savedOpenRefPath)
        XCTAssertNil(relaunched.lastRefFilePath)
        XCTAssertNil(relaunched.lastClipboardText)

        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: relaunched, hasCurrentFile: true),
            .noRefToRecall
        )
    }

    func testFolderThenClipboardThenRelaunchDoesNotRecallStaleFolder() {
        var state = CodeLabView.RefToggleState()
        state = CodeLabView.refStateAfterOpenFile(state, path: "/tmp/demo/old.cpp", persist: true)
        state = CodeLabView.refStateAfterClose(state, clearSaved: true)
        // 之後改貼剪貼簿範本：應覆蓋上次記憶，清掉舊的 lastRefFilePath
        state = CodeLabView.refStateAfterOpenClipboard(state, text: "int clip = 42;")
        XCTAssertNil(state.lastRefFilePath)
        state = CodeLabView.refStateAfterClose(state, clearSaved: true)
        XCTAssertNil(state.lastRefFilePath)
        XCTAssertEqual(state.lastClipboardText, "int clip = 42;")

        // 重開後不能把過時的 old.cpp 叫回來，必須是 .noRefToRecall
        let relaunched = CodeLabView.refStateAfterRelaunch(
            savedOpenRefPath: state.savedOpenRefPath,
            lastRefFilePath: state.lastRefFilePath
        )
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: relaunched, hasCurrentFile: true),
            .noRefToRecall
        )
    }

    func testClipboardThenFolderClearsClipboardMemory() {
        var state = CodeLabView.RefToggleState()
        state = CodeLabView.refStateAfterOpenClipboard(state, text: "clip")
        state = CodeLabView.refStateAfterOpenFile(state, path: "/tmp/demo/new.cpp", persist: true)
        XCTAssertNil(state.lastClipboardText)
        XCTAssertEqual(state.lastRefFilePath, "/tmp/demo/new.cpp")

        state = CodeLabView.refStateAfterClose(state, clearSaved: true)
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: state, hasCurrentFile: true),
            .recallFile("/tmp/demo/new.cpp")
        )
    }

    // MARK: - 其他關閉路徑（範例檔被刪 / 開到同檔自動關）

    func testDeletedFileCloseClearsLastRefMemory() {
        var state = CodeLabView.RefToggleState()
        state = CodeLabView.refStateAfterOpenFile(state, path: "/tmp/demo/gone.cpp", persist: true)
        // checkRefStillExists 發現檔案被刪：clearLastMemory = true
        state = CodeLabView.refStateAfterClose(state, clearSaved: true, clearLastMemory: true)
        XCTAssertFalse(state.isActive)
        XCTAssertNil(state.savedOpenRefPath)
        XCTAssertNil(state.lastRefFilePath)
        XCTAssertNil(state.lastClipboardText)
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: state, hasCurrentFile: true),
            .noRefToRecall
        )
    }

    func testSameFileAutoClosePreservesLastRefPath() {
        let path = "/tmp/demo/ref.cpp"
        var state = CodeLabView.RefToggleState()
        state = CodeLabView.refStateAfterOpenFile(state, path: path, persist: true)
        // handleRightFileOpened 開到同檔自動關：clearSaved = true，但仍保留 lastRefFilePath
        state = CodeLabView.refStateAfterClose(state, clearSaved: true, clearLastMemory: false)
        XCTAssertFalse(state.isActive)
        XCTAssertNil(state.savedOpenRefPath)
        XCTAssertEqual(state.lastRefFilePath, path)
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: state, hasCurrentFile: true),
            .recallFile(path)
        )
    }

    func testShouldClearLastRefOnMissingFileCanonicalMatch() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codelab-reftoggle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFile = tempDir.appendingPathComponent("target.cpp")
        try "int main() {}".write(to: realFile, atomically: true, encoding: .utf8)
        let linkFile = tempDir.appendingPathComponent("alias.cpp")
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)
        let otherFile = tempDir.appendingPathComponent("other.cpp")
        try "int x = 1;".write(to: otherFile, atomically: true, encoding: .utf8)

        XCTAssertTrue(CodeLabView.shouldClearLastRefOnMissingFile(
            missingPath: linkFile.path,
            lastRefFilePath: realFile.path
        ))
        XCTAssertFalse(CodeLabView.shouldClearLastRefOnMissingFile(
            missingPath: otherFile.path,
            lastRefFilePath: realFile.path
        ))
        XCTAssertFalse(CodeLabView.shouldClearLastRefOnMissingFile(
            missingPath: realFile.path,
            lastRefFilePath: nil
        ))
        XCTAssertEqual(
            CodeLabView.normalizedCanonicalPath(linkFile.path),
            CodeLabView.normalizedCanonicalPath(realFile.path)
        )
    }

    // MARK: - 寫入掛鉤保護（layoutBHookAllowed）

    func testRefToggleHookWriteGuardRequiresStateDir() {
        // 唯讀查詢
        XCTAssertTrue(CodeLabView.isRefToggleTestAction("reftogglestate"))
        XCTAssertFalse(CodeLabView.isRefToggleWriteAction("reftogglestate"))

        // 所有寫入／互動掛鉤皆必須歸類為寫入動作
        let writeActions = [
            "f7key",
            "f7composing",
            "f7repeat",
            "f7reverse",
            "refclosebtn",
            "reftoggleclose",
            "reftogglefocusref",
            "reftogglefocusweb",
            "reftogglepaste",
            "reftogglepaste=codenv-test-pb",
            "reftoggleopen=ref.cpp",
            "reftoggleopenright=main.cpp",
        ]
        for act in writeActions {
            XCTAssertTrue(CodeLabView.isRefToggleTestAction(act), "\(act) 應被識別為 F7 測試掛鉤")
            XCTAssertTrue(CodeLabView.isRefToggleWriteAction(act), "\(act) 應被識別為需要 --state-dir 的寫入掛鉤")
        }

        // 不相關掛鉤不可誤攔
        XCTAssertFalse(CodeLabView.isRefToggleTestAction("refopen=ref.cpp"))
        XCTAssertFalse(CodeLabView.isRefToggleTestAction("layoutb"))
        XCTAssertFalse(CodeLabView.isRefToggleTestAction("unknown"))

        // layoutBHookAllowed 守門
        XCTAssertFalse(CodeLabView.layoutBHookAllowed(args: ["Workbench"]))
        XCTAssertFalse(CodeLabView.layoutBHookAllowed(args: ["Workbench", "--background"]))
        XCTAssertTrue(CodeLabView.layoutBHookAllowed(args: ["Workbench", "--state-dir", "/tmp/codenv-test"]))
    }

    // MARK: - 獨立 UserDefaults Suite 模擬持久化（不碰正式 domain）

    func testIsolatedUserDefaultsRoundTripForRefAndLastRefKeys() {
        let suiteName = "codenv-test-reftoggle-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("無法建立獨立 UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let refKey = CodeLabView.refPersistenceKey(prefix: "codelab.ref.", chatKey: "chat-a")
        let lastKey = CodeLabView.refPersistenceKey(prefix: "codelab.lastRef.", chatKey: "chat-a")

        var state = CodeLabView.RefToggleState()
        state = CodeLabView.refStateAfterOpenFile(state, path: "/tmp/demo/ref.cpp", persist: true)
        defaults.set(state.savedOpenRefPath, forKey: refKey)
        defaults.set(state.lastRefFilePath, forKey: lastKey)

        // 關閉：清 refKey、保留 lastRefKey
        state = CodeLabView.refStateAfterClose(state, clearSaved: true)
        defaults.removeObject(forKey: refKey)
        if let last = state.lastRefFilePath {
            defaults.set(last, forKey: lastKey)
        } else {
            defaults.removeObject(forKey: lastKey)
        }

        // 模擬重開後從同一個獨立 suite 讀回
        let relaunched = CodeLabView.refStateAfterRelaunch(
            savedOpenRefPath: defaults.string(forKey: refKey),
            lastRefFilePath: defaults.string(forKey: lastKey)
        )
        XCTAssertNil(relaunched.savedOpenRefPath)
        XCTAssertEqual(relaunched.lastRefFilePath, "/tmp/demo/ref.cpp")
        XCTAssertEqual(
            CodeLabView.decideRefToggle(state: relaunched, hasCurrentFile: true),
            .recallFile("/tmp/demo/ref.cpp")
        )
    }

    // MARK: - 被動關閉不搶焦點（靜態檢查）

    func testPassiveCloseRefPathsDoNotStealFocus() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let codeLabURL = repoRoot.appendingPathComponent("Sources/Workbench/CodeLab.swift")
        let source = try String(contentsOf: codeLabURL, encoding: .utf8)

        func extractMethod(_ signature: String) -> String? {
            let lines = source.components(separatedBy: "\n")
            guard let startIdx = lines.firstIndex(where: { $0.contains(signature) }) else { return nil }
            let startLine = lines[startIdx]
            let indent = startLine.prefix { $0 == " " || $0 == "\t" }.count
            var endIdx = lines.count
            for idx in (startIdx + 1)..<lines.count {
                let line = lines[idx]
                let trimmed = line.drop { $0 == " " || $0 == "\t" }
                if trimmed.isEmpty || trimmed.hasPrefix("//") { continue }
                let curIndent = line.count - trimmed.count
                if curIndent <= indent, trimmed.range(of: #"^(?:@objc\s+|@discardableResult\s+)?(?:(?:private|fileprivate|internal|public|override|static|final)\s+)*func\b"#, options: .regularExpression) != nil {
                    endIdx = idx
                    break
                }
                if curIndent < indent && trimmed.hasPrefix("}") {
                    endIdx = idx
                    break
                }
            }
            return lines[startIdx..<endIdx].joined(separator: "\n")
        }

        for sig in ["private func handleRightFileOpened(", "func checkRefStillExists("] {
            let body = try XCTUnwrap(extractMethod(sig), "找不到函式：\(sig)")
            XCTAssertTrue(body.contains("closeRef("), "\(sig) 應呼叫 closeRef")
            XCTAssertTrue(body.contains("focusEditor: false"), "\(sig) 被動關閉必須明確傳 focusEditor: false")
            XCTAssertFalse(body.contains("focusEditor: true"), "\(sig) 被動關閉不可傳 focusEditor: true")
            XCTAssertFalse(body.contains("focusEditor: isFocusInsideCodeLabView()"), "\(sig) 被動關閉不可傳 isFocusInsideCodeLabView()")
        }
    }
}
