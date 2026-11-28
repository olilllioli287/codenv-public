import AppKit
import SwiftUI

/// 側欄總指揮列與其他版面列的名稱顏色（固定 8 色語意鍵，查不到時退回預設色）。
enum CommanderNameColor: String, CaseIterable, Equatable {
    case red
    case orange
    case yellow
    case green
    case cyan
    case blue
    case purple
    case pink

    init?(storageKey: String?) {
        guard let key = storageKey else { return nil }
        self.init(rawValue: key)
    }

    var label: String {
        switch self {
        case .red: return L("紅")
        case .orange: return L("橘")
        case .yellow: return L("黃")
        case .green: return L("綠")
        case .cyan: return L("青")
        case .blue: return L("藍")
        case .purple: return L("紫")
        case .pink: return L("粉")
        }
    }

    var nsColorName: String {
        switch self {
        case .red: return "systemRed"
        case .orange: return "systemOrange"
        case .yellow: return "systemYellow"
        case .green: return "systemGreen"
        case .cyan: return "systemCyan"
        case .blue: return "systemBlue"
        case .purple: return "systemPurple"
        case .pink: return "systemPink"
        }
    }

    var nsColor: NSColor {
        switch self {
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .cyan: return .systemCyan
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .pink: return .systemPink
        }
    }

    static func resolvedNSColor(for storageKey: String?) -> NSColor? {
        CommanderNameColor(storageKey: storageKey)?.nsColor
    }

    static func resolvedColor(for storageKey: String?) -> Color {
        if let ns = resolvedNSColor(for: storageKey) {
            return Color(nsColor: ns)
        }
        return Color.primary
    }

    struct SRGBComponents: Equatable {
        let r: Double
        let g: Double
        let b: Double
        let a: Double
        let hex: String

        func jsonObject(extra: [String: Any] = [:]) -> [String: Any] {
            var dict: [String: Any] = [
                "r": (r * 10000).rounded() / 10000,
                "g": (g * 10000).rounded() / 10000,
                "b": (b * 10000).rounded() / 10000,
                "a": (a * 10000).rounded() / 10000,
                "hex": hex,
            ]
            for (k, v) in extra { dict[k] = v }
            return dict
        }
    }

    static func srgbComponents(of color: NSColor, appearance: NSAppearance) -> SRGBComponents {
        var resolved = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
                ?? color.usingColorSpace(.deviceRGB)
                ?? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        }
        let r = Double(max(0, min(1, resolved.redComponent)))
        let g = Double(max(0, min(1, resolved.greenComponent)))
        let b = Double(max(0, min(1, resolved.blueComponent)))
        let a = Double(max(0, min(1, resolved.alphaComponent)))
        let ri = Int((r * 255).rounded())
        let gi = Int((g * 255).rounded())
        let bi = Int((b * 255).rounded())
        let hex = String(format: "#%02X%02X%02X", ri, gi, bi)
        return SRGBComponents(r: r, g: g, b: b, a: a, hex: hex)
    }
}

struct CommanderColorMenuItem: Equatable {
    let key: String?
    let title: String
    let checked: Bool
}

/// 右鍵選單結構的單一真相來源：SidebarView 與隔離探針共用。
enum CommanderRowMenuSpec {
    static func topLevelTitles(isCommander: Bool) -> [String] {
        if isCommander {
            return [
                L("改名"),
                L("刪除總指揮…"),
                L("名稱顏色"),
                L("總指揮類型"),
                L("換總指揮聊天室"),
                L("編輯涵蓋的組"),
            ]
        }
        return [L("名稱顏色")]
    }

    static func colorItems(currentKey: String?) -> [CommanderColorMenuItem] {
        let resolved = CommanderNameColor(storageKey: currentKey)
        var items: [CommanderColorMenuItem] = [
            CommanderColorMenuItem(key: nil, title: L("預設"), checked: resolved == nil)
        ]
        for color in CommanderNameColor.allCases {
            items.append(CommanderColorMenuItem(key: color.rawValue, title: color.label, checked: resolved == color))
        }
        return items
    }
}

extension Store {
    /// 設定總指揮列或「其他版面」列的名稱顏色。傳入 nil 清除為預設；傳入非法字串忽略不覆寫原值。
    func setSessionNameColor(_ sessionID: UUID, _ colorKey: String?) {
        guard let i = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        if let key = colorKey {
            guard CommanderNameColor(storageKey: key) != nil else { return }
            if sessions[i].nameColor != key { sessions[i].nameColor = key }
        } else {
            if sessions[i].nameColor != nil { sessions[i].nameColor = nil }
        }
    }
}

/// 隔離測試探針收集單一 CommanderRow 真實 SwiftUI 佈局幾何的結構。
struct CommanderRowLayoutMetrics: Equatable {
    var layoutMode: String? = nil
    var rowFrame: CGRect? = nil
    var nameFrame: CGRect? = nil
    var chiefFrame: CGRect? = nil
    var countFrame: CGRect? = nil
    var indicatorFrame: CGRect? = nil
    var chiefAvailableWidth: CGFloat? = nil
}

final class CommanderRowProbeCollector {
    private(set) var metricsBySession: [UUID: CommanderRowLayoutMetrics] = [:]

    func record(_ sessionID: UUID, metrics: CommanderRowLayoutMetrics) {
        metricsBySession[sessionID] = metrics
    }

    func reset() {
        metricsBySession.removeAll()
    }
}

private struct CommanderRowProbeKey: EnvironmentKey {
    static let defaultValue: CommanderRowProbeCollector? = nil
}

extension EnvironmentValues {
    var commanderRowProbe: CommanderRowProbeCollector? {
        get { self[CommanderRowProbeKey.self] }
        set { self[CommanderRowProbeKey.self] = newValue }
    }
}
