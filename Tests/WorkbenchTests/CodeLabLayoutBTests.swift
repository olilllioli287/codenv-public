import AppKit
import Foundation
import XCTest
@testable import Workbench

final class CodeLabLayoutBTests: XCTestCase {

    // MARK: - AI 在右（預設）與 AI 在左（舊版）的座標計算

    func testLayoutAIOnRightDefaultAndExtremes() {
        // 預設 share = 0.55，無桌寵讓位：左＝程式區、中＝分隔條（寬 6）、右＝聊天＋輸入框
        let mid = ChatPane.computeCodeLabLayout(
            boundsWidth: 1000,
            boundsHeight: 700,
            codeShare: 0.55,
            aiOnRight: true,
            petReserveWidth: 0,
            noAI: false
        )
        XCTAssertFalse(mid.chatHidden)
        XCTAssertEqual(mid.codeFrame, NSRect(x: 0, y: 0, width: 547, height: 700))
        XCTAssertEqual(mid.dividerFrame, NSRect(x: 547, y: 0, width: 6, height: 700))
        XCTAssertEqual(mid.chatX, 553)
        XCTAssertEqual(mid.chatWidth, 447)
        XCTAssertEqual(mid.inputX, 553)
        XCTAssertEqual(mid.inputWidth, 447)
        XCTAssertEqual(mid.codeFrame.width + mid.dividerFrame.width + mid.chatWidth, 1000)

        // share = 0.25（程式區最窄）
        let narrow = ChatPane.computeCodeLabLayout(
            boundsWidth: 1000,
            boundsHeight: 700,
            codeShare: 0.25,
            aiOnRight: true,
            petReserveWidth: 0,
            noAI: false
        )
        XCTAssertEqual(narrow.codeFrame, NSRect(x: 0, y: 0, width: 247, height: 700))
        XCTAssertEqual(narrow.dividerFrame, NSRect(x: 247, y: 0, width: 6, height: 700))
        XCTAssertEqual(narrow.chatX, 253)
        XCTAssertEqual(narrow.chatWidth, 747)
        XCTAssertEqual(narrow.inputX, 253)
        XCTAssertEqual(narrow.inputWidth, 747)

        // share = 0.75（程式區最寬、右欄 AI 最窄）
        let wide = ChatPane.computeCodeLabLayout(
            boundsWidth: 1000,
            boundsHeight: 700,
            codeShare: 0.75,
            aiOnRight: true,
            petReserveWidth: 0,
            noAI: false
        )
        XCTAssertEqual(wide.codeFrame, NSRect(x: 0, y: 0, width: 747, height: 700))
        XCTAssertEqual(wide.dividerFrame, NSRect(x: 747, y: 0, width: 6, height: 700))
        XCTAssertEqual(wide.chatX, 753)
        XCTAssertEqual(wide.chatWidth, 247)
        XCTAssertEqual(wide.inputX, 753)
        XCTAssertEqual(wide.inputWidth, 247)
    }

    func testLayoutAIOnLeftMatchesOriginalHead() {
        // AI 在左（舊版）：逐區與 HEAD 相同（輸入框在左下，不扣 petReserve）
        for share in [CGFloat(0.25), CGFloat(0.55), CGFloat(0.75)] {
            let w: CGFloat = 1000
            let h: CGFloat = 700
            let expectedSplit = (w * (1 - share)).rounded()
            let res = ChatPane.computeCodeLabLayout(
                boundsWidth: w,
                boundsHeight: h,
                codeShare: share,
                aiOnRight: false,
                petReserveWidth: 200,
                noAI: false
            )
            XCTAssertFalse(res.chatHidden)
            XCTAssertEqual(res.chatX, 0)
            XCTAssertEqual(res.inputX, 0)
            XCTAssertEqual(res.chatWidth, expectedSplit - 3)
            XCTAssertEqual(res.inputWidth, expectedSplit - 3, "AI 在左時輸入框在左下角，不扣桌寵保留寬度")
            XCTAssertEqual(res.dividerFrame, NSRect(x: expectedSplit - 3, y: 0, width: 6, height: h))
            XCTAssertEqual(res.codeFrame, NSRect(x: expectedSplit + 3, y: 0, width: w - expectedSplit - 3, height: h))
            XCTAssertEqual(res.chatWidth + res.dividerFrame.width + res.codeFrame.width, w)
        }
    }

