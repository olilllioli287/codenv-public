import Foundation
import Darwin

// MARK: - Syrtis 非現用 agy 帳號額度讀取與指紋配對（F12 規格第 2 版＋刪去法）
//
// 紅線：
// 1. 只讀 Syrtis `quota-pace-history-v3.json`，純唯讀 `Data(contentsOf:)`＋讀檔案 mtime。
//    絕不讀偏好設定、quota-account-scope-*、installation key、Cache.db；絕不用 UserDefaults(suiteName:)；
//    絕不寫入 Syrtis 目錄任何檔案。
// 2. 從 Syrtis 讀到的數字只存記憶體供顯示，絕不寫回 AgySwapUsageCache 或任何快取檔。
// 3. 配對狀態檔只存 `scope -> 帳號名`，絕不存數字、信箱或其他 Syrtis 內容。
// 4. log 不寫 scope 與帳號名以外的 Syrtis 內容。

enum SyrtisHistoryStatus: String, Equatable {
    case disabled
    case missing
    case stale
    case corrupt
    case ok
}

enum SyrtisMatchMethod: String, Equatable {
    case liveFingerprint = "live_fingerprint"
    case saved = "saved"
    case cacheFingerprint = "cache_fingerprint"
    case elimination = "elimination"
}

struct SyrtisQuotaConfig: Equatable {
    static let historyEnvKey = "CODENV_SYRTIS_HISTORY_FILE"
    static let matchStateEnvKey = "CODENV_SYRTIS_MATCH_STATE_FILE"
    static let staleThresholdSeconds: TimeInterval = 30 * 60
    static let eliminationWindowSeconds: TimeInterval = 7 * 86400
    static let resetAtToleranceSeconds: TimeInterval = 120
    /// 近期樣本（供重複 scope 合併的成對比對）：每個視窗最多幾筆、只留最新樣本往回多久（記憶體上限，見 retainRecentSamples）。
    static let recentSampleLimitPerWindow = 12
    static let recentSampleWindowSeconds: TimeInterval = 30 * 60
    /// 重複 scope 合併（規格：audit/2026-12-01/syrtis-dup-scope-spec.md）。
    /// 成對的取樣時間差上限、成對數下限、成對 usedPercent 差上限、邊界（任一邊 ≤ low 或 ≥ high 的成對不計入、也不當反證）、週 resetAt 至少吻合幾槽。
    static let mergePairedSampleMaxGapSeconds: TimeInterval = 10
    static let mergeMinCountedPairs = 3
    static let mergeMaxPairedUsedPercentDiff: Double = 1.0
    static let mergeBoundaryLowPercent: Double = 0.5
    static let mergeBoundaryHighPercent: Double = 99.5
    static let mergeMinMatchingWeeklySlots = 2

    let enabled: Bool
    let historyFileURL: URL?
    let matchStateFileURL: URL?

