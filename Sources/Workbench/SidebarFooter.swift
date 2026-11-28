import SwiftUI
import AppKit

// 左欄左下角摘要全機 Claude／agy／Codex exec 活動；滑過看派工來源、執行時間與記憶體，點開看完整明細。

struct SidebarFooter: View {
    @Environment(\.uiScale) private var s
    @ObservedObject private var mem = MemoryMonitor.shared
    @ObservedObject private var activity = AgentActivityMonitor.shared
    @ObservedObject private var store: Store
    @State private var memOpen = false

    init(store: Store) {
        _store = ObservedObject(wrappedValue: store)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().opacity(0.5)
            VStack(alignment: .leading, spacing: 2 * s) {
                // 用量（Claude／Codex／agy）只放在輸入框下面那條（UsageGlanceStrip），左下角不再列

                Button(action: { memOpen.toggle() }) {
                    ViewThatFits(in: .horizontal) {
                        Text(activityHeadline).lineLimit(1)
                        Text(compactActivityHeadline).lineLimit(1)
                        Text(shortActivityHeadline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .truncationMode(.tail)
                    }
                    .font(InterfaceFont.swiftUIFont(size: 11 * s))
                    .foregroundStyle(activity.isStale ? .tertiary : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(activityDetail)
                .popover(isPresented: $memOpen, arrowEdge: .trailing) { MemoryDetailList(workingClaude: workingClaudeCount) }
            }
            .padding(.horizontal, 8).padding(.vertical, 4 * s)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var workingClaudeCount: Int {
        AgentActivityLogic.workingClaudeCount(in: store.conversations.map {
            AgentChatState(
                engineCategory: $0.modelCategory,
                isChat: Store.isChat($0),
                isWorking: store.status[$0.id] == .working
            )
        })
    }

    private var activityHeadline: String {
        L("Claude 工作中 \(max(0, workingClaudeCount))／開著 \(AgentActivityLogic.openedClaudeCount(workingClaude: workingClaudeCount, snapshot: activity.snapshot))・背景 agy \(activity.snapshot.agyCount)・Codex exec \(activity.snapshot.codexExecCount)") + staleMark
    }

    private var compactActivityHeadline: String {
        L("Claude \(workingClaudeCount)／\(AgentActivityLogic.openedClaudeCount(workingClaude: workingClaudeCount, snapshot: activity.snapshot))・agy \(activity.snapshot.agyCount)・Codex \(activity.snapshot.codexExecCount)") + staleMark
    }

    private var shortActivityHeadline: String {
        L("C\(workingClaudeCount)/\(AgentActivityLogic.openedClaudeCount(workingClaude: workingClaudeCount, snapshot: activity.snapshot))・agy\(activity.snapshot.agyCount)・Codex\(activity.snapshot.codexExecCount)") + staleMark
    }

    private var staleMark: String {
        activity.isStale ? "？" : ""
    }

    private var activityDetail: String {
        var lines = [activityHeadline]
        if activity.isStale { lines.append(L("程序資料過期；顯示上次成功掃描結果")) }
        if activity.snapshot.jobs.isEmpty {
            lines.append(L("目前沒有找到 Claude、agy 或 Codex exec 程序"))
        } else {
            lines.append(contentsOf: activity.snapshot.jobs.map { job in
                L("\(job.kind.label)・\(job.owner)・\(AgentActivityLogic.durationLabel(job.elapsedSeconds))")
            })
        }
        lines.append("")
        lines.append(L("記憶體"))
        lines.append(L("codenv \(MemoryMonitor.format(mem.rows.first?.bytes ?? mem.total))"))
        lines.append(L("Claude \(mem.claudeCount) 個・\(MemoryMonitor.format(mem.claudeBytes))"))
        return lines.joined(separator: "\n")
    }

    /// 「66% · 2h13m」；重置時間字串（今天 22:00／明天 01:00／10/30 01:00）轉成倒數，轉不出來就只留百分比
    static func trailing(_ b: UsageBucket) -> String {
        var t = "\(b.remaining)%"
        let resets = UsageMonitor.displayResetText(for: b)
        if let c = countdown(resets) { t += " · " + c }
        return t
    }

    static func countdown(_ s: String, now: Date = Date()) -> String? {
        let cal = Calendar.current
        let parts = s.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let hm = parts[1].split(separator: ":").compactMap { Int($0) }
        guard hm.count == 2 else { return nil }
        var d = cal.startOfDay(for: now)
        let day = String(parts[0])
        if day == "今天" { }
        else if day == "明天" { d = cal.date(byAdding: .day, value: 1, to: d) ?? d }
        else {
            let md = day.split(separator: "/").compactMap { Int($0) }
            guard md.count == 2 else { return nil }
            var c = cal.dateComponents([.year], from: now); c.month = md[0]; c.day = md[1]
            guard var t = cal.date(from: c) else { return nil }
            if t < cal.startOfDay(for: now) { t = cal.date(byAdding: .year, value: 1, to: t) ?? t }
            d = t
        }
        guard let target = cal.date(bySettingHour: hm[0], minute: hm[1], second: 0, of: d) else { return nil }
        let sec = Int(target.timeIntervalSince(now))
        if sec <= 0 { return nil }
        let m = sec / 60
        if m >= 2880 { return "\(m / 1440)d" }
        if m >= 60 { return "\(m / 60)h\(String(format: "%02d", m % 60))m" }
        return "\(max(m, 1))m"
    }
}
