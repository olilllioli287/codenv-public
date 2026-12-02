import XCTest
@testable import Workbench

// Syrtis 重複 scope 合併的考卷（規格：audit/2026-12-01/syrtis-dup-scope-spec.md）。
// 全部走「歷史檔 JSON → parseHistoryData → matchScopes」，與實際讀檔路徑相同；時間一律以 now 為基準，不讀牆上時間。

@MainActor
final class SyrtisDuplicateScopeTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_764_000_000)
    private let accountName = "acct-n"
    private let otherAccountName = "acct-q"

    private let c3p = SyrtisQuotaReader.thirdPartyWeeklyKey
    private let cGW = SyrtisQuotaReader.geminiWeeklyKey
    private let c5h = SyrtisQuotaReader.gemini5hKey

    /// 共用帳號的快取週 resetAt（兩個 scope 預設與它完全相同）。
    private var resetGemini: Date { now.addingTimeInterval(2 * 86400) }
    private var resetClaude: Date { now.addingTimeInterval(3 * 86400) }

    /// 第 i 個成對時間點（最早為 now-1 小時，相隔 60 秒，遠大於 10 秒容差，相鄰時間點不會互相配對）。
    private func slot(_ i: Int, offset: TimeInterval = 0) -> Date {
        now.addingTimeInterval(-3600 + Double(i) * 60 + offset)
    }

    private struct Fixture {
        let scope: String
        let geminiWeeklyReset: Date
        let claudeWeeklyReset: Date
        let rows: [(key: String, used: Double, at: Date)]
    }

    private func fixture(
        _ scope: String,
        _ rows: [(key: String, used: Double, at: Date)],
        gemini: Date? = nil,
        claude: Date? = nil
    ) -> Fixture {
        Fixture(
            scope: scope,
            geminiWeeklyReset: gemini ?? resetGemini,
            claudeWeeklyReset: claude ?? resetClaude,
            rows: rows
        )
    }

    /// 只在 Claude 每週視窗放樣本（用於成對數、數值、時間的考卷）。
    private func rows3p(_ values: [Double], offset: TimeInterval = 0) -> [(key: String, used: Double, at: Date)] {
        values.indices.map { i in (key: c3p, used: values[i], at: slot(i, offset: offset)) }
    }

    private func makeAccount(_ name: String) -> AgySwapStatus.Account {
        AgySwapStatus.Account(name: name, invalid: false, exhausted: [:], verifyFailures: 0, verifyFailedAt: nil)
    }

    private func makeCacheEntry(
        account: String,
        readAt: Date,
        geminiWeeklyReset: Date?,
        claudeWeeklyReset: Date?
    ) -> AgySwapUsageCacheEntry {
        var pools: [AgySwapCachedPool] = []
        if let d = geminiWeeklyReset {
            pools.append(AgySwapCachedPool(name: "Gemini 每週", remainingPercent: 50, resetAt: d))
        }
        if let d = claudeWeeklyReset {
            pools.append(AgySwapCachedPool(name: "Claude 每週", remainingPercent: 70, resetAt: d))
        }
        return AgySwapUsageCacheEntry(account: account, readAt: readAt, pools: pools, source: "mac")
    }

    private func makeSample(used: Double, resetAt: Date, sampledAt: Date) -> [String: Any] {
        [
            "usedPercent": used,
            "resetAt": resetAt.timeIntervalSince1970,
            "sampledAt": sampledAt.timeIntervalSince1970,
        ]
    }

    private func makeSeries(scope: String, windowKey: String, samples: [[String: Any]]) -> [String: Any] {
        [
            "providerId": "antigravity",
            "accountScope": scope,
            "windowKey": windowKey,
            "samples": samples,
        ]
    }

    /// 組出歷史檔 JSON。每個 scope 的兩個週視窗各放一筆 50% 的錨點（時間早於所有成對樣本），
    /// 讓 resetAt 指紋一定存在；各 scope 錨點互差 60 秒，不會彼此成對。
    private func historyData(_ fixtures: [Fixture]) throws -> Data {
        var series: [[String: Any]] = []
        for (index, fx) in fixtures.enumerated() {
            let anchorAt = now.addingTimeInterval(-3600 - 7200 - Double(index) * 60)
            var rows = fx.rows
            rows.append((key: cGW, used: 50, at: anchorAt))
            rows.append((key: c3p, used: 50, at: anchorAt))
            for key in [c5h, cGW, c3p] {
                let matching = rows.filter { $0.key == key }
                guard !matching.isEmpty else { continue }
                let resetAt: Date
                if key == c5h {
                    resetAt = now.addingTimeInterval(5 * 3600)
                } else if key == cGW {
                    resetAt = fx.geminiWeeklyReset
                } else {
                    resetAt = fx.claudeWeeklyReset
                }
                let samples = matching.map { makeSample(used: $0.used, resetAt: resetAt, sampledAt: $0.at) }
                series.append(makeSeries(scope: fx.scope, windowKey: key, samples: samples))
            }
        }
        let root: [String: Any] = ["schemaVersion": 4, "series": series]
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// 走真實路徑：歷史檔 JSON → parseHistoryData → matchScopes（現用帳號為 nil，只看快取指紋）。
    private func runMatch(
        _ fixtures: [Fixture],
        accounts: [String]? = nil
    ) throws -> SyrtisMatchResult {
        let scopes = try XCTUnwrap(SyrtisQuotaReader.parseHistoryData(try historyData(fixtures)))
        let cache = makeCacheEntry(
            account: accountName,
            readAt: now,
            geminiWeeklyReset: resetGemini,
            claudeWeeklyReset: resetClaude
        )
        return SyrtisQuotaReader.matchScopes(
            scopes: scopes,
            accounts: (accounts ?? [accountName]).map { makeAccount($0) },
            activeAccountName: nil,
            activeLiveBuckets: nil,
            cachedEntries: [accountName: cache],
            savedMatches: [:],
            now: now
        )
    }

    /// 預期「合併成功」：帳號配上、代表 scope 是指定的那個、無衝突。
    private func assertMerged(
        _ res: SyrtisMatchResult,
        into representative: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(res.matchedByAccount[accountName]?.scope, representative, file: file, line: line)
        XCTAssertEqual(res.matchedByAccount[accountName]?.method, SyrtisMatchMethod.cacheFingerprint, file: file, line: line)
        XCTAssertTrue(res.conflictAccounts.isEmpty, file: file, line: line)
        XCTAssertTrue(res.conflictScopes.isEmpty, file: file, line: line)
    }

    /// 預期「維持衝突」：帳號不配、衝突帳號與衝突 scope 都是指定的。
    private func assertStillConflict(
        _ res: SyrtisMatchResult,
        scopes: Set<String>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertNil(res.matchedByAccount[accountName], file: file, line: line)
        XCTAssertEqual(res.conflictAccounts, [accountName], file: file, line: line)
        XCTAssertEqual(res.conflictScopes, scopes, file: file, line: line)
    }

    // MARK: - 正例

    /// P1：JmGfor／yZIf-S 的實際數字形狀——3p 5.88/5.88；Gemini 每週 5.28/5.95；Gemini 5h 兩組 2.56/3.33、2.62/3.33。
    /// 兩個週視窗 resetAt 吻合，帳號快取指紋與兩者吻合 → 帳號配上，代表 scope 是較新的那個，無衝突。
    /// 修之前（現行嚴格一對一）必為衝突、配不上。
    func testP1RealShapeDuplicateScopesMergeToNewestAndAccountMatches() throws {
        let a = fixture("scope-p1-a", [
            (key: c3p, used: 5.88, at: slot(0)),
            (key: cGW, used: 5.28, at: slot(0)),
            (key: c5h, used: 2.56, at: slot(1)),
            (key: c5h, used: 2.62, at: slot(2)),
        ])
        let b = fixture("scope-p1-b", [
            (key: c3p, used: 5.88, at: slot(0, offset: 2)),
            (key: cGW, used: 5.95, at: slot(0, offset: 3)),
            (key: c5h, used: 3.33, at: slot(1)),
            (key: c5h, used: 3.33, at: slot(2, offset: 2)),
        ])
        let res = try runMatch([a, b])
        assertMerged(res, into: "scope-p1-b")
    }

    /// N2b：邊界成對（任一邊 ≤ 0.5）不計入成對數、也不當反證。
    /// 三對中間值完全相同，第四對是 0.2 對 40.0（差 39.8）但屬邊界 → 仍然合併。
    func testBoundaryPairIsNotCounterEvidence() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10, 0.2]))
        let b = fixture("scope-b", rows3p([10, 10, 10, 40], offset: 2))
        let res = try runMatch([a, b])
        assertMerged(res, into: "scope-b")
    }

    /// N4b：成對數剛好 3 → 接受（與 N4「成對數 2 → 拒絕」成對，卡住下界）。
    func testExactlyThreeCountedPairsIsAccepted() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([10, 10, 10], offset: 2))
        let res = try runMatch([a, b])
        assertMerged(res, into: "scope-b")
    }

    /// N5b：差恰好 1.0 → 接受（上界包含 1.0）。
    func testPairedDiffExactlyOneIsAccepted() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([11, 11, 11], offset: 2))
        let res = try runMatch([a, b])
        assertMerged(res, into: "scope-b")
    }

    /// N7b：三個 scope 兩兩都通過（差 0.5、0.5、1.0）→ 全部合併，代表是最新的 scope-c。
    func testThreeScopesAllPairsPassMergeIntoNewest() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([10.5, 10.5, 10.5], offset: 2))
        let c = fixture("scope-c", rows3p([11, 11, 11], offset: 4))
        let res = try runMatch([a, b, c])
        assertMerged(res, into: "scope-c")
    }

    // MARK: - 反例（都必須維持衝突）

    /// N1：resetAt 完全相同，但同時段 usedPercent 差 3.0（> 1.0）→ 拒絕。
    func testN1SameResetsButPairedDiffOverOneStaysConflict() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([13, 13, 13], offset: 2))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N2：resetAt 相同，成對樣本只有 0% 與 100% → 全是邊界，成對數 0 → 拒絕。
    func testN2OnlyBoundaryPairsStayConflict() throws {
        let a = fixture("scope-a", rows3p([0, 100, 0]))
        let b = fixture("scope-b", rows3p([0, 100, 0], offset: 2))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N3：沒有時間重疊的樣本（相差 30 秒 > 10 秒）→ 沒有成對 → 拒絕。
    func testN3NoTimeOverlapStaysConflict() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([10, 10, 10], offset: 30))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N4：成對數只有 2（< 3）→ 拒絕。
    func testN4FewerThanThreeCountedPairsStaysConflict() throws {
        let a = fixture("scope-a", rows3p([10, 10]))
        let b = fixture("scope-b", rows3p([10, 10], offset: 2))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N5a：差 1.5（> 1.0）→ 拒絕。與 N5b（差 1.0 接受）成對，卡住上界。
    func testN5aPairedDiffOnePointFiveStaysConflict() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([11.5, 11.5, 11.5], offset: 2))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N6（重點）：低用量區。兩個 scope 實際上是兩個不同帳號（週 resetAt 差 200 秒，超過 120 秒容差），
    /// 但兩者都落在 acct-n 快取的容差內，因此進入衝突候選。成對值全在 2～4%、差距都 < 1，
    /// 若合併只看成對數值，這組會被錯誤合併。此題證明「兩個週 resetAt 都吻合」那一關沒有被成對比對取代：必須仍衝突。
    func testN6LowUsageDifferentResetsStaysConflictEvenWhenValuesAgree() throws {
        let a = fixture(
            "scope-a",
            rows3p([2.0, 3.0, 4.0]),
            gemini: resetGemini.addingTimeInterval(-100)
        )
        let b = fixture(
            "scope-b",
            rows3p([2.5, 2.9, 3.8], offset: 2),
            gemini: resetGemini.addingTimeInterval(100)
        )
        let res = try runMatch([a, b], accounts: [accountName, otherAccountName])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N7：三個 scope 中 A-C 一對差 1.5 → 兩兩不全通過 → 整組維持衝突（A-B 0.5、B-C 1.0 雖然各自通過）。
    func testN7OnePairFailingKeepsWholeThreeScopeGroupConflicting() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([10.5, 10.5, 10.5], offset: 2))
        let c = fixture("scope-c", rows3p([11.5, 11.5, 11.5], offset: 4))
        let res = try runMatch([a, b, c])
        assertStillConflict(res, scopes: ["scope-a", "scope-b", "scope-c"])
    }

    // MARK: - 限量

    /// L1：近期樣本每視窗 ≤ 12 筆、只留最新樣本往回 30 分鐘內。
    /// 灌 100 筆（每分鐘一筆）加上 2 小時前的過舊樣本，驗被截：應剩最新的 12 筆，最舊的那筆是 11 分鐘前。
    func testL1RecentSamplesCappedAtTwelveAndWithinThirtyMinutes() throws {
        var rows: [(key: String, used: Double, at: Date)] = []
        for minute in 0..<100 {
            rows.append((key: c3p, used: 10, at: now.addingTimeInterval(-Double(minute) * 60)))
        }
        for k in 0..<3 {
            rows.append((key: c3p, used: 10, at: now.addingTimeInterval(-7200 - Double(k) * 60)))
        }
        let scopes = try XCTUnwrap(SyrtisQuotaReader.parseHistoryData(try historyData([fixture("scope-l1", rows)])))
        let snapshot = try XCTUnwrap(scopes.first)
        let kept = try XCTUnwrap(snapshot.recentSamples[c3p])
        XCTAssertEqual(kept.count, 12)
        XCTAssertEqual(kept.last?.sampledAt, now)
        XCTAssertEqual(kept.first?.sampledAt, now.addingTimeInterval(-11 * 60))
        XCTAssertTrue(kept.allSatisfy { $0.sampledAt >= now.addingTimeInterval(-SyrtisQuotaConfig.recentSampleWindowSeconds) })
        XCTAssertEqual(kept.map(\.sampledAt), kept.map(\.sampledAt).sorted())
    }

    /// L1 補充：限量常數集中定義，修剪函式直接遵守它們（數字本身另外釘住）。
    func testL1ConstantsPinnedAndRetainRulesApplyDirectly() {
        XCTAssertEqual(SyrtisQuotaConfig.recentSampleLimitPerWindow, 12)
        XCTAssertEqual(SyrtisQuotaConfig.recentSampleWindowSeconds, 30 * 60)

        // 每分鐘一筆、共 10 筆：都在 30 分鐘內且未超過上限 → 全留
        let tenMinutely = (0..<10).map {
            SyrtisWindowSample(windowKey: c3p, usedPercent: 10, resetAt: resetClaude, sampledAt: now.addingTimeInterval(-Double($0) * 60))
        }
        XCTAssertEqual(SyrtisQuotaReader.retainRecentSamples(tenMinutely).count, 10)

        // 每 5 分鐘一筆、共 20 筆（最舊 95 分鐘前）：30 分鐘內只有 0、5、…、30 分鐘前共 7 筆
        let fiveMinutely = (0..<20).map {
            SyrtisWindowSample(windowKey: c3p, usedPercent: 10, resetAt: resetClaude, sampledAt: now.addingTimeInterval(-Double($0) * 300))
        }
        XCTAssertEqual(SyrtisQuotaReader.retainRecentSamples(fiveMinutely).count, 7)

        XCTAssertTrue(SyrtisQuotaReader.retainRecentSamples([]).isEmpty)
    }
}
