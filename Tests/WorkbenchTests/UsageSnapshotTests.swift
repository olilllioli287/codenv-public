import Darwin
import Foundation
import XCTest
@testable import Workbench

final class UsageSnapshotTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        EventLog.testSink = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-snap-test-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.local.aiworkbench.test.snap.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return (defaults, suite)
    }

    private func fileModeAndInode(_ url: URL) -> (mode: mode_t, inode: ino_t)? {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return nil }
        return (st.st_mode & 0o777, st.st_ino)
    }

    /// §10-13 隱私掃描規則（正則＋哨兵黑名單，只掃字串值中的 token=/api_key/secret，不誤殺合法欄位名）
    private func privacyViolations(inJSONData data: Data, sentinels: [String] = []) -> [String] {
        guard let rawText = String(data: data, encoding: .utf8) else {
            return ["invalid-utf8"]
        }
        var violations: [String] = []

        // 1. 哨兵黑名單（全文零殘留）
        for s in sentinels where !s.isEmpty {
            if rawText.contains(s) {
                violations.append("sentinel:\(s)")
            }
        }

        // 2. 全文正則掃描（符合 §10-13）
        let fullPatterns: [(String, String)] = [
            ("at-sign", "@"),
            ("encoded-at", "(?i)%40"),
            ("sk-prefix", "(?:^|[^A-Za-z0-9])sk-[A-Za-z0-9]"),
            ("gsk-prefix", "gsk_"),
            ("nvapi-prefix", "nvapi-"),
            ("aiza-prefix", "AIza"),
            ("gh-token", "gho_|ghp_|github_pat_"),
            ("jwt", "eyJ[A-Za-z0-9_-]+"),
            ("bearer", "\\bBearer\\b"),
            ("users-path", "/Users/"),
            ("tilde-path", "~/"),
            ("apps-path", "/Applications/"),
            ("tmp-path", "/private/tmp/"),
            ("local-state", "\\.local/state/"),
            ("http-url", "https?://"),
            ("tld", "\\.(?:com|edu\\.tw|org|net)\\b"),
            ("long-alnum-33", "[A-Za-z0-9]{33,}"),
        ]
        let fullRange = NSRange(location: 0, length: (rawText as NSString).length)
        for (name, pattern) in fullPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(in: rawText, range: fullRange) != nil {
                violations.append("regex:\(name)")
            }
        }

        // 3. 只掃字串值中的 token=、api[_-]?key、secret（不誤殺合法欄位名）
        if let json = try? JSONSerialization.jsonObject(with: data) {
            var stringValues: [String] = []
            func collect(_ node: Any) {
                if let s = node as? String {
                    stringValues.append(s)
                } else if let arr = node as? [Any] {
                    arr.forEach(collect)
                } else if let dict = node as? [String: Any] {
                    dict.values.forEach(collect)
                }
            }
            collect(json)
            let valuePatterns: [(String, String)] = [
                ("token-eq", "(?i)token="),
                ("api-key", "(?i)api[_-]?key"),
                ("secret", "(?i)secret"),
            ]
            for val in stringValues {
                let r = NSRange(location: 0, length: (val as NSString).length)
                for (name, pattern) in valuePatterns {
                    if let regex = try? NSRegularExpression(pattern: pattern),
                       regex.firstMatch(in: val, range: r) != nil {
                        violations.append("value:\(name):\(val)")
                    }
                }
            }
        }
        return violations
    }

    // MARK: - 1. 測試隔離三層防線（§10-4）

    func testDefaultFileURLIsolationGuards() throws {
        let formal = try makeTempDir("formal-support")
        let formalSub = formal.appendingPathComponent("nested-existing", isDirectory: true)
        try FileManager.default.createDirectory(at: formalSub, withIntermediateDirectories: true)
        let formalUncreatedSub = formal.appendingPathComponent("future/sub", isDirectory: true)

        let linkParent = try makeTempDir("symlink-holder")
        let symlinkToFormal = linkParent.appendingPathComponent("link-formal", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkToFormal, withDestinationURL: formal)
        let symlinkToFormalSub = linkParent.appendingPathComponent("link-formal-sub", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkToFormalSub, withDestinationURL: formalSub)

        let siblingLikeFormal = formal.deletingLastPathComponent()
            .appendingPathComponent(formal.lastPathComponent + "-other", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingLikeFormal, withIntermediateDirectories: true)
        tempDirs.append(siblingLikeFormal)

        let isolated = try makeTempDir("isolated-state")

        // XCTest 環境下預設一律拒寫（回 nil）
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench"], environment: [:], formalSupportDir: formal))

        // 模擬非 XCTest 環境
        XCTAssertEqual(
            UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench"], environment: [:], formalSupportDir: formal, isXCTest: false)?.path,
            formal.appendingPathComponent("usage-snapshot.json").standardizedFileURL.path
        )

        // 合法 --state-dir 與前綴相似兄弟目錄皆照常回傳快照 URL
        XCTAssertEqual(
            UsageSnapshotWriter.defaultFileURL(
                arguments: ["Workbench", "--state-dir", isolated.path],
                environment: [:],
                formalSupportDir: formal,
                isXCTest: false
            )?.path,
            isolated.appendingPathComponent("usage-snapshot.json").standardizedFileURL.path
        )
        XCTAssertEqual(
            UsageSnapshotWriter.defaultFileURL(
                arguments: ["Workbench", "--state-dir", siblingLikeFormal.path],
                environment: [:],
                formalSupportDir: formal,
                isXCTest: false
            )?.path,
            siblingLikeFormal.appendingPathComponent("usage-snapshot.json").standardizedFileURL.path
        )

        // --state-dir 指向正式目錄本身（含尾斜線／..）、已存在子目錄、未建立子目錄、指向正式目錄的 symlink 皆回 nil 拒寫
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", formal.path], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", formal.path + "/"], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", formal.path + "/../" + formal.lastPathComponent], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", formalSub.path], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", formalUncreatedSub.path], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", symlinkToFormal.path], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", symlinkToFormal.appendingPathComponent("uncreated/child").path], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", symlinkToFormalSub.path + "/.."], environment: [:], formalSupportDir: formal, isXCTest: false))
        // 真實 Edition.supportDir 預設參數同樣拒寫（不讀寫磁碟，只驗證回傳 nil）
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", Edition.supportDir.path], environment: [:], isXCTest: false))

        // 帶 --state-dir 卻缺值／空字串／接另一個 --flag：一律回 nil，絕不退回正式路徑
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir"], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", ""], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", "   "], environment: [:], formalSupportDir: formal, isXCTest: false))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--state-dir", "--background"], environment: [:], formalSupportDir: formal, isXCTest: false))

        // CODENV_USAGE_FAKE=1 且無 --state-dir：回 nil
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench"], environment: ["CODENV_USAGE_FAKE": "1"], formalSupportDir: formal, isXCTest: false))

        // 其他測試長選項（KeyVault.isTestInstance）無 --state-dir：回 nil
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: ["Workbench", "--usage-fake"], environment: [:], formalSupportDir: formal, isXCTest: false))
    }

    func testUnitTestMonitorDisablesWriterAndDoesNotTouchFormalPath() {
        let formalSnapshot = Edition.support("usage-snapshot.json")
        let beforeExists = FileManager.default.fileExists(atPath: formalSnapshot.path)
        let beforeAttrs = try? FileManager.default.attributesOfItem(atPath: formalSnapshot.path)
        let beforeMtime = beforeAttrs?[.modificationDate] as? Date

        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [UsageBucket(label: "5 小時", used: 40, resets: "今天 20:00", resetAt: Date())]
        let cycle = monitor.beginRefreshCycleOnMain()
        monitor.completeMainCycleOnMain(cycle: cycle, gotClaude: true, gotOther: false)
        monitor.finishAgyRefreshBranchOnMain(gotData: false)
        monitor.notifySnapshotChanged()

        let afterExists = FileManager.default.fileExists(atPath: formalSnapshot.path)
        let afterAttrs = try? FileManager.default.attributesOfItem(atPath: formalSnapshot.path)
        let afterMtime = afterAttrs?[.modificationDate] as? Date
        XCTAssertEqual(beforeExists, afterExists)
        XCTAssertEqual(beforeMtime, afterMtime)
    }

    func testCacheStateDirOverlapGuardRejectsWrite() throws {
        let sharedDir = try makeTempDir("overlap")
        let targetURL = sharedDir.appendingPathComponent("usage-snapshot.json")
        XCTAssertFalse(UsageSnapshotWriter.isSafeTargetDirectory(sharedDir, cacheStateDir: sharedDir))

        var logged: [(String, String)] = []
        EventLog.testSink = { cat, msg in logged.append((cat, msg)) }

        let monitor = UsageMonitor.makeForUnitTest()
        let writer = UsageSnapshotWriter(
            debounceInterval: 0,
            maxWaitInterval: 0,
            targetURLProvider: { targetURL },
            cacheStateDirProvider: { sharedDir },
            observeAppTermination: false
        )
        monitor.setSnapshotWriterForTest(writer)
        writer.noteMainCycleCompleted()
        writer.waitForPendingWritesForTest()

        XCTAssertFalse(FileManager.default.fileExists(atPath: targetURL.path))
        XCTAssertEqual(logged.count, 1)
        XCTAssertEqual(logged[0].0, "額度快照")
    }

    // MARK: - 2. Schema v1、所有池與 enum 映射（§10-6, 8, 9, 10, 11, 12, G）

    func testBuildPayloadCompleteSchemaAndEnums() throws {
        let (defaults, _) = makeIsolatedDefaults()
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let recent = now.addingTimeInterval(-120)
        let resetAt = now.addingTimeInterval(3600)

        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [
            UsageBucket(label: "5 小時", used: 120, resets: "raw-ignored", resetAt: resetAt), // >100 須 clamp 到 100
            UsageBucket(label: "Sonnet 4.5 每週", used: -5, resets: "", resetAt: nil),       // <0 須 clamp 到 0
        ]
        monitor.claudeLoginExpiry = ClaudeLoginExpiry(expiresAt: now.addingTimeInterval(7200))

        // Codex 多帳號（Magpie 路徑）
        monitor.codexBuckets = [UsageBucket(label: "5 小時", used: 30, resets: "", resetAt: resetAt)]
        monitor.codexAccounts = [
            CodexUsageAccountQuota(
                id: "secret-id-1",
                user: "private@example.com",
                plan: "ChatGPT Plus Tier",
                active: true,
                buckets: [UsageBucket(label: "GPT-5.3-Codex-Spark 每週", used: 45, resets: "ignored", resetAt: resetAt)],
                resetCredits: 2,
                resetExpiries: [resetAt],
                alias: "my-alias"
            ),
            CodexUsageAccountQuota(
                id: "secret-id-2",
                user: "other@school.edu.tw",
                plan: "CustomUnknownPlan",
                active: false,
                buckets: [UsageBucket(label: "5 小時", used: 10, resets: "", resetAt: nil)],
                resetCredits: 0,
                resetExpiries: []
            ),
        ]
        monitor.codexResets = 2
        monitor.codexResetExpiries = [resetAt]

        // Copilot 正常有 buckets
        monitor.copilotBuckets = [UsageBucket(label: "每月", used: 15, resets: "ignored", resetAt: resetAt)]
        monitor.copilotRemaining = 170
        monitor.copilotTotal = 200

        // agy swap 模式：涵蓋 mac / syrtis / cached / never / invalid 五種狀態
        AgyPlanMultipliers.setMultiplier(5.0, for: "acct-a", defaults: defaults)
        monitor.agySwapMode = true
        monitor.syrtisReadResult = SyrtisReadResult(
            enabled: true,
            historyStatus: .ok,
            matchStateFile: URL(fileURLWithPath: "/Users/secretuser/Library/Application Support/AI 工作台/syrtis-scope-matches.json"),
            accountResults: [
                "acct-b": SyrtisMatchedAccount(
                    accountName: "acct-b",
                    scope: "scope-secret-uuid-9999",
                    method: .saved,
                    latestSampledAt: recent,
                    buckets: [UsageBucket(label: "Gemini 每週", used: 40, resets: "", resetAt: resetAt)]
                )
            ],
            conflictAccounts: []
        )
        monitor.agySwapAccounts = [
            AgySwapAccountDisplay(name: "acct-a", isActive: true, state: .live, readAt: recent, ageText: "剛剛",
                                  buckets: [UsageBucket(label: "Gemini 每週", used: 20, resets: "", resetAt: resetAt),
                                            UsageBucket(label: "Claude 每週", used: 50, resets: "", resetAt: resetAt)],
                                  source: "mac"),
            AgySwapAccountDisplay(name: "acct-b", isActive: false, state: .live, readAt: recent, ageText: "剛剛",
                                  buckets: [UsageBucket(label: "Gemini 每週", used: 40, resets: "", resetAt: resetAt)],
                                  source: "syrtis"),
            AgySwapAccountDisplay(name: "acct-c", isActive: false, state: .cached, readAt: now.addingTimeInterval(-3600), ageText: "1 小時前",
                                  buckets: [UsageBucket(label: "Gemini 每週", used: 60, resets: "", resetAt: nil)],
                                  source: "mac"),
            AgySwapAccountDisplay(name: "acct-d", isActive: false, state: .never, readAt: nil, ageText: "還沒讀過", buckets: [], source: nil),
            AgySwapAccountDisplay(name: "acct-e", isActive: false, state: .invalid, readAt: nil, ageText: "登入失效", buckets: [], source: nil),
        ]
        // 故意塞入 magpieAccounts / magpieQuotaTips 驗證 Writer 絕不讀取
        monitor.magpieAccounts = [MagpieAccountQuota(id: "leak-id", name: "magpie-leak@example.com", buckets: [:])]
        monitor.magpieQuotaTips = ["tip": "magpie-tip-leak@example.com"]

        monitor.setColabSnapshotForTest(balance: 12.5, ratePerHour: 1.75, machineCount: 1, readAt: recent)
        monitor.setReadMetadataForTest(
            claudeReadAt: recent,
            codexReadAt: recent,
            codexSource: "magpie",
            copilotReadAt: recent,
            agyReadAt: recent
        )

        // 額外池（含全部合法池＋1 個不認識的池名應被略過）
        monitor.setExtraLoadedAtForTest(recent)
        monitor.setExtraPoolsForTest(
            remote: [
                ExtraKeyPool(
                    name: "OpenRouter",
                    source: "官方即時",
                    buckets: [
                        UsageBucket(label: "免費模型每日 剩 40／50 次", used: 20, resets: "", resetAt: resetAt),
                        UsageBucket(label: "用量 $1.50／$10.00", used: 15, resets: ""),
                    ],
                    notes: ["notes-secret-sentinel"],
                    readAt: recent,
                    snapshotMetrics: ExtraKeyPoolMetrics(callsToday: 10, freeDailyRemaining: 40, freeDailyLimit: 50, paidUsageUSD: 1.5, paidLimitUSD: 10.0)
                ),
                ExtraKeyPool(
                    name: "Groq",
                    source: "官方數字（14:20 探測）",
                    buckets: [
                        UsageBucket(label: "每日請求 剩 900／1000", used: 10, resets: "", resetAt: resetAt),
                        UsageBucket(label: "每分鐘 token 剩 5000／6000", used: 17, resets: "", resetAt: nil),
                    ],
                    readAt: now.addingTimeInterval(-35 * 60), // 35 分鐘：對 Groq（45 分鐘 TTL）不應 stale
                    snapshotMetrics: ExtraKeyPoolMetrics(remainingRequests: 900, limitRequests: 1000, remainingTokens: 5000, limitTokens: 6000)
                ),
                ExtraKeyPool(
                    name: "DeepSeek",
                    source: "DeepSeek 官方 API",
                    buckets: [],
                    notes: ["餘額 9.50 USD"],
                    snapshotMetrics: ExtraKeyPoolMetrics(deepSeekBalances: [
                        DeepSeekBalanceEntry(currency: "USD", total: 9.5, toppedUp: 9.0, granted: 0.5)
                    ])
                ),
                ExtraKeyPool(
                    name: "NVIDIA",
                    source: "本機計數",
                    buckets: [],
                    snapshotMetrics: ExtraKeyPoolMetrics(callsToday: 7, last429At: recent)
                ),
                ExtraKeyPool(
                    name: "AI Studio",
                    source: "本機計數",
                    buckets: [],
                    snapshotMetrics: ExtraKeyPoolMetrics(callsToday: 3, last429At: recent, last429Metric: "RPM")
                ),
                ExtraKeyPool(
                    name: "Kaggle",
                    source: "官方數字（14:15 快取）",
                    buckets: [],
                    kaggleQuotas: [KaggleQuotaLine(resource: "GPU", remaining: 28.5, total: 30.0, refreshAt: resetAt)],
                    readAt: now.addingTimeInterval(-35 * 60) // 35 分鐘：對 Kaggle（45 分鐘 TTL）不應 stale
                ),
                ExtraKeyPool(
                    name: "OpenCode 免費模型",
                    source: "本機計數",
                    buckets: [],
                    snapshotMetrics: ExtraKeyPoolMetrics(callsToday: 12, lastFailureAt: recent)
                ),
                ExtraKeyPool(name: "UnknownEvilPool", source: "官方即時", buckets: []),
            ],
            local: [
                ExtraKeyPool(
                    name: "Qwen",
                    source: "本機帳本",
                    buckets: [],
                    snapshotMetrics: ExtraKeyPoolMetrics(qwenSpentUSD: 2.5, qwenCapUSD: 10.0, qwenCallCount: 4)
                )
            ]
        )

        let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "", now: now)
        let data = try XCTUnwrap(UsageSnapshotWriter.encodePayload(payload))

        // 隱私與哨兵零殘留（正常池不得誤殺）
        let violations = privacyViolations(inJSONData: data, sentinels: [
            "private@example.com", "other@school.edu.tw", "secret-id-1", "my-alias",
            "CustomUnknownPlan", "magpie-leak@example.com", "magpie-tip-leak@example.com",
            "scope-secret-uuid-9999", "secretuser", "notes-secret-sentinel", "UnknownEvilPool",
        ])
        XCTAssertTrue(violations.isEmpty, "合法快照不得出現隱私違規或誤殺：\(violations)")

        XCTAssertEqual(payload["schema_version"] as? Int, 1)
        XCTAssertEqual(payload["app_version"] as? String, "unknown")
        XCTAssertEqual(payload["generated_at"] as? String, AgySwapUsageCache.formatISO8601UTC(now))

        let refresh = try XCTUnwrap(payload["refresh"] as? [String: Any])
        XCTAssertNotNil(refresh["main_read_at"] as? String)
        XCTAssertNotNil(refresh["extra_read_at"] as? String)
        XCTAssertNotNil(refresh["agy_read_at"] as? String)
        XCTAssertNotNil(refresh["colab_read_at"] as? String)

        let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
        let byID = Dictionary(uniqueKeysWithValues: pools.compactMap { p -> (String, [String: Any])? in
            guard let id = p["id"] as? String else { return nil }
            return (id, p)
        })

        // Claude clamp & 數字間小數點白名單
        let claudeBuckets = try XCTUnwrap(byID["claude"]?["buckets"] as? [[String: Any]])
        XCTAssertEqual(claudeBuckets[0]["used_pct"] as? Int, 100)
        XCTAssertEqual(claudeBuckets[0]["remaining_pct"] as? Int, 0)
        XCTAssertEqual(claudeBuckets[1]["label"] as? String, "Sonnet 4.5 每週")
        XCTAssertEqual(claudeBuckets[1]["used_pct"] as? Int, 0)
        XCTAssertEqual(claudeBuckets[1]["remaining_pct"] as? Int, 100)

        // Codex source & plan enum & 無 user/id/alias
        let codex = try XCTUnwrap(byID["codex"])
        XCTAssertEqual(codex["source"] as? String, "magpie")
        let codexAccounts = try XCTUnwrap(codex["accounts"] as? [[String: Any]])
        XCTAssertEqual(codexAccounts.count, 2)
        XCTAssertEqual(codexAccounts[0]["index"] as? Int, 0)
        XCTAssertEqual(codexAccounts[0]["plan"] as? String, "plus")
        XCTAssertEqual(codexAccounts[1]["plan"] as? String, "unknown")
        XCTAssertNil(codexAccounts[0]["user"])
        XCTAssertNil(codexAccounts[0]["alias"])

        // agy-accounts & agy-total
        let agyAccounts = try XCTUnwrap(byID["agy-accounts"])
        XCTAssertEqual(agyAccounts["mode"] as? String, "swap")
        XCTAssertEqual(agyAccounts["syrtis_stale"] as? Bool, false)
        let agyList = try XCTUnwrap(agyAccounts["accounts"] as? [[String: Any]])
        XCTAssertEqual(agyList.count, 5)
        XCTAssertEqual(agyList[0]["source"] as? String, "mac")
        XCTAssertEqual(agyList[1]["source"] as? String, "syrtis")
        XCTAssertEqual(agyList[2]["state"] as? String, "cached")
        XCTAssertTrue(agyList[3]["source"] is NSNull)
        XCTAssertEqual(agyList[4]["state"] as? String, "invalid")

        let agyTotal = try XCTUnwrap(byID["agy-total"])
        XCTAssertEqual(agyTotal["weighted"] as? Bool, true)
        let totalRows = try XCTUnwrap(agyTotal["rows"] as? [[String: Any]])
        XCTAssertFalse(totalRows.isEmpty)
        let excluded = try XCTUnwrap(agyTotal["excluded"] as? [[String: Any]])
        XCTAssertEqual(excluded.count, 3)

        // Groq / Kaggle 45 分鐘 TTL（35 分鐘不 stale）＆ Groq label 無 "token"
        let groq = try XCTUnwrap(byID["groq"])
        XCTAssertEqual(groq["source"] as? String, "official-probe")
        XCTAssertEqual(groq["status"] as? String, "ok")
        XCTAssertEqual(groq["stale"] as? Bool, false)
        let groqBuckets = try XCTUnwrap(groq["buckets"] as? [[String: Any]])
        XCTAssertEqual(groqBuckets.map { $0["label"] as? String }, ["每日請求", "每分鐘額度"])

        let kaggle = try XCTUnwrap(byID["kaggle"])
        XCTAssertEqual(kaggle["source"] as? String, "official-api")
        XCTAssertEqual(kaggle["status"] as? String, "ok")
        XCTAssertEqual(kaggle["stale"] as? Bool, false)

        // DeepSeek / Qwen / NVIDIA / AI Studio / OpenCode metrics
        let dsMetrics = try XCTUnwrap(byID["deepseek"]?["metrics"] as? [String: Any])
        XCTAssertEqual((dsMetrics["balances"] as? [[String: Any]])?.count, 1)
        let qwenMetrics = try XCTUnwrap(byID["qwen"]?["metrics"] as? [String: Any])
        XCTAssertEqual(qwenMetrics["spent_usd"] as? Double, 2.5)
        XCTAssertEqual(qwenMetrics["cap_usd"] as? Double, 10.0)
        XCTAssertEqual(qwenMetrics["call_count"] as? Int, 4)
        XCTAssertEqual(byID["nvidia"]?["source"] as? String, "local-count")
        XCTAssertEqual(byID["ai-studio"]?["source"] as? String, "local-count")
        XCTAssertEqual(byID["opencode"]?["source"] as? String, "local-count")
        XCTAssertNil(byID["UnknownEvilPool"])
    }

    func testF12CardDumpConsistencyWithSnapshot() throws {
        let (defaults, _) = makeIsolatedDefaults()
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let recent = now.addingTimeInterval(-60)

        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [UsageBucket(label: "5 小時", used: 34, resets: "", resetAt: nil)]
        monitor.codexBuckets = [UsageBucket(label: "每週", used: 47, resets: "", resetAt: nil)]
        monitor.copilotBuckets = [UsageBucket(label: "每月", used: 3, resets: "", resetAt: nil)]
        monitor.agySwapMode = true
        monitor.agySwapAccounts = [
            AgySwapAccountDisplay(name: "acct-a", isActive: true, state: .live, readAt: recent, ageText: "剛剛",
                                  buckets: [UsageBucket(label: "Gemini 5 小時", used: 10, resets: "", resetAt: nil)],
                                  source: "mac"),
            AgySwapAccountDisplay(name: "acct-b", isActive: false, state: .live, readAt: recent, ageText: "剛剛",
                                  buckets: [UsageBucket(label: "Gemini 5 小時", used: 30, resets: "", resetAt: nil)],
                                  source: "syrtis"),
        ]
        monitor.setReadMetadataForTest(
            claudeReadAt: recent,
            codexReadAt: recent,
            codexSource: "codex-app-server",
            copilotReadAt: recent,
            agyReadAt: recent
        )

        let dump = monitor.buildUsageCardDumpPayload(defaults: defaults)
        let snap = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "00.08.10", now: now)

        let dumpFullPage = try XCTUnwrap(dump["fullPage"] as? [String: Any])
        let dumpAccounts = try XCTUnwrap(dumpFullPage["accounts"] as? [[String: Any]])
        let dumpTotal = try XCTUnwrap(dumpFullPage["total"] as? [String: Any])
        let dumpTotalRows = try XCTUnwrap(dumpTotal["rows"] as? [[String: Any]])

        let snapPools = try XCTUnwrap(snap["pools"] as? [[String: Any]])
        let snapAgy = try XCTUnwrap(snapPools.first { ($0["id"] as? String) == "agy-accounts" })
        let snapAccounts = try XCTUnwrap(snapAgy["accounts"] as? [[String: Any]])
        let snapTotal = try XCTUnwrap(snapPools.first { ($0["id"] as? String) == "agy-total" })
        let snapTotalRows = try XCTUnwrap(snapTotal["rows"] as? [[String: Any]])

        XCTAssertEqual(snapAccounts.count, dumpAccounts.count)
        for i in 0..<dumpAccounts.count {
            XCTAssertEqual(snapAccounts[i]["name"] as? String, dumpAccounts[i]["name"] as? String)
            XCTAssertEqual(snapAccounts[i]["state"] as? String, dumpAccounts[i]["state"] as? String)
            XCTAssertEqual(snapAccounts[i]["source"] as? String, dumpAccounts[i]["source"] as? String)
            let dRow = (dumpAccounts[i]["rows"] as? [[String: Any]])?.first
            let sBucket = (snapAccounts[i]["buckets"] as? [[String: Any]])?.first
            XCTAssertEqual(sBucket?["remaining_pct"] as? Int, dRow?["remainingPercent"] as? Int)
        }
        XCTAssertEqual(snapTotal["weighted"] as? Bool, dumpTotal["weighted"] as? Bool)
        XCTAssertEqual(snapTotalRows.first?["remaining_pct"] as? Int, dumpTotalRows.first?["percent"] as? Int)
        XCTAssertEqual(snapTotalRows.first?["covered"] as? Int, dumpTotalRows.first?["covered"] as? Int)
    }

    func testSyrtisStaleFieldRemainsTrueWhenMtimeOver30Min() throws {
        let (defaults, _) = makeIsolatedDefaults()
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let fourHoursAgo = now.addingTimeInterval(-4 * 3600)
        let resetAt = now.addingTimeInterval(86400)

        let monitor = UsageMonitor.makeForUnitTest()
        monitor.agySwapMode = true
        monitor.syrtisReadResult = SyrtisReadResult(
            enabled: true,
            historyStatus: .stale,
            matchStateFile: nil,
            accountResults: [
                "acct-b": SyrtisMatchedAccount(
                    accountName: "acct-b",
                    scope: "scope-b",
                    method: .saved,
                    latestSampledAt: fourHoursAgo,
                    buckets: [UsageBucket(label: "Gemini 每週", used: 30, resets: "", resetAt: resetAt)]
                ),
            ],
            conflictAccounts: [],
            historyMtime: fourHoursAgo
        )
        monitor.agySwapAccounts = [
            AgySwapAccountDisplay(
                name: "acct-a", isActive: true, state: .live, readAt: now, ageText: "剛剛",
                buckets: [UsageBucket(label: "Gemini 每週", used: 20, resets: "", resetAt: resetAt)],
                source: "mac"
            ),
            AgySwapAccountDisplay(
                name: "acct-b", isActive: false, state: .live, readAt: fourHoursAgo, ageText: "4 小時前",
                buckets: [UsageBucket(label: "Gemini 每週", used: 30, resets: "", resetAt: resetAt)],
                source: "syrtis",
                loginInvalid: true
            ),
        ]

        let snap = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "00.08.10", now: now)
        let pools = try XCTUnwrap(snap["pools"] as? [[String: Any]])
        let agyAccounts = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-accounts" })
        XCTAssertEqual(agyAccounts["syrtis_stale"] as? Bool, true, "usage-snapshot.json 的 syrtis_stale 欄位語意（檔案 mtime > 30 分鐘）必須維持為 true")
    }

    func testLegacyPickSnapshotDemotesInvalidAccountWithSyrtisToInvalid() throws {
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let recent = now.addingTimeInterval(-120)
        let resetAt = now.addingTimeInterval(3600)

        // 子情境 1：混合正常 Mac live 帳號與 invalid+Syrtis 帳號
        do {
            let (defaults, _) = makeIsolatedDefaults()
            let monitor = UsageMonitor.makeForUnitTest()
            monitor.agySwapMode = true
            monitor.syrtisReadResult = SyrtisReadResult(
                enabled: true,
                historyStatus: .ok,
                matchStateFile: nil,
                accountResults: [
                    "acct-inv": SyrtisMatchedAccount(
                        accountName: "acct-inv",
                        scope: "scope-inv",
                        method: .saved,
                        latestSampledAt: recent,
                        buckets: [UsageBucket(label: "Gemini 每週", used: 60, resets: "", resetAt: resetAt)]
                    ),
                ],
                conflictAccounts: [],
                historyMtime: recent
            )
            monitor.agySwapAccounts = [
                AgySwapAccountDisplay(
                    name: "acct-a",
                    isActive: true,
                    state: .live,
                    readAt: recent,
                    ageText: "剛剛",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 20, resets: "", resetAt: resetAt)],
                    source: "mac"
                ),
                AgySwapAccountDisplay(
                    name: "acct-inv",
                    isActive: false,
                    state: .live,
                    readAt: recent,
                    ageText: "剛剛",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 60, resets: "", resetAt: resetAt)],
                    source: "syrtis",
                    loginInvalid: true
                ),
            ]
            monitor.setReadMetadataForTest(agyReadAt: recent)

            let snap = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "00.08.10", now: now)
            let pools = try XCTUnwrap(snap["pools"] as? [[String: Any]])
            let agyAccounts = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-accounts" })
            XCTAssertEqual(agyAccounts["syrtis_stale"] as? Bool, false)
            XCTAssertEqual(agyAccounts["status"] as? String, "ok")

            let accounts = try XCTUnwrap(agyAccounts["accounts"] as? [[String: Any]])
            let acctInv = try XCTUnwrap(accounts.first { ($0["name"] as? String) == "acct-inv" })
            XCTAssertEqual(acctInv["state"] as? String, "invalid")
            XCTAssertTrue((acctInv["buckets"] as? [[String: Any]])?.isEmpty == true)
            XCTAssertTrue(acctInv["source"] is NSNull)
            XCTAssertTrue(acctInv["read_at"] is NSNull)

            let agyTotal = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-total" })
            XCTAssertEqual(agyTotal["status"] as? String, "ok")
            let rows = try XCTUnwrap(agyTotal["rows"] as? [[String: Any]])
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows[0]["remaining_pct"] as? Int, 80)
            XCTAssertEqual(rows[0]["covered"] as? Int, 1)
            XCTAssertEqual(rows[0]["eligible_total"] as? Int, 2)
            XCTAssertEqual(rows[0]["total"] as? Int, 2)
            let excluded = try XCTUnwrap(agyTotal["excluded"] as? [[String: Any]])
            XCTAssertEqual(excluded.count, 1)
            XCTAssertEqual(excluded[0]["name"] as? String, "acct-inv")
            XCTAssertEqual(excluded[0]["reason"] as? String, "invalid")
        }

        // 子情境 2a：只有 invalid+Syrtis 與 .never 帳號，pool 不得因它變 ok
        do {
            let (defaults, _) = makeIsolatedDefaults()
            let monitor = UsageMonitor.makeForUnitTest()
            monitor.agySwapMode = true
            monitor.syrtisReadResult = SyrtisReadResult(
                enabled: true,
                historyStatus: .ok,
                matchStateFile: nil,
                accountResults: [:],
                conflictAccounts: [],
                historyMtime: recent
            )
            monitor.agySwapAccounts = [
                AgySwapAccountDisplay(
                    name: "acct-inv",
                    isActive: false,
                    state: .live,
                    readAt: recent,
                    ageText: "剛剛",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 60, resets: "", resetAt: resetAt)],
                    source: "syrtis",
                    loginInvalid: true
                ),
                AgySwapAccountDisplay(
                    name: "acct-never",
                    isActive: false,
                    state: .never,
                    readAt: nil,
                    ageText: "還沒讀過",
                    buckets: [],
                    source: nil
                ),
            ]
            monitor.setReadMetadataForTest(agyReadAt: recent)

            let snap = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "00.08.10", now: now)
            let pools = try XCTUnwrap(snap["pools"] as? [[String: Any]])
            let agyAccounts = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-accounts" })
            XCTAssertEqual(agyAccounts["status"] as? String, "no_data")
            let accounts = try XCTUnwrap(agyAccounts["accounts"] as? [[String: Any]])
            let acctInv = try XCTUnwrap(accounts.first { ($0["name"] as? String) == "acct-inv" })
            XCTAssertEqual(acctInv["state"] as? String, "invalid")
            XCTAssertTrue((acctInv["buckets"] as? [[String: Any]])?.isEmpty == true)

            let agyTotal = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-total" })
            XCTAssertEqual(agyTotal["status"] as? String, "no_data")
            XCTAssertTrue((agyTotal["rows"] as? [[String: Any]])?.isEmpty == true)
        }

        // 子情境 2b：.cached Mac 帳號 + invalid+Syrtis 帳號，pool 維持 stale 而非 ok
        do {
            let (defaults, _) = makeIsolatedDefaults()
            let monitor = UsageMonitor.makeForUnitTest()
            monitor.agySwapMode = true
            monitor.syrtisReadResult = SyrtisReadResult(
                enabled: true,
                historyStatus: .ok,
                matchStateFile: nil,
                accountResults: [:],
                conflictAccounts: [],
                historyMtime: recent
            )
            monitor.agySwapAccounts = [
                AgySwapAccountDisplay(
                    name: "acct-cached",
                    isActive: false,
                    state: .cached,
                    readAt: now.addingTimeInterval(-3600),
                    ageText: "1 小時前",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 40, resets: "", resetAt: nil)],
                    source: "mac"
                ),
                AgySwapAccountDisplay(
                    name: "acct-inv",
                    isActive: false,
                    state: .live,
                    readAt: recent,
                    ageText: "剛剛",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 60, resets: "", resetAt: resetAt)],
                    source: "syrtis",
                    loginInvalid: true
                ),
            ]
            monitor.setReadMetadataForTest(agyReadAt: recent)

            let snap = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "00.08.10", now: now)
            let pools = try XCTUnwrap(snap["pools"] as? [[String: Any]])
            let agyAccounts = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-accounts" })
            XCTAssertEqual(agyAccounts["status"] as? String, "stale")

            let agyTotal = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-total" })
            XCTAssertEqual(agyTotal["status"] as? String, "no_data")
            XCTAssertTrue((agyTotal["rows"] as? [[String: Any]])?.isEmpty == true)
        }
    }

    func testLegacyPickSnapshotClearsSyrtisAccountsWhenHistoryStale() throws {
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let recent = now.addingTimeInterval(-120)
        let fourHoursAgo = now.addingTimeInterval(-4 * 3600)
        let resetAt = now.addingTimeInterval(86400)

        // 子情境 1：stale Syrtis + 正常 Mac live + invalid+Syrtis
        do {
            let (defaults, _) = makeIsolatedDefaults()
            let monitor = UsageMonitor.makeForUnitTest()
            monitor.agySwapMode = true
            monitor.syrtisReadResult = SyrtisReadResult(
                enabled: true,
                historyStatus: .stale,
                matchStateFile: nil,
                accountResults: [
                    "acct-b": SyrtisMatchedAccount(
                        accountName: "acct-b",
                        scope: "scope-b",
                        method: .saved,
                        latestSampledAt: fourHoursAgo,
                        buckets: [UsageBucket(label: "Gemini 每週", used: 50, resets: "", resetAt: resetAt)]
                    ),
                    "acct-inv-stale": SyrtisMatchedAccount(
                        accountName: "acct-inv-stale",
                        scope: "scope-inv-stale",
                        method: .saved,
                        latestSampledAt: fourHoursAgo,
                        buckets: [UsageBucket(label: "Gemini 每週", used: 70, resets: "", resetAt: resetAt)]
                    ),
                ],
                conflictAccounts: [],
                historyMtime: fourHoursAgo
            )
            monitor.agySwapAccounts = [
                AgySwapAccountDisplay(
                    name: "acct-a",
                    isActive: true,
                    state: .live,
                    readAt: recent,
                    ageText: "剛剛",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 20, resets: "", resetAt: resetAt)],
                    source: "mac"
                ),
                AgySwapAccountDisplay(
                    name: "acct-b",
                    isActive: false,
                    state: .live,
                    readAt: fourHoursAgo,
                    ageText: "4 小時前",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 50, resets: "", resetAt: resetAt)],
                    source: "syrtis",
                    loginInvalid: false
                ),
                AgySwapAccountDisplay(
                    name: "acct-inv-stale",
                    isActive: false,
                    state: .live,
                    readAt: fourHoursAgo,
                    ageText: "4 小時前",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 70, resets: "", resetAt: resetAt)],
                    source: "syrtis",
                    loginInvalid: true
                ),
            ]
            monitor.setReadMetadataForTest(agyReadAt: recent)

            let snap = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "00.08.10", now: now)
            let pools = try XCTUnwrap(snap["pools"] as? [[String: Any]])
            let agyAccounts = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-accounts" })
            XCTAssertEqual(agyAccounts["syrtis_stale"] as? Bool, true)
            XCTAssertEqual(agyAccounts["status"] as? String, "ok")

            let accounts = try XCTUnwrap(agyAccounts["accounts"] as? [[String: Any]])
            let acctA = try XCTUnwrap(accounts.first { ($0["name"] as? String) == "acct-a" })
            XCTAssertEqual(acctA["state"] as? String, "live")
            XCTAssertEqual(acctA["source"] as? String, "mac")
            XCTAssertEqual((acctA["buckets"] as? [[String: Any]])?.count, 1)

            let acctB = try XCTUnwrap(accounts.first { ($0["name"] as? String) == "acct-b" })
            XCTAssertEqual(acctB["state"] as? String, "never")
            XCTAssertTrue((acctB["buckets"] as? [[String: Any]])?.isEmpty == true)
            XCTAssertTrue(acctB["source"] is NSNull)
            XCTAssertTrue(acctB["read_at"] is NSNull)

            let acctInvStale = try XCTUnwrap(accounts.first { ($0["name"] as? String) == "acct-inv-stale" })
            XCTAssertEqual(acctInvStale["state"] as? String, "invalid")
            XCTAssertTrue((acctInvStale["buckets"] as? [[String: Any]])?.isEmpty == true)
            XCTAssertTrue(acctInvStale["source"] is NSNull)
            XCTAssertTrue(acctInvStale["read_at"] is NSNull)

            let agyTotal = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-total" })
            XCTAssertEqual(agyTotal["status"] as? String, "ok")
            let rows = try XCTUnwrap(agyTotal["rows"] as? [[String: Any]])
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows[0]["remaining_pct"] as? Int, 80)
            XCTAssertEqual(rows[0]["covered"] as? Int, 1)
            XCTAssertEqual(rows[0]["eligible_total"] as? Int, 3)
            XCTAssertEqual(rows[0]["total"] as? Int, 3)

            let excluded = try XCTUnwrap(agyTotal["excluded"] as? [[String: Any]])
            let reasonByName = Dictionary(uniqueKeysWithValues: excluded.compactMap { item -> (String, String)? in
                guard let name = item["name"] as? String, let reason = item["reason"] as? String else { return nil }
                return (name, reason)
            })
            XCTAssertEqual(reasonByName, ["acct-b": "syrtis_stale", "acct-inv-stale": "invalid"])
        }

        // 子情境 2：僅有 stale Syrtis 帳號、無 Mac live 帳號
        do {
            let (defaults, _) = makeIsolatedDefaults()
            let monitor = UsageMonitor.makeForUnitTest()
            monitor.agySwapMode = true
            monitor.syrtisReadResult = SyrtisReadResult(
                enabled: true,
                historyStatus: .stale,
                matchStateFile: nil,
                accountResults: [:],
                conflictAccounts: [],
                historyMtime: fourHoursAgo
            )
            monitor.agySwapAccounts = [
                AgySwapAccountDisplay(
                    name: "acct-b",
                    isActive: false,
                    state: .live,
                    readAt: fourHoursAgo,
                    ageText: "4 小時前",
                    buckets: [UsageBucket(label: "Gemini 每週", used: 50, resets: "", resetAt: resetAt)],
                    source: "syrtis",
                    loginInvalid: false
                ),
            ]
            monitor.setReadMetadataForTest(agyReadAt: recent)

            let snap = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "00.08.10", now: now)
            let pools = try XCTUnwrap(snap["pools"] as? [[String: Any]])
            let agyAccounts = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-accounts" })
            XCTAssertEqual(agyAccounts["syrtis_stale"] as? Bool, true)
            XCTAssertEqual(agyAccounts["status"] as? String, "no_data")

            let accounts = try XCTUnwrap(agyAccounts["accounts"] as? [[String: Any]])
            let acctB = try XCTUnwrap(accounts.first { ($0["name"] as? String) == "acct-b" })
            XCTAssertEqual(acctB["state"] as? String, "never")
            XCTAssertTrue((acctB["buckets"] as? [[String: Any]])?.isEmpty == true)
            XCTAssertTrue(acctB["source"] is NSNull)
            XCTAssertTrue(acctB["read_at"] is NSNull)

            let agyTotal = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-total" })
            XCTAssertEqual(agyTotal["status"] as? String, "no_data")
            XCTAssertTrue((agyTotal["rows"] as? [[String: Any]])?.isEmpty == true)
        }
    }

    func testLegacyPickSnapshotPreservesNormalFreshAccountsUnchanged() throws {
        let (defaults, _) = makeIsolatedDefaults()
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let recent = now.addingTimeInterval(-120)
        let cachedAt = now.addingTimeInterval(-3600)
        let resetAt = now.addingTimeInterval(3600)

        let monitor = UsageMonitor.makeForUnitTest()
        monitor.agySwapMode = true
        monitor.syrtisReadResult = SyrtisReadResult(
            enabled: true,
            historyStatus: .ok,
            matchStateFile: nil,
            accountResults: [
                "acct-b": SyrtisMatchedAccount(
                    accountName: "acct-b",
                    scope: "scope-b",
                    method: .saved,
                    latestSampledAt: recent,
                    buckets: [UsageBucket(label: "Gemini 每週", used: 40, resets: "", resetAt: resetAt)]
                ),
            ],
            conflictAccounts: [],
            historyMtime: recent
        )
        monitor.agySwapAccounts = [
            AgySwapAccountDisplay(
                name: "acct-a",
                isActive: true,
                state: .live,
                readAt: recent,
                ageText: "剛剛",
                buckets: [UsageBucket(label: "Gemini 每週", used: 20, resets: "", resetAt: resetAt)],
                source: "mac"
            ),
            AgySwapAccountDisplay(
                name: "acct-b",
                isActive: false,
                state: .live,
                readAt: recent,
                ageText: "剛剛",
                buckets: [UsageBucket(label: "Gemini 每週", used: 40, resets: "", resetAt: resetAt)],
                source: "syrtis"
            ),
            AgySwapAccountDisplay(
                name: "acct-c",
                isActive: false,
                state: .cached,
                readAt: cachedAt,
                ageText: "1 小時前",
                buckets: [UsageBucket(label: "Gemini 每週", used: 50, resets: "", resetAt: nil)],
                source: "mac"
            ),
            AgySwapAccountDisplay(
                name: "acct-d",
                isActive: false,
                state: .never,
                readAt: nil,
                ageText: "還沒讀過",
                buckets: [],
                source: nil
            ),
        ]
        monitor.setReadMetadataForTest(agyReadAt: recent)

        let snap = UsageSnapshotWriter.buildPayload(monitor: monitor, defaults: defaults, appVersion: "00.08.10", now: now)
        let pools = try XCTUnwrap(snap["pools"] as? [[String: Any]])
        let agyAccounts = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-accounts" })
        XCTAssertEqual(agyAccounts["syrtis_stale"] as? Bool, false)
        XCTAssertEqual(agyAccounts["status"] as? String, "ok")

        let accounts = try XCTUnwrap(agyAccounts["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.count, 4)

        let recentISO = AgySwapUsageCache.formatISO8601UTC(recent)
        let cachedISO = AgySwapUsageCache.formatISO8601UTC(cachedAt)

        XCTAssertEqual(accounts[0]["name"] as? String, "acct-a")
        XCTAssertEqual(accounts[0]["state"] as? String, "live")
        XCTAssertEqual(accounts[0]["source"] as? String, "mac")
        XCTAssertEqual(accounts[0]["read_at"] as? String, recentISO)
        XCTAssertEqual((accounts[0]["buckets"] as? [[String: Any]])?.first?["remaining_pct"] as? Int, 80)

        XCTAssertEqual(accounts[1]["name"] as? String, "acct-b")
        XCTAssertEqual(accounts[1]["state"] as? String, "live")
        XCTAssertEqual(accounts[1]["source"] as? String, "syrtis")
        XCTAssertEqual(accounts[1]["read_at"] as? String, recentISO)
        XCTAssertEqual((accounts[1]["buckets"] as? [[String: Any]])?.first?["remaining_pct"] as? Int, 60)

        XCTAssertEqual(accounts[2]["name"] as? String, "acct-c")
        XCTAssertEqual(accounts[2]["state"] as? String, "cached")
        XCTAssertEqual(accounts[2]["source"] as? String, "mac")
        XCTAssertEqual(accounts[2]["read_at"] as? String, cachedISO)
        XCTAssertEqual((accounts[2]["buckets"] as? [[String: Any]])?.first?["remaining_pct"] as? Int, 50)

        XCTAssertEqual(accounts[3]["name"] as? String, "acct-d")
        XCTAssertEqual(accounts[3]["state"] as? String, "never")
        XCTAssertTrue(accounts[3]["source"] is NSNull)
        XCTAssertTrue(accounts[3]["read_at"] is NSNull)
        XCTAssertTrue((accounts[3]["buckets"] as? [[String: Any]])?.isEmpty == true)

        let agyTotal = try XCTUnwrap(pools.first { ($0["id"] as? String) == "agy-total" })
        XCTAssertEqual(agyTotal["status"] as? String, "ok")
        let rows = try XCTUnwrap(agyTotal["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["remaining_pct"] as? Int, 70)
        XCTAssertEqual(rows[0]["covered"] as? Int, 2)
        XCTAssertEqual(rows[0]["eligible_total"] as? Int, 4)
        XCTAssertEqual(rows[0]["total"] as? Int, 4)

        let excluded = try XCTUnwrap(agyTotal["excluded"] as? [[String: Any]])
        let reasonByName = Dictionary(uniqueKeysWithValues: excluded.compactMap { item -> (String, String)? in
            guard let name = item["name"] as? String, let reason = item["reason"] as? String else { return nil }
            return (name, reason)
        })
        XCTAssertEqual(reasonByName, ["acct-c": "unmatched", "acct-d": "unmatched"])
    }

    // MARK: - 3. 邊界條件、壞資料清洗與特殊狀態（§10-6, 9, 10, 11, 12）

    func testEdgeCasesAndSanitization() throws {
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let monitor = UsageMonitor.makeForUnitTest()

        // Copilot 學生版：無 buckets 但有 footnote -> no_data + metrics.footnote_only = true
        monitor.copilotFootnote = "補全不限，對話用額度"

        // Codex 失敗清空 codexAccounts 但保留舊 codexBuckets，且超過 30 分鐘 -> stale
        monitor.codexBuckets = [UsageBucket(label: "5 小時", used: 20, resets: "", resetAt: nil)]
        monitor.codexAccounts = []
        monitor.setReadMetadataForTest(
            codexReadAt: now.addingTimeInterval(-31 * 60),
            codexSource: "codex-app-server",
            agyLegacyAccountName: "bad@name" // 非法 legacy 名應退回 "default"
        )

        // Colab 非有限數（NaN / infinity）不得讓 JSONSerialization 崩潰
        monitor.setColabSnapshotForTest(balance: Double.nan, ratePerHour: Double.infinity, machineCount: 2, readAt: nil)

        // 壞 label 與壞額外池測試
        monitor.buckets = [
            UsageBucket(label: "leak a@b.com here", used: 10, resets: "token=abc"),
            UsageBucket(label: "ABCDEFGHIJKLMNOPQRSTUV", used: 20, resets: ""),       // >= 20 ASCII 英數
            UsageBucket(label: "evil.com", used: 30, resets: ""),                     // 非數字間小數點
            UsageBucket(label: "sk-12345678901234567890", used: 40, resets: ""),
            UsageBucket(label: String(repeating: "a", count: 41), used: 50, resets: ""),
        ]
        monitor.setExtraLoadedAtForTest(now)
        monitor.setExtraPoolsForTest(remote: [
            ExtraKeyPool(name: "DeepSeek", source: "鑰匙圈", buckets: [], message: ExtraKeySources.denied,
                         snapshotMetrics: ExtraKeyPoolMetrics(errorCode: "credential_denied")),
            ExtraKeyPool(name: "Kaggle", source: "官方數字（14:00 探測）", buckets: [],
                         notes: ["查不到（網路錯誤）"], kaggleQuotas: []),
            ExtraKeyPool(name: "OpenRouter", source: "官方即時", buckets: [],
                         snapshotMetrics: ExtraKeyPoolMetrics(deepSeekBalances: [
                            DeepSeekBalanceEntry(currency: "BAD$", total: Double.nan, toppedUp: 1, granted: 1)
                         ])),
        ], local: [
            ExtraKeyPool(name: "Qwen", source: "本機帳本", buckets: [], message: "查不到帳本",
                         snapshotMetrics: ExtraKeyPoolMetrics(errorCode: "ledger_unreadable")),
        ])

        let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, appVersion: "00.08.10", now: now)
        let data = try XCTUnwrap(UsageSnapshotWriter.encodePayload(payload))
        let violations = privacyViolations(inJSONData: data, sentinels: ["a@b.com", "token=abc", "evil.com", "bad@name", "BAD$"])
        XCTAssertTrue(violations.isEmpty, "壞資料必須全清掉：\(violations)")

        let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
        let byID = Dictionary(uniqueKeysWithValues: pools.compactMap { p -> (String, [String: Any])? in
            guard let id = p["id"] as? String else { return nil }
            return (id, p)
        })

        // 所有壞 label 都必須被洗成 "unknown"
        let claudeBuckets = try XCTUnwrap(byID["claude"]?["buckets"] as? [[String: Any]])
        XCTAssertEqual(claudeBuckets.map { $0["label"] as? String }, Array(repeating: "unknown", count: 5))

        // Codex 留舊 buckets 且超 30 分鐘 -> stale
        XCTAssertEqual(byID["codex"]?["status"] as? String, "stale")
        XCTAssertEqual(byID["codex"]?["stale"] as? Bool, true)
        XCTAssertEqual(byID["codex"]?["source"] as? String, "codex-app-server")

        // Copilot footnote_only
        XCTAssertEqual(byID["copilot"]?["status"] as? String, "no_data")
        XCTAssertEqual((byID["copilot"]?["metrics"] as? [String: Any])?["footnote_only"] as? Bool, true)

        // Colab NaN -> no_data，且不含 balance/rate_per_hour
        XCTAssertEqual(byID["colab"]?["status"] as? String, "no_data")
        XCTAssertEqual(byID["colab"]?["stale"] as? Bool, false)
        let colabMetrics = try XCTUnwrap(byID["colab"]?["metrics"] as? [String: Any])
        XCTAssertNil(colabMetrics["balance"])
        XCTAssertNil(colabMetrics["rate_per_hour"])
        XCTAssertEqual(colabMetrics["machine_count"] as? Int, 2)

        // agy legacy 非法名退回 "default"
        let agyAccounts = try XCTUnwrap(byID["agy-accounts"]?["accounts"] as? [[String: Any]])
        XCTAssertEqual(agyAccounts.first?["name"] as? String, "default")

        // DeepSeek keychain error / Kaggle notes[0] 失敗 / Qwen ledger_unreadable
        XCTAssertEqual(byID["deepseek"]?["source"] as? String, "keychain")
        XCTAssertEqual(byID["deepseek"]?["status"] as? String, "error")
        XCTAssertEqual(byID["deepseek"]?["error_code"] as? String, "credential_denied")
        XCTAssertEqual(byID["kaggle"]?["status"] as? String, "error")
        XCTAssertEqual(byID["kaggle"]?["error_code"] as? String, "fetch_failed")
        XCTAssertEqual(byID["qwen"]?["status"] as? String, "error")
        XCTAssertEqual(byID["qwen"]?["error_code"] as? String, "ledger_unreadable")
    }

    func testExtraPoolsNotLoadedYetOutputsNoData() throws {
        let monitor = UsageMonitor.makeForUnitTest()
        let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, now: Date())
        let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
        let openrouter = try XCTUnwrap(pools.first { ($0["id"] as? String) == "openrouter" })
        XCTAssertEqual(openrouter["status"] as? String, "no_data")
        XCTAssertEqual(openrouter["stale"] as? Bool, false)
        XCTAssertTrue(openrouter["read_at"] is NSNull)

        // 一旦 extraLoadedAt != nil（已載入）但某池未設金鑰（不在 allExtraKeyPools），該池略過不出
        monitor.setExtraLoadedAtForTest(Date())
        monitor.setExtraPoolsForTest(remote: [
            ExtraKeyPool(name: "OpenCode 免費模型", source: "本機計數", buckets: [], snapshotMetrics: ExtraKeyPoolMetrics(callsToday: 1))
        ])
        let loadedPayload = UsageSnapshotWriter.buildPayload(monitor: monitor, now: Date())
        let loadedPools = try XCTUnwrap(loadedPayload["pools"] as? [[String: Any]])
        XCTAssertNil(loadedPools.first { ($0["id"] as? String) == "openrouter" })
        XCTAssertNotNil(loadedPools.first { ($0["id"] as? String) == "opencode" })
    }

    func testAllSourceMappingCases() {
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("鑰匙圈"), "keychain")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("DeepSeek 官方 API"), "official-api")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("官方即時"), "official-api")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("官方數字（14:20 探測）"), "official-probe")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("官方數字（14:20 使用時）"), "official-api")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("官方數字（14:20 快取）"), "official-api")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("本機計數"), "local-count")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("本機估計"), "local-estimate")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("本機帳本"), "local-ledger")
        XCTAssertEqual(UsageSnapshotWriter.mapExtraPoolSource("其他未知來源"), "unknown")
    }

    // MARK: - 4. 檔案行為、取代矩陣、Debounce、退出 Flush 與原子壓測（§10-5, 7, 15, 16）

    func testFileReplacementMatrixAndFailureLogging() throws {
        let dir = try makeTempDir("matrix")
        let cacheDir = dir.appendingPathComponent("agy-swap/state", isDirectory: true)
        let targetURL = dir.appendingPathComponent("usage-snapshot.json")

        // 1) 未觸發刷新前 flushOnTerminate 不寫檔
        let idleWriter = UsageSnapshotWriter(
            debounceInterval: 0.05,
            maxWaitInterval: 0.2,
            targetURLProvider: { targetURL },
            cacheStateDirProvider: { cacheDir },
            observeAppTermination: false,
            snapshotDataOverride: { Data("{\"v\":0}".utf8) }
        )
        idleWriter.flushOnTerminate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetURL.path))

        // 2) 舊檔不存在 -> 寫出 0600 完整檔
        XCTAssertTrue(UsageSnapshotWriter.writeAtomically(data: Data("{\"v\":1}".utf8), to: targetURL))
        let st1 = try XCTUnwrap(fileModeAndInode(targetURL))
        XCTAssertEqual(st1.mode, 0o600)

        // 3) 舊檔權限被改寬成 0644 -> rename 取代後新檔 inode 改變且權限回復 0600
        XCTAssertEqual(Darwin.chmod(targetURL.path, 0o644), 0)
        XCTAssertEqual(fileModeAndInode(targetURL)?.mode, 0o644)
        XCTAssertTrue(UsageSnapshotWriter.writeAtomically(data: Data("{\"v\":2}".utf8), to: targetURL))
        let st2 = try XCTUnwrap(fileModeAndInode(targetURL))
        XCTAssertEqual(st2.mode, 0o600)
        XCTAssertNotEqual(st1.inode, st2.inode)

        // 4) 舊檔損壞 -> 原子覆蓋成合法 JSON
        try Data("{corrupt".utf8).write(to: targetURL)
        XCTAssertTrue(UsageSnapshotWriter.writeAtomically(data: Data("{\"v\":3}".utf8), to: targetURL))
        let content3 = try Data(contentsOf: targetURL)
        let obj3 = try XCTUnwrap(JSONSerialization.jsonObject(with: content3) as? [String: Any])
        XCTAssertEqual(obj3["v"] as? Int, 3)

        // 5) 目錄不可寫 -> 寫失敗不拋錯、只留一行 EventLog 且不含快照內容
        let roDir = try makeTempDir("readonly")
        let roTarget = roDir.appendingPathComponent("usage-snapshot.json")
        XCTAssertEqual(Darwin.chmod(roDir.path, 0o500), 0)
        defer { _ = Darwin.chmod(roDir.path, 0o700) }

        var logged: [(String, String)] = []
        EventLog.testSink = { cat, msg in logged.append((cat, msg)) }
        let secretPayload = "{\"secret_marker\":\"DO_NOT_LOG_THIS\"}"
        let roWriter = UsageSnapshotWriter(
            debounceInterval: 0,
            maxWaitInterval: 0,
            targetURLProvider: { roTarget },
            cacheStateDirProvider: { cacheDir },
            observeAppTermination: false,
            snapshotDataOverride: { Data(secretPayload.utf8) }
        )
        roWriter.noteMainCycleCompleted()
        roWriter.waitForPendingWritesForTest()
        XCTAssertFalse(FileManager.default.fileExists(atPath: roTarget.path))
        XCTAssertEqual(logged.count, 1)
        XCTAssertEqual(logged[0].0, "額度快照")
        XCTAssertFalse(logged[0].1.contains("DO_NOT_LOG_THIS"))
    }

    func testDebounceCoalescesTenUpdatesAndMatchesTenthState() throws {
        let dir = try makeTempDir("debounce")
        let cacheDir = dir.appendingPathComponent("agy-swap/state", isDirectory: true)
        let targetURL = dir.appendingPathComponent("usage-snapshot.json")

        var currentStep = 0
        var writeCount = 0
        let exp = expectation(description: "debounce completed")
        exp.assertForOverFulfill = false

        let writer = UsageSnapshotWriter(
            debounceInterval: 0.15,
            maxWaitInterval: 2.0,
            targetURLProvider: { targetURL },
            cacheStateDirProvider: { cacheDir },
            observeAppTermination: false,
            snapshotDataOverride: {
                Data("{\"step\":\(currentStep)}".utf8)
            },
            writeCompletionHandler: { ok in
                if ok {
                    writeCount += 1
                    if currentStep == 10 {
                        exp.fulfill()
                    }
                }
            }
        )

        for i in 1...10 {
            currentStep = i
            if i == 1 {
                writer.noteMainCycleCompleted()
            } else {
                writer.noteChanged()
            }
        }

        wait(for: [exp], timeout: 3.0)
        writer.waitForPendingWritesForTest()

        XCTAssertTrue((1...2).contains(writeCount), "寫入次數應 ∈ [1, 2]，實際：\(writeCount)")
        let data = try Data(contentsOf: targetURL)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["step"] as? Int, 10, "最終檔內容必須等於第 10 次狀態（防 leading-only）")
    }

    func testFlushOnTerminateWritesPendingSnapshotSynchronously() throws {
        let dir = try makeTempDir("terminate")
        let cacheDir = dir.appendingPathComponent("agy-swap/state", isDirectory: true)
        let targetURL = dir.appendingPathComponent("usage-snapshot.json")

        let writer = UsageSnapshotWriter(
            debounceInterval: 10.0, // 長 debounce，若不 flush 絕對不會在測試期間寫出
            maxWaitInterval: 30.0,
            targetURLProvider: { targetURL },
            cacheStateDirProvider: { cacheDir },
            observeAppTermination: false,
            snapshotDataOverride: { Data("{\"final\":true}".utf8) }
        )

        writer.noteMainCycleCompleted()
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetURL.path))

        writer.flushOnTerminate()
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetURL.path))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: targetURL)) as? [String: Any])
        XCTAssertEqual(obj["final"] as? Bool, true)
    }

    func testAtomicWriteStressLargePayloadOver64KBAndInodeChanges() throws {
        let dir = try makeTempDir("atomic-stress")
        let targetURL = dir.appendingPathComponent("usage-snapshot.json")
        let padding = String(repeating: "x", count: 70_000) // > 64 KB

        // 先寫一版初始檔，讓讀者一開始就讀得到
        let initData = Data("{\"seq\":0,\"pad\":\"\(padding)\"}".utf8)
        XCTAssertGreaterThan(initData.count, 65_536)
        XCTAssertTrue(UsageSnapshotWriter.writeAtomically(data: initData, to: targetURL))

        final class StressState: @unchecked Sendable {
            let lock = NSLock()
            var stopReading = false
            var readerErrors: [String] = []
            var readCount = 0
        }
        let state = StressState()
        let readerDone = expectation(description: "reader finished")

        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                state.lock.lock()
                let done = state.stopReading
                state.lock.unlock()
                if done { break }
                do {
                    let data = try Data(contentsOf: targetURL)
                    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          obj["seq"] is Int,
                          (obj["pad"] as? String)?.count == 70_000 else {
                        state.lock.lock()
                        state.readerErrors.append("torn-or-invalid-json")
                        state.lock.unlock()
                        break
                    }
                    state.lock.lock()
                    state.readCount += 1
                    state.lock.unlock()
                } catch {
                    state.lock.lock()
                    state.readerErrors.append("read-error:\(error)")
                    state.lock.unlock()
                    break
                }
            }
            readerDone.fulfill()
        }

        var prevInode = try XCTUnwrap(fileModeAndInode(targetURL)?.inode)
        var inodeChanges = 0
        for seq in 1...40 {
            let payload = Data("{\"seq\":\(seq),\"pad\":\"\(padding)\"}".utf8)
            XCTAssertTrue(UsageSnapshotWriter.writeAtomically(data: payload, to: targetURL))
            let st = try XCTUnwrap(fileModeAndInode(targetURL))
            XCTAssertEqual(st.mode, 0o600, "權限必須恆為 0600")
            if st.inode != prevInode {
                inodeChanges += 1
                prevInode = st.inode
            }
        }

        state.lock.lock()
        state.stopReading = true
        state.lock.unlock()
        wait(for: [readerDone], timeout: 5.0)

        XCTAssertTrue(state.readerErrors.isEmpty, "併發讀取不得看到半份或壞 JSON：\(state.readerErrors)")
        XCTAssertGreaterThan(state.readCount, 0)
        XCTAssertEqual(inodeChanges, 40, "每次 rename 更新都必須更換 inode（st_ino）")
    }

    func testExtraKeyPoolsEndToEndMetricsAndPrivacyZeroFalsePositives() throws {
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let today = PoolUsageSnapshot.localDay(now)
        let poolUsageJSON: [String: [String: Any]] = [
            "nvidia": ["day": today, "calls_today": 6, "last_429_at": AgySwapUsageCache.formatISO8601UTC(now.addingTimeInterval(-60))],
            "gemini_free": ["day": today, "calls_today": 2, "last_429_at": AgySwapUsageCache.formatISO8601UTC(now.addingTimeInterval(-90)), "last_429_metric": "TPM"],
            "opencode": ["day": today, "calls_today": 9, "last_status": 500, "updated_at": AgySwapUsageCache.formatISO8601UTC(now.addingTimeInterval(-30))],
            "openrouter": ["day": today, "calls_today": 4],
        ]
        let poolUsage = PoolUsageSnapshot(pools: poolUsageJSON)
        let deepSeekBody = Data("""
        {"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"12.34","topped_up_balance":"10.00","granted_balance":"2.34"}]}
        """.utf8)
        let openRouterBody = Data("""
        {"data":{"limit":10.0,"usage":1.25,"usage_daily":0.5,"free_model_daily_requests":{"limit":50,"remaining":42}}}
        """.utf8)
        let qwenBody = Data("""
        {"spent_usd":1.5,"cap_usd":10.0,"calls":[{"prompt":"secret-should-never-appear"}]}
        """.utf8)
        let kaggleBody = Data("""
        {"quotas":[{"resource":"GPU","remaining":25.5,"total":30.0,"refreshAt":"2026-11-30T00:00:00Z"}]}
        """.utf8)

        let src = ExtraKeySources(
            readKey: { id in
                switch id {
                case "openrouter", "groq", "deepseek": return .value("sk-fake-key-must-not-leak-1234567890")
                default: return .missing
                }
            },
            hasKey: { ["nvidia", "ai_studio", "kaggle"].contains($0) },
            fetchOpenRouter: { _ in openRouterBody },
            fetchGroq: { _ in
                [
                    "x-ratelimit-remaining-requests": "800",
                    "x-ratelimit-limit-requests": "1000",
                    "x-ratelimit-reset-requests": "2m",
                    "x-ratelimit-remaining-tokens": "5500",
                    "x-ratelimit-limit-tokens": "6000",
                    "x-ratelimit-reset-tokens": "15s",
                ]
            },
            fetchDeepSeek: { _ in deepSeekBody },
            fetchKaggleQuota: { (kaggleBody, nil) },
            fetchQwenLedger: { .data(qwenBody) },
            localEstimate: { _ in [] },
            poolUsage: poolUsage,
            now: { now }
        )

        let monitor = UsageMonitor.makeForUnitTest()
        monitor.setExtraLoadedAtForTest(now)
        monitor.setExtraPoolsForTest(
            remote: ExtraKeyPools.pools(src, groqCache: nil, kaggleCache: nil),
            local: ExtraKeyPools.localPools(src)
        )

        let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, appVersion: "00.08.10", now: now)
        let data = try XCTUnwrap(UsageSnapshotWriter.encodePayload(payload))

        let violations = privacyViolations(inJSONData: data, sentinels: [
            "sk-fake-key-must-not-leak-1234567890",
            "secret-should-never-appear",
        ])
        XCTAssertTrue(violations.isEmpty, "真實 ExtraKeyPools 輸出進隱私掃描不得誤殺或洩漏：\(violations)")

        let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
        let byID = Dictionary(uniqueKeysWithValues: pools.compactMap { p -> (String, [String: Any])? in
            guard let id = p["id"] as? String else { return nil }
            return (id, p)
        })
        XCTAssertEqual((byID["deepseek"]?["metrics"] as? [String: Any])?["balances"] is [[String: Any]], true)
        XCTAssertEqual((byID["qwen"]?["metrics"] as? [String: Any])?["spent_usd"] as? Double, 1.5)
        XCTAssertEqual((byID["groq"]?["metrics"] as? [String: Any])?["remaining_tpm"] as? Int, 5500)
        XCTAssertEqual((byID["nvidia"]?["metrics"] as? [String: Any])?["calls_today"] as? Int, 6)
        XCTAssertEqual((byID["ai-studio"]?["metrics"] as? [String: Any])?["last_429_metric"] as? String, "TPM")
        XCTAssertEqual((byID["kaggle"]?["metrics"] as? [String: Any])?["quotas"] is [[String: Any]], true)
        XCTAssertEqual((byID["opencode"]?["metrics"] as? [String: Any])?["calls_today"] as? Int, 9)
    }

    // MARK: - 5. 動態哨兵題：預放合法數字 77%/73% + 非法值 123%/sentinel，絕不被讀回（§10-14）

    func testSentinelSnapshotNeverReadBackIntoMonitorOrCaches() throws {
        let stateDir = try makeTempDir("sentinel")
        let cacheStateDir = stateDir.appendingPathComponent("agy-swap/state", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheStateDir, withIntermediateDirectories: true)

        let snapshotURL = stateDir.appendingPathComponent("usage-snapshot.json")
        let usageLogURL = stateDir.appendingPathComponent("usage-log.jsonl")
        let matchStateURL = stateDir.appendingPathComponent("syrtis-scope-matches.json")

        // 預放哨兵快照：對既有 .never 帳號 acct-never 放合法 77%、對失敗 Claude 放合法 73%、另放非法 123% 與帳號 sentinel
        let sentinelJSON: [String: Any] = [
            "schema_version": 1,
            "generated_at": "2026-11-24T00:00:00Z",
            "app_version": "00.08.10",
            "pools": [
                [
                    "id": "claude",
                    "status": "ok",
                    "buckets": [["label": "5 小時", "used_pct": 27, "remaining_pct": 73, "reset_at": NSNull()]],
                ],
                [
                    "id": "agy-accounts",
                    "mode": "swap",
                    "accounts": [
                        [
                            "name": "acct-never",
                            "active": false,
                            "source": "syrtis",
                            "state": "live",
                            "buckets": [["label": "Gemini 每週", "used_pct": 23, "remaining_pct": 77, "reset_at": NSNull()]],
                        ],
                        [
                            "name": "sentinel",
                            "active": false,
                            "source": "syrtis",
                            "state": "live",
                            "buckets": [["label": "Gemini 每週", "used_pct": -23, "remaining_pct": 123, "reset_at": NSNull()]],
                        ],
                    ],
                ],
            ],
        ]
        let sentinelData = try JSONSerialization.data(withJSONObject: sentinelJSON)
        XCTAssertTrue(UsageSnapshotWriter.writeAtomically(data: sentinelData, to: snapshotURL))

        // 模擬一輪刷新：Claude 本輪失敗（buckets 空、error 非 nil），agy 本輪 acct-never 仍為 .never（只有 acct-live 有 Mac 50%）
        let monitor = UsageMonitor.makeForUnitTest()
        let writer = UsageSnapshotWriter(
            debounceInterval: 0,
            maxWaitInterval: 0,
            targetURLProvider: { snapshotURL },
            cacheStateDirProvider: { cacheStateDir },
            observeAppTermination: false
        )
        monitor.setSnapshotWriterForTest(writer)

        let now = Date()
        monitor.buckets = [] // 本輪 Claude 失敗
        monitor.error = "查不到用量"
        monitor.agySwapMode = true
        monitor.agySwapAccounts = [
            AgySwapAccountDisplay(name: "acct-live", isActive: true, state: .live, readAt: now, ageText: "剛剛",
                                  buckets: [UsageBucket(label: "Gemini 每週", used: 50, resets: "", resetAt: nil)],
                                  source: "mac"),
            AgySwapAccountDisplay(name: "acct-never", isActive: false, state: .never, readAt: nil, ageText: "還沒讀過",
                                  buckets: [], source: nil),
        ]
        let cycle = monitor.beginRefreshCycleOnMain()
        monitor.completeMainCycleOnMain(cycle: cycle, gotClaude: false, gotOther: false)
        monitor.finishAgyRefreshBranchOnMain(gotData: true)
        writer.waitForPendingWritesForTest()

        // 1) F12 dump 絕不含哨兵值 77、73、123、sentinel
        let dumpData = try JSONSerialization.data(withJSONObject: monitor.buildUsageCardDumpPayload())
        let dumpText = String(decoding: dumpData, as: UTF8.self)
        XCTAssertFalse(dumpText.contains("sentinel"))
        XCTAssertFalse(dumpText.contains("123"))
        XCTAssertFalse(dumpText.contains("77"))
        XCTAssertFalse(dumpText.contains("73"))

        // 2) agy-swap 快取目錄 scanDiskCache 絕不含哨兵或 snapshot 帳號
        let scannedCache = AgySwapUsageCache.scanDiskCache(stateDir: cacheStateDir)
        XCTAssertTrue(scannedCache.isEmpty)

        // 3) usage-log.jsonl 與 syrtis-scope-matches.json 均未被寫入哨兵
        XCTAssertFalse(FileManager.default.fileExists(atPath: usageLogURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: matchStateURL.path))

        // 4) 快照檔本身已被覆寫為新快照，不再含哨兵
        let overwrittenText = String(decoding: try Data(contentsOf: snapshotURL), as: UTF8.self)
        XCTAssertFalse(overwrittenText.contains("sentinel"))
        XCTAssertFalse(overwrittenText.contains("123"))
        XCTAssertFalse(overwrittenText.contains("\"remaining_pct\":77"))
        XCTAssertFalse(overwrittenText.contains("\"remaining_pct\":73"))
        XCTAssertTrue(overwrittenText.contains("\"name\":\"acct-live\""))
    }

    // MARK: - 6. 第 2 輪補強：路徑／網址 label 清洗、三池失敗狀態矩陣、首次寫檔守門

    func testLabelPathAndURLSanitizationThroughWriter() throws {
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let recent = now.addingTimeInterval(-60)

        // 1) 實際經 UsageMonitor.parse 餵入含路徑／家目錄的 Claude CLI 輸出（另以 UsageBucket 補測含 ':' 的 http://a.b/c）
        let badClaudeText = [
            "Current /Users/alice: 1% used",
            "Current ~/x: 2% used",
            "Current /private/tmp/k: 4% used",
            "Current /var/folders/z: 5% used",
            "Current /Applications/Foo: 6% used",
            "Current /tmp/bar: 7% used",
            "Current foo/.local/bar: 8% used",
            "Current /opt/secret/pool: 9% used",
            "Current session: 10% used",
            "Current 1/5: 11% used",
        ].joined(separator: "\n")
        let parsedClaude = UsageMonitor.parse(badClaudeText)
        XCTAssertEqual(parsedClaude.count, 10)

        // 2) 實際經 UsageMonitor.parseAgy 餵入未知 Agy pool／span 含路徑／網址／家目錄
        let badAgyText = [
            "/Users/alice/pool\tFive Hour\t80%\t2026-11-25T00:00:00Z",
            "CustomGroup\t/private/tmp/span\t75%",
            "~/x\tWeekly\t70%",
            "http://a.b/c\tWeekly\t65%",
            "foo/.local/bar\tWeekly\t60%",
            "/var/folders/ab\tWeekly\t55%",
            "/Applications/App\tWeekly\t50%",
            "/tmp/work\tWeekly\t45%",
            "/opt/custom/pool\tWeekly\t40%",
            "Gemini Models\tFive Hour Limit Remaining\t90%",
        ].joined(separator: "\n")
        let parsedAgy = UsageMonitor.parseAgy(badAgyText)
        XCTAssertEqual(parsedAgy.count, 10)

        // 同時驗證 legacy 與 swap 路徑的 Agy 序列化 + 合法 label 不誤殺
        for useSwap in [false, true] {
            let monitor = UsageMonitor.makeForUnitTest()
            monitor.buckets = [
                UsageBucket(label: "http://a.b/c", used: 3, resets: ""),
            ] + parsedClaude + [
                UsageBucket(label: "額度 1/5", used: 20, resets: ""),
                UsageBucket(label: "免費模型每日 剩 40／50 次", used: 20, resets: ""),
            ]
            monitor.agySwapMode = useSwap
            if useSwap {
                monitor.agySwapAccounts = [
                    AgySwapAccountDisplay(
                        name: "acct-a",
                        isActive: true,
                        state: .live,
                        readAt: recent,
                        ageText: "剛剛",
                        buckets: parsedAgy,
                        source: "mac"
                    )
                ]
            } else {
                monitor.agyBuckets = parsedAgy
            }
            monitor.setReadMetadataForTest(claudeReadAt: recent, agyReadAt: recent)
            monitor.setExtraLoadedAtForTest(recent)
            monitor.setExtraPoolsForTest(remote: [
                ExtraKeyPool(
                    name: "Groq",
                    source: "官方數字（14:20 探測）",
                    buckets: [
                        UsageBucket(label: "每日請求 剩 900／1000", used: 10, resets: ""),
                        UsageBucket(label: "每分鐘 token 剩 5000／6000", used: 17, resets: ""),
                    ],
                    readAt: recent
                )
            ])

            let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, appVersion: "00.08.10", now: now)
            let data = try XCTUnwrap(UsageSnapshotWriter.encodePayload(payload))

            // 輸出零殘留（路徑／網址／家目錄與哨兵全部清除）
            let violations = privacyViolations(inJSONData: data, sentinels: [
                "alice", "/Users/", "~/x", "http://", "a.b/c",
                "/private/", "/var/", "/Applications/", "/tmp/", ".local/",
                "/opt/secret", "/opt/custom", "CustomGroup",
            ])
            XCTAssertTrue(violations.isEmpty, "經 Writer 序列化後不得殘留任何路徑或 URL：\(violations)")

            let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
            let byID = Dictionary(uniqueKeysWithValues: pools.compactMap { p -> (String, [String: Any])? in
                guard let id = p["id"] as? String else { return nil }
                return (id, p)
            })

            // Claude：source 與 status 仍可用；9 個壞 label 換成固定值 "unknown"，合法 label 完整保留
            let claude = try XCTUnwrap(byID["claude"])
            XCTAssertEqual(claude["source"] as? String, "claude-cli")
            XCTAssertEqual(claude["status"] as? String, "ok")
            let claudeLabels = try XCTUnwrap(claude["buckets"] as? [[String: Any]]).compactMap { $0["label"] as? String }
            XCTAssertEqual(Array(claudeLabels.prefix(9)), Array(repeating: UsageSnapshotWriter.unknownLabel, count: 9))
            XCTAssertEqual(Array(claudeLabels.dropFirst(9)), ["5 小時", "1/5", "額度 1/5", "免費模型每日 剩 40／50 次"])

            // Agy：source 與 status 仍可用；合法 "Gemini 5 小時" 保留，其餘 9 個壞 label 全換 "unknown"
            let agy = try XCTUnwrap(byID["agy-accounts"])
            XCTAssertEqual(agy["source"] as? String, "agy-swap")
            XCTAssertEqual(agy["status"] as? String, "ok")
            let agyAccts = try XCTUnwrap(agy["accounts"] as? [[String: Any]])
            let agyBuckets = try XCTUnwrap(agyAccts.first?["buckets"] as? [[String: Any]])
            let agyLabels = agyBuckets.compactMap { $0["label"] as? String }
            XCTAssertTrue(agyLabels.contains("Gemini 5 小時"))
            XCTAssertEqual(agyLabels.filter { $0 == UsageSnapshotWriter.unknownLabel }.count, 9)

            // Groq 合法 label 不被誤殺
            let groqBuckets = try XCTUnwrap(byID["groq"]?["buckets"] as? [[String: Any]])
            XCTAssertEqual(groqBuckets.compactMap { $0["label"] as? String }, ["每日請求", "每分鐘額度"])
        }
    }

    func testMainPoolsErrorStatusMatrixForClaudeCodexCopilot() throws {
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let freshReadAt = now.addingTimeInterval(-5 * 60)  // 5 分鐘前（未過 30 分鐘 stale 門檻）
        let staleReadAt = now.addingTimeInterval(-35 * 60) // 35 分鐘前（已過 30 分鐘 stale 門檻）
        let freshISO = AgySwapUsageCache.formatISO8601UTC(freshReadAt)
        let staleISO = AgySwapUsageCache.formatISO8601UTC(staleReadAt)

        func poolsByID(_ monitor: UsageMonitor) throws -> [String: [String: Any]] {
            let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, appVersion: "00.08.10", now: now)
            let data = try XCTUnwrap(UsageSnapshotWriter.encodePayload(payload))
            let violations = privacyViolations(inJSONData: data, sentinels: ["token=secret_err", "/Users/alice/err"])
            XCTAssertTrue(violations.isEmpty, "錯誤狀態不可洩漏錯誤原文：\(violations)")
            let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
            return Dictionary(uniqueKeysWithValues: pools.compactMap { p -> (String, [String: Any])? in
                guard let id = p["id"] as? String else { return nil }
                return (id, p)
            })
        }

        // 情境 1：三池皆成功（有資料、未 stale、無 error）-> ok
        do {
            let m = UsageMonitor.makeForUnitTest()
            m.buckets = [UsageBucket(label: "5 小時", used: 20, resets: "")]
            m.codexBuckets = [UsageBucket(label: "5 小時", used: 30, resets: "")]
            m.copilotBuckets = [UsageBucket(label: "每月", used: 10, resets: "")]
            m.setReadMetadataForTest(
                claudeReadAt: freshReadAt,
                codexReadAt: freshReadAt,
                codexSource: "codex-app-server",
                copilotReadAt: freshReadAt
            )
            let byID = try poolsByID(m)
            for id in ["claude", "codex", "copilot"] {
                XCTAssertEqual(byID[id]?["status"] as? String, "ok", "\(id) 成功應為 ok")
                XCTAssertNil(byID[id]?["error_code"], "\(id) 成功不應有 error_code")
                XCTAssertEqual(byID[id]?["read_at"] as? String, freshISO)
                XCTAssertEqual(byID[id]?["stale"] as? Bool, false)
            }
        }

        // 情境 2：三池皆本輪失敗，但記憶體保留舊資料且尚未過 stale 門檻 -> 必為 error（不可誤標 ok），read_at 維持上次成功時間
        do {
            let m = UsageMonitor.makeForUnitTest()
            m.buckets = [UsageBucket(label: "5 小時", used: 20, resets: "")]
            m.codexBuckets = [UsageBucket(label: "5 小時", used: 30, resets: "")]
            m.copilotBuckets = [UsageBucket(label: "每月", used: 10, resets: "")]
            m.error = "Claude 用量這次查不到 token=secret_err"
            m.setReadMetadataForTest(
                claudeReadAt: freshReadAt,
                codexReadAt: freshReadAt,
                codexSource: "magpie",
                copilotReadAt: freshReadAt,
                codexError: "/Users/alice/err",
                copilotError: "fetch_failed"
            )
            let byID = try poolsByID(m)
            for id in ["claude", "codex", "copilot"] {
                XCTAssertEqual(byID[id]?["status"] as? String, "error", "\(id) 失敗有未過期舊資料必須標 error，不可標 ok")
                XCTAssertEqual(byID[id]?["error_code"] as? String, "fetch_failed")
                XCTAssertEqual(byID[id]?["read_at"] as? String, freshISO, "\(id) 保留舊資料時 read_at 須維持上次成功時間")
                XCTAssertEqual(byID[id]?["stale"] as? Bool, false)
                XCTAssertFalse((byID[id]?["buckets"] as? [[String: Any]] ?? []).isEmpty)
            }
        }

        // 情境 2b：Claude 透過 claudeError（即使整體 monitor.error 為 nil）亦須標 error
        do {
            let m = UsageMonitor.makeForUnitTest()
            m.buckets = [UsageBucket(label: "5 小時", used: 20, resets: "")]
            m.error = nil
            m.setReadMetadataForTest(claudeReadAt: freshReadAt, claudeError: "fetch_failed")
            let byID = try poolsByID(m)
            XCTAssertEqual(byID["claude"]?["status"] as? String, "error")
            XCTAssertEqual(byID["claude"]?["error_code"] as? String, "fetch_failed")
            XCTAssertEqual(byID["claude"]?["read_at"] as? String, freshISO)
        }

        // 情境 3：三池皆本輪失敗，且保留的舊資料已過 stale 門檻 -> status 為 error、stale 為 true、read_at 維持上次成功時間
        do {
            let m = UsageMonitor.makeForUnitTest()
            m.buckets = [UsageBucket(label: "5 小時", used: 20, resets: "")]
            m.codexBuckets = [UsageBucket(label: "5 小時", used: 30, resets: "")]
            m.copilotBuckets = [UsageBucket(label: "每月", used: 10, resets: "")]
            m.setReadMetadataForTest(
                claudeReadAt: staleReadAt,
                codexReadAt: staleReadAt,
                codexSource: "codex-app-server",
                copilotReadAt: staleReadAt,
                claudeError: "fetch_failed",
                codexError: "fetch_failed",
                copilotError: "fetch_failed"
            )
            let byID = try poolsByID(m)
            for id in ["claude", "codex", "copilot"] {
                XCTAssertEqual(byID[id]?["status"] as? String, "error", "\(id) 失敗有已過期舊資料應為 error")
                XCTAssertEqual(byID[id]?["error_code"] as? String, "fetch_failed")
                XCTAssertEqual(byID[id]?["read_at"] as? String, staleISO)
                XCTAssertEqual(byID[id]?["stale"] as? Bool, true)
            }
        }

        // 情境 4：三池皆本輪失敗且無任何舊資料 -> status 為 error、read_at 為 null、stale 為 false
        do {
            let m = UsageMonitor.makeForUnitTest()
            m.setReadMetadataForTest(
                claudeError: "fetch_failed",
                codexError: "fetch_failed",
                copilotError: "fetch_failed"
            )
            let byID = try poolsByID(m)
            for id in ["claude", "codex", "copilot"] {
                XCTAssertEqual(byID[id]?["status"] as? String, "error", "\(id) 失敗無資料應為 error")
                XCTAssertEqual(byID[id]?["error_code"] as? String, "fetch_failed")
                XCTAssertTrue(byID[id]?["read_at"] is NSNull)
                XCTAssertEqual(byID[id]?["stale"] as? Bool, false)
            }
        }
    }

    func testInitialWriteGateBlocksBranchNotificationsUntilMainCycleCompletes() throws {
        let dir = try makeTempDir("initial-gate")
        let cacheDir = dir.appendingPathComponent("agy-swap/state", isDirectory: true)
        let targetURL = dir.appendingPathComponent("usage-snapshot.json")

        let writeExp = expectation(description: "initial write after main cycle")
        let branchUpdateExp = expectation(description: "subsequent agy update after unlock")
        var writeCount = 0

        let writer = UsageSnapshotWriter(
            debounceInterval: 1.0,
            maxWaitInterval: 5.0,
            targetURLProvider: { targetURL },
            cacheStateDirProvider: { cacheDir },
            observeAppTermination: false,
            writeCompletionHandler: { ok in
                guard ok else { return }
                writeCount += 1
                if writeCount == 1 {
                    writeExp.fulfill()
                } else if writeCount == 2 {
                    branchUpdateExp.fulfill()
                }
            }
        )

        let monitor = UsageMonitor.makeForUnitTest()
        monitor.setSnapshotWriterForTest(writer)

        // 啟動後先收到 agy 分支與其他分支（額外池／Colab）通知：不得解鎖首次寫檔
        let t0 = Date()
        monitor.agySwapMode = true
        monitor.agySwapAccounts = [
            AgySwapAccountDisplay(
                name: "acct-a",
                isActive: true,
                state: .live,
                readAt: t0,
                ageText: "剛剛",
                buckets: [UsageBucket(label: "Gemini 5 小時", used: 15, resets: "")],
                source: "mac"
            )
        ]
        monitor.setReadMetadataForTest(agyReadAt: t0)
        monitor.finishAgyRefreshBranchOnMain(gotData: true)
        monitor.notifySnapshotChanged()

        // 等超過 1 秒 debounce：磁碟不得出現快照檔
        let waitBeforeUnlock = expectation(description: "wait >1s before main cycle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            waitBeforeUnlock.fulfill()
        }
        wait(for: [waitBeforeUnlock], timeout: 3.0)
        writer.waitForPendingWritesForTest()
        XCTAssertEqual(writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetURL.path), "只有 agy／分支通知時，1 秒後不可寫檔")

        // 未解鎖前 flushOnTerminate 也不可寫檔
        writer.flushOnTerminate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetURL.path), "未解鎖前 flushOnTerminate 不可寫檔")

        // 主流程首輪收尾 -> 解鎖首次寫檔，並一併輸出先前累積的 agy 與主流程資料
        monitor.buckets = [UsageBucket(label: "5 小時", used: 25, resets: "")]
        monitor.setReadMetadataForTest(claudeReadAt: t0, agyReadAt: t0)
        let cycle = monitor.beginRefreshCycleOnMain()
        monitor.completeMainCycleOnMain(cycle: cycle, gotClaude: true, gotOther: false)

        wait(for: [writeExp], timeout: 3.0)
        writer.waitForPendingWritesForTest()
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetURL.path))
        let firstObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: targetURL)) as? [String: Any])
        let firstPools = try XCTUnwrap(firstObj["pools"] as? [[String: Any]])
        let firstClaude = try XCTUnwrap(firstPools.first { ($0["id"] as? String) == "claude" })
        let firstAgy = try XCTUnwrap(firstPools.first { ($0["id"] as? String) == "agy-accounts" })
        XCTAssertEqual((firstClaude["buckets"] as? [[String: Any]])?.first?["used_pct"] as? Int, 25)
        XCTAssertEqual((firstAgy["accounts"] as? [[String: Any]])?.first?["name"] as? String, "acct-a")

        // 解鎖後，單獨的 agy 分支通知即可正常觸發後續寫入
        monitor.agySwapAccounts = [
            AgySwapAccountDisplay(
                name: "acct-a",
                isActive: true,
                state: .live,
                readAt: Date(),
                ageText: "剛剛",
                buckets: [UsageBucket(label: "Gemini 5 小時", used: 42, resets: "")],
                source: "mac"
            )
        ]
        monitor.finishAgyRefreshBranchOnMain(gotData: true)
        wait(for: [branchUpdateExp], timeout: 3.0)
        writer.waitForPendingWritesForTest()
        let secondObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: targetURL)) as? [String: Any])
        let secondPools = try XCTUnwrap(secondObj["pools"] as? [[String: Any]])
        let secondAgy = try XCTUnwrap(secondPools.first { ($0["id"] as? String) == "agy-accounts" })
        let secondAgyBuckets = ((secondAgy["accounts"] as? [[String: Any]])?.first?["buckets"] as? [[String: Any]])
        XCTAssertEqual(secondAgyBuckets?.first?["used_pct"] as? Int, 42)
    }

    // MARK: - 7. 第 3 輪補強：大小寫／Unicode 正規化／相對路徑／未建立正式目錄守門、短密鑰前綴與 Kaggle resource 共用清洗、未嘗試 Claude 輸出 no_data

    func testFormalSupportDirCaseUnicodeRelativeAndUncreatedGuards() throws {
        let baseDir = try makeTempDir("formal-variants")
        let uncreatedFormal = baseDir.appendingPathComponent("AI 工作台", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: uncreatedFormal.path))

        // 1) 正式目錄尚未建立時：原名、大小寫變體、尾斜線、..、子目錄、NFD 寫法、懸空 symlink 全回 nil
        let uncreatedAliases = [
            uncreatedFormal.path,
            baseDir.appendingPathComponent("ai 工作台", isDirectory: true).path,
            baseDir.appendingPathComponent("Ai 工作台", isDirectory: true).path,
            baseDir.appendingPathComponent("ai 工作台", isDirectory: true).path + "/",
            baseDir.appendingPathComponent("ai 工作台/nested/sub", isDirectory: true).path,
            baseDir.appendingPathComponent("ai 工作台/sub/..", isDirectory: true).path,
            baseDir.appendingPathComponent("other/../ai 工作台", isDirectory: true).path,
            baseDir.appendingPathComponent("AI 工作台".decomposedStringWithCanonicalMapping, isDirectory: true).path,
            baseDir.appendingPathComponent("ai 工作台".decomposedStringWithCanonicalMapping, isDirectory: true).path,
        ]
        for alias in uncreatedAliases {
            XCTAssertNil(
                UsageSnapshotWriter.defaultFileURL(
                    arguments: ["Workbench", "--state-dir", alias],
                    environment: [:],
                    formalSupportDir: uncreatedFormal,
                    isXCTest: false
                ),
                "未建立正式目錄的別名必須拒寫：\(alias)"
            )
        }

        // 懸空 symlink 指向未建立的正式目錄大小寫別名 -> 亦須拒寫
        let linkHolder = try makeTempDir("dangling-holder")
        let danglingToLower = linkHolder.appendingPathComponent("dangling-formal", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            atPath: danglingToLower.path,
            withDestinationPath: baseDir.appendingPathComponent("ai 工作台").path
        )
        XCTAssertNil(
            UsageSnapshotWriter.defaultFileURL(
                arguments: ["Workbench", "--state-dir", danglingToLower.path],
                environment: [:],
                formalSupportDir: uncreatedFormal,
                isXCTest: false
            ),
            "懸空 symlink 指向未建立正式目錄別名必須拒寫"
        )

        // 2) 真實 NFC vs NFD（UTF-8 位元組不同，且路徑皆尚未建立）＋中文目錄名與大小寫變體雙向皆回 nil
        let nfcFormal = baseDir
            .appendingPathComponent("caf\u{00E9}", isDirectory: true)
            .appendingPathComponent("ガ", isDirectory: true)
            .appendingPathComponent("AI 工作台", isDirectory: true)
        let nfdCandidate = baseDir
            .appendingPathComponent("cafe\u{0301}", isDirectory: true)
            .appendingPathComponent("カ\u{3099}", isDirectory: true)
            .appendingPathComponent("ai 工作台", isDirectory: true)
        XCTAssertNotEqual(Array(nfcFormal.path.utf8), Array(nfdCandidate.path.utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nfcFormal.path))

        XCTAssertNil(
            UsageSnapshotWriter.defaultFileURL(
                arguments: ["Workbench", "--state-dir", nfdCandidate.path],
                environment: [:],
                formalSupportDir: nfcFormal,
                isXCTest: false
            ),
            "NFD＋小寫別名必須匹配 NFC 正式目錄並拒寫"
        )
        XCTAssertNil(
            UsageSnapshotWriter.defaultFileURL(
                arguments: ["Workbench", "--state-dir", nfcFormal.path],
                environment: [:],
                formalSupportDir: nfdCandidate,
                isXCTest: false
            ),
            "NFC＋大寫別名必須匹配 NFD 正式目錄並拒寫"
        )

        // 3) 相對路徑指向未建立正式目錄與其大小寫變體皆回 nil；一般相對暫存目錄照常
        let originalCwd = FileManager.default.currentDirectoryPath
        defer { _ = FileManager.default.changeCurrentDirectoryPath(originalCwd) }

        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(baseDir.path))
        for relBad in ["AI 工作台", "ai 工作台", "./ai 工作台/", "ai 工作台/sub"] {
            XCTAssertNil(
                UsageSnapshotWriter.defaultFileURL(
                    arguments: ["Workbench", "--state-dir", relBad],
                    environment: [:],
                    formalSupportDir: uncreatedFormal,
                    isXCTest: false
                ),
                "相對路徑指向正式目錄別名必須拒寫：\(relBad)"
            )
        }
        let relGoodURL = UsageSnapshotWriter.defaultFileURL(
            arguments: ["Workbench", "--state-dir", "./isolated-rel"],
            environment: [:],
            formalSupportDir: uncreatedFormal,
            isXCTest: false
        )
        XCTAssertEqual(
            relGoodURL?.lastPathComponent,
            UsageSnapshotWriter.fileName,
            "一般相對暫存目錄應照常允許"
        )

        let subCwd = baseDir.appendingPathComponent("subcwd", isDirectory: true)
        try FileManager.default.createDirectory(at: subCwd, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(subCwd.path))
        for relUpBad in ["../AI 工作台", "../ai 工作台/", "../ai 工作台/child"] {
            XCTAssertNil(
                UsageSnapshotWriter.defaultFileURL(
                    arguments: ["Workbench", "--state-dir", relUpBad],
                    environment: [:],
                    formalSupportDir: uncreatedFormal,
                    isXCTest: false
                ),
                "含 .. 的相對路徑指向正式目錄別名必須拒寫：\(relUpBad)"
            )
        }

        // 4) ~ 展開＋大小寫變體對照真實 Edition.supportDir（純字串判斷，不讀寫磁碟）
        let lowerFormalName = Edition.supportDir.lastPathComponent.lowercased()
        let tildeLowerFormal = "~/Library/Application Support/\(lowerFormalName)"
        XCTAssertNil(
            UsageSnapshotWriter.defaultFileURL(
                arguments: ["Workbench", "--state-dir", tildeLowerFormal],
                environment: [:],
                isXCTest: false
            ),
            "~ 展開＋小寫正式目錄名必須拒寫"
        )

        // 5) 一般暫存目錄與前綴相似兄弟目錄照常
        let isolated = try makeTempDir("normal-isolated")
        let sibling = baseDir.appendingPathComponent("ai 工作台-other", isDirectory: true)
        XCTAssertEqual(
            UsageSnapshotWriter.defaultFileURL(
                arguments: ["Workbench", "--state-dir", isolated.path],
                environment: [:],
                formalSupportDir: uncreatedFormal,
                isXCTest: false
            )?.path,
            isolated.appendingPathComponent(UsageSnapshotWriter.fileName).standardizedFileURL.path
        )
        XCTAssertEqual(
            UsageSnapshotWriter.defaultFileURL(
                arguments: ["Workbench", "--state-dir", sibling.path],
                environment: [:],
                formalSupportDir: uncreatedFormal,
                isXCTest: false
            )?.path,
            sibling.appendingPathComponent(UsageSnapshotWriter.fileName).standardizedFileURL.path
        )
    }

    func testShortSecretPrefixesSanitizedAcrossAllPoolsAndKaggleResource() throws {
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let recent = now.addingTimeInterval(-60)

        let secretLabels = [
            "gsk_abcd",
            "GSK_UPPER",
            "sk-1234567890123456789",
            "SK-short1",
            "Bearer abc",
            "bearer xyz",
            "nvapi-short",
            "AIzaSyShort",
            "aiza123",
            "ghp_short",
            "gho_short",
            "ghs_short",
            "ghu_short",
            "github_pat_123",
            "eyJhbGci",
            "xoxb-123",
            "token=abc",
            "my_secret_val",
            "user_password",
            "my_api_key",
            "my-api-key",
            "myapikey",
        ]

        // 涵蓋 Claude／Codex／Copilot／Agy（swap 與 legacy）／Kaggle resource／額外池
        let kaggleBody = Data("""
        {"quotas":[
          {"resource":"gsk_abcd","remaining":10.0,"total":30.0},
          {"resource":"sk-1234","remaining":11.0,"total":30.0},
          {"resource":"Bearer abc","remaining":12.0,"total":30.0},
          {"resource":"AIza123","remaining":13.0,"total":30.0},
          {"resource":"ghp_123","remaining":14.0,"total":30.0},
          {"resource":"xoxb-1","remaining":15.0,"total":30.0},
          {"resource":"secret_res","remaining":16.0,"total":30.0},
          {"resource":"password","remaining":17.0,"total":30.0},
          {"resource":"apikey","remaining":18.0,"total":30.0},
          {"resource":"GPU","remaining":25.0,"total":30.0},
          {"resource":"TPU","remaining":18.5,"total":20.0}
        ]}
        """.utf8)
        let parsedKaggle = try XCTUnwrap(ExtraKeyPools.parseKaggleQuota(kaggleBody))
        XCTAssertEqual(parsedKaggle.count, 11)

        let badAgyParsed = UsageMonitor.parseAgy([
            "gsk_abcd\tWeekly\t80%",
            "sk-1234567890123456789\tWeekly\t75%",
            "Bearer abc\tWeekly\t70%",
            "Gemini Models\tFive Hour Limit Remaining\t90%",
        ].joined(separator: "\n"))
        XCTAssertEqual(badAgyParsed.count, 4)

        for useSwap in [false, true] {
            let monitor = UsageMonitor.makeForUnitTest()
            monitor.buckets = secretLabels.map { UsageBucket(label: $0, used: 10, resets: "") } + [
                UsageBucket(label: "5 小時", used: 20, resets: ""),
                UsageBucket(label: "1/5", used: 25, resets: ""),
            ]
            monitor.codexBuckets = [
                UsageBucket(label: "gsk_abcd", used: 15, resets: ""),
                UsageBucket(label: "5 小時", used: 30, resets: ""),
            ]
            monitor.codexAccounts = [
                CodexUsageAccountQuota(
                    id: "acct-1",
                    user: "u@example.com",
                    plan: "Plus",
                    active: true,
                    buckets: [
                        UsageBucket(label: "sk-1234567890123456789", used: 12, resets: ""),
                        UsageBucket(label: "Bearer abc", used: 13, resets: ""),
                    ],
                    resetCredits: 1,
                    resetExpiries: []
                )
            ]
            monitor.copilotBuckets = [
                UsageBucket(label: "Bearer abc", used: 5, resets: ""),
                UsageBucket(label: "1/5", used: 10, resets: ""),
            ]
            monitor.agySwapMode = useSwap
            if useSwap {
                monitor.agySwapAccounts = [
                    AgySwapAccountDisplay(
                        name: "acct-a",
                        isActive: true,
                        state: .live,
                        readAt: recent,
                        ageText: "剛剛",
                        buckets: badAgyParsed,
                        source: "mac"
                    )
                ]
            } else {
                monitor.agyBuckets = badAgyParsed
            }
            monitor.setReadMetadataForTest(
                claudeReadAt: recent,
                codexReadAt: recent,
                codexSource: "codex-app-server",
                copilotReadAt: recent,
                agyReadAt: recent
            )
            monitor.setExtraLoadedAtForTest(recent)
            monitor.setExtraPoolsForTest(remote: [
                ExtraKeyPool(
                    name: "Groq",
                    source: "官方數字（14:20 探測）",
                    buckets: [
                        UsageBucket(label: "每日請求 剩 900／1000", used: 10, resets: ""),
                        UsageBucket(label: "每分鐘 token 剩 5000／6000", used: 17, resets: ""),
                        UsageBucket(label: "gsk_abcd", used: 18, resets: ""),
                    ],
                    readAt: recent
                ),
                ExtraKeyPool(
                    name: "OpenRouter",
                    source: "官方即時",
                    buckets: [
                        UsageBucket(label: "sk-1234567890123456789", used: 12, resets: ""),
                        UsageBucket(label: "Bearer abc", used: 14, resets: ""),
                    ],
                    readAt: recent
                ),
                ExtraKeyPool(
                    name: "Kaggle",
                    source: "官方數字（14:20 探測）",
                    buckets: [],
                    kaggleQuotas: parsedKaggle,
                    readAt: recent
                ),
            ])

            let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, appVersion: "00.08.10", now: now)
            let data = try XCTUnwrap(UsageSnapshotWriter.encodePayload(payload))
            let rawText = try XCTUnwrap(String(data: data, encoding: .utf8))
            let loweredText = rawText.lowercased()

            // 全部密鑰前綴與關鍵字在序列化輸出必須零殘留
            let sentinels = secretLabels + ["sk-1234", "aiza123", "ghp_123", "xoxb-1", "secret_res", "password", "apikey"]
            let violations = privacyViolations(inJSONData: data, sentinels: sentinels)
            XCTAssertTrue(violations.isEmpty, "經 Writer 序列化後不得殘留任何短密鑰前綴或關鍵字：\(violations)")
            for s in sentinels {
                XCTAssertFalse(loweredText.contains(s.lowercased()), "序列化 JSON 不得包含 \(s)")
            }

            let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
            let byID = Dictionary(uniqueKeysWithValues: pools.compactMap { p -> (String, [String: Any])? in
                guard let id = p["id"] as? String else { return nil }
                return (id, p)
            })

            // Claude：22 個壞 label 全換固定占位；合法「5 小時」「1/5」不被誤殺
            let claudeLabels = try XCTUnwrap(byID["claude"]?["buckets"] as? [[String: Any]]).compactMap { $0["label"] as? String }
            XCTAssertEqual(Array(claudeLabels.prefix(secretLabels.count)), Array(repeating: UsageSnapshotWriter.unknownLabel, count: secretLabels.count))
            XCTAssertEqual(Array(claudeLabels.dropFirst(secretLabels.count)), ["5 小時", "1/5"])

            // Codex（頂層與多帳號）
            let codexLabels = try XCTUnwrap(byID["codex"]?["buckets"] as? [[String: Any]]).compactMap { $0["label"] as? String }
            XCTAssertEqual(codexLabels, [UsageSnapshotWriter.unknownLabel, "5 小時"])
            let codexAcctBuckets = try XCTUnwrap((byID["codex"]?["accounts"] as? [[String: Any]])?.first?["buckets"] as? [[String: Any]])
            XCTAssertEqual(codexAcctBuckets.compactMap { $0["label"] as? String }, [UsageSnapshotWriter.unknownLabel, UsageSnapshotWriter.unknownLabel])

            // Copilot
            let copilotLabels = try XCTUnwrap(byID["copilot"]?["buckets"] as? [[String: Any]]).compactMap { $0["label"] as? String }
            XCTAssertEqual(copilotLabels, [UsageSnapshotWriter.unknownLabel, "1/5"])

            // Agy（swap 與 legacy）
            let agyAccts = try XCTUnwrap(byID["agy-accounts"]?["accounts"] as? [[String: Any]])
            let agyLabels = try XCTUnwrap(agyAccts.first?["buckets"] as? [[String: Any]]).compactMap { $0["label"] as? String }
            XCTAssertEqual(agyLabels.filter { $0 == UsageSnapshotWriter.unknownLabel }.count, 3)
            XCTAssertTrue(agyLabels.contains("Gemini 5 小時"))

            // Groq 合法「每日請求」「每分鐘額度」不被誤殺，壞 label 換固定占位
            let groqLabels = try XCTUnwrap(byID["groq"]?["buckets"] as? [[String: Any]]).compactMap { $0["label"] as? String }
            XCTAssertEqual(groqLabels, ["每日請求", "每分鐘額度", UsageSnapshotWriter.unknownLabel])

            // OpenRouter 壞 label 換固定占位
            let orLabels = try XCTUnwrap(byID["openrouter"]?["buckets"] as? [[String: Any]]).compactMap { $0["label"] as? String }
            XCTAssertEqual(orLabels, [UsageSnapshotWriter.unknownLabel, UsageSnapshotWriter.unknownLabel])

            // Kaggle resource：9 個壞值換固定占位，合法 GPU／TPU 保留
            let kaggleQuotas = try XCTUnwrap((byID["kaggle"]?["metrics"] as? [String: Any])?["quotas"] as? [[String: Any]])
            let kaggleResources = kaggleQuotas.compactMap { $0["resource"] as? String }
            XCTAssertEqual(Array(kaggleResources.prefix(9)), Array(repeating: UsageSnapshotWriter.unknownResource, count: 9))
            XCTAssertEqual(Array(kaggleResources.dropFirst(9)), ["GPU", "TPU"])
        }
    }

    func testClaudeUnattemptedOutputsNoDataWhileAttemptedFailureOutputsError() throws {
        let now = Date(timeIntervalSince1970: 1_795_500_000)
        let recent = now.addingTimeInterval(-60)

        func claudePool(from monitor: UsageMonitor) throws -> [String: Any] {
            let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, appVersion: "00.08.10", now: now)
            let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
            return try XCTUnwrap(pools.first { ($0["id"] as? String) == "claude" })
        }

        // 1) 未嘗試 Claude（--state-dir 測試實例刻意略過，attemptedClaude = false）-> status: "no_data"，無 error_code
        do {
            let m = UsageMonitor.makeForUnitTest()
            let cycle = m.beginRefreshCycleOnMain()
            m.completeMainCycleOnMain(cycle: cycle, gotClaude: false, gotOther: false, attemptedClaude: false)
            XCTAssertNil(m.claudeError)

            let claude = try claudePool(from: m)
            XCTAssertEqual(claude["status"] as? String, "no_data")
            XCTAssertNil(claude["error_code"])
            XCTAssertTrue(claude["read_at"] is NSNull)
            XCTAssertEqual(claude["stale"] as? Bool, false)

            // 即使其他來源有資料（reconcileRefreshStatus 設了整體 error），未嘗試的 Claude 池快照仍須為 no_data
            m.finishAgyRefreshBranchOnMain(gotData: true)
            let claudeAfterAgy = try claudePool(from: m)
            XCTAssertEqual(claudeAfterAgy["status"] as? String, "no_data")
            XCTAssertNil(claudeAfterAgy["error_code"])
            XCTAssertTrue(claudeAfterAgy["read_at"] is NSNull)
            XCTAssertEqual(claudeAfterAgy["stale"] as? Bool, false)
        }

        // 2) 有嘗試 Claude 但沒拿到資料（attemptedClaude = true, gotClaude = false）-> status: "error", error_code: "fetch_failed"
        do {
            let m = UsageMonitor.makeForUnitTest()
            let cycle = m.beginRefreshCycleOnMain()
            m.completeMainCycleOnMain(cycle: cycle, gotClaude: false, gotOther: true, attemptedClaude: true)
            XCTAssertEqual(m.claudeError, "fetch_failed")

            let claude = try claudePool(from: m)
            XCTAssertEqual(claude["status"] as? String, "error")
            XCTAssertEqual(claude["error_code"] as? String, "fetch_failed")
            XCTAssertTrue(claude["read_at"] is NSNull)
            XCTAssertEqual(claude["stale"] as? Bool, false)
        }

        // 3) 有嘗試且失敗但留有未過期舊資料 -> status 仍為 error、維持上次成功 read_at
        do {
            let m = UsageMonitor.makeForUnitTest()
            m.buckets = [UsageBucket(label: "5 小時", used: 22, resets: "")]
            m.setReadMetadataForTest(claudeReadAt: recent)
            let cycle = m.beginRefreshCycleOnMain()
            m.completeMainCycleOnMain(cycle: cycle, gotClaude: false, gotOther: false, attemptedClaude: true)
            XCTAssertEqual(m.claudeError, "fetch_failed")

            let claude = try claudePool(from: m)
            XCTAssertEqual(claude["status"] as? String, "error")
            XCTAssertEqual(claude["error_code"] as? String, "fetch_failed")
            XCTAssertEqual(claude["read_at"] as? String, AgySwapUsageCache.formatISO8601UTC(recent))
            XCTAssertEqual(claude["stale"] as? Bool, false)
        }
    }
}