    static func current(
        swapConfig: AgySwapConfig = AgySwapConfig.current(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDir: URL = Edition.home,
        formalSupportDir: URL = Edition.supportDir
    ) -> SyrtisQuotaConfig {
        let rawHistory = environment[historyEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawMatchState = environment[matchStateEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines)

        if swapConfig.isTestInstance {
            // 測試實例絕不退回正式 Syrtis 路徑；只有明確提供 CODENV_SYRTIS_HISTORY_FILE 才啟用。
            guard let rawHistory, !rawHistory.isEmpty else {
                return SyrtisQuotaConfig(enabled: false, historyFileURL: nil, matchStateFileURL: nil)
            }
            let historyURL = URL(fileURLWithPath: rawHistory).standardizedFileURL
            let matchURL: URL
            if let rawMatchState, !rawMatchState.isEmpty {
                matchURL = URL(fileURLWithPath: rawMatchState).standardizedFileURL
            } else if let stateDir = swapConfig.stateDir {
                matchURL = stateDir.appendingPathComponent("syrtis-scope-matches.json")
            } else {
                // 測試實例沒給任何狀態位置：改放系統暫存，絕不寫進歷史檔所在（可能是 Syrtis）的資料夾。
                matchURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codenv-syrtis-scope-matches-\(getuid()).json")
            }
            return SyrtisQuotaConfig(enabled: true, historyFileURL: historyURL, matchStateFileURL: matchURL)
        }

        let historyURL: URL
        if let rawHistory, !rawHistory.isEmpty {
            historyURL = URL(fileURLWithPath: rawHistory).standardizedFileURL
        } else {
            historyURL = homeDir
                .appendingPathComponent("Library/Application Support/com.nyanako.tokenbar/quota-pace-history-v3.json")
                .standardizedFileURL
        }
        let matchURL: URL
        if let rawMatchState, !rawMatchState.isEmpty {
            matchURL = URL(fileURLWithPath: rawMatchState).standardizedFileURL
        } else {
            matchURL = formalSupportDir.appendingPathComponent("syrtis-scope-matches.json").standardizedFileURL
        }
        return SyrtisQuotaConfig(enabled: true, historyFileURL: historyURL, matchStateFileURL: matchURL)
    }
}

struct SyrtisWindowSample: Equatable {
    let windowKey: String
    let usedPercent: Double
    let resetAt: Date
    let sampledAt: Date
}

struct SyrtisScopeSnapshot: Equatable {
    let accountScope: String
    /// 僅含可顯示且有有效 resetAt 的 3 個 antigravity windowKey 最新樣本。
    let windows: [String: SyrtisWindowSample]
    /// 該 scope 所有 antigravity series 裡最新的 sampledAt（含被略過視窗，供 7 天活躍判定）。
    let latestSampledAt: Date
    /// 每個可顯示視窗的近期樣本（時間序；每視窗最多 recentSampleLimitPerWindow 筆、只留最新樣本往回 recentSampleWindowSeconds 內）。
    /// 只供重複 scope 合併時的成對比對使用，記憶體有上限。
    let recentSamples: [String: [SyrtisWindowSample]]

    init(
        accountScope: String,
        windows: [String: SyrtisWindowSample],
        latestSampledAt: Date,
        recentSamples: [String: [SyrtisWindowSample]] = [:]
    ) {
        self.accountScope = accountScope
        self.windows = windows
        self.latestSampledAt = latestSampledAt
        self.recentSamples = recentSamples
    }

    var geminiWeeklyResetAt: Date? { windows[SyrtisQuotaReader.geminiWeeklyKey]?.resetAt }
    var thirdPartyWeeklyResetAt: Date? { windows[SyrtisQuotaReader.thirdPartyWeeklyKey]?.resetAt }
}

struct SyrtisMatchedAccount: Equatable {
    let accountName: String
    let scope: String
    let method: SyrtisMatchMethod
    let latestSampledAt: Date
    let buckets: [UsageBucket]
}

struct SyrtisMatchResult: Equatable {
    /// accountName -> 配對結果（含 buckets，只存記憶體）
    let matchedByAccount: [String: SyrtisMatchedAccount]
    /// 應持久化回狀態檔的 `scope -> accountName` 對應
    let updatedSavedMatches: [String: String]
    /// 因嚴格一對一撞號而被排除的帳號名
    let conflictAccounts: Set<String>
    /// 因嚴格一對一撞號而被排除的 scope
    let conflictScopes: Set<String>
}

struct SyrtisReadResult: Equatable {
    static let unreadableHintText = "Syrtis 讀不到"

    let enabled: Bool
    let historyStatus: SyrtisHistoryStatus
    let matchStateFile: URL?
    let accountResults: [String: SyrtisMatchedAccount]
    let conflictAccounts: Set<String>
    let historyMtime: Date?

    init(
        enabled: Bool,
        historyStatus: SyrtisHistoryStatus,
        matchStateFile: URL?,
        accountResults: [String: SyrtisMatchedAccount],
        conflictAccounts: Set<String>,
        historyMtime: Date? = nil
    ) {
        self.enabled = enabled
        self.historyStatus = historyStatus
        self.matchStateFile = matchStateFile
        self.accountResults = accountResults
        self.conflictAccounts = conflictAccounts
        self.historyMtime = historyMtime
    }

    var stale: Bool {
        enabled && historyStatus != .ok
    }

    /// 歷史檔不存在或 JSON 損壞（唯一會清空 Syrtis 來源數字與顯示底部「Syrtis 讀不到」的條件）。
    var unreadable: Bool {
        enabled && (historyStatus == .missing || historyStatus == .corrupt)
    }

    /// 歷史檔可讀（`.ok` 或 `.stale`；`.stale` 代表檔案 mtime > 30 分鐘但資料仍保留顯示）。
    var isReadable: Bool {
        enabled && (historyStatus == .ok || historyStatus == .stale)
    }

    var unreadableHint: String? {
        unreadable ? L("Syrtis 讀不到") : nil
    }

    var staleHint: String? {
        unreadableHint
    }

    /// 計算該帳號 Syrtis 資料的有效時間戳：若有檔案 mtime 則取 `min(historyMtime, matched.latestSampledAt)`，
    /// 讓檔案 mtime 被延遲（或被 `os.utime` 設為較舊）與單一帳號長期未採樣都能正確反映資料年齡。
    func effectiveDataDate(for matched: SyrtisMatchedAccount) -> Date {
        if let mtime = historyMtime {
            return min(mtime, matched.latestSampledAt)
        }
        return matched.latestSampledAt
    }

    static let disabled = SyrtisReadResult(
        enabled: false,
        historyStatus: .disabled,
        matchStateFile: nil,
        accountResults: [:],
        conflictAccounts: [],
        historyMtime: nil
    )

    func dumpPayload() -> [String: Any] {
        let matchedScopes: [String: String] = Dictionary(
            uniqueKeysWithValues: accountResults.map { ($0.key, $0.value.scope) }
        )
        return [
            "enabled": enabled,
            "historyStatus": historyStatus.rawValue,
            "stale": stale,
            "unreadable": unreadable,
            "staleHint": staleHint ?? NSNull(),
            "unreadableHint": unreadableHint ?? NSNull(),
            "historyMtime": historyMtime.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "matchStateFile": matchStateFile?.path ?? NSNull(),
            "matchedScopes": matchedScopes,
        ]
    }
}

enum SyrtisQuotaReader {
    static let gemini5hKey = "agy.gemini-5h.v1"
    static let geminiWeeklyKey = "agy.gemini-weekly.v1"
    static let thirdPartyWeeklyKey = "agy.3p-weekly.v1"
    static let thirdParty5hKey = "agy.3p-5h.v1"

    static let supportedDisplayKeys: Set<String> = [
        gemini5hKey,
        geminiWeeklyKey,
        thirdPartyWeeklyKey,
    ]

    static func sourceDisplayLabel(_ source: String?) -> String? {
        if source == "syrtis" {
            return L("來源：Syrtis")
        }
        if let source, AgySwapUsageCache.validatedCacheSource(source) == "mac" {
            return L("來源：Mac")
        }
        return nil
    }

    // MARK: - 純函式：解析歷史檔 JSON

    /// 解析 `quota-pace-history-v3.json` 的位元組內容，抽出所有 `providerId == "antigravity"` 的 scope 快照。
    /// 若 JSON 結構毀損或缺少 `series` 陣列，回傳 `nil`（代表檔案讀不懂）。
    static func parseHistoryData(_ data: Data) -> [SyrtisScopeSnapshot]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let seriesList = root["series"] as? [[String: Any]] else {
            return nil
        }

        struct MutableScope {
            var windows: [String: SyrtisWindowSample] = [:]
            var latestSampledAt: Date
            var recentSamples: [String: [SyrtisWindowSample]] = [:]
        }

        var byScope: [String: MutableScope] = [:]

        for series in seriesList {
            guard let provider = series["providerId"] as? String,
                  provider == "antigravity",
                  let rawScope = series["accountScope"] as? String,
                  !rawScope.isEmpty,
                  let windowKey = series["windowKey"] as? String,
                  !windowKey.isEmpty,
                  let samples = series["samples"] as? [[String: Any]] else {
                continue
            }

            // 取 samples 中 sampledAt 最大的一筆
            var bestRawSample: [String: Any]? = nil
            var bestSampledEpoch: Double = -.greatestFiniteMagnitude
            for sample in samples {
                guard let sampledEpoch = finiteDouble(sample["sampledAt"]) else { continue }
                if bestRawSample == nil || sampledEpoch >= bestSampledEpoch {
                    bestRawSample = sample
                    bestSampledEpoch = sampledEpoch
                }
            }
            guard let latest = bestRawSample else { continue }
            let sampledAt = Date(timeIntervalSince1970: bestSampledEpoch)

            if var existing = byScope[rawScope] {
                if sampledAt > existing.latestSampledAt {
                    existing.latestSampledAt = sampledAt
                }
                byScope[rawScope] = existing
            } else {
                byScope[rawScope] = MutableScope(windows: [:], latestSampledAt: sampledAt)
            }

            // 3p-5h 與認不得的 windowKey 略過，不當錯
            guard supportedDisplayKeys.contains(windowKey) else { continue }

            // 近期樣本（供重複 scope 合併比對）：每一筆各自驗證，不受下面「最新樣本」那段 continue 影響；
            // 時間與筆數上限在建立 snapshot 時由 retainRecentSamples 統一修剪
            let recentCandidates: [SyrtisWindowSample] = samples.compactMap { sample in
                guard let sampledEpoch = finiteDouble(sample["sampledAt"]),
                      let used = finiteDouble(sample["usedPercent"]),
                      let reset = UsageMonitor.validResetDate(epoch: finiteDouble(sample["resetAt"]))
                        ?? UsageMonitor.validResetDate(epoch: finiteDouble(series["activeResetAt"])) else {
                    return nil
                }
                return SyrtisWindowSample(
                    windowKey: windowKey,
                    usedPercent: used,
                    resetAt: reset,
                    sampledAt: Date(timeIntervalSince1970: sampledEpoch)
                )
            }
            byScope[rawScope]?.recentSamples[windowKey, default: []].append(contentsOf: recentCandidates)
            guard let usedPercent = finiteDouble(latest["usedPercent"]) else { continue }

            // resetAt 缺或無效（0／負數／過小）→ 退回 series 的有效 activeResetAt；仍缺 → 不顯示該視窗
            guard let resetAt = UsageMonitor.validResetDate(epoch: finiteDouble(latest["resetAt"]))
                ?? UsageMonitor.validResetDate(epoch: finiteDouble(series["activeResetAt"])) else {
                continue
            }

            let candidate = SyrtisWindowSample(
                windowKey: windowKey,
                usedPercent: usedPercent,
                resetAt: resetAt,
                sampledAt: sampledAt
            )
            if let existingWindow = byScope[rawScope]?.windows[windowKey],
               existingWindow.sampledAt > candidate.sampledAt {
                continue
            }
            byScope[rawScope]?.windows[windowKey] = candidate
        }

        return byScope.map { scope, acc in
            SyrtisScopeSnapshot(
                accountScope: scope,
                windows: acc.windows,
                latestSampledAt: acc.latestSampledAt,
                recentSamples: acc.recentSamples.mapValues { retainRecentSamples($0) }
            )
        }
        .sorted { $0.accountScope < $1.accountScope }
    }

    private static func finiteDouble(_ raw: Any?) -> Double? {
        guard let num = raw as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return nil
        }
        let value = num.doubleValue
        return value.isFinite ? value : nil
    }

