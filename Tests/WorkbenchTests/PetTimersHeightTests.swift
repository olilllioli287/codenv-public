import XCTest
@testable import Workbench

/// 進度列高度：WindowHost.layoutPetSlot 設的 frame 高度，要等於 PetTimersHost.resizeForTasks 想要的高度，
/// 否則在「桌寵空位關著」時兩邊互相呼叫（resizeForTasks → onHeightChange → layoutPetSlot → setMinimumHeight → resizeForTasks）無限遞迴。
/// 00.08.10／00.08.11 在「桌寵空位關著、沒有任務」時啟動就當機。
/// （空位開著時 onHeightChange 直接 return，不會遞迴；WindowHost.swift:1075 的 guard。）
final class PetTimersHeightTests: XCTestCase {
    /// 跟 WindowHost.layoutPetSlot 的 timerBase 同一條
    private func timerBase(slotH: CGFloat) -> CGFloat {
        max(0, slotH - 6 - (slotH >= PetSlotView.termSize * 2 + 6 + 14 ? PetSlotView.termSize * 2 + 16 : slotH >= PetSlotView.termSize + 14 ? PetSlotView.termSize + 10 : 0))
    }

    /// 模擬 layoutPetSlot ↔ resizeForTasks：resize 想要的高度跟目前不同就改高度，並（只有空位關著時）再觸發 layout。回傳來回幾次，到 limit 視為無限遞迴。
    private func bounces(layout: (_ n: Int, _ base: CGFloat, _ slotH: CGFloat, _ h: CGFloat) -> CGFloat,
                         wanted: (_ n: Int, _ base: CGFloat, _ h: CGFloat) -> CGFloat,
                         n: Int, slotH: CGFloat, h: CGFloat, limit: Int = 50) -> Int {
        let base = timerBase(slotH: slotH)
        var count = 0
        var frameH = layout(n, base, slotH, h)
        while count < limit {
            let w = wanted(n, base, h)
            if abs(frameH - w) <= 0.5 { return count }
            frameH = w                                   // resizeForTasks 改高度
            count += 1
            if slotH != 0 { return count }              // 空位開著：onHeightChange 直接 return，不會再 layout
            frameH = layout(n, base, slotH, h)          // 空位關著：onHeightChange → layoutPetSlot 又設回去
        }
        return limit
    }

    private let slots: [CGFloat] = [0, 8, 12, 16, 20, 60, 100, 160, 300]   // 8、12 讓 timerBase 落在 0～10 之間

    private func currentLayout(_ n: Int, _ base: CGFloat, _ slotH: CGFloat, _ h: CGFloat) -> CGFloat {
        PetTimersHost.layoutHeight(taskCount: n, timerBase: base, slotH: slotH, parentHeight: h)
    }
    private func currentWanted(_ n: Int, _ base: CGFloat, _ h: CGFloat) -> CGFloat {
        PetTimersHost.wantedHeight(taskCount: n, minimumHeight: base, parentHeight: h)
    }

    func testCurrentFormulasNeverBounce() {
        for slotH in slots {
            for n in 0...8 {
                let c = bounces(layout: currentLayout, wanted: currentWanted, n: n, slotH: slotH, h: 600)
                // 空位關著：layout 與 resize 必須一致，一次都不能來回；空位開著：resize 可以把高度長高一次（onHeightChange 不再觸發 layout），不會遞迴
                XCTAssertLessThanOrEqual(c, slotH == 0 ? 0 : 1, "slotH=\(slotH) n=\(n)：進度列高度來回改了 \(c) 次")
            }
        }
    }

    /// 修之前的 resizeForTasks 算式（沒任務時至少 10）：空位關著、沒任務時永遠對不上 layout 的 0 → 當機。證明這個測試抓得到那個 bug
    func testOldResizeFormulaBouncesForeverWhenPetSlotClosedAndNoTasks() {
        let oldWanted: (Int, CGFloat, CGFloat) -> CGFloat = { n, base, h in min(h, max(base, CGFloat(n) * PetTimersView.rowH + 10)) }
        XCTAssertEqual(bounces(layout: currentLayout, wanted: oldWanted, n: 0, slotH: 0, h: 600), 50)
        // 有任務時兩邊本來就一致：舊算式不會當
        XCTAssertEqual(bounces(layout: currentLayout, wanted: oldWanted, n: 2, slotH: 0, h: 600), 0)
    }

    func testNoTasksWithClosedPetSlotWantsZero() {
        XCTAssertEqual(PetTimersHost.wantedHeight(taskCount: 0, minimumHeight: 0, parentHeight: 600), 0)
        XCTAssertEqual(PetTimersHost.neededHeight(taskCount: 0, parentHeight: 600), 0)
    }

    func testTaskRowsGrowThenCapAtParent() {
        XCTAssertEqual(PetTimersHost.neededHeight(taskCount: 1, parentHeight: 600), PetTimersView.rowH + 10)
        XCTAssertEqual(PetTimersHost.neededHeight(taskCount: 100, parentHeight: 120), 120)
    }

    func testTimerBaseCoversSubTenRange() {
        XCTAssertTrue(timerBase(slotH: 8) > 0 && timerBase(slotH: 8) < 10)
        XCTAssertTrue(timerBase(slotH: 12) > 0 && timerBase(slotH: 12) < 10)
    }
}
