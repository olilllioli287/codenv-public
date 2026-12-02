import AppKit

/// 主視窗換螢幕／螢幕倍率或色彩描述檔變動後，重新提交一次視窗的幀給 WindowServer（frame 位移 1 點再移回）。
/// 背景（00.09.03 後使用者回報、看板 7db8d8）：用 Rectangle 把視窗丟到別的螢幕，偶爾整個視窗肉眼看起來半透明、截圖卻看不到；
/// 抓一下視窗上緣（DragHandle → setFrameOrigin）就恢復。事件記錄 37,434 筆顯示 AppKit 端的 alpha／opaque／背景／內容層都正常，
/// 所以判斷是 WindowServer 端表面沒重新提交，這裡替使用者做那一下。只動 frame，不改任何透明度屬性。
/// 注意：這只是針對已知有效的手動動作，無法在測試裡重現半透明，是否有效要由使用者實機驗。
@MainActor
final class WindowResubmitter {
    static let delays: [TimeInterval] = [0.05, 0.6]
    /// 同一次換螢幕可能連發多個通知（didChangeScreen、backing、色彩描述檔）：這段時間內的重複通知忽略
    static let dedupeWindow: TimeInterval = 0.9
    /// 移 1 點之後等多久再移回（約 1/60 秒）
    static let restoreDelay: TimeInterval = 1.0 / 60.0

    private weak var window: NSWindow?
    private var tokens: [NSObjectProtocol] = []
    private var lastScheduled: Date = .distantPast
    private var generation = 0
    private(set) var isNudging = false
    private(set) var nudgeCount = 0
    /// 測試用：換掉「現在幾點」、「是否全螢幕」、「是否在拖視窗」
    var now: () -> Date = { Date() }
    var isFullScreen: (NSWindow) -> Bool = { $0.styleMask.contains(.fullScreen) }
    var isDragging: () -> Bool = { DragHandle.isTrackingWindowMove }
    /// 測試用：換成立刻執行，不等 asyncAfter
    var schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { d, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { MainActor.assumeIsolated { work() } }
    }
    var log: (String) -> Void = { EventLog.log("視窗診斷", $0) }

    init(window: NSWindow) {
        self.window = window
    }

    func install() {
        guard let window else { return }
        let nc = NotificationCenter.default
        for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification, NSWindow.didChangeScreenProfileNotification] {
            tokens.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { self?.screenChanged(reason: n.name.rawValue) }
            })
        }
    }

    deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }

    /// 收到換螢幕類通知。回傳這次有沒有排程（被去重、正在微移、全螢幕時回 false）
    @discardableResult
    func screenChanged(reason: String = "換螢幕") -> Bool {
        guard let window, !isNudging else { return false }
        let t = now()
        if t.timeIntervalSince(lastScheduled) < Self.dedupeWindow { return false }
        lastScheduled = t
        generation += 1
        let gen = generation
        for d in Self.delays {
            schedule(d) { [weak self] in self?.nudge(expected: gen, delay: d, reason: reason) }
        }
        _ = window
        return true
    }

    /// 微移 1 點再移回；全螢幕、正在拖視窗、視窗不可見時跳過（不是失敗，下一個時間點或下次換螢幕再做）
    func nudge(expected gen: Int, delay: TimeInterval, reason: String) {
        guard gen == generation, let w = window, !isNudging else { return }
        if isFullScreen(w) { log("換螢幕重提交 跳過（全螢幕）"); return }
        if isDragging() { log("換螢幕重提交 跳過（正在拖視窗）"); return }
        guard w.isVisible, !w.isMiniaturized else { return }
        // 兩段：先移 1 點並真的畫一次，過約 1/60 秒（下一個 runloop）再移回。同一個 runloop 內來回，WindowServer 可能合併成「沒變」，
        // 等於沒重提交（使用者手動抓上緣時，視窗是真的在新位置停過幾幀）。isNudging 涵蓋整段。
        isNudging = true
        let original = w.frame
        w.setFrame(original.offsetBy(dx: 1, dy: 0), display: true)
        schedule(Self.restoreDelay) { [weak self] in
            guard let self else { return }
            _ = gen
            defer { self.isNudging = false }
            guard let w = self.window else { return }
            // 拖曳中交給拖曳；視窗在這 1/60 秒內被別人（例如 Rectangle）又改了位置也不硬移回，只在還停在「移 1 點」的位置時才還原
            if !self.isDragging(), w.frame == original.offsetBy(dx: 1, dy: 0) {
                w.setFrame(original, display: true)
            }
            w.invalidateShadow()
            w.displayIfNeeded()
            self.nudgeCount += 1
            self.log("換螢幕重提交 +\(delay)s（\(reason)）frame=\(NSStringFromRect(w.frame)) alpha=\(String(format: "%.3f", w.alphaValue))")
        }
    }
}
