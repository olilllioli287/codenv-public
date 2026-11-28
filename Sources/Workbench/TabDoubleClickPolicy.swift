import Foundation

/// 上方分頁列雙擊改名判斷（純邏輯）：
/// 只有「這一組連點的第一下按下那一刻，該分頁已經是現用分頁」且本次為第 2 下時才進入改名；
/// 從別的分頁點兩下想切過去時，第一下切到目標分頁、第二下不得誤觸改名。
enum TabDoubleClickPolicy {
    static func shouldRename(wasActiveAtFirstDown: Bool, clickCount: Int) -> Bool {
        wasActiveAtFirstDown && clickCount == 2
    }
}

/// 記錄分頁列同一組滑鼠連點（自 clickCount == 1 開始）的起始分頁與現用狀態。
/// 由 TabBar 持有而非個別 TabButton：第一下切分頁會觸發 TabBar.update() 重建所有按鈕，
/// 第二下（clickCount == 2）會落在新的 TabButton 實例上。
struct TabClickSequenceState {
    private(set) var firstDownTabIndex: Int?
    private(set) var wasActiveAtFirstDown = false

    mutating func recordFirstDown(tabIndex: Int, wasActive: Bool) {
        firstDownTabIndex = tabIndex
        wasActiveAtFirstDown = wasActive
    }

    mutating func reset() {
        firstDownTabIndex = nil
        wasActiveAtFirstDown = false
    }

    func shouldRename(tabIndex: Int, clickCount: Int) -> Bool {
        let wasActive = (firstDownTabIndex == tabIndex) && wasActiveAtFirstDown
        return TabDoubleClickPolicy.shouldRename(wasActiveAtFirstDown: wasActive, clickCount: clickCount)
    }
}
