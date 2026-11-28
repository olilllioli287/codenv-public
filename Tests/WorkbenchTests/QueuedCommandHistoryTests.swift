import XCTest
@testable import Workbench

final class QueuedCommandHistoryTests: XCTestCase {
    private let sampleImageBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

    private func jsonLine(_ obj: [String: Any], compact: Bool = true) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: compact ? [] : [.prettyPrinted])
        let raw = String(decoding: data, as: UTF8.self)
        return compact ? raw : raw.replacingOccurrences(of: "\n", with: " ")
    }

    private func writeTempJSONL(_ objects: [[String: Any]]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codenv-c513-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("session.jsonl")
        let content = try objects.map { try jsonLine($0) }.joined(separator: "\n") + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testLoadsUserQueuedCommandWithImageAndFiltersTaskAndPeer() throws {
        let records: [[String: Any]] = [
            [
                "type": "user",
                "uuid": "u-normal-1",
                "timestamp": "2026-11-23T02:50:00.000Z",
                "message": ["role": "user", "content": [["type": "text", "text": "一般提問"]]],
            ],
            [
                "type": "assistant",
                "uuid": "a-1",
                "timestamp": "2026-11-23T02:50:05.000Z",
                "message": ["role": "assistant", "content": [["type": "text", "text": "一般回覆"]]],
            ],
            [
                "type": "queue-operation",
                "operation": "dequeue",
                "reason": "absorbed_mid_turn",
                "timestamp": "2026-11-23T02:54:00.000Z",
            ],
            [
                "type": "attachment",
                "uuid": "att-user-1",
                "timestamp": "2026-11-23T02:54:00.000Z",
                "attachment": [
                    "type": "queued_command",
                    "commandMode": "prompt",
                    "source_uuid": "u-queued-1",
                    "prompt": [
                        [
                            "type": "image",
                            "source": ["type": "base64", "media_type": "image/png", "data": sampleImageBase64],
                        ],
                        ["type": "text", "text": "比如說總指揮的調整順位，這樣"],
                    ],
                ],
            ],
            [
                "type": "attachment",
                "uuid": "att-task-1",
                "timestamp": "2026-11-23T02:54:10.000Z",
                "attachment": [
                    "type": "queued_command",
                    "commandMode": "task-notification",
                    "prompt": "<task-notification><summary>done</summary></task-notification>",
                ],
            ],
            [
                "type": "attachment",
                "uuid": "att-peer-1",
                "timestamp": "2026-11-23T02:54:20.000Z",
                "attachment": [
                    "type": "queued_command",
                    "commandMode": "prompt",
                    "origin": ["kind": "peer", "from": "other-session"],
                    "prompt": "<cross-session-message>別的聊天室來的</cross-session-message>",
                ],
            ],
            [
                "type": "assistant",
                "uuid": "a-2",
                "timestamp": "2026-11-23T02:54:30.000Z",
                "message": ["role": "assistant", "content": [["type": "text", "text": "收到調整順位"]]],
            ],
        ]

        let url = try writeTempJSONL(records)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let dump = ChatPane.dumpHistoryRecordsForTest(url: url)
        XCTAssertEqual(dump["count"] as? Int, 4)
        XCTAssertEqual(dump["hasMore"] as? Bool, false)

        let items = try XCTUnwrap(dump["records"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["uuid"] as? String ?? "" }, ["u-normal-1", "a-1", "u-queued-1", "a-2"])
        XCTAssertEqual(items.map { $0["type"] as? String ?? "" }, ["user", "assistant", "user", "assistant"])

        let queued = items[2]
        XCTAssertEqual(queued["timestamp"] as? String, "2026-11-23T02:54:00.000Z")
        XCTAssertEqual(queued["text"] as? String, "比如說總指揮的調整順位，這樣")
        XCTAssertEqual(queued["imageCount"] as? Int, 1)
        XCTAssertEqual(queued["imageMediaTypes"] as? [String], ["image/png"])
        XCTAssertEqual(queued["fromQueuedCommand"] as? Bool, true)
    }

    func testDeduplicatesQueuedCommandAgainstUserReplayInBothOrders() throws {
        let userLine = try jsonLine([
            "type": "user",
            "uuid": "U-DUP-1",
            "timestamp": "2026-11-23T02:55:00.000Z",
            "message": ["role": "user", "content": "有回送的訊息"],
        ])
        let attLine = try jsonLine([
            "type": "attachment",
            "uuid": "att-dup-1",
            "timestamp": "2026-11-23T02:54:59.000Z",
            "attachment": [
                "type": "queued_command",
                "commandMode": "prompt",
                "source_uuid": "u-dup-1",
                "prompt": "有回送的訊息",
            ],
        ])

        // attachment 在前、user 在後
        let res1 = ChatPane.prepareHistoryLines([attLine, userLine])
        XCTAssertEqual(res1.lines.count, 1)
        XCTAssertTrue(res1.convertedLineIndices.isEmpty)

        // user 在前、attachment 在後
        let res2 = ChatPane.prepareHistoryLines([userLine, attLine])
        XCTAssertEqual(res2.lines.count, 1)
        XCTAssertTrue(res2.convertedLineIndices.isEmpty)
    }

    func testDeduplicatesAcrossPagedHistoryLoads() throws {
        let records: [[String: Any]] = [
            [
                "type": "attachment",
                "uuid": "att-cross-1",
                "timestamp": "2026-11-23T02:50:00.000Z",
                "attachment": [
                    "type": "queued_command",
                    "commandMode": "prompt",
                    "source_uuid": "u-cross-1",
                    "prompt": "跨頁同一則",
                ],
            ],
            [
                "type": "assistant",
                "uuid": "a-mid",
                "timestamp": "2026-11-23T02:50:10.000Z",
                "message": ["role": "assistant", "content": [["type": "text", "text": "中間回覆"]]],
            ],
            [
                "type": "user",
                "uuid": "u-cross-1",
                "timestamp": "2026-11-23T02:50:20.000Z",
                "message": ["role": "user", "content": "跨頁同一則"],
            ],
        ]

        let url = try writeTempJSONL(records)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // 每頁只拿 1 筆，確保 user 與 attachment 分屬不同頁
        let dump = ChatPane.dumpHistoryRecordsForTest(url: url, limit: 1, paged: true)
        let items = try XCTUnwrap(dump["records"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.filter { ($0["uuid"] as? String) == "u-cross-1" }.count, 1)
    }

    func testIsMessageBytesRejectsTaskNotificationAndPeerOrigin() throws {
        let taskLine = try jsonLine([
            "type": "attachment",
            "uuid": "att-task",
            "attachment": [
                "type": "queued_command",
                "commandMode": "task-notification",
                "prompt": "<task-notification>done</task-notification>",
            ],
        ])
        let peerLine = try jsonLine([
            "type": "attachment",
            "uuid": "att-peer",
            "attachment": [
                "type": "queued_command",
                "commandMode": "prompt",
                "origin": ["kind": "peer"],
                "prompt": "<agent-message>hi</agent-message>",
            ],
        ])
        let userQueuedLine = try jsonLine([
            "type": "attachment",
            "uuid": "att-ok",
            "attachment": [
                "type": "queued_command",
                "commandMode": "prompt",
                "prompt": "使用者純文字排隊訊息",
            ],
        ])

        XCTAssertFalse(ChatPane.isMessageBytes(Data(taskLine.utf8)[...]))
        XCTAssertFalse(ChatPane.isMessageBytes(Data(peerLine.utf8)[...]))
        XCTAssertTrue(ChatPane.isMessageBytes(Data(userQueuedLine.utf8)[...]))
    }

    func testOutboxReconcileConfirmsAbsorbedQueuedCommandBySourceUUID() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codenv-outbox-c513-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcript = dir.appendingPathComponent("session.jsonl")
        try Data().write(to: transcript)

        let outbox = OutboxPersistence(directory: dir, conversationID: UUID())
        try outbox.append(
            id: "u-outbox-1",
            text: "中途被吸收的訊息",
            wireText: "中途被吸收的訊息",
            quotes: [],
            filePaths: [],
            images: [],
            transcriptURLs: [transcript]
        )

        let line = try jsonLine([
            "type": "attachment",
            "uuid": "att-outbox-1",
            "timestamp": "2026-11-23T02:54:00.000Z",
            "attachment": [
                "type": "queued_command",
                "commandMode": "prompt",
                "source_uuid": "u-outbox-1",
                "prompt": [["type": "text", "text": "中途被吸收的訊息"]],
            ],
        ]) + "\n"
        try line.write(to: transcript, atomically: true, encoding: .utf8)

        let remaining = try outbox.reconcile(transcriptURLs: [transcript])
        XCTAssertTrue(remaining.isEmpty)
    }
}
