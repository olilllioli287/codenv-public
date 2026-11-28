import CoreGraphics
import Foundation
import XCTest
@testable import Workbench

final class F12ColabCardTests: XCTestCase {
    private var isolatedSuites: [String] = []

    override func tearDown() {
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.local.aiworkbench.unit.f12colab.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // WorkbenchTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    // MARK: - 1. 純模型文字與著色規則

    func testColabCardModelNormalValuesAndOrangeHighlight() {
        let model = ColabCardModel.make(balance: 12.34, rate: 1.76, machineCount: 1)
        XCTAssertEqual(model.title, "Colab")
        XCTAssertEqual(model.balanceText, "剩餘 12.3 單位")
        XCTAssertEqual(model.rateText, "消耗 1.76/hr")
        XCTAssertEqual(model.machinesText, "1 台開著")
        XCTAssertEqual(model.sourceText, "Colab CLI")
        XCTAssertTrue(model.highlightMachinesOrange)
        XCTAssertEqual(model.displayLines, [
            "剩餘 12.3 單位",
            "消耗 1.76/hr",
            "1 台開著",
            "Colab CLI",
        ])

        let rounded = ColabCardModel.make(balance: 12.36, rate: 1.7, machineCount: 3)
        XCTAssertEqual(rounded.balanceText, "剩餘 12.4 單位")
        XCTAssertEqual(rounded.rateText, "消耗 1.70/hr")
        XCTAssertEqual(rounded.machinesText, "3 台開著")
        XCTAssertEqual(rounded.sourceText, "Colab CLI")
        XCTAssertTrue(rounded.highlightMachinesOrange)
        XCTAssertEqual(rounded.displayLines, [
            "剩餘 12.4 單位",
            "消耗 1.70/hr",
            "3 台開著",
            "Colab CLI",
        ])
    }

    func testColabCardModelZeroAndNegativeMachinesNotOrange() {
        let zero = ColabCardModel.make(balance: 25.0, rate: 0.5, machineCount: 0)
        XCTAssertEqual(zero.balanceText, "剩餘 25.0 單位")
        XCTAssertEqual(zero.rateText, "消耗 0.50/hr")
        XCTAssertEqual(zero.machinesText, "沒有開著的機器")
        XCTAssertEqual(zero.sourceText, "Colab CLI")
        XCTAssertFalse(zero.highlightMachinesOrange)
        XCTAssertFalse(zero.machinesText.contains("0"), "0 台時機器文字不應顯示 0：\(zero.machinesText)")
        XCTAssertEqual(zero.displayLines, [
            "剩餘 25.0 單位",
            "消耗 0.50/hr",
            "沒有開著的機器",
            "Colab CLI",
        ])

        let negative = ColabCardModel.make(balance: 10.0, rate: 1.0, machineCount: -2)
        XCTAssertEqual(negative.balanceText, "剩餘 10.0 單位")
        XCTAssertEqual(negative.rateText, "消耗 1.00/hr")
        XCTAssertEqual(negative.machinesText, "沒有開著的機器")
        XCTAssertEqual(negative.sourceText, "Colab CLI")
        XCTAssertFalse(negative.highlightMachinesOrange)
        XCTAssertEqual(negative.machinesText, zero.machinesText)
    }

    func testColabCardModelNilAndNonFiniteShowUnavailableWithoutZero() {
        let unavailable = ColabCardModel.make(balance: nil, rate: nil, machineCount: 0)
        XCTAssertEqual(unavailable.balanceText, "剩餘：查不到")
        XCTAssertEqual(unavailable.rateText, "消耗：查不到")
        XCTAssertEqual(unavailable.machinesText, "沒有開著的機器")
        XCTAssertEqual(unavailable.sourceText, "Colab CLI")
        XCTAssertFalse(unavailable.highlightMachinesOrange)
        XCTAssertEqual(unavailable.displayLines, [
            "剩餘：查不到",
            "消耗：查不到",
            "沒有開著的機器",
            "Colab CLI",
        ])
        let joined = unavailable.displayLines.joined(separator: "\n")
        XCTAssertFalse(joined.contains("0"), "未登入或讀不到時絕不應顯示 0：\(joined)")

        let partialBalanceNil = ColabCardModel.make(balance: nil, rate: 1.76, machineCount: 2)
        XCTAssertEqual(partialBalanceNil.balanceText, "剩餘：查不到")
        XCTAssertFalse(partialBalanceNil.balanceText.contains("0"))
        XCTAssertEqual(partialBalanceNil.rateText, "消耗 1.76/hr")
        XCTAssertEqual(partialBalanceNil.machinesText, "2 台開著")
        XCTAssertEqual(partialBalanceNil.sourceText, "Colab CLI")
        XCTAssertTrue(partialBalanceNil.highlightMachinesOrange)
        XCTAssertEqual(partialBalanceNil.displayLines, [
            "剩餘：查不到",
            "消耗 1.76/hr",
            "2 台開著",
            "Colab CLI",
        ])

        let partialRateNil = ColabCardModel.make(balance: 88.88, rate: nil, machineCount: 0)
        XCTAssertEqual(partialRateNil.balanceText, "剩餘 88.9 單位")
        XCTAssertEqual(partialRateNil.rateText, "消耗：查不到")
        XCTAssertFalse(partialRateNil.rateText.contains("0"))
        XCTAssertEqual(partialRateNil.machinesText, "沒有開著的機器")
        XCTAssertEqual(partialRateNil.sourceText, "Colab CLI")
        XCTAssertFalse(partialRateNil.highlightMachinesOrange)
        XCTAssertEqual(partialRateNil.displayLines, [
            "剩餘 88.9 單位",
            "消耗：查不到",
            "沒有開著的機器",
            "Colab CLI",
        ])

        let nonFinite = ColabCardModel.make(balance: .nan, rate: .infinity, machineCount: 0)
        XCTAssertEqual(nonFinite.balanceText, "剩餘：查不到")
        XCTAssertEqual(nonFinite.rateText, "消耗：查不到")
        XCTAssertEqual(nonFinite.machinesText, "沒有開著的機器")
        XCTAssertEqual(nonFinite.sourceText, "Colab CLI")
        XCTAssertFalse(nonFinite.highlightMachinesOrange)
        XCTAssertEqual(nonFinite.displayLines, [
            "剩餘：查不到",
            "消耗：查不到",
            "沒有開著的機器",
            "Colab CLI",
        ])
        XCTAssertFalse(nonFinite.displayLines.joined(separator: "\n").contains("0"))
    }

    // MARK: - 2. 卡片鍵、預設排最後、dump 與重排持久化

    func testColabCardDefaultOrderLastAndDumpSnapshot() throws {
        XCTAssertEqual(UsageCardOrder.colabKey, "extra:Colab")

        let defaults = makeIsolatedDefaults()
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [UsageBucket(label: "5 小時", used: 20, resets: "明天 10:00")]
        monitor.agyBuckets = [UsageBucket(label: "Gemini 5 小時", used: 10, resets: "明天 11:00")]
        let ds = ExtraKeyPool(name: "DeepSeek", source: "DeepSeek 官方 API", buckets: [], notes: ["餘額 10.00 CNY"])
        let qw = ExtraKeyPool(name: "Qwen", source: "本機帳本", buckets: [], notes: ["已花 1.35／10.00 USD"])
        monitor.setExtraPoolsForTest(remote: [ds], local: [qw])
        monitor.setColabSnapshotForTest(balance: 12.34, ratePerHour: 1.76, machineCount: 1)
        monitor.setExtraLoadedAtForTest(Date(timeIntervalSince1970: 1_800_000_000))

        // 預設順序：pool:* → extraKeyPools → localExtraPools → extra:Colab（排最後）
        let ordered = UsageFullPage.orderedItems(for: monitor)
        XCTAssertEqual(ordered.map(\.key), ["pool:cc", "pool:gemini", "extra:DeepSeek", "extra:Qwen", "extra:Colab"])
        XCTAssertEqual(ordered.last?.key, UsageCardOrder.colabKey)

        // 單卡模式不含 Colab 卡
        let single = UsageFullPage.orderedItems(for: monitor, onlyPool: .cc)
        XCTAssertEqual(single.map(\.key), ["pool:cc"])

        let payload = monitor.buildUsagePanelDumpPayload(
            panelFrame: CGRect(x: 0, y: 0, width: 1280, height: 600),
            screenVisibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            columns: 4,
            panelScale: 1.0,
            defaults: defaults
        )
        let order = try XCTUnwrap(payload["order"] as? [String])
        XCTAssertEqual(order.last, "extra:Colab")
        let cards = try XCTUnwrap(payload["cards"] as? [[String: Any]])
        let colabCard = try XCTUnwrap(cards.first { ($0["key"] as? String) == "extra:Colab" })
        XCTAssertEqual(colabCard["title"] as? String, "Colab")
        let lines = try XCTUnwrap(colabCard["lines"] as? [String])
        XCTAssertEqual(lines, [
            "剩餘 12.3 單位",
            "消耗 1.76/hr",
            "1 台開著",
            "Colab CLI",
        ])
        XCTAssertEqual(colabCard["highlightMachinesOrange"] as? Bool, true)

        let purpleFields = payload["purpleFields"] as? [[String: Any]] ?? []
        XCTAssertFalse(purpleFields.contains { ($0["cardKey"] as? String) == "extra:Colab" })

        // 讀不到時：卡片仍在、顯示「查不到」且不含 0
        monitor.setColabSnapshotForTest(balance: nil, ratePerHour: nil, machineCount: 0)
        let unavailablePayload = monitor.buildUsagePanelDumpPayload(
            panelFrame: CGRect(x: 0, y: 0, width: 1280, height: 600),
            screenVisibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            columns: 4,
            panelScale: 1.0,
            defaults: defaults
        )
        let unavailableCards = try XCTUnwrap(unavailablePayload["cards"] as? [[String: Any]])
        let unavailableColab = try XCTUnwrap(unavailableCards.first { ($0["key"] as? String) == "extra:Colab" })
        let unavailableLines = try XCTUnwrap(unavailableColab["lines"] as? [String])
        XCTAssertEqual(unavailableLines, [
            "剩餘：查不到",
            "消耗：查不到",
            "沒有開著的機器",
            "Colab CLI",
        ])
        XCTAssertFalse(unavailableLines.joined(separator: "\n").contains("0"))
        XCTAssertEqual(unavailableColab["highlightMachinesOrange"] as? Bool, false)
    }

    func testColabCardMovePersistsAcrossStoreReload() {
        let defaults = makeIsolatedDefaults()
        let store1 = UsageCardOrderStore(defaults: defaults)
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [UsageBucket(label: "5 小時", used: 20, resets: "明天 10:00")]
        monitor.agyBuckets = [UsageBucket(label: "Gemini 5 小時", used: 10, resets: "明天 11:00")]
        let ds = ExtraKeyPool(name: "DeepSeek", source: "DeepSeek 官方 API", buckets: [], notes: ["餘額 10.00 CNY"])
        monitor.setExtraPoolsForTest(remote: [ds], local: [])

        // moveCard 入口支援把 extra:Colab 移到 pool:cc 前面並存進 usageCardColumns.v1
        XCTAssertTrue(
            UsageSheet.moveCard(
                sourceKey: UsageCardOrder.colabKey,
                target: .before("pool:cc"),
                columnCount: 4,
                monitor: monitor,
                orderStore: store1
            )
        )
        XCTAssertNil(defaults.object(forKey: UsageCardOrder.defaultsKey))

        let store2 = UsageCardOrderStore(defaults: defaults)
        let visibleKeys = UsageFullPage.orderedItems(for: monitor).map(\.key)
        let resolved = store2.resolveVisibleColumns(columnCount: 4, visibleKeys: visibleKeys)
        XCTAssertEqual(resolved.first?.first, "extra:Colab")
        XCTAssertEqual(resolved.first, ["extra:Colab", "pool:cc"])
    }

    func testLegacyPreferencesUpgradeWithoutColabPreservesFixedColumns4And3() {
        let defaults = makeIsolatedDefaults()
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [UsageBucket(label: "5 小時", used: 20, resets: "明天 10:00")]
        monitor.agyBuckets = [UsageBucket(label: "Gemini 5 小時", used: 10, resets: "明天 11:00")]
        monitor.codexBuckets = [UsageBucket(label: "5 小時", used: 15, resets: "明天 12:00")]
        monitor.copilotBuckets = [UsageBucket(label: "每月", used: 5, resets: "12/1 08:00")]
        let ds = ExtraKeyPool(name: "DeepSeek", source: "DeepSeek 官方 API", buckets: [], notes: ["餘額 10.00 CNY"])
        let qw = ExtraKeyPool(name: "Qwen", source: "本機帳本", buckets: [], notes: ["已花 1.35／10.00 USD"])
        monitor.setExtraPoolsForTest(remote: [ds], local: [qw])
        monitor.setColabSnapshotForTest(balance: 12.34, ratePerHour: 1.76, machineCount: 1)
        monitor.setExtraLoadedAtForTest(Date(timeIntervalSince1970: 1_800_000_000))

        // 模擬升級前舊偏好：4 欄、3 欄固定欄與舊 usageCardOrder 皆不含 extra:Colab
        let legacyOrder = [
            "extra:Qwen",
            "pool:codex",
            "pool:cc",
            "extra:DeepSeek",
            "pool:copilot",
            "pool:gemini",
        ]
        let saved4: [[String]] = [
            ["extra:Qwen", "pool:cc"],
            ["pool:codex", "extra:DeepSeek"],
            ["pool:copilot"],
            ["pool:gemini"],
        ]
        let saved3: [[String]] = [
            ["extra:Qwen", "pool:cc"],
            ["pool:codex", "extra:DeepSeek"],
            ["pool:copilot", "pool:gemini"],
        ]
        UsageCardOrder.saveOrder(legacyOrder, to: defaults)
        XCTAssertTrue(UsageCardOrder.saveColumns(saved4, forColumnCount: 4, to: defaults))
        XCTAssertTrue(UsageCardOrder.saveColumns(saved3, forColumnCount: 3, to: defaults))

        let store = UsageCardOrderStore(defaults: defaults)
        let orderedKeys = UsageFullPage.orderedItems(for: monitor, savedOrder: store.savedOrder).map(\.key)
        // 舊一維排序：舊卡順序完全不變，新卡 extra:Colab 排最後且恰出現 1 次
        XCTAssertEqual(orderedKeys, legacyOrder + [UsageCardOrder.colabKey])
        XCTAssertEqual(orderedKeys.filter { $0 == UsageCardOrder.colabKey }.count, 1)

        // 1) 4 欄固定欄（不等高）：col 0=324, col 1=264, col 2=212, col 3=122 → 新卡 extra:Colab 落最矮欄 col 3 底部
        let heights4: [String: CGFloat] = [
            "extra:Qwen": 120,
            "pool:cc": 180,
            "pool:codex": 140,
            "extra:DeepSeek": 100,
            "pool:copilot": 200,
            "pool:gemini": 110,
            "extra:Colab": 90,
        ]
        let resolved4 = store.resolveVisibleColumns(
            columnCount: 4,
            visibleKeys: orderedKeys,
            cardHeights: heights4,
            gap: 12
        )
        let expected4: [[String]] = [
            ["extra:Qwen", "pool:cc"],
            ["pool:codex", "extra:DeepSeek"],
            ["pool:copilot"],
            ["pool:gemini", "extra:Colab"],
        ]
        XCTAssertEqual(resolved4, expected4)
        let flat4 = resolved4.flatMap { $0 }
        XCTAssertEqual(flat4.filter { $0 == UsageCardOrder.colabKey }.count, 1)
        XCTAssertEqual(flat4.count, Set(flat4).count)
        XCTAssertEqual(resolved4.map { col in col.filter { $0 != UsageCardOrder.colabKey } }, saved4)

        // 4 欄平手（未提供高度，每卡只計 gap=12）：col 2 與 col 3 各 1 張平手 → 取最左 col 2 底部
        let resolved4Tie = store.resolveVisibleColumns(columnCount: 4, visibleKeys: orderedKeys)
        XCTAssertEqual(resolved4Tie, [
            ["extra:Qwen", "pool:cc"],
            ["pool:codex", "extra:DeepSeek"],
            ["pool:copilot", "extra:Colab"],
            ["pool:gemini"],
        ])

        // 4 欄 buildUsagePanelDumpPayload 亦符合固定欄升級結果且不改寫既有存檔
        let payload4 = monitor.buildUsagePanelDumpPayload(
            panelFrame: CGRect(x: 0, y: 0, width: 1280, height: 600),
            screenVisibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            columns: 4,
            panelScale: 1.0,
            savedOrder: store.savedOrder,
            savedColumnsByCount: store.savedColumnsByCount,
            cardHeights: heights4,
            gap: 12,
            defaults: defaults
        )
        XCTAssertEqual(payload4["hasSavedColumns"] as? Bool, true)
        XCTAssertEqual(payload4["columnCards"] as? [[String]], expected4)
        XCTAssertEqual(payload4["order"] as? [String], expected4.flatMap { $0 })

        // 2) 3 欄固定欄（不等高）：col 0=364, col 1=204, col 2=324 → 新卡 extra:Colab 落最矮欄 col 1 底部
        let heights3: [String: CGFloat] = [
            "extra:Qwen": 160,
            "pool:cc": 180,
            "pool:codex": 90,
            "extra:DeepSeek": 90,
            "pool:copilot": 150,
            "pool:gemini": 150,
            "extra:Colab": 90,
        ]
        let resolved3 = store.resolveVisibleColumns(
            columnCount: 3,
            visibleKeys: orderedKeys,
            cardHeights: heights3,
            gap: 12
        )
        let expected3: [[String]] = [
            ["extra:Qwen", "pool:cc"],
            ["pool:codex", "extra:DeepSeek", "extra:Colab"],
            ["pool:copilot", "pool:gemini"],
        ]
        XCTAssertEqual(resolved3, expected3)
        let flat3 = resolved3.flatMap { $0 }
        XCTAssertEqual(flat3.filter { $0 == UsageCardOrder.colabKey }.count, 1)
        XCTAssertEqual(flat3.count, Set(flat3).count)
        XCTAssertEqual(resolved3.map { col in col.filter { $0 != UsageCardOrder.colabKey } }, saved3)

        // 3 欄全平手（每欄皆 2 張卡）→ 取最左 col 0 底部
        let resolved3Tie = store.resolveVisibleColumns(columnCount: 3, visibleKeys: orderedKeys)
        XCTAssertEqual(resolved3Tie, [
            ["extra:Qwen", "pool:cc", "extra:Colab"],
            ["pool:codex", "extra:DeepSeek"],
            ["pool:copilot", "pool:gemini"],
        ])

        let payload3 = monitor.buildUsagePanelDumpPayload(
            panelFrame: CGRect(x: 0, y: 0, width: 960, height: 600),
            screenVisibleFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            columns: 3,
            panelScale: 1.0,
            savedOrder: store.savedOrder,
            savedColumnsByCount: store.savedColumnsByCount,
            cardHeights: heights3,
            gap: 12,
            defaults: defaults
        )
        XCTAssertEqual(payload3["hasSavedColumns"] as? Bool, true)
        XCTAssertEqual(payload3["columnCards"] as? [[String]], expected3)
        XCTAssertEqual(payload3["order"] as? [String], expected3.flatMap { $0 })

        // 僅載入升級路徑不應破壞或覆寫舊存檔
        XCTAssertEqual(UsageCardOrder.loadSavedColumns(from: defaults)[4], saved4)
        XCTAssertEqual(UsageCardOrder.loadSavedColumns(from: defaults)[3], saved3)
        XCTAssertEqual(UsageCardOrder.loadSavedOrder(from: defaults), legacyOrder)
    }

    func testLegacyOrderOnlyUpgradeWithoutFixedColumnsAppendsColabLast() {
        let defaults = makeIsolatedDefaults()
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [UsageBucket(label: "5 小時", used: 20, resets: "明天 10:00")]
        monitor.agyBuckets = [UsageBucket(label: "Gemini 5 小時", used: 10, resets: "明天 11:00")]
        monitor.codexBuckets = [UsageBucket(label: "5 小時", used: 15, resets: "明天 12:00")]
        monitor.copilotBuckets = [UsageBucket(label: "每月", used: 5, resets: "12/1 08:00")]
        let ds = ExtraKeyPool(name: "DeepSeek", source: "DeepSeek 官方 API", buckets: [], notes: ["餘額 10.00 CNY"])
        monitor.setExtraPoolsForTest(remote: [ds], local: [])
        monitor.setColabSnapshotForTest(balance: 12.34, ratePerHour: 1.76, machineCount: 1)
        monitor.setExtraLoadedAtForTest(Date(timeIntervalSince1970: 1_800_000_000))

        // 僅有舊 usageCardOrder（不含 extra:Colab），無 usageCardColumns.v1
        let legacyOrder = ["extra:DeepSeek", "pool:copilot", "pool:codex", "pool:gemini", "pool:cc"]
        UsageCardOrder.saveOrder(legacyOrder, to: defaults)

        let store = UsageCardOrderStore(defaults: defaults)
        XCTAssertTrue(store.savedColumnsByCount.isEmpty)

        let defaultKeys = UsageFullPage.orderedItems(for: monitor).map(\.key)
        let orderedKeys = store.orderedKeys(for: defaultKeys)
        XCTAssertEqual(orderedKeys, legacyOrder + [UsageCardOrder.colabKey])

        let heights: [String: CGFloat] = [
            "extra:DeepSeek": 110,
            "pool:copilot": 140,
            "pool:codex": 200,
            "pool:gemini": 260,
            "pool:cc": 180,
            "extra:Colab": 90,
        ]
        for colCount in [4, 3] {
            let resolved = store.resolveVisibleColumns(
                columnCount: colCount,
                visibleKeys: defaultKeys,
                cardHeights: heights,
                gap: 12
            )
            let expected = UsageCardOrder.masonryColumns(
                columnCount: colCount,
                orderedVisibleKeys: legacyOrder + [UsageCardOrder.colabKey],
                cardHeights: heights,
                gap: 12
            )
            XCTAssertEqual(resolved, expected)
            let flat = resolved.flatMap { $0 }
            XCTAssertEqual(flat.filter { $0 == UsageCardOrder.colabKey }.count, 1)
            XCTAssertEqual(Set(flat), Set(legacyOrder + [UsageCardOrder.colabKey]))
        }

        let payload = monitor.buildUsagePanelDumpPayload(
            panelFrame: CGRect(x: 0, y: 0, width: 1280, height: 600),
            screenVisibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            columns: 4,
            panelScale: 1.0,
            savedOrder: store.savedOrder,
            savedColumnsByCount: store.savedColumnsByCount,
            cardHeights: heights,
            gap: 12,
            defaults: defaults
        )
        XCTAssertEqual(payload["hasSavedColumns"] as? Bool, false)
        XCTAssertEqual(payload["order"] as? [String], legacyOrder + [UsageCardOrder.colabKey])
    }

    // MARK: - 3. 靜態守門：左下角移除 Colab、右欄保留 Colab (N) 按鈕

    func testStaticGuardsSidebarFooterAndRightPanel() throws {
        let root = repoRootURL()

        let footerURL = root.appendingPathComponent("Sources/Workbench/SidebarFooter.swift")
        let footerSource = try String(contentsOf: footerURL, encoding: .utf8)
        XCTAssertFalse(footerSource.contains("Colab"), "SidebarFooter.swift 不得再含 Colab")
        XCTAssertFalse(footerSource.lowercased().contains("colab"), "SidebarFooter.swift 不得再含 colab（不分大小寫）")

        let rightURL = root.appendingPathComponent("Sources/Workbench/RightPanelView.swift")
        let rightSource = try String(contentsOf: rightURL, encoding: .utf8)
        XCTAssertTrue(rightSource.contains("Text(\"Colab (\\(colab.machines.count))\")"), "RightPanelView.swift 必須保留右欄 Colab (N) 按鈕")
        XCTAssertTrue(rightSource.contains("ColabPopover()"), "RightPanelView.swift 必須保留 ColabPopover()")
    }

    // MARK: - 4. ColabMonitor 隔離目錄預設與 --usage-panel-shot 旗標限制

    func testColabMonitorConfigDirIsolation() {
        let fakeHome = "/Users/example"
        let realDir = "/Users/example/.config/colab-cli"

        // 正式版（isolated == false）：永遠使用 ~/.config/colab-cli，不吃 CODENV_COLAB_DIR
        XCTAssertEqual(
            ColabMonitor.resolvedConfigDir(isolated: false, env: [:], home: fakeHome),
            realDir
        )
        XCTAssertEqual(
            ColabMonitor.resolvedConfigDir(isolated: false, env: ["CODENV_COLAB_DIR": "/private/tmp/codenv-test/custom"], home: fakeHome),
            realDir
        )

        // 隔離測試版（isolated == true）無 CODENV_COLAB_DIR 或空字串：不得指向真實 ~/.config/colab-cli
        let isoDefault = ColabMonitor.resolvedConfigDir(isolated: true, env: [:], home: fakeHome)
        XCTAssertNotEqual(isoDefault, realDir)
        XCTAssertFalse(isoDefault.contains(".config/colab-cli"), "隔離預設路徑不應指向真實 colab-cli 目錄：\(isoDefault)")
        XCTAssertTrue((isoDefault as NSString).lastPathComponent.hasPrefix("codenv-colab-isolated-"), isoDefault)
        XCTAssertFalse(FileManager.default.fileExists(atPath: isoDefault + "/token.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: isoDefault + "/sessions.json"))

        let isoEmptyEnv = ColabMonitor.resolvedConfigDir(isolated: true, env: ["CODENV_COLAB_DIR": ""], home: fakeHome)
        XCTAssertNotEqual(isoEmptyEnv, realDir)
        XCTAssertFalse(isoEmptyEnv.contains(".config/colab-cli"))

        // 隔離測試版明確指定 CODENV_COLAB_DIR 時維持該路徑
        let explicit = "/private/tmp/codenv-test/colab-fixture"
        XCTAssertEqual(
            ColabMonitor.resolvedConfigDir(isolated: true, env: ["CODENV_COLAB_DIR": explicit], home: fakeHome),
            explicit
        )
    }

    func testUsagePanelShotConfigParsingAndPathWhitelist() {
        let stateDir = "/private/tmp/codenv-test/unit-shot-state"
        let allowedPrivate = "/private/tmp/codenv-test/unit-shot/f12.png"
        let allowedTmp = "/tmp/codenv-test/unit-shot/f12.png"

        // 正式實例（無 --state-dir）：一律忽略
        let formal = UsagePanelDumpConfig.from(arguments: [
            "codenv", "--usage-panel-open", "--usage-panel-shot", allowedPrivate
        ])
        XCTAssertFalse(formal.isTestInstance)
        XCTAssertNil(formal.shotURL)
        XCTAssertFalse(formal.hasAnyPanelHook)

        // 隔離實例：允許 /private/tmp/codenv-test/ 與 /tmp/codenv-test/
        let okPrivate = UsagePanelDumpConfig.from(arguments: [
            "codenv", "--state-dir", stateDir, "--usage-panel-open", "--usage-panel-shot", allowedPrivate
        ])
        XCTAssertTrue(okPrivate.isTestInstance)
        XCTAssertTrue(okPrivate.hasAnyPanelHook)
        XCTAssertEqual(okPrivate.shotURL?.path, URL(fileURLWithPath: allowedPrivate).standardizedFileURL.path)

        let okTmp = UsagePanelDumpConfig.from(arguments: [
            "codenv", "--state-dir", stateDir, "--usage-panel-open", "--usage-panel-shot", allowedTmp
        ])
        XCTAssertEqual(okTmp.shotURL?.path, URL(fileURLWithPath: allowedTmp).standardizedFileURL.path)

        // 隔離實例：僅帶 --usage-panel-shot（無 --usage-panel-dump）量測完成後亦視為 ready
        let geo = UsageSheet.GeometrySnapshot(
            columns: 4, panelScale: 1.0, panelWidth: 1288, originX: 0, originY: 0,
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945)
        )
        XCTAssertTrue(UsageSheet.isDumpReady(
            config: okPrivate, panelVisible: true, extraLoaded: true, extraRefreshInFlight: false,
            geometry: geo, hasMeasuredLayout: true, measuredGridSize: CGSize(width: 1252, height: 420),
            pendingMovesCount: 0, pendingMovesCompleted: true
        ))
        XCTAssertFalse(UsageSheet.isDumpReady(
            config: okPrivate, panelVisible: true, extraLoaded: true, extraRefreshInFlight: false,
            geometry: geo, hasMeasuredLayout: false, measuredGridSize: CGSize(width: 1252, height: 420),
            pendingMovesCount: 0, pendingMovesCompleted: true
        ))

        // 非白名單路徑（他目錄、.. 逃逸、使用者家目錄、相對路徑）一律拒絕並回報訊息
        let rejectedPaths = [
            "/private/tmp/other/bad.png",
            "/tmp/codenv-test/../escape.png",
            "/private/tmp/codenv-test-other/bad.png",
            "/Users/example/Desktop/bad.png",
            "relative-shot.png",
        ]
        for badPath in rejectedPaths {
            var warnings: [String] = []
            let cfg = UsagePanelDumpConfig.from(
                arguments: ["codenv", "--state-dir", stateDir, "--usage-panel-open", "--usage-panel-shot", badPath],
                onRejectedShot: { warnings.append($0) }
            )
            XCTAssertNil(cfg.shotURL, "非白名單路徑應被拒絕：\(badPath)")
            XCTAssertEqual(warnings.count, 1, "拒絕非白名單路徑應回報一行訊息：\(badPath)")
            XCTAssertTrue(warnings.first?.contains("--usage-panel-shot") == true)
        }
    }
}