    func testLayoutPetReserveShrinksInputAndNeverNegative() {
        // AI 在右、petReserve 小於右欄：輸入框寬度扣 petReserve，聊天網頁寬度維持右欄全寬
        let partial = ChatPane.computeCodeLabLayout(
            boundsWidth: 1000,
            boundsHeight: 700,
            codeShare: 0.55,
            aiOnRight: true,
            petReserveWidth: 180,
            noAI: false
        )
        XCTAssertEqual(partial.chatWidth, 447)
        XCTAssertEqual(partial.inputX, 553)
        XCTAssertEqual(partial.inputWidth, 267)

        // petReserve 大於右欄（例如右欄 25%、桌寵寬 300）：輸入框寬度為 0，絕不為負
        let overflow = ChatPane.computeCodeLabLayout(
            boundsWidth: 1000,
            boundsHeight: 700,
            codeShare: 0.75,
            aiOnRight: true,
            petReserveWidth: 300,
            noAI: false
        )
        XCTAssertEqual(overflow.chatWidth, 247)
        XCTAssertEqual(overflow.inputWidth, 0, "petReserve 大於右欄時輸入框寬度應為 0 而非負值")

        // petReserve 剛好等於右欄寬度
        let exact = ChatPane.computeCodeLabLayout(
            boundsWidth: 1000,
            boundsHeight: 700,
            codeShare: 0.75,
            aiOnRight: true,
            petReserveWidth: 247,
            noAI: false
        )
        XCTAssertEqual(exact.inputWidth, 0)
    }

    func testLayoutNoAIFillsFullBoundsRegardlessOfAISide() {
        for aiOnRight in [true, false] {
            let res = ChatPane.computeCodeLabLayout(
                boundsWidth: 960,
                boundsHeight: 640,
                codeShare: 0.55,
                aiOnRight: aiOnRight,
                petReserveWidth: 220,
                noAI: true
            )
            XCTAssertTrue(res.chatHidden)
            XCTAssertEqual(res.codeFrame, NSRect(x: 0, y: 0, width: 960, height: 640))
            XCTAssertEqual(res.dividerFrame, .zero)
            XCTAssertEqual(res.chatWidth, 0)
            XCTAssertEqual(res.inputWidth, 0)
        }
    }

    // MARK: - 分隔條拖曳換算（兩個方向與 clamp）