    // MARK: - 純函式：數字計算（resetAt <= now → 100%，clamp 0...100 四捨五入）

    static func computeRemainingPercent(usedPercent: Double, resetAt: Date, now: Date) -> Int {
        if resetAt <= now {
            return 100
        }
        let rawRemaining = 100.0 - usedPercent
        let clamped = max(0.0, min(100.0, rawRemaining))
        return Int(clamped.rounded())
    }

    static func bucketLabel(for windowKey: String) -> String? {
        switch windowKey {
        case gemini5hKey:
            return "Gemini \(L("5 小時"))"
        case geminiWeeklyKey:
            return "Gemini \(L("每週"))"
        case thirdPartyWeeklyKey:
            return "Claude \(L("每週"))"
        default:
            return nil
        }
    }

    static func buildBuckets(from snapshot: SyrtisScopeSnapshot, now: Date) -> [UsageBucket] {
        let orderedKeys = [gemini5hKey, geminiWeeklyKey, thirdPartyWeeklyKey]
        var out: [UsageBucket] = []
        for key in orderedKeys {
            guard let sample = snapshot.windows[key],
                  let label = bucketLabel(for: key) else { continue }
            let validReset = UsageMonitor.validResetDate(sample.resetAt)
            let remaining: Int
            let resets: String
            if let validReset {
                remaining = computeRemainingPercent(
                    usedPercent: sample.usedPercent,
                    resetAt: validReset,
                    now: now
                )
                if validReset <= now {
                    resets = ""
                } else {
                    resets = UsageMonitor.when(validReset)
                }
            } else {
                let clamped = max(0.0, min(100.0, 100.0 - sample.usedPercent))
                remaining = Int(clamped.rounded())
                resets = ""
            }
            out.append(UsageBucket(
                label: label,
                used: 100 - remaining,
                resets: resets,
                resetAt: validReset
            ))
        }
        return out
    }

