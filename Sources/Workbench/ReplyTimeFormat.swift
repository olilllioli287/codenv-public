import Foundation

/// 助理回覆完成時間的純函式格式化與紀錄時間戳標註（即時／歷史共用）。
enum ReplyTimeFormat {
    private static let parseLock = NSLock()
    private static let isoWithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// 將 Date 轉成含毫秒的 ISO 8601 字串。
    static func isoString(from date: Date) -> String {
        parseLock.lock()
        defer { parseLock.unlock() }
        return isoWithFractional.string(from: date)
    }

    /// 解析紀錄或事件中的 ISO 8601 時間戳；缺值或無效一律回傳 nil。
    static func parseTimestamp(_ raw: Any?) -> Date? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        parseLock.lock()
        defer { parseLock.unlock() }
        return isoWithFractional.date(from: trimmed) ?? isoPlain.date(from: trimmed)
    }

    /// 將指定時間轉為顯示標籤（12 小時制＋時段詞；跨日加上月/日，跨年加上年/月/日）。
    static func label(
        for date: Date?,
        now: Date = Date(),
        calendar: Calendar = Calendar(identifier: .gregorian),
        timeZone: TimeZone = .current,
        translate: (String, [String]) -> String = I18n.translate
    ) -> String? {
        guard let date else { return nil }
        var cal = calendar
        cal.timeZone = timeZone
        let dc = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let rc = cal.dateComponents([.year, .month, .day], from: now)
        guard let year = dc.year, let month = dc.month, let day = dc.day,
              let hour = dc.hour, let minute = dc.minute,
              let refYear = rc.year, let refMonth = rc.month, let refDay = rc.day else {
            return nil
        }

        let periodKey: String
        switch hour {
        case 0...4: periodKey = "凌晨 %@"
        case 5...11: periodKey = "早上 %@"
        case 12: periodKey = "中午 %@"
        case 13...17: periodKey = "下午 %@"
        default: periodKey = "晚上 %@"
        }

        let hour12 = hour % 12 == 0 ? 12 : hour % 12
        let clock = String(format: "%d:%02d", hour12, minute)
        let timePart = translate(periodKey, [clock])

        if year == refYear && month == refMonth && day == refDay {
            return timePart
        }
        if year != refYear {
            return "\(year)/\(month)/\(day) \(timePart)"
        }
        return "\(month)/\(day) \(timePart)"
    }

    /// 從原始時間戳欄位解析並產生顯示標籤；取不到或無效回傳 nil。
    static func label(
        forTimestamp raw: Any?,
        now: Date = Date(),
        calendar: Calendar = Calendar(identifier: .gregorian),
        timeZone: TimeZone = .current,
        translate: (String, [String]) -> String = I18n.translate
    ) -> String? {
        label(
            for: parseTimestamp(raw),
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            translate: translate
        )
    }

    /// 為歷史對話紀錄（assistant／result）標註 `replyTimeLabel`；無效時間戳時保持不標註。
    static func annotateRecord(
        _ record: [String: Any],
        now: Date = Date(),
        calendar: Calendar = Calendar(identifier: .gregorian),
        timeZone: TimeZone = .current,
        translate: (String, [String]) -> String = I18n.translate
    ) -> [String: Any] {
        guard let type = record["type"] as? String, type == "assistant" || type == "result" else {
            return record
        }
        if let existing = record["replyTimeLabel"] as? String, !existing.isEmpty {
            return record
        }
        guard let timeLabel = label(
            forTimestamp: record["timestamp"],
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            translate: translate
        ) else {
            return record
        }
        var out = record
        out["replyTimeLabel"] = timeLabel
        return out
    }

    /// 為即時 `result` 事件補上完成時間戳與 `replyTimeLabel`（已有有效時間戳時沿用）。
    static func stampLiveResult(
        _ event: [String: Any],
        now: Date = Date(),
        calendar: Calendar = Calendar(identifier: .gregorian),
        timeZone: TimeZone = .current,
        translate: (String, [String]) -> String = I18n.translate
    ) -> [String: Any] {
        guard event["type"] as? String == "result" else { return event }
        var out = event
        let date: Date
        if let parsed = parseTimestamp(out["timestamp"]) {
            date = parsed
        } else {
            date = now
            out["timestamp"] = isoString(from: now)
        }
        let existingLabel = (out["replyTimeLabel"] as? String)?.isEmpty == false
        if !existingLabel,
           let timeLabel = label(for: date, now: now, calendar: calendar, timeZone: timeZone, translate: translate) {
            out["replyTimeLabel"] = timeLabel
        }
        return out
    }
}