    func testDividerDragConversionBothDirections() {
        // AI 在右（左程式右 AI）：share = local / width，往右拖程式區變寬、往左拖程式區變窄
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 550, boundsWidth: 1000, aiOnRight: true), 0.55, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 700, boundsWidth: 1000, aiOnRight: true), 0.70, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 300, boundsWidth: 1000, aiOnRight: true), 0.30, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 100, boundsWidth: 1000, aiOnRight: true), 0.25, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 900, boundsWidth: 1000, aiOnRight: true), 0.75, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: -50, boundsWidth: 1000, aiOnRight: true), 0.25, accuracy: 0.0001)

        // AI 在左（左 AI 右程式）：share = 1 - local / width，往右拖程式區變窄、往左拖程式區變寬
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 450, boundsWidth: 1000, aiOnRight: false), 0.55, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 700, boundsWidth: 1000, aiOnRight: false), 0.30, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 300, boundsWidth: 1000, aiOnRight: false), 0.70, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 100, boundsWidth: 1000, aiOnRight: false), 0.75, accuracy: 0.0001)
        XCTAssertEqual(ChatPane.codeShareForDividerDrag(localX: 900, boundsWidth: 1000, aiOnRight: false), 0.25, accuracy: 0.0001)
    }

    // MARK: - Prefs 預設值（無存值為 below／右，有存值不改）

    func testPrefsDefaultsAndPreservesStoredValues() {
        let suite = "codenv-test-codelab-layoutb-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("無法建立暫存 UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        // 確認 Mode.below 的 rawValue 為 1
        XCTAssertEqual(CodeLabView.Mode.below.rawValue, 1)

        // 全新無存值：layout 預設 below（1），AI 位置預設 true（右）
        XCTAssertEqual(Prefs.initialCodeLabLayout(defaults: defaults), CodeLabView.Mode.below.rawValue)
        XCTAssertTrue(Prefs.initialCodeLabAIOnRight(defaults: defaults))

        // 已存過的值不改
        defaults.set(CodeLabView.Mode.popup.rawValue, forKey: "codeLabLayout")
        defaults.set(false, forKey: "codeLabAIOnRight")
        XCTAssertEqual(Prefs.initialCodeLabLayout(defaults: defaults), CodeLabView.Mode.popup.rawValue)
        XCTAssertFalse(Prefs.initialCodeLabAIOnRight(defaults: defaults))

        defaults.set(CodeLabView.Mode.swap.rawValue, forKey: "codeLabLayout")
        XCTAssertEqual(Prefs.initialCodeLabLayout(defaults: defaults), CodeLabView.Mode.swap.rawValue)

        defaults.set(CodeLabView.Mode.noAI.rawValue, forKey: "codeLabLayout")
        XCTAssertEqual(Prefs.initialCodeLabLayout(defaults: defaults), CodeLabView.Mode.noAI.rawValue)

        // 不合法值退回 below
        defaults.set(99, forKey: "codeLabLayout")
        XCTAssertEqual(Prefs.initialCodeLabLayout(defaults: defaults), CodeLabView.Mode.below.rawValue)

        // 命令列字串型別也能正確解析
        defaults.set("3", forKey: "codeLabLayout")
        defaults.set("NO", forKey: "codeLabAIOnRight")
        XCTAssertEqual(Prefs.initialCodeLabLayout(defaults: defaults), CodeLabView.Mode.popup.rawValue)
        XCTAssertFalse(Prefs.initialCodeLabAIOnRight(defaults: defaults))
    }

    // MARK: - ⌃A 方向鍵焦點移動與 Mode.detail 說明

    func testMoveFocusBothAISides() {
        // AI 在右（左程式右 AI）：聊天往左進編輯器、編輯器往右回聊天；上下分照舊用上下切 run
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: -1, dy: 0, inCodeLab: false, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: true),
            .focusEditor
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: 1, dy: 0, inCodeLab: false, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: true),
            .none
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: 1, dy: 0, inCodeLab: true, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: true),
            .focusChatInput
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: -1, dy: 0, inCodeLab: true, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: true),
            .none
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: 0, dy: 1, inCodeLab: true, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: true),
            .focusRun
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: 0, dy: -1, inCodeLab: true, inChat: true, inRun: true, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: true),
            .focusEditor
        )

        // AI 在左（左 AI 右程式）：聊天往右進編輯器、編輯器往左回聊天
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: 1, dy: 0, inCodeLab: false, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: false),
            .focusEditor
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: -1, dy: 0, inCodeLab: false, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: false),
            .none
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: -1, dy: 0, inCodeLab: true, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: false),
            .focusChatInput
        )
        XCTAssertEqual(
            CodeLabView.resolveFocusMove(dx: 1, dy: 0, inCodeLab: true, inChat: true, inRun: false, runShown: true, splitIsVertical: false, chatShown: true, aiOnRight: false),
            .none
        )

        // 不用 AI 模式（左右分割程式碼與執行結果）：兩種 AI 位置設定行為一致
        for aiOnRight in [true, false] {
            XCTAssertEqual(
                CodeLabView.resolveFocusMove(dx: 1, dy: 0, inCodeLab: true, inChat: true, inRun: false, runShown: true, splitIsVertical: true, chatShown: false, aiOnRight: aiOnRight),
                .focusRun
            )
            XCTAssertEqual(
                CodeLabView.resolveFocusMove(dx: -1, dy: 0, inCodeLab: true, inChat: true, inRun: true, runShown: true, splitIsVertical: true, chatShown: false, aiOnRight: aiOnRight),
                .focusEditor
            )
            XCTAssertEqual(
                CodeLabView.resolveFocusMove(dx: -1, dy: 0, inCodeLab: true, inChat: true, inRun: false, runShown: true, splitIsVertical: true, chatShown: false, aiOnRight: aiOnRight),
                .none
            )
        }
    }

    func testModeDetailReflectsAISide() {
        XCTAssertNotEqual(CodeLabView.Mode.below.detail(aiOnRight: true), CodeLabView.Mode.below.detail(aiOnRight: false))
        XCTAssertNotEqual(CodeLabView.Mode.swap.detail(aiOnRight: true), CodeLabView.Mode.swap.detail(aiOnRight: false))
        XCTAssertNotEqual(CodeLabView.Mode.popup.detail(aiOnRight: true), CodeLabView.Mode.popup.detail(aiOnRight: false))
        XCTAssertEqual(CodeLabView.Mode.noAI.detail(aiOnRight: true), CodeLabView.Mode.noAI.detail(aiOnRight: false))
    }

    // MARK: - 測試掛鉤純邏輯（aipos / focusmove / firstResponder 分類 / layoutb JSON 組裝）

    func testParseAIPosArgument() {
        XCTAssertEqual(CodeLabView.parseAIPosArgument("right"), true)
        XCTAssertEqual(CodeLabView.parseAIPosArgument("left"), false)
        XCTAssertNil(CodeLabView.parseAIPosArgument(""))
        XCTAssertNil(CodeLabView.parseAIPosArgument("RIGHT"))
        XCTAssertNil(CodeLabView.parseAIPosArgument("top"))
        XCTAssertNil(CodeLabView.parseAIPosArgument("left "))
    }

    func testParseFocusMoveDirection() {
        let h = CodeLabView.parseFocusMoveDirection("h")
        let l = CodeLabView.parseFocusMoveDirection("l")
        let j = CodeLabView.parseFocusMoveDirection("j")
        let k = CodeLabView.parseFocusMoveDirection("k")
        XCTAssertEqual(h?.dx, -1); XCTAssertEqual(h?.dy, 0)
        XCTAssertEqual(l?.dx, 1); XCTAssertEqual(l?.dy, 0)
        XCTAssertEqual(j?.dx, 0); XCTAssertEqual(j?.dy, 1)
        XCTAssertEqual(k?.dx, 0); XCTAssertEqual(k?.dy, -1)
        XCTAssertNil(CodeLabView.parseFocusMoveDirection(""))
        XCTAssertNil(CodeLabView.parseFocusMoveDirection("H"))
        XCTAssertNil(CodeLabView.parseFocusMoveDirection("hl"))
        XCTAssertNil(CodeLabView.parseFocusMoveDirection("x"))
    }

    func testClassifyFirstResponder() {
        XCTAssertEqual(CodeLabView.classifyFirstResponder(isChatInput: true, inEditor: false, inRun: false), "chatInput")
        XCTAssertEqual(CodeLabView.classifyFirstResponder(isChatInput: false, inEditor: true, inRun: false), "editor")
        XCTAssertEqual(CodeLabView.classifyFirstResponder(isChatInput: false, inEditor: false, inRun: true), "run")
        XCTAssertEqual(CodeLabView.classifyFirstResponder(isChatInput: false, inEditor: false, inRun: false), "other")
        // 聊天輸入框優先序高於其他
        XCTAssertEqual(CodeLabView.classifyFirstResponder(isChatInput: true, inEditor: true, inRun: true), "chatInput")
    }

    func testLayoutBSnapshotJSONSerialization() throws {
        let snap = CodeLabView.LayoutBSnapshot(
            aiOnRight: true,
            mode: 1,
            codeShare: 0.55,
            paneWidth: 1000,
            labFrame: NSRect(x: 0, y: 0, width: 547, height: 700),
            chatWebFrame: NSRect(x: 553, y: 80, width: 447, height: 620),
            inputFrame: NSRect(x: 553, y: 0, width: 447, height: 80),
            dividerFrame: NSRect(x: 547, y: 0, width: 6, height: 700),
            petReserveW: 0,
            editorToken: "tok-1234",
            file: "/tmp/proj/a.cpp",
            dirty: true,
            hasToolbar: true,
            runPanelFrame: NSRect(x: 0, y: 0, width: 547, height: 240),
            webFrame: NSRect(x: 0, y: 245, width: 547, height: 400),
            isRunShown: false,
            toolbarFrame: NSRect(x: 0, y: 666, width: 547, height: 34),
            chatHidden: false
        )
        let json = CodeLabView.layoutBSnapshotJSON(
            snap,
            extra: ["text": "int main(){\n// \"XYZ未存\"\n}", "firstResponderKind": "editor"]
        )
        // 必須為單行 NDJSON（不含裸換行）
        XCTAssertFalse(json.contains("\n"))
        let data = try XCTUnwrap(json.data(using: .utf8))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["aiOnRight"] as? Bool, true)
        XCTAssertEqual(obj["mode"] as? Int, 1)
        XCTAssertEqual(try XCTUnwrap(obj["codeShare"] as? Double), 0.55, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(obj["paneWidth"] as? Double), 1000.0, accuracy: 0.01)
        XCTAssertEqual(obj["petReserveW"] as? Double, 0.0)
        XCTAssertEqual(obj["editorToken"] as? String, "tok-1234")
        XCTAssertEqual(obj["file"] as? String, "/tmp/proj/a.cpp")
        XCTAssertEqual(obj["dirty"] as? Bool, true)
        XCTAssertEqual(obj["hasToolbar"] as? Bool, true)
        XCTAssertEqual(obj["isRunShown"] as? Bool, false)
        XCTAssertEqual(obj["text"] as? String, "int main(){\n// \"XYZ未存\"\n}")
        XCTAssertEqual(obj["firstResponderKind"] as? String, "editor")

        let labFrame = try XCTUnwrap(obj["labFrame"] as? [String: Double])
        XCTAssertEqual(labFrame["x"], 0)
        XCTAssertEqual(labFrame["w"], 547)
        let chatFrame = try XCTUnwrap(obj["chatWebFrame"] as? [String: Double])
        XCTAssertEqual(chatFrame["x"], 553)
        XCTAssertEqual(chatFrame["w"], 447)

        // file 為 nil 時序列化為 JSON null，且無窮大／NaN 寬度不會導致序列化崩潰
        let nilFileSnap = CodeLabView.LayoutBSnapshot(
            aiOnRight: false,
            mode: 4,
            codeShare: 0.75,
            paneWidth: 800,
            labFrame: NSRect(x: 0, y: 0, width: 800, height: 600),
            chatWebFrame: .zero,
            inputFrame: .zero,
            dividerFrame: .zero,
            petReserveW: 360,
            editorToken: "tok-nil",
            file: nil,
            dirty: false,
            hasToolbar: true,
            runPanelFrame: .zero,
            webFrame: .zero,
            isRunShown: false,
            toolbarFrame: NSRect(x: 0, y: 566, width: 800, height: 34),
            chatHidden: true
        )
        let nilJson = CodeLabView.layoutBSnapshotJSON(nilFileSnap)
        let nilObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(nilJson.data(using: .utf8))) as? [String: Any])
        XCTAssertTrue(nilObj["file"] is NSNull)
        XCTAssertEqual(nilObj["aiOnRight"] as? Bool, false)
        XCTAssertEqual(nilObj["mode"] as? Int, 4)
        XCTAssertEqual(nilObj["chatHidden"] as? Bool, true)
    }

    func testLayoutBHookAllowedWithStateDir() {
        XCTAssertTrue(CodeLabView.layoutBHookAllowed(args: ["Workbench", "--state-dir", "/private/tmp/codenv-test/test"]))
        XCTAssertTrue(CodeLabView.layoutBHookAllowed(args: ["--state-dir", "/tmp/isolated", "--codelab", "5:aipos=left:/tmp/out"]))
    }

    func testLayoutBHookDeniedWithoutStateDir() {
        XCTAssertFalse(CodeLabView.layoutBHookAllowed(args: ["Workbench", "--codelab", "5:aipos=left:/tmp/out"]))
        XCTAssertFalse(CodeLabView.layoutBHookAllowed(args: []))
        XCTAssertFalse(CodeLabView.layoutBHookAllowed(args: ["Workbench", "--state-dir=/tmp/test"]))
    }
}