    // MARK: - 純函式：帳號指紋配對（現用優先、已學記憶、快取指紋、嚴格一對一、刪去法）

    struct WeeklyResetFingerprint: Equatable {
        let geminiWeekly: Date?
        let thirdPartyWeekly: Date?

        var presentPairs: [(Int, Date)] {
            var pairs: [(Int, Date)] = []
            if let d = geminiWeekly { pairs.append((0, d)) }
            if let d = thirdPartyWeekly { pairs.append((1, d)) }
            return pairs
        }

        func date(forSlot slot: Int) -> Date? {
            switch slot {
            case 0: return geminiWeekly
            case 1: return thirdPartyWeekly
            default: return nil
            }
        }
    }

    static func weeklyFingerprint(from buckets: [UsageBucket]) -> WeeklyResetFingerprint {
        let week = L("每週")
        return WeeklyResetFingerprint(
            geminiWeekly: UsageMonitor.validResetDate(buckets.first(where: { $0.label == "Gemini \(week)" })?.resetAt),
            thirdPartyWeekly: UsageMonitor.validResetDate(buckets.first(where: { $0.label == "Claude \(week)" })?.resetAt)
        )
    }

    static func weeklyFingerprint(from entry: AgySwapUsageCacheEntry) -> WeeklyResetFingerprint {
        let week = L("每週")
        return WeeklyResetFingerprint(
            geminiWeekly: UsageMonitor.validResetDate(entry.pools.first(where: { $0.name == "Gemini \(week)" })?.resetAt),
            thirdPartyWeekly: UsageMonitor.validResetDate(entry.pools.first(where: { $0.name == "Claude \(week)" })?.resetAt)
        )
    }

    static func weeklyFingerprint(from snapshot: SyrtisScopeSnapshot) -> WeeklyResetFingerprint {
        WeeklyResetFingerprint(
            geminiWeekly: UsageMonitor.validResetDate(snapshot.geminiWeeklyResetAt),
            thirdPartyWeekly: UsageMonitor.validResetDate(snapshot.thirdPartyWeeklyResetAt)
        )
    }

    /// 計算兩個週視窗指紋之間，各自容差 ≤ tolerance 秒的吻合數（禁止 mod 7d 跨週猜測）。
    static func matchingWeeklyWindowCount(
        _ lhs: WeeklyResetFingerprint,
        _ rhs: WeeklyResetFingerprint,
        tolerance: TimeInterval = SyrtisQuotaConfig.resetAtToleranceSeconds
    ) -> Int {
        var hits = 0
        for slot in 0..<2 {
            guard let a = lhs.date(forSlot: slot),
                  let b = rhs.date(forSlot: slot) else { continue }
            if abs(a.timeIntervalSince(b)) <= tolerance {
                hits += 1
            }
        }
        return hits
    }

    /// 嚴格一對一篩選器：任何一個 scope 配到 ≥2 個帳號，或 ≥2 個 scope 配到同一帳號，牽涉的雙邊全部標記衝突並排除。
    static func enforceStrictOneToOne(
        edges: [(scope: String, account: String)]
    ) -> (accepted: [(scope: String, account: String)], conflictScopes: Set<String>, conflictAccounts: Set<String>) {
        var accountsByScope: [String: Set<String>] = [:]
        var scopesByAccount: [String: Set<String>] = [:]
        for edge in edges {
            accountsByScope[edge.scope, default: []].insert(edge.account)
            scopesByAccount[edge.account, default: []].insert(edge.scope)
        }

        var conflictScopes: Set<String> = []
        var conflictAccounts: Set<String> = []

        for (scope, accounts) in accountsByScope where accounts.count > 1 {
            conflictScopes.insert(scope)
            conflictAccounts.formUnion(accounts)
        }
        for (account, scopes) in scopesByAccount where scopes.count > 1 {
            conflictAccounts.insert(account)
            conflictScopes.formUnion(scopes)
        }

        var accepted: [(scope: String, account: String)] = []
        var seenScopes: Set<String> = []
        for edge in edges {
            guard !conflictScopes.contains(edge.scope),
                  !conflictAccounts.contains(edge.account) else { continue }
            if seenScopes.insert(edge.scope).inserted {
                accepted.append(edge)
            }
        }
        return (accepted, conflictScopes, conflictAccounts)
    }

    // MARK: - 近期樣本修剪與重複 scope 合併（規格：audit/2026-12-01/syrtis-dup-scope-spec.md）

    /// 近期樣本修剪：以該視窗最新一筆為基準，只留往回 recentSampleWindowSeconds 內的，
    /// 再取最新的 recentSampleLimitPerWindow 筆（時間序）。記憶體上限由此保證。
    static func retainRecentSamples(_ samples: [SyrtisWindowSample]) -> [SyrtisWindowSample] {
        guard let newest = samples.map(\.sampledAt).max() else { return [] }
        let cutoff = newest.addingTimeInterval(-SyrtisQuotaConfig.recentSampleWindowSeconds)
        let fresh = samples
            .filter { $0.sampledAt >= cutoff }
            .sorted { $0.sampledAt < $1.sampledAt }
        return Array(fresh.suffix(SyrtisQuotaConfig.recentSampleLimitPerWindow))
    }

    private static func isBoundaryPercent(_ value: Double) -> Bool {
        value <= SyrtisQuotaConfig.mergeBoundaryLowPercent || value >= SyrtisQuotaConfig.mergeBoundaryHighPercent
    }

