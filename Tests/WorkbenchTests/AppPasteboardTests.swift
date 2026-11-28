import AppKit
import Foundation
import XCTest
@testable import Workbench

/// `AppPasteboard` 單元測試。
/// 全程只對 `NSPasteboard.withUniqueName()` 寫入，絕不觸碰使用者 `.general` 剪貼簿。
final class AppPasteboardTests: XCTestCase {
    private var uniquePasteboards: [NSPasteboard] = []

    override func setUp() {
        super.setUp()
        XCTAssertTrue(AppPasteboard.resetForTesting())
    }

    override func tearDown() {
        XCTAssertTrue(AppPasteboard.resetForTesting())
        for pb in uniquePasteboards {
            pb.releaseGlobally()
        }
        uniquePasteboards.removeAll()
        super.tearDown()
    }

    private func makeUniquePasteboard() -> NSPasteboard {
        let pb = NSPasteboard.withUniqueName()
        uniquePasteboards.append(pb)
        return pb
    }

    private func decodeJSON(_ text: String) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8))
        let obj = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(obj as? [String: Any])
    }

    // MARK: - 1. 寫入計數與測試 seam

    func testCopyIncrementsWriteCountAndWritesToUniquePasteboard() {
        let pb = makeUniquePasteboard()
        XCTAssertTrue(AppPasteboard.setTargetPasteboardForTesting(pb))
        XCTAssertEqual(AppPasteboard.generalWriteCount, 0)
        XCTAssertNil(AppPasteboard.lastWriteSource)

        let firstOK = AppPasteboard.copy("hello-clipboard-1")
        XCTAssertTrue(firstOK)
        XCTAssertEqual(AppPasteboard.generalWriteCount, 1)
        XCTAssertEqual(pb.string(forType: .string), "hello-clipboard-1")
        XCTAssertEqual(AppPasteboard.readForPaste().string(forType: .string), "hello-clipboard-1")
        XCTAssertTrue(AppPasteboard.lastWriteSource?.contains("AppPasteboardTests.swift") == true)
        XCTAssertFalse(AppPasteboard.lastWriteSource?.contains("hello-clipboard-1") == true)

        let secondOK = AppPasteboard.copy("hello-clipboard-2", source: "CustomTag:42")
        XCTAssertTrue(secondOK)
        XCTAssertEqual(AppPasteboard.generalWriteCount, 2)
        XCTAssertEqual(pb.string(forType: .string), "hello-clipboard-2")
        XCTAssertEqual(AppPasteboard.lastWriteSource, "CustomTag:42")
    }

    func testCopyFromBackgroundThreadRunsOnMainAndIncrementsCount() {
        let pb = makeUniquePasteboard()
        XCTAssertTrue(AppPasteboard.setTargetPasteboardForTesting(pb))

        let done = expectation(description: "background copy completes via DispatchQueue.main.sync")
        var copiedOK = false
        var wasOffMainBeforeCall = false

        DispatchQueue.global(qos: .userInitiated).async {
            wasOffMainBeforeCall = !Thread.isMainThread
            copiedOK = AppPasteboard.copy("from-background-thread")
            done.fulfill()
        }

        wait(for: [done], timeout: 5.0)
        XCTAssertTrue(wasOffMainBeforeCall)
        XCTAssertTrue(copiedOK)
        XCTAssertEqual(AppPasteboard.generalWriteCount, 1)
        XCTAssertEqual(pb.string(forType: .string), "from-background-thread")
    }

    func testConcurrentCopiesMaintainExactCount() {
        let pb = makeUniquePasteboard()
        XCTAssertTrue(AppPasteboard.setTargetPasteboardForTesting(pb))

        let total = 12
        let expectations = (0..<total).map { i in expectation(description: "copy-\(i)") }
        for i in 0..<total {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = AppPasteboard.copy("concurrent-\(i)")
                expectations[i].fulfill()
            }
        }

        wait(for: expectations, timeout: 10.0)
        XCTAssertEqual(AppPasteboard.generalWriteCount, total)
        XCTAssertNotNil(pb.string(forType: .string))
    }

    // MARK: - 2. 掛鉤 pasteboard-write-count 放行條件與 JSON 契約

    func testWriteCountHookAllowedRequiresLayoutBHookAllowedAndStateDir() {
        XCTAssertTrue(AppPasteboard.writeCountHookAllowed(args: ["Workbench", "--state-dir", "/private/tmp/codenv-test/t"]))
        XCTAssertTrue(AppPasteboard.writeCountHookAllowed(args: ["--state-dir", "/tmp/isolated", "--background"]))

        XCTAssertFalse(AppPasteboard.writeCountHookAllowed(args: []))
        XCTAssertFalse(AppPasteboard.writeCountHookAllowed(args: ["Workbench"]))
        XCTAssertFalse(AppPasteboard.writeCountHookAllowed(args: ["Workbench", "--background"]))
        XCTAssertFalse(AppPasteboard.writeCountHookAllowed(args: ["Workbench", "--state-dir=/tmp/t"]))
    }

    func testWriteCountHookRejectsProductionWithoutStateDir() throws {
        for prodArgs in [["Workbench"], ["Workbench", "--background"], []] {
            let json = AppPasteboard.writeCountHookJSON(args: prodArgs)
            XCTAssertFalse(json.contains("\n"), "掛鉤回應必須是單行 JSON")
            let obj = try decodeJSON(json)
            XCTAssertEqual(obj["ok"] as? Bool, false, "無 --state-dir 時必須明確拒絕")
            XCTAssertNil(obj["count"], "無 --state-dir 不可回傳 count 或 fallback 成 0")
            let err = try XCTUnwrap(obj["error"] as? String)
            XCTAssertFalse(err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    func testWriteCountHookReturnsIntegerCountAndNeverLeaksClipboardContent() throws {
        let pb = makeUniquePasteboard()
        XCTAssertTrue(AppPasteboard.setTargetPasteboardForTesting(pb))

        let stateArgs = ["Workbench", "--state-dir", "/private/tmp/codenv-test/pb-test"]
        let beforeJSON = AppPasteboard.writeCountHookJSON(args: stateArgs)
        let beforeObj = try decodeJSON(beforeJSON)
        XCTAssertEqual(beforeObj["ok"] as? Bool, true)
        XCTAssertEqual(beforeObj["count"] as? Int, 0)
        XCTAssertNil(beforeObj["lastSource"])

        let secret = "SENSITIVE_CLIPBOARD_TOKEN_MUST_NOT_APPEAR_IN_HOOK_987654"
        AppPasteboard.copy(secret)

        let afterJSON = AppPasteboard.writeCountHookJSON(args: stateArgs)
        XCTAssertFalse(afterJSON.contains("\n"))
        XCTAssertFalse(afterJSON.contains(secret), "掛鉤回應絕不可包含剪貼簿內容")
        let afterObj = try decodeJSON(afterJSON)
        XCTAssertEqual(afterObj["ok"] as? Bool, true)
        XCTAssertEqual(afterObj["count"] as? Int, 1)
        let src = try XCTUnwrap(afterObj["lastSource"] as? String)
        XCTAssertTrue(src.contains("AppPasteboardTests.swift"))
    }

    // MARK: - 3. 測試 seam 隔離守門

    func testSeamRejectedOutsideTestingContext() {
        let pb = makeUniquePasteboard()
        XCTAssertFalse(AppPasteboard.seamAllowed(args: ["Workbench"], env: [:], hasXCTest: false))
        XCTAssertFalse(AppPasteboard.setTargetPasteboardForTesting(pb, args: ["Workbench"], env: [:], hasXCTest: false))
        XCTAssertFalse(AppPasteboard.resetForTesting(args: ["Workbench"], env: [:], hasXCTest: false))

        XCTAssertTrue(AppPasteboard.seamAllowed(args: ["Workbench", "--state-dir", "/tmp/t"], env: [:], hasXCTest: false))
        XCTAssertTrue(AppPasteboard.seamAllowed(args: ["Workbench"], env: ["XCTestConfigurationFilePath": "/tmp/a.xctestconfiguration"], hasXCTest: false))
    }
}
