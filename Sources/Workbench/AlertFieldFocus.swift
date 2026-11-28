import AppKit

/// 「NSAlert＋文字欄位 accessoryView」共用：打到一半切去別的 App 再切回來，游標要回到原本那個欄位續打。
///
/// 做法：App 即將失焦時記下「使用者是不是正在這個欄位打字」；App 切回前景、或對話框視窗重新成為 key 時，
/// 若原本在打字、現在焦點已經不在欄位上，就把焦點放回欄位（field editor），插入點移到結尾，文字不動。
/// 原本不在欄位上（例如游標在按鈕）就不碰；對話框以外的視窗（含聊天輸入框）不碰。
///
/// 用法：一律走 `AlertFieldFocus.runModal` 或 `AlertFieldFocus.beginSheet`，不要自己接觀察者。
final class AlertFieldFocus {
    private weak var window: NSWindow?
    private weak var target: NSView?
    private var wantsFocus: Bool
    private var observers: [NSObjectProtocol] = []

    /// - Parameters:
    ///   - alert: 已設好 accessoryView 的對話框
    ///   - field: 要保住游標的欄位（NSTextField／NSTextView／包含它們的容器）
    ///   - initiallyFocused: 對話框一開始游標就在欄位上（有設 initialFirstResponder）
    init(alert: NSAlert, field: NSView, initiallyFocused: Bool = true) {
        window = alert.window
        target = field
        wantsFocus = initiallyFocused
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.noteResign()
        })
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRestore()
        })
        observers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: alert.window, queue: .main) { [weak self] _ in
            self?.scheduleRestore()
        })
    }

    deinit { stop() }

    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    /// App 即將失焦：記下目前是不是正在欄位上打字（探針也直接呼叫這一條，走同一路徑）
    func noteResign() {
        guard let w = window, let t = target else { return }
        wantsFocus = Self.isEditing(t, in: w)
    }

    private func scheduleRestore() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.restoreIfNeeded() }
    }

    /// App 切回前景：原本在打字、現在不在了，就放回去。回傳是否有動作（探針用）
    @discardableResult
    func restoreIfNeeded() -> Bool {
        guard wantsFocus, let w = window, let t = target else { return false }
        guard !Self.isHidden(t), !Self.isEditing(t, in: w) else { return false }
        guard w.makeFirstResponder(t) else { return false }
        Self.moveInsertionPointToEnd(of: t, in: w)
        return true
    }

    static func isHidden(_ v: NSView) -> Bool {
        sequence(first: v, next: { $0.superview }).contains { $0.isHidden }
    }

    static func isEditing(_ target: NSView, in w: NSWindow) -> Bool {
        guard let r = w.firstResponder else { return false }
        if r === target { return true }
        if let text = r as? NSText, let d = text.delegate as? NSView, d === target || d.isDescendant(of: target) { return true }
        if let v = r as? NSView, v.isDescendant(of: target) { return true }
        return false
    }

    static func moveInsertionPointToEnd(of target: NSView, in w: NSWindow) {
        let text: NSText? = (target as? NSTextField)?.currentEditor() ?? (w.firstResponder as? NSText)
        guard let text else { return }
        text.selectedRange = NSRange(location: (text.string as NSString).length, length: 0)
    }

    // MARK: 共用入口

    /// 取代 `alert.runModal()`：跑完自動收掉觀察者
    static func runModal(_ alert: NSAlert, field: NSView, initiallyFocused: Bool = true) -> NSApplication.ModalResponse {
        let keeper = AlertFieldFocus(alert: alert, field: field, initiallyFocused: initiallyFocused)
        defer { keeper.stop() }
        return alert.runModal()
    }

    /// 取代 `alert.beginSheetModal(for:completionHandler:)`
    static func beginSheet(_ alert: NSAlert, for window: NSWindow, field: NSView, initiallyFocused: Bool = true,
                           completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let keeper = AlertFieldFocus(alert: alert, field: field, initiallyFocused: initiallyFocused)
        alert.beginSheetModal(for: window) { r in
            keeper.stop()
            completion(r)
        }
    }
}
