import Foundation
import XCTest
@testable import Workbench

/// 沒有數字的 agy 帳號（例如 south2：還沒有 Syrtis 數字）要照樣列一行、數字位置顯示「—」；
/// 登入失效的帳號已有自己的「登入失效」列，不能重複列。
@MainActor
final class AgyNoNumberAccountRowTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.local.aiworkbench.test.agynonumber.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { removeTestSuiteFile(suite) }
        return defaults
    }

    private func account(
        _ name: String,
        state: AgySwapAccountState,
        isActive: Bool = false,
        buckets: [UsageBucket] = []
    ) -> AgySwapAccountDisplay {
        AgySwapAccountDisplay(
            name: name,
            isActive: isActive,
            state: state,
            readAt: nil,
            ageText: "",
            buckets: buckets
        )
    }

    /// north、south、west 有數字；south2 沒有數字；gamma 登入失效。
    private func makeAccounts() -> [AgySwapAccountDisplay] {
        [
            account("north", state: .live, isActive: true,
                    buckets: [UsageBucket(label: "Gemini 5 小時", used: 20, resets: "明天 01:00")]),
            account("south", state: .cached,
                    buckets: [UsageBucket(label: "Gemini 每週", used: 10, resets: "11/28 08:00")]),
            account("west", state: .live,
                    buckets: [UsageBucket(label: "Gemini 5 小時", used: 40, resets: "明天 02:00")]),
            account("south2", state: .never),
            account("gamma", state: .invalid),
        ]
    }

    // MARK: - 分組

    func testDisplayedAccountsKeepsOnlyAccountsWithNumbers() {
        XCTAssertEqual(
            AgyAccountSectionPresentation.displayedAccounts(makeAccounts()).map(\.name),
            ["north", "south", "west"]
        )
    }

    func testNoNumberAccountsIsExactlyNumberlessAndNotInvalid() {
        // south2 要列「—」；gamma 已有「登入失效」列，不重複收
        XCTAssertEqual(
            AgyAccountSectionPresentation.noNumberAccounts(makeAccounts()).map(\.name),
            ["south2"]
        )
    }

    func testNoNumberAccountsKeepsOriginalOrder() {
        let accounts = [
            account("zeta", state: .never),
            account("north", state: .live, buckets: [UsageBucket(label: "Gemini 5 小時", used: 20, resets: "")]),
            account("alpha", state: .cached),
        ]
        XCTAssertEqual(
            AgyAccountSectionPresentation.noNumberAccounts(accounts).map(\.name),
            ["zeta", "alpha"]
        )
    }

    func testEveryAccountIsInExactlyOneSection() {
        let accounts = makeAccounts()
        let displayed = AgyAccountSectionPresentation.displayedAccounts(accounts).map(\.name)
        let noNumber = AgyAccountSectionPresentation.noNumberAccounts(accounts).map(\.name)
        let invalid = accounts.filter { $0.state == .invalid }.map(\.name)
        XCTAssertEqual((displayed + noNumber + invalid).sorted(), accounts.map(\.name).sorted())
    }

    // MARK: - 單列文字

    func testNoNumberLineShowsDashWhereNumbersWouldBe() {
        XCTAssertEqual(
            AgyAccountSectionPresentation.noNumberLine(for: account("south2", state: .never)),
            "south2 —"
        )
    }

    func testNoNumberLineAddsPlanBadgeBeforeDash() {
        XCTAssertEqual(
            AgyAccountSectionPresentation.noNumberLine(for: account("south2", state: .never), planBadge: "Pro"),
            "south2 Pro —"
        )
    }

    func testNoNumberLineMarksActiveAccount() {
        let active = account("south2", state: .never, isActive: true)
        // 「使用中」經 L() 翻譯，英文介面下文字不同，所以用 L() 比對；繁中介面再直接比對中文字面。
        XCTAssertEqual(AgyAccountSectionPresentation.noNumberLine(for: active), "south2 \(L("使用中")) —")
        XCTAssertEqual(
            AgyAccountSectionPresentation.noNumberLine(for: active, planBadge: "Pro"),
            "south2 Pro \(L("使用中")) —"
        )
        if !I18n.isEnglish {
            XCTAssertEqual(
                AgyAccountSectionPresentation.noNumberLine(for: active, planBadge: "Pro"),
                "south2 Pro 使用中 —"
            )
        }
    }

    // MARK: - 文字 dump（與面板共用同一段產生邏輯）

    func testTextDumpListsNoNumberRowBetweenNumberAccountsAndInvalidRow() throws {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.agySwapMode = true
        monitor.agySwapAccounts = makeAccounts()
        let panelDump = monitor.buildUsagePanelDumpPayload(
            panelFrame: nil,
            screenVisibleFrame: nil,
            columns: 2,
            panelScale: 1.0,
            defaults: makeIsolatedDefaults()
        )
        let cards = try XCTUnwrap(panelDump["cards"] as? [[String: Any]])
        let agyCard = try XCTUnwrap(cards.first { ($0["key"] as? String) == "pool:gemini" })
        let lines = try XCTUnwrap(agyCard["lines"] as? [String])

        let westIndex = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("west") })
        let noNumberIndex = try XCTUnwrap(lines.firstIndex(of: "south2 —"))
        let invalidIndex = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("gamma") })
        XCTAssertLessThan(westIndex, noNumberIndex, "lines=\(lines)")
        XCTAssertLessThan(noNumberIndex, invalidIndex, "lines=\(lines)")

        // 合計的灰字說明（「這個合計只含 …」）不再出現在 dump
        XCTAssertFalse(lines.contains { $0.hasPrefix("這個合計只含") }, "lines=\(lines)")
    }
}
