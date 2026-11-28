import Foundation
import XCTest
@testable import Workbench

final class ReplyTimeFormatTests: XCTestCase {
    private let taipeiTZ = TimeZone(identifier: "Asia/Taipei")!
    private let utcTZ = TimeZone(secondsFromGMT: 0)!
    private var gregorian: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = taipeiTZ
        return cal
    }

    private func makeDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int = 0,
        timeZone: TimeZone? = nil
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone ?? taipeiTZ
        let comps = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        return cal.date(from: comps)!
    }

    private func zhTranslate(_ key: String, _ args: [String]) -> String {
        guard let first = args.first else { return key }
        return key.replacingOccurrences(of: "%@", with: first)
    }

    private func enTranslate(_ key: String, _ args: [String]) -> String {
        let map: [String: String] = [
            "凌晨 %@": "%@ AM",
            "早上 %@": "%@ AM",
            "中午 %@": "%@ PM",
            "下午 %@": "%@ PM",
            "晚上 %@": "%@ PM",
        ]
        let template = map[key] ?? key
        guard let first = args.first else { return template }
        return template.replacingOccurrences(of: "%@", with: first)
    }

    func testPeriodBoundariesAnd12HourClock() {
        let now = makeDate(year: 2026, month: 11, day: 28, hour: 21, minute: 35)
        let cases: [(hour: Int, minute: Int, expected: String)] = [
            (0, 0, "凌晨 12:00"),
            (0, 30, "凌晨 12:30"),
            (4, 59, "凌晨 4:59"),
            (5, 0, "早上 5:00"),
            (11, 59, "早上 11:59"),
            (12, 0, "中午 12:00"),
            (12, 5, "中午 12:05"),
            (12, 59, "中午 12:59"),
            (13, 0, "下午 1:00"),
            (17, 59, "下午 5:59"),
            (18, 0, "晚上 6:00"),
            (20, 45, "晚上 8:45"),
            (23, 59, "晚上 11:59"),
        ]
        for c in cases {
            let date = makeDate(year: 2026, month: 11, day: 28, hour: c.hour, minute: c.minute)
            let actual = ReplyTimeFormat.label(
                for: date,
                now: now,
                calendar: gregorian,
                timeZone: taipeiTZ,
                translate: zhTranslate
            )
            XCTAssertEqual(actual, c.expected, "時間 \(c.hour):\(String(format: "%02d", c.minute)) 格式化錯誤")
        }
    }

    func testCrossDayMidnightLastYearAndTimeZone() {
        let nowSameDay = makeDate(year: 2026, month: 11, day: 28, hour: 21, minute: 35)

        // 昨天
        let yesterday = makeDate(year: 2026, month: 11, day: 27, hour: 20, minute: 45)
        XCTAssertEqual(
            ReplyTimeFormat.label(for: yesterday, now: nowSameDay, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate),
            "11/27 晚上 8:45"
        )

        // 跨午夜：昨天 23:59 相對於今天 0:00 需加日期
        let justAfterMidnight = makeDate(year: 2026, month: 11, day: 28, hour: 0, minute: 0)
        let yesterdayLate = makeDate(year: 2026, month: 11, day: 27, hour: 23, minute: 59)
        XCTAssertEqual(
            ReplyTimeFormat.label(for: yesterdayLate, now: justAfterMidnight, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate),
            "11/27 晚上 11:59"
        )

        // 今天 0:00 相對於今天 0:01 不加日期
        let today0001 = makeDate(year: 2026, month: 11, day: 28, hour: 0, minute: 1)
        XCTAssertEqual(
            ReplyTimeFormat.label(for: justAfterMidnight, now: today0001, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate),
            "凌晨 12:00"
        )

        // 去年同月同日／不同月日
        let lastYearSameDay = makeDate(year: 2025, month: 11, day: 28, hour: 20, minute: 45)
        XCTAssertEqual(
            ReplyTimeFormat.label(for: lastYearSameDay, now: nowSameDay, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate),
            "2025/11/28 晚上 8:45"
        )
        let lastYearOtherDay = makeDate(year: 2025, month: 1, day: 5, hour: 0, minute: 5)
        XCTAssertEqual(
            ReplyTimeFormat.label(for: lastYearOtherDay, now: nowSameDay, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate),
            "2025/1/5 凌晨 12:05"
        )

        // 同一 UTC instant 在台北為 11/28 凌晨 1:30（當日），在 UTC 為 11/27 下午 5:30（跨日）
        let instant = makeDate(year: 2026, month: 11, day: 27, hour: 17, minute: 30, timeZone: utcTZ)
        let nowUtcDay28 = makeDate(year: 2026, month: 11, day: 28, hour: 12, minute: 0, timeZone: utcTZ)
        XCTAssertEqual(
            ReplyTimeFormat.label(for: instant, now: nowUtcDay28, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate),
            "凌晨 1:30"
        )
        XCTAssertEqual(
            ReplyTimeFormat.label(for: instant, now: nowUtcDay28, calendar: gregorian, timeZone: utcTZ, translate: zhTranslate),
            "11/27 下午 5:30"
        )
    }

    func testMissingOrInvalidTimestampReturnsNil() {
        let now = makeDate(year: 2026, month: 11, day: 28, hour: 21, minute: 35)
        XCTAssertNil(ReplyTimeFormat.label(for: nil, now: now, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate))
        XCTAssertNil(ReplyTimeFormat.label(forTimestamp: nil, now: now, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate))
        XCTAssertNil(ReplyTimeFormat.label(forTimestamp: "", now: now, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate))
        XCTAssertNil(ReplyTimeFormat.label(forTimestamp: "   ", now: now, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate))
        XCTAssertNil(ReplyTimeFormat.label(forTimestamp: "not-a-timestamp", now: now, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate))
        XCTAssertNil(ReplyTimeFormat.label(forTimestamp: 1234567890, now: now, calendar: gregorian, timeZone: taipeiTZ, translate: zhTranslate))

        let missingRecord: [String: Any] = [
            "type": "assistant",
            "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "hi"]]],
        ]
        let annotated = ReplyTimeFormat.annotateRecord(
            missingRecord,
            now: now,
            calendar: gregorian,
            timeZone: taipeiTZ,
            translate: zhTranslate
        )
        XCTAssertNil(annotated["replyTimeLabel"])
    }

    func testISO8601ParsingAnnotateAndLiveResult() {
        let now = makeDate(year: 2026, month: 11, day: 28, hour: 21, minute: 35)

        // 含小數秒與不含小數秒的 ISO 8601（2026-11-28T12:45:10Z = 台北 20:45）
        XCTAssertEqual(
            ReplyTimeFormat.label(
                forTimestamp: "2026-11-28T12:45:10.123Z",
                now: now,
                calendar: gregorian,
                timeZone: taipeiTZ,
                translate: zhTranslate
            ),
            "晚上 8:45"
        )
        XCTAssertEqual(
            ReplyTimeFormat.label(
                forTimestamp: "2026-11-27T12:45:10Z",
                now: now,
                calendar: gregorian,
                timeZone: taipeiTZ,
                translate: zhTranslate
            ),
            "11/27 晚上 8:45"
        )

        // annotateRecord 只為 assistant/result 補標，不替 user 補標
        let assistantRec: [String: Any] = [
            "type": "assistant",
            "timestamp": "2026-11-28T12:45:10.123Z",
            "message": ["id": "a1", "role": "assistant", "content": []],
        ]
        let annotatedAssistant = ReplyTimeFormat.annotateRecord(
            assistantRec,
            now: now,
            calendar: gregorian,
            timeZone: taipeiTZ,
            translate: zhTranslate
        )
        XCTAssertEqual(annotatedAssistant["replyTimeLabel"] as? String, "晚上 8:45")

        let userRec: [String: Any] = [
            "type": "user",
            "timestamp": "2026-11-28T12:45:10.123Z",
            "message": ["role": "user", "content": "hi"],
        ]
        let annotatedUser = ReplyTimeFormat.annotateRecord(
            userRec,
            now: now,
            calendar: gregorian,
            timeZone: taipeiTZ,
            translate: zhTranslate
        )
        XCTAssertNil(annotatedUser["replyTimeLabel"])

        // stampLiveResult 為沒有 timestamp 的 result 補上 now 的 timestamp 與 replyTimeLabel
        let liveResult: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "duration_ms": 11000]
        let stamped = ReplyTimeFormat.stampLiveResult(
            liveResult,
            now: now,
            calendar: gregorian,
            timeZone: taipeiTZ,
            translate: zhTranslate
        )
        XCTAssertNotNil(ReplyTimeFormat.parseTimestamp(stamped["timestamp"]))
        XCTAssertEqual(stamped["replyTimeLabel"] as? String, "晚上 9:35")
    }

    func testLocalizationAndFallback() {
        let now = makeDate(year: 2026, month: 11, day: 28, hour: 21, minute: 35)
        let evening = makeDate(year: 2026, month: 11, day: 28, hour: 20, minute: 45)
        let morning = makeDate(year: 2026, month: 11, day: 27, hour: 8, minute: 5)

        XCTAssertEqual(
            ReplyTimeFormat.label(for: evening, now: now, calendar: gregorian, timeZone: taipeiTZ, translate: enTranslate),
            "8:45 PM"
        )
        XCTAssertEqual(
            ReplyTimeFormat.label(for: morning, now: now, calendar: gregorian, timeZone: taipeiTZ, translate: enTranslate),
            "11/27 8:05 AM"
        )
        // 找不到對應翻譯時保持中文格式
        let missingTable: (String, [String]) -> String = { key, args in
            guard let first = args.first else { return key }
            return key.replacingOccurrences(of: "%@", with: first)
        }
        XCTAssertEqual(
            ReplyTimeFormat.label(for: evening, now: now, calendar: gregorian, timeZone: taipeiTZ, translate: missingTable),
            "晚上 8:45"
        )
    }
}
