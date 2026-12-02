import XCTest
@testable import Workbench

/// cross-session 往來保活：近 2 小時內收到或寄出過別的 Claude 訊息的聊天室，閒置回收時不收。
final class CrossSessionKeepTests: XCTestCase {
    /// 把一行 JSON 解析成事件再判斷（跟 ChatSession 實際路徑一樣）；type 參數可覆蓋，用來測 stream_event／無 type
    private func traffic(_ line: String, type: String?) -> Bool {
        var event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        if let type { event["type"] = type } else { event["type"] = nil }
        return ChatSession.isCrossSessionTraffic(line: line, event: event)
    }

    func testSendMessageDetectionIgnoresJSONWhitespace() {
        let spaced = #"{ "type" : "assistant", "message" : { "content" : [ { "type" : "tool_use", "name" : "SendMessage", "input" : {} } ] } }"#
        XCTAssertTrue(traffic(spaced, type: "assistant"), "JSON 有空白也要認得（審查 Copilot／dsfree 指出）")
        let otherTool = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"echo SendMessage"}}]}}"#
        XCTAssertFalse(traffic(otherTool, type: "assistant"), "別的工具、內容只是提到 SendMessage 不算")
    }

    func testIsCrossSessionTraffic() {
        let inbound = #"{"type":"user","message":{"content":"<cross-session-message from=\"abc\">hi</cross-session-message>"}}"#
        let attachment = #"{"type":"attachment","attachment":{"content":"<cross-session-message from=\"abc\">hi</cross-session-message>"}}"#
        let send = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"SendMessage","input":{"to":"x","message":"hi"}}]}}"#
        let plainUser = #"{"type":"user","message":{"content":"hello"}}"#
        let plainAssistant = #"{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}]}}"#

        XCTAssertTrue(traffic(inbound, type: "user"), "收到的 cross-session 訊息要算往來")
        XCTAssertTrue(traffic(attachment, type: "attachment"), "attachment 型的 cross-session 訊息也要算")
        XCTAssertTrue(traffic(send, type: "assistant"), "自己呼叫 SendMessage 要算寄出的往來")
        XCTAssertFalse(traffic(inbound, type: "stream_event"), "串流片段一律不掃")
        XCTAssertFalse(traffic(send, type: "stream_event"), "串流片段一律不掃")
        XCTAssertFalse(traffic(inbound, type: nil), "沒有 type 不算")
        XCTAssertFalse(traffic(plainUser, type: "user"), "一般使用者訊息不算")
        XCTAssertFalse(traffic(plainAssistant, type: "assistant"), "一般回覆不算")
    }

    func testExcludingRecentCrossSession() {
        let a = UUID(), b = UUID(), c = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let keep: TimeInterval = 2 * 60 * 60
        let lastAt: [UUID: Date] = [
            a: now.addingTimeInterval(-10 * 60),       // 10 分鐘前有往來：留著
            b: now.addingTimeInterval(-3 * 60 * 60),   // 3 小時前：照舊可收
        ]
        let releasable = Workspace.excludingRecentCrossSession([a, b, c], lastAt: lastAt, now: now, keep: keep)
        XCTAssertEqual(releasable, [b, c], "近 2 小時有往來的 a 要排除；b、c 照舊可收")
    }

    func testBoundaryExactlyKeepSecondsIsReleasable() {
        let a = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let keep: TimeInterval = 2 * 60 * 60
        let releasable = Workspace.excludingRecentCrossSession([a], lastAt: [a: now.addingTimeInterval(-keep)], now: now, keep: keep)
        XCTAssertEqual(releasable, [a], "剛好 keep 秒前的往來不算近期，會被收")
    }

    /// 修前的行為對照：沒有這條規則（keep=0）時，有往來的聊天室也會被收；有規則（2 小時）才留下。
    func testBeforeFixRecentCrossSessionChatWasReleasedAfterFixItStays() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let a = UUID(), b = UUID()
        let lastAt = [a: now.addingTimeInterval(-600)]
        let before = Workspace.excludingRecentCrossSession([a, b], lastAt: lastAt, now: now, keep: 0)
        XCTAssertEqual(before, [a, b], "修前（沒有保留期）a 會被收")
        let after = Workspace.excludingRecentCrossSession([a, b], lastAt: lastAt, now: now, keep: 2 * 3600)
        XCTAssertEqual(after, [b], "修後 a 近 2 小時有往來，不被收；沒往來的 b 照收")
    }
}