    /// 同一 windowKey 內兩邊樣本的一對一配對：時間差 ≤ maxGap 才算一對；先配時間差最小的，每筆樣本只用一次。
    static func pairedSamples(
        _ lhs: [SyrtisWindowSample],
        _ rhs: [SyrtisWindowSample],
        maxGap: TimeInterval
    ) -> [(lhs: SyrtisWindowSample, rhs: SyrtisWindowSample)] {
        var candidates: [(gap: TimeInterval, i: Int, j: Int)] = []
        for i in lhs.indices {
            for j in rhs.indices {
                let gap = abs(lhs[i].sampledAt.timeIntervalSince(rhs[j].sampledAt))
                if gap <= maxGap {
                    candidates.append((gap: gap, i: i, j: j))
                }
            }
        }
        candidates.sort { a, b in
            if a.gap != b.gap { return a.gap < b.gap }
            if a.i != b.i { return a.i < b.i }
            return a.j < b.j
        }
        var usedLeft: Set<Int> = []
        var usedRight: Set<Int> = []
        var pairs: [(lhs: SyrtisWindowSample, rhs: SyrtisWindowSample)] = []
        for candidate in candidates where !usedLeft.contains(candidate.i) && !usedRight.contains(candidate.j) {
            usedLeft.insert(candidate.i)
            usedRight.insert(candidate.j)
            pairs.append((lhs: lhs[candidate.i], rhs: rhs[candidate.j]))
        }
        return pairs
    }

    /// 兩個 scope 是否為「同一帳號的重複 scope」：全部條件成立才 true（任一不成立＝維持現行嚴格一對一）。
    /// 1) 每週 resetAt：兩個週視窗都要有值，且各自差 ≤ tolerance（這一關獨立判斷，不由成對數值取代）
    /// 2) 成對樣本：同一 windowKey、取樣時間差 ≤ 10 秒
    /// 3) 成對數值：任一邊 ≤ 0.5 或 ≥ 99.5 的成對不計入、也不當反證；計入的每一對差 ≤ 1.0；計入對數 ≥ 3。
    ///    規格的「至少 1 對落在中間值」與「成對數」同樣排除邊界，計入的成對本身就是中間值，因此 ≥ 3 已蘊含，不另外判斷。
    static func isDuplicateScopePair(
        _ lhs: SyrtisScopeSnapshot,
        _ rhs: SyrtisScopeSnapshot,
        tolerance: TimeInterval = SyrtisQuotaConfig.resetAtToleranceSeconds
    ) -> Bool {
        let lhsWeekly = weeklyFingerprint(from: lhs)
        let rhsWeekly = weeklyFingerprint(from: rhs)
        var matchingSlots = 0
        for slot in 0..<2 {
            guard let lhsDate = lhsWeekly.date(forSlot: slot),
                  let rhsDate = rhsWeekly.date(forSlot: slot) else { continue }
            guard abs(lhsDate.timeIntervalSince(rhsDate)) <= tolerance else { return false }
            matchingSlots += 1
        }
        guard matchingSlots >= SyrtisQuotaConfig.mergeMinMatchingWeeklySlots else { return false }

        var countedPairs = 0
        for key in supportedDisplayKeys.sorted() {
            let pairs = pairedSamples(
                lhs.recentSamples[key] ?? [],
                rhs.recentSamples[key] ?? [],
                maxGap: SyrtisQuotaConfig.mergePairedSampleMaxGapSeconds
            )
            for pair in pairs {
                if isBoundaryPercent(pair.lhs.usedPercent) || isBoundaryPercent(pair.rhs.usedPercent) {
                    continue
                }
                let diff = abs(pair.lhs.usedPercent - pair.rhs.usedPercent)
                guard diff <= SyrtisQuotaConfig.mergeMaxPairedUsedPercentDiff else { return false }
                countedPairs += 1
            }
        }
        return countedPairs >= SyrtisQuotaConfig.mergeMinCountedPairs
    }

    /// 指紋是否吻合某帳號（判準與 matchScopesOneToOne 的 Step 1／Step 3 相同）：
    /// 現用帳號先看即時值（所有即時週視窗都吻合）；否則看快取（兩個週視窗至少 2 槽吻合）。
    private static func scopeFingerprintMatchesAccount(
        _ snapshot: SyrtisScopeSnapshot,
        account: String,
        activeAccountName: String?,
        activeLiveBuckets: [UsageBucket]?,
        cachedEntries: [String: AgySwapUsageCacheEntry],
        tolerance: TimeInterval
    ) -> Bool {
        let scopeFingerprint = weeklyFingerprint(from: snapshot)
        if account == activeAccountName,
           let liveBuckets = activeLiveBuckets,
           !liveBuckets.isEmpty {
            let livePairs = weeklyFingerprint(from: liveBuckets).presentPairs
            if !livePairs.isEmpty {
                let liveMatch = livePairs.allSatisfy { slot, liveDate in
                    guard let scopeDate = scopeFingerprint.date(forSlot: slot) else { return false }
                    return abs(scopeDate.timeIntervalSince(liveDate)) <= tolerance
                }
                if liveMatch { return true }
            }
        }
        guard let cacheEntry = cachedEntries[account] else { return false }
        return matchingWeeklyWindowCount(
            scopeFingerprint,
            weeklyFingerprint(from: cacheEntry),
            tolerance: tolerance
        ) >= 2
    }

