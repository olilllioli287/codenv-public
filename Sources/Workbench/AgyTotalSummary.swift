import Foundation

// MARK: - agy 帳號方案倍率（存在 appDefaults["agyPlanMultipliers"]，純邏輯可單測）

enum AgyPlanOption: Double, CaseIterable, Identifiable {
    case pro1 = 1
    case ultra5 = 5
    case ultra20 = 20

    var id: Double { rawValue }
    var multiplier: Double { rawValue }

    var displayLabel: String {
        switch self {
        case .pro1: return L("Pro ×1")
        case .ultra5: return L("Ultra ×5")
        case .ultra20: return L("Ultra ×20")
        }
    }
}

enum AgyPlanMultipliers {
    static let defaultsKey = "agyPlanMultipliers"

    /// 將原始讀入值正規化為有效正數倍率；非數字、布林、非正數、NaN、無限大一律回傳 1。
    static func sanitizedMultiplier(_ raw: Any?) -> Double {
        guard let raw else { return 1 }
        if type(of: raw) == Bool.self { return 1 }
        guard let number = raw as? NSNumber else { return 1 }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return 1 }
        return sanitizedMultiplier(from: number.doubleValue)
    }

    static func sanitizedMultiplier(from value: Double?) -> Double {
        guard let value, value.isFinite, value > 0 else { return 1 }
        return value
    }

    /// 讀取單一帳號的有效倍率；遇到壞值時當作 1，絕不修改或清除已存的值。
    static func multiplier(for accountName: String, defaults: UserDefaults = appDefaults) -> Double {
        guard let rawDict = defaults.dictionary(forKey: defaultsKey) else { return 1 }
        return sanitizedMultiplier(rawDict[accountName])
    }

    /// 讀取所有已存帳號的有效倍率對照表；遇到壞值時當作 1，絕不修改或清除已存的值。
    static func load(from defaults: UserDefaults = appDefaults) -> [String: Double] {
        guard let rawDict = defaults.dictionary(forKey: defaultsKey) else { return [:] }
        var result: [String: Double] = [:]
        result.reserveCapacity(rawDict.count)
        for (accountName, rawValue) in rawDict {
            result[accountName] = sanitizedMultiplier(rawValue)
        }
        return result
    }

    /// 寫入單一帳號的方案倍率（僅更新該帳號，不動其他帳號既有項目）。
    static func setMultiplier(_ multiplier: Double, for accountName: String, defaults: UserDefaults = appDefaults) {
        let valid = sanitizedMultiplier(from: multiplier)
        var dict = defaults.dictionary(forKey: defaultsKey) ?? [:]
        dict[accountName] = valid
        defaults.set(dict, forKey: defaultsKey)
    }

    /// 檢查此組帳號中是否有任何帳號的有效倍率 ≠ 1。
    static func hasNonUnitMultiplier(for accountNames: [String], multipliers: [String: Double]) -> Bool {
        accountNames.contains { sanitizedMultiplier(from: multipliers[$0]) != 1 }
    }

    /// 帳號列名稱旁的方案小字；倍率為 1（或壞值退回 1）時回傳 `nil`（不顯示）。
    static func badgeText(for multiplier: Double) -> String? {
        let valid = sanitizedMultiplier(from: multiplier)
        guard valid != 1 else { return nil }
        if valid == AgyPlanOption.ultra5.multiplier {
            return AgyPlanOption.ultra5.displayLabel
        }
        if valid == AgyPlanOption.ultra20.multiplier {
            return AgyPlanOption.ultra20.displayLabel
        }
        if valid.rounded() == valid, valid < Double(Int.max) {
            return "×\(Int(valid))"
        }
        return "×\(String(format: "%g", valid))"
    }
}

// MARK: - agy 多帳號合計計算（00.08.03：改用 Syrtis 與本輪即時值，不混入 agy-swap 舊快取）

enum AgyTotalExclusionReason: String, Equatable, CaseIterable {
    case invalid = "invalid"
    case syrtisStale = "syrtis_stale"
    case unmatched = "unmatched"

    var displayText: String {
        switch self {
        case .invalid:
            return L("登入失效")
        case .syrtisStale:
            return L("Syrtis 讀不到")
        case .unmatched:
            return L("沒配上")
        }
    }
}

struct AgyTotalExcludedAccount: Equatable {
    let name: String
    let reason: AgyTotalExclusionReason
}

