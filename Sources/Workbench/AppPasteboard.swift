import AppKit
import Foundation

/// App 對系統一般剪貼簿（`.general`）的單一入口。
/// 所有對 `.general` 的寫入都必須經由此處，以便測試實例精準計數而不受外部程式或使用者複製影響。
/// 日後若需寫入其他型別到 `.general`，一律擴充在此並共用 `generalWriteCount`。
enum AppPasteboard {
    private static let lock = NSLock()
    private static var _generalWriteCount = 0
    private static var _lastWriteSource: String?
    private static var _testTargetPasteboard: NSPasteboard?

    /// 目前行程經由 `AppPasteboard` 寫入 `.general`（含測試 seam）的累計次數。
    static var generalWriteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _generalWriteCount
    }

    /// 最近一次寫入的呼叫端標記（僅檔名與行號，不含剪貼簿內容）。
    static var lastWriteSource: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastWriteSource
    }

    /// 測試用 seam 放行條件：僅限測試實例（`--state-dir`）或 XCTest 測試目標。
    static func seamAllowed(
        args: [String] = ProcessInfo.processInfo.arguments,
        env: [String: String] = ProcessInfo.processInfo.environment,
        hasXCTest: Bool = (NSClassFromString("XCTestCase") != nil)
    ) -> Bool {
        writeCountHookAllowed(args: args)
            || env["XCTestConfigurationFilePath"] != nil
            || hasXCTest
    }

    /// 測試掛鉤 `pasteboard-write-count` 放行條件：
    /// 明確以 AND 同時要求 `CodeLabView.layoutBHookAllowed(args:)` 與 `--state-dir`。
    static func writeCountHookAllowed(args: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        CodeLabView.layoutBHookAllowed(args: args) && args.contains("--state-dir")
    }

    /// 測試用 seam：注入目標剪貼簿（例如 `NSPasteboard.withUniqueName()`），避免單元測試碰使用者剪貼簿。
    /// 不繞過計數；非測試環境呼叫直接拒絕並回傳 `false`。
    @discardableResult
    static func setTargetPasteboardForTesting(
        _ pasteboard: NSPasteboard?,
        args: [String] = ProcessInfo.processInfo.arguments,
        env: [String: String] = ProcessInfo.processInfo.environment,
        hasXCTest: Bool = (NSClassFromString("XCTestCase") != nil)
    ) -> Bool {
        guard seamAllowed(args: args, env: env, hasXCTest: hasXCTest) else { return false }
        lock.lock()
        _testTargetPasteboard = pasteboard
        lock.unlock()
        return true
    }

    /// 測試用重置：歸零計數、清除呼叫端標記與測試目標剪貼簿。非測試環境呼叫直接拒絕。
    @discardableResult
    static func resetForTesting(
        args: [String] = ProcessInfo.processInfo.arguments,
        env: [String: String] = ProcessInfo.processInfo.environment,
        hasXCTest: Bool = (NSClassFromString("XCTestCase") != nil)
    ) -> Bool {
        guard seamAllowed(args: args, env: env, hasXCTest: hasXCTest) else { return false }
        lock.lock()
        _generalWriteCount = 0
        _lastWriteSource = nil
        _testTargetPasteboard = nil
        lock.unlock()
        return true
    }

    /// 寫入純文字到系統一般剪貼簿（於主執行緒執行）。
    /// 在 `clearContents()` 之前無條件將計數 +1（清空即視為寫入），並回傳 `setString` 的結果。
    @discardableResult
    static func copy(
        _ string: String,
        source: String? = nil,
        file: StaticString = #fileID,
        line: UInt = #line
    ) -> Bool {
        let callerTag = source ?? "\(file):\(line)"
        let perform: () -> Bool = {
            lock.lock()
            _generalWriteCount += 1
            _lastWriteSource = callerTag
            let target = _testTargetPasteboard ?? NSPasteboard.general
            lock.unlock()

            target.clearContents()
            return target.setString(string, forType: .string)
        }
        if Thread.isMainThread {
            return perform()
        }
        return DispatchQueue.main.sync(execute: perform)
    }

    /// 唯讀系統一般剪貼簿入口（供貼上與 CodeLab 從剪貼簿載入範本使用）。
    /// 呼叫端僅供讀取，不應對回傳值執行任何寫入 API。
    static func readForPaste() -> NSPasteboard {
        lock.lock()
        let target = _testTargetPasteboard ?? NSPasteboard.general
        lock.unlock()
        return target
    }

    /// 測試掛鉤 `pasteboard-write-count` 的單行 JSON 回應。
    /// - 無 `--state-dir`（正式版）：明確拒絕並回傳 `{"error":...,"ok":false}`，絕不回傳 `count: 0`。
    /// - 測試實例：回傳 `{"count":<Int>,"ok":true}`（若有寫入紀錄另附不含內容的 `lastSource`）。
    static func writeCountHookJSON(args: [String] = ProcessInfo.processInfo.arguments) -> String {
        guard writeCountHookAllowed(args: args) else {
            return encodeSingleLineJSON([
                "ok": false,
                "error": "需要 --state-dir 才能使用 pasteboard-write-count 測試掛鉤",
            ])
        }
        lock.lock()
        let count = _generalWriteCount
        let source = _lastWriteSource
        lock.unlock()

        var payload: [String: Any] = [
            "ok": true,
            "count": count,
        ]
        if let source, !source.isEmpty {
            payload["lastSource"] = source
        }
        return encodeSingleLineJSON(payload)
    }

    private static func encodeSingleLineJSON(_ dict: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"error\":\"json encode failed\",\"ok\":false}"
        }
        return text.replacingOccurrences(of: "\n", with: "")
    }
}