    /// 找出要合併的重複 scope。只看 conflict 裡的衝突帳號與衝突 scope：
    /// 每個衝突帳號取指紋吻合它的衝突 scope，≥ 2 個才是候選；同一 scope 若被兩個以上帳號認領，那幾組一律不合併。
    /// 組內兩兩都 isDuplicateScopePair 才全併（三個以上也一樣，任一對不過就整組維持衝突）。
    /// 代表是 latestSampledAt 較新者（同時間取 accountScope 較小者），其餘視同不存在。沒有任何組合併 → nil。
    static func collapseDuplicateScopes(
        scopes: [SyrtisScopeSnapshot],
        activeAccountName: String?,
        activeLiveBuckets: [UsageBucket]?,
        cachedEntries: [String: AgySwapUsageCacheEntry],
        conflict: SyrtisMatchResult,
        tolerance: TimeInterval
    ) -> [SyrtisScopeSnapshot]? {
        let conflictedScopes = scopes.filter { conflict.conflictScopes.contains($0.accountScope) }

        var groups: [(account: String, members: [SyrtisScopeSnapshot])] = []
        for account in conflict.conflictAccounts.sorted() {
            let members = conflictedScopes.filter { snapshot in
                scopeFingerprintMatchesAccount(
                    snapshot,
                    account: account,
                    activeAccountName: activeAccountName,
                    activeLiveBuckets: activeLiveBuckets,
                    cachedEntries: cachedEntries,
                    tolerance: tolerance
                )
            }
            if members.count >= 2 {
                groups.append((account: account, members: members))
            }
        }

        var claimCount: [String: Int] = [:]
        for group in groups {
            for member in group.members {
                claimCount[member.accountScope, default: 0] += 1
            }
        }

        var dropped: Set<String> = []
        for group in groups {
            guard group.members.allSatisfy({ claimCount[$0.accountScope] == 1 }) else { continue }
            var allPairsPass = true
            for i in group.members.indices where allPairsPass {
                for j in group.members.indices where j > i && allPairsPass {
                    allPairsPass = isDuplicateScopePair(group.members[i], group.members[j], tolerance: tolerance)
                }
            }
            guard allPairsPass else { continue }
            guard let representative = group.members.max(by: { lhs, rhs in
                if lhs.latestSampledAt == rhs.latestSampledAt {
                    return lhs.accountScope > rhs.accountScope
                }
                return lhs.latestSampledAt < rhs.latestSampledAt
            }) else { continue }
            for member in group.members where member.accountScope != representative.accountScope {
                dropped.insert(member.accountScope)
            }
        }

        guard !dropped.isEmpty else { return nil }
        return scopes.filter { !dropped.contains($0.accountScope) }
    }

    /// 配對入口（對外的參數與回傳不變）。流程：
    /// 1) 先跑既有的嚴格一對一（matchScopesOneToOne，本體未改動）；
    /// 2) 只有 enforceOneToOne 且產生衝突時，才由 collapseDuplicateScopes 判斷衝突候選是否為重複 scope；
    /// 3) 有組合併 → 以合併後的 scope 重跑同一套嚴格一對一；沒有 → 回傳第 1 步結果（與現行行為完全相同）。
    static func matchScopes(
        scopes: [SyrtisScopeSnapshot],
        accounts: [AgySwapStatus.Account],
        activeAccountName: String?,
        activeLiveBuckets: [UsageBucket]?,
        cachedEntries: [String: AgySwapUsageCacheEntry],
        savedMatches: [String: String],
        now: Date,
        tolerance: TimeInterval = SyrtisQuotaConfig.resetAtToleranceSeconds,
        enforceOneToOne: Bool = true
    ) -> SyrtisMatchResult {
        let first = matchScopesOneToOne(
            scopes: scopes,
            accounts: accounts,
            activeAccountName: activeAccountName,
            activeLiveBuckets: activeLiveBuckets,
            cachedEntries: cachedEntries,
            savedMatches: savedMatches,
            now: now,
            tolerance: tolerance,
            enforceOneToOne: enforceOneToOne
        )
        guard enforceOneToOne, !first.conflictAccounts.isEmpty else { return first }
        guard let collapsed = collapseDuplicateScopes(
            scopes: scopes,
            activeAccountName: activeAccountName,
            activeLiveBuckets: activeLiveBuckets,
            cachedEntries: cachedEntries,
            conflict: first,
            tolerance: tolerance
        ) else {
            return first
        }
        return matchScopesOneToOne(
            scopes: collapsed,
            accounts: accounts,
            activeAccountName: activeAccountName,
            activeLiveBuckets: activeLiveBuckets,
            cachedEntries: cachedEntries,
            savedMatches: savedMatches,
            now: now,
            tolerance: tolerance,
            enforceOneToOne: enforceOneToOne
        )
    }