struct AgyTotalRow: Identifiable, Equatable {
    var id: String { label }
    /// `parseAgy` / `SyrtisQuotaReader` 原始標籤（dump 與規格對齊用）。
    let label: String
    /// 畫面顯示標題（「Claude 每週」顯示為「Claude／GPT 每週」）。
    let displayLabel: String
    let percent: Int
    /// 納入本列平均的帳號數（即灰字中的 K）。
    let covered: Int
    /// 本列「應計入」的帳號數（`= covered + excludedAccounts.count`；不含方案本來就沒有此視窗的 `.live` 帳號）。
    let eligibleTotal: Int
    /// 全部換帳號清單的帳號總數（`accounts.count`）。
    let total: Int
    /// 應計入但沒有數字的帳號與原因（依帳號名排序）。
    let excludedAccounts: [AgyTotalExcludedAccount]

    /// 每個視窗底下的灰字提醒：若所有「應計入」帳號都有數字，回傳 `nil`（整行不顯示）。
    func footnoteText() -> String? {
        guard !excludedAccounts.isEmpty else { return nil }
        let namesText: String
        switch excludedAccounts.count {
        case 1:
            namesText = excludedAccounts[0].name
        case 2:
            namesText = "\(excludedAccounts[0].name)、\(excludedAccounts[1].name)"
        default:
            namesText = L("\(excludedAccounts[0].name)、\(excludedAccounts[1].name) 等 \(excludedAccounts.count) 個")
        }

        let presentReasons = Set(excludedAccounts.map(\.reason))
        let reasonsText = AgyTotalExclusionReason.allCases
            .filter { presentReasons.contains($0) }
            .map(\.displayText)
            .joined(separator: "／")

        return L("這個合計只含 \(covered) 個帳號（沒有數字：\(namesText)；原因：\(reasonsText)）")
    }
}

struct AgyTotalSummary: Equatable {
    let title: String
    let accountCount: Int
    let isWeighted: Bool
    let rows: [AgyTotalRow]

    init(title: String, accountCount: Int, isWeighted: Bool = false, rows: [AgyTotalRow]) {
        self.title = title
        self.accountCount = accountCount
        self.isWeighted = isWeighted
        self.rows = rows
    }

    func dumpPayload() -> [String: Any] {
        [
            "title": title,
            "accountCount": accountCount,
            "weighted": isWeighted,
            "rows": rows.map { row -> [String: Any] in
                [
                    "label": row.label,
                    "displayLabel": row.displayLabel,
                    "percent": row.percent,
                    "covered": row.covered,
                    "eligibleTotal": row.eligibleTotal,
                    "total": row.total,
                    "excludedAccounts": row.excludedAccounts.map { [
                        "name": $0.name,
                        "reason": $0.reason.rawValue,
                    ] as [String: Any] },
                    "footnote": row.footnoteText() ?? NSNull(),
                ]
            },
        ]
    }

    /// 固定額度種類與順序（依 `parseAgy` / `SyrtisQuotaReader` 實際產出標籤）。
    static var fixedOrderLabels: [String] {
        let five = L("5 小時")
        let week = L("每週")
        return [
            "Gemini \(five)",
            "Gemini \(week)",
            "Claude \(week)",
            "Claude \(five)",
        ]
    }

    static func displayLabel(for canonicalLabel: String) -> String {
        let week = L("每週")
        let five = L("5 小時")
        if canonicalLabel == "Claude \(week)" {
            return "Claude／GPT \(week)"
        }
        if canonicalLabel == "Claude \(five)" {
            return "Claude／GPT \(five)"
        }
        return canonicalLabel
    }

    static func title(forAccountCount count: Int, weighted: Bool = false) -> String {
        let base = count == 3 ? L("三帳號合計") : L("\(count) 帳號合計")
        guard weighted else { return base }
        return L("\(base)（依方案加權）")
    }