    /// 既有的嚴格一對一配對（本體未改動；合併步驟在它外面，見 matchScopes）。
    private static func matchScopesOneToOne(
        scopes: [SyrtisScopeSnapshot],
        accounts: [AgySwapStatus.Account],
        activeAccountName: String?,
        activeLiveBuckets: [UsageBucket]?,
        cachedEntries: [String: AgySwapUsageCacheEntry],
        savedMatches: [String: String],
        now: Date,
        tolerance: TimeInterval = SyrtisQuotaConfig.resetAtToleranceSeconds,
        enforceOneToOne: Bool = true
    ) -> SyrtisMatchResult {
        let scopeByID: [String: SyrtisScopeSnapshot] = Dictionary(
            uniqueKeysWithValues: scopes.map { ($0.accountScope, $0) }
        )
        let presentScopes = Set(scopeByID.keys)
        let knownAccounts = Set(accounts.map(\.name))

        var matchedScopeToAccount: [String: String] = [:]
        var matchedAccountToScope: [String: String] = [:]
        var matchMethodByAccount: [String: SyrtisMatchMethod] = [:]
        var conflictScopes: Set<String> = []
        var conflictAccounts: Set<String> = []

        // Step 0: 清理已消失的 scope（或不存在的帳號），並確保載入的 savedMatches 符合一對一
        let filteredSavedEdges: [(scope: String, account: String)] = savedMatches.compactMap { scope, account in
            guard presentScopes.contains(scope), knownAccounts.contains(account) else { return nil }
            return (scope: scope, account: account)
        }
        let cleanSaved = enforceStrictOneToOne(edges: filteredSavedEdges)
        var validSavedMap: [String: String] = [:]
        for edge in cleanSaved.accepted {
            validSavedMap[edge.scope] = edge.account
        }

        // Step 1: 現用帳號即時額度優先配對（各週視窗 resetAt 都與現用帳號即時值相差 ≤ 120 秒且唯一）
        if let activeName = activeAccountName,
           knownAccounts.contains(activeName),
           let liveBuckets = activeLiveBuckets,
           !liveBuckets.isEmpty {
            let liveFP = weeklyFingerprint(from: liveBuckets)
            let livePairs = liveFP.presentPairs
            if !livePairs.isEmpty {
                let matchingScopes = scopes.filter { snapshot in
                    let scopeFP = weeklyFingerprint(from: snapshot)
                    return livePairs.allSatisfy { slot, liveDate in
                        guard let scopeDate = scopeFP.date(forSlot: slot) else { return false }
                        return abs(scopeDate.timeIntervalSince(liveDate)) <= tolerance
                    }
                }
                if matchingScopes.count == 1 {
                    let chosenScope = matchingScopes[0].accountScope
                    matchedScopeToAccount[chosenScope] = activeName
                    matchedAccountToScope[activeName] = chosenScope
                    matchMethodByAccount[activeName] = .liveFingerprint
                    // 若舊記憶有同帳號指到其他 scope，或同 scope 指到其他帳號，視為已被即時值覆寫
                    validSavedMap = validSavedMap.filter { $0.key != chosenScope && $0.value != activeName }
                } else if matchingScopes.count > 1 {
                    conflictAccounts.insert(activeName)
                    for s in matchingScopes {
                        conflictScopes.insert(s.accountScope)
                    }
                }
            }
        }

        // Step 2: 套用已記住的配對（scope 仍在歷史檔中，即使快取過期也照用）
        for (scope, account) in validSavedMap.sorted(by: { $0.key < $1.key }) {
            guard matchedScopeToAccount[scope] == nil,
                  matchedAccountToScope[account] == nil,
                  !conflictScopes.contains(scope),
                  !conflictAccounts.contains(account) else {
                continue
            }
            matchedScopeToAccount[scope] = account
            matchedAccountToScope[account] = scope
            matchMethodByAccount[account] = .saved
        }

        // Step 3: 剩下的 scope 用 AgySwapUsageCache 兩個週視窗（Gemini 每週／Claude 每週）指紋比對（容差 ≤ 120 秒，兩槽皆須一致）
        let remainingScopes = scopes.filter {
            matchedScopeToAccount[$0.accountScope] == nil && !conflictScopes.contains($0.accountScope)
        }
        let remainingAccounts = accounts.filter {
            matchedAccountToScope[$0.name] == nil && !conflictAccounts.contains($0.name)
        }

        var candidateEdges: [(scope: String, account: String)] = []
        for scope in remainingScopes {
            let scopeFP = weeklyFingerprint(from: scope)
            for account in remainingAccounts {
                guard let cacheEntry = cachedEntries[account.name] else { continue }
                let cacheFP = weeklyFingerprint(from: cacheEntry)
                let hits = matchingWeeklyWindowCount(scopeFP, cacheFP, tolerance: tolerance)
                if hits >= 2 {
                    candidateEdges.append((scope: scope.accountScope, account: account.name))
                }
            }
        }

        if enforceOneToOne {
            let resolved = enforceStrictOneToOne(edges: candidateEdges)
            conflictScopes.formUnion(resolved.conflictScopes)
            conflictAccounts.formUnion(resolved.conflictAccounts)
            for edge in resolved.accepted {
                matchedScopeToAccount[edge.scope] = edge.account
                matchedAccountToScope[edge.account] = edge.scope
                matchMethodByAccount[edge.account] = .cacheFingerprint
            }
        } else {
            // 僅供單元測試「對照組」驗證：拿掉嚴格一對一檢查時，撞號會錯誤配出結果。
            for edge in candidateEdges {
                if matchedScopeToAccount[edge.scope] == nil && matchedAccountToScope[edge.account] == nil {
                    matchedScopeToAccount[edge.scope] = edge.account
                    matchedAccountToScope[edge.account] = edge.scope
                    matchMethodByAccount[edge.account] = .cacheFingerprint
                }
            }
        }

        // Step 4: 刪去法（條件全部成立才用）
        // - 最近 7 天內有樣本的 antigravity scope 數量 == agy-swap 帳號數量
        // - 沒有任何撞號衝突
        // - 其他帳號都已嚴格一對一配上（已配對的都落在最近 7 天內），只剩一個 scope、一個帳號
        // - 若該帳號已有 agy-swap 快取，剩下那個 scope 的週 resetAt 須與快取至少一個吻合（≤ tolerance）才配；
        //   有快取卻全不吻合 → 不配；無快取才純靠刪去法。
        // - 刪去法配上的不記住（不寫進 updatedSavedMatches），每次重算。
        if !accounts.isEmpty && conflictScopes.isEmpty && conflictAccounts.isEmpty {
            let recentScopes = scopes.filter {
                now.timeIntervalSince($0.latestSampledAt) <= SyrtisQuotaConfig.eliminationWindowSeconds
            }
            if recentScopes.count == accounts.count {
                let unmatchedRecentScopes = recentScopes.filter { matchedScopeToAccount[$0.accountScope] == nil }
                let unmatchedAccounts = accounts.filter { matchedAccountToScope[$0.name] == nil }
                if unmatchedRecentScopes.count == 1 && unmatchedAccounts.count == 1 {
                    let lastScopeSnapshot = unmatchedRecentScopes[0]
                    let lastScope = lastScopeSnapshot.accountScope
                    let lastAccount = unmatchedAccounts[0].name
                    let canEliminate: Bool
                    if let cacheEntry = cachedEntries[lastAccount] {
                        let scopeFP = weeklyFingerprint(from: lastScopeSnapshot)
                        let cacheFP = weeklyFingerprint(from: cacheEntry)
                        canEliminate = matchingWeeklyWindowCount(scopeFP, cacheFP, tolerance: tolerance) >= 1
                    } else {
                        canEliminate = true
                    }
                    if canEliminate {
                        matchedScopeToAccount[lastScope] = lastAccount
                        matchedAccountToScope[lastAccount] = lastScope
                        matchMethodByAccount[lastAccount] = .elimination
                    }
                }
            }
        }

        // 組裝最終結果（只放記憶體）
        var matchedByAccount: [String: SyrtisMatchedAccount] = [:]
        for (account, scope) in matchedAccountToScope {
            guard let snapshot = scopeByID[scope],
                  let method = matchMethodByAccount[account] else { continue }
            let buckets = buildBuckets(from: snapshot, now: now)
            matchedByAccount[account] = SyrtisMatchedAccount(
                accountName: account,
                scope: scope,
                method: method,
                latestSampledAt: snapshot.latestSampledAt,
                buckets: buckets
            )
        }

        // 僅持久化嚴格指紋配對（liveFingerprint / saved / cacheFingerprint）；刪去法配上的不記住，每次重算。
        let persistedMatches = matchedScopeToAccount.filter { _, account in
            matchMethodByAccount[account] != .elimination
        }

        return SyrtisMatchResult(
            matchedByAccount: matchedByAccount,
            updatedSavedMatches: persistedMatches,
            conflictAccounts: conflictAccounts,
            conflictScopes: conflictScopes
        )
    }

    // MARK: - 配對狀態檔讀寫（只存 scope 與帳號名，0600 原子寫入）

    static func loadMatchState(from url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawMatches = root["matches"] as? [String: String] else {
            return [:]
        }
        var out: [String: String] = [:]
        for (scope, account) in rawMatches {
            guard !scope.isEmpty, AgySwapUsageCache.isValidAccountName(account) else { continue }
            out[scope] = account
        }
        return out
    }

    @discardableResult
    static func saveMatchState(_ matches: [String: String], to url: URL) -> Bool {
        var sanitized: [String: String] = [:]
        for (scope, account) in matches {
            guard !scope.isEmpty, AgySwapUsageCache.isValidAccountName(account) else { continue }
            sanitized[scope] = account
        }
        let payload: [String: Any] = [
            "version": 1,
            "matches": sanitized,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return false
        }
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return false
        }
        let tempURL = dir.appendingPathComponent(".syrtis-matches.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return false }

        let writeOK = AgySwapUsageCache.writeAllBytes(data) { ptr, count in
            Darwin.write(fd, ptr, count)
        }
        if writeOK {
            _ = Darwin.fsync(fd)
        }
        _ = Darwin.close(fd)

        guard writeOK else {
            _ = Darwin.unlink(tempURL.path)
            return false
        }
        if Darwin.rename(tempURL.path, url.path) != 0 {
            _ = Darwin.unlink(tempURL.path)
            return false
        }
        return true
    }

    // MARK: - 檔案讀取與整合入口（只碰 quota-pace-history-v3.json 與 codenv 自己的狀態檔）

    static func loadAndMatch(
        config: SyrtisQuotaConfig,
        accounts: [AgySwapStatus.Account],
        activeAccountName: String?,
        activeLiveBuckets: [UsageBucket]?,
        cacheLoader: (String) -> AgySwapUsageCacheEntry?,
        now: Date = Date()
    ) -> SyrtisReadResult {
        guard config.enabled, let historyURL = config.historyFileURL else {
            return .disabled
        }

        // 1) 檢查檔案存在與 mtime（純唯讀，不寫任何檔）
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: historyURL.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return SyrtisReadResult(
                enabled: true,
                historyStatus: .missing,
                matchStateFile: config.matchStateFileURL,
                accountResults: [:],
                conflictAccounts: [],
                historyMtime: nil
            )
        }

        // 2) 純唯讀 Data(contentsOf:) 解析歷史檔（即使 mtime > 30 分鐘仍解析，不整批丟掉）
        guard let data = try? Data(contentsOf: historyURL),
              let scopes = parseHistoryData(data) else {
            return SyrtisReadResult(
                enabled: true,
                historyStatus: .corrupt,
                matchStateFile: config.matchStateFileURL,
                accountResults: [:],
                conflictAccounts: [],
                historyMtime: mtime
            )
        }

        let isStaleMtime = now.timeIntervalSince(mtime) > SyrtisQuotaConfig.staleThresholdSeconds

        // 3) 讀既有配對狀態檔與各帳號 AgySwapUsageCache（只讀）
        let savedMatches: [String: String]
        if let matchURL = config.matchStateFileURL {
            savedMatches = loadMatchState(from: matchURL)
        } else {
            savedMatches = [:]
        }

        var cachedEntries: [String: AgySwapUsageCacheEntry] = [:]
        for account in accounts {
            if let entry = cacheLoader(account.name) {
                cachedEntries[account.name] = entry
            }
        }

        // 4) 純函式配對
        let matchResult = matchScopes(
            scopes: scopes,
            accounts: accounts,
            activeAccountName: activeAccountName,
            activeLiveBuckets: activeLiveBuckets,
            cachedEntries: cachedEntries,
            savedMatches: savedMatches,
            now: now
        )

        // 5) 僅在 mtime 未過舊且配對表有變動（學到新配對或忘掉已消失 scope）時原子寫回 codenv 自己的狀態檔
        if !isStaleMtime,
           let matchURL = config.matchStateFileURL,
           matchResult.updatedSavedMatches != savedMatches {
            saveMatchState(matchResult.updatedSavedMatches, to: matchURL)
        }

        return SyrtisReadResult(
            enabled: true,
            historyStatus: isStaleMtime ? .stale : .ok,
            matchStateFile: config.matchStateFileURL,
            accountResults: matchResult.matchedByAccount,
            conflictAccounts: matchResult.conflictAccounts,
            historyMtime: mtime
        )
    }
}