    /// 算術平均並採「0.5 進位（遠離零）」（`.toNearestOrAwayFromZero`）。
    static func roundedAveragePercent(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return 0 }
        let sum = values.reduce(0, +)
        let average = Double(sum) / Double(values.count)
        return Int(average.rounded(.toNearestOrAwayFromZero))
    }

    /// 依方案倍率加權平均並採「0.5 進位（遠離零）」（`.toNearestOrAwayFromZero`）。
    /// 每筆權重經 `AgyPlanMultipliers.sanitizedMultiplier` 正規化（非正數／NaN／無限大一律視為 1）。
    static func roundedWeightedAveragePercent(_ entries: [(percent: Int, weight: Double)]) -> Int {
        guard !entries.isEmpty else { return 0 }
        let sanitizedWeights = entries.map { AgyPlanMultipliers.sanitizedMultiplier(from: $0.weight) }
        var weightedSum = 0.0
        var totalWeight = 0.0
        for (entry, weight) in zip(entries, sanitizedWeights) {
            weightedSum += Double(entry.percent) * weight
            totalWeight += weight
        }
        if !weightedSum.isFinite || !totalWeight.isFinite {
            guard let maxWeight = sanitizedWeights.max(), maxWeight > 0 else { return 0 }
            weightedSum = 0.0
            totalWeight = 0.0
            for (entry, weight) in zip(entries, sanitizedWeights) {
                let scaled = weight / maxWeight
                weightedSum += Double(entry.percent) * scaled
                totalWeight += scaled
            }
        }
        guard totalWeight > 0 else { return 0 }
        let average = weightedSum / totalWeight
        guard average.isFinite else { return 0 }
        return Int(average.rounded(.toNearestOrAwayFromZero))
    }

    /// 由 `agySwapAccounts` 計算多帳號合計區塊；無任何 `.live` 帳號或無任何列時回傳 `nil`（不顯示合計區塊）。
    /// - 僅納入 `state == .live && !buckets.isEmpty`（本輪即時值或 Syrtis 已配對值），絕不混入 `.cached`／`.invalid`／`.never`。
    /// - `.live` 帳號若方案本來就沒有某視窗（例：部分方案不含 Claude 5 小時），該列排除它且不列入 `excludedAccounts`。
    /// - `planMultipliers` 記錄各帳號方案倍率（未設定或壞值一律視為 1）；有任何帳號倍率 ≠ 1 時以加權平均計算並在標題加註「（依方案加權）」。
    static func computeTotalSummary(
        accounts: [AgySwapAccountDisplay],
        syrtisStale: Bool = false,
        syrtisUnreadable: Bool? = nil,
        planMultipliers: [String: Double] = [:]
    ) -> AgyTotalSummary? {
        let totalCount = accounts.count
        guard totalCount > 0 else { return nil }

        let liveAccounts = accounts.filter { $0.state == .live && !$0.buckets.isEmpty }
        guard !liveAccounts.isEmpty else { return nil }

        let isWeighted = AgyPlanMultipliers.hasNonUnitMultiplier(
            for: liveAccounts.map(\.name),
            multipliers: planMultipliers
        )

        let treatAsSyrtisUnavailable = syrtisUnreadable ?? syrtisStale
        let excludedAccounts: [AgyTotalExcludedAccount] = accounts.compactMap { account in
            if account.state == .live && !account.buckets.isEmpty {
                return nil
            }
            let reason: AgyTotalExclusionReason
            if account.state == .invalid {
                reason = .invalid
            } else if treatAsSyrtisUnavailable {
                reason = .syrtisStale
            } else {
                reason = .unmatched
            }
            return AgyTotalExcludedAccount(name: account.name, reason: reason)
        }

        var rows: [AgyTotalRow] = []
        for label in fixedOrderLabels {
            var weightedEntries: [(percent: Int, weight: Double)] = []
            for account in liveAccounts {
                // 同帳號重複標籤只取第一個，避免納入數超過帳號總數。
                guard let bucket = account.buckets.first(where: { $0.label == label }) else { continue }
                let clamped = max(0, min(100, bucket.remaining))
                let weight = AgyPlanMultipliers.sanitizedMultiplier(from: planMultipliers[account.name])
                weightedEntries.append((percent: clamped, weight: weight))
            }
            guard !weightedEntries.isEmpty else { continue }
            rows.append(AgyTotalRow(
                label: label,
                displayLabel: displayLabel(for: label),
                percent: roundedWeightedAveragePercent(weightedEntries),
                covered: weightedEntries.count,
                eligibleTotal: weightedEntries.count + excludedAccounts.count,
                total: totalCount,
                excludedAccounts: excludedAccounts
            ))
        }
        guard !rows.isEmpty else { return nil }
        return AgyTotalSummary(
            title: title(forAccountCount: totalCount, weighted: isWeighted),
            accountCount: totalCount,
            isWeighted: isWeighted,
            rows: rows
        )
    }
}
