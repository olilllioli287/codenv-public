import AppKit
import WebKit

/// 診斷用（CodeLab 聊天輸入框與 Monaco 編輯器同時有打字游標、不記得怎麼觸發、很常發生）
/// 原生第一回應者、App 前景、視窗 key、編輯器 DOM 文字焦點任一變動時，各記一筆到事件紀錄（分類「焦點」）。
/// 只記種類與是非，不記任何文字內容；狀態沒變就不記。
/// 疑似雙游標＝編輯器說自己有文字焦點（Monaco hasTextFocus 且 DOM activeElement 是它的輸入區）、原生第一回應者卻不在編輯器網頁（打字會進原生那邊，編輯器卻還在閃游標），會加「⚠疑似雙游標」；
/// 連續兩次（間隔 0.4 秒）都是這個狀態，就讓編輯器網頁放掉文字焦點（blur），只剩原生焦點那一個游標。
/// 重現（探針）：原生焦點在聊天輸入框時，編輯器網頁自己 focus（JS 端 cl.focus／Monaco focus，原生不動）。
/// 啟動參數 --no-focus-heal 關掉放手（只記），供考卷做修前對照。
final class CodeLabFocusDiag {
    struct SnapshotJSResult: Equatable {
        let editorTextFocus: Bool
        let documentHasFocus: Bool
        let visibleCursors: Int
    }

    struct SnapshotEvaluation: Equatable {
        let state: String
        let editorSuspicious: Bool
        let chatSuspicious: Bool
        var suspicious: Bool { editorSuspicious || chatSuspicious }
    }

    /// 去重與 blur 失敗重試狀態機：避免 `state != last` 在自癒失敗後永久鎖死重試，同時設上限避免無限洗紀錄。
    struct DedupHealState {
        private(set) var last = ""
        private(set) var lastHealTargetState = ""
        private(set) var healFailureCount = 0

        mutating func record(state: String, editorSuspicious: Bool) -> (shouldLog: Bool, shouldHeal: Bool) {
            guard state != last else { return (false, false) }
            last = state
            if !editorSuspicious {
                lastHealTargetState = ""
                healFailureCount = 0
                return (true, false)
            }
            if state != lastHealTargetState {
                lastHealTargetState = state
                healFailureCount = 0
            }
            return (true, true)
        }

        mutating func markHealSucceeded() {
            last = ""
            lastHealTargetState = ""
            healFailureCount = 0
        }

        /// blur 失敗時若未達重試上限則清 last 讓下輪巡檢重試；達上限保留 last 並回傳 true。
        mutating func markHealFailed(maxRetries: Int = CodeLabFocusDiag.maxHealRetries) -> Bool {
            healFailureCount += 1
            if healFailureCount < maxRetries {
                last = ""
                return false
            }
            return healFailureCount == maxRetries
        }

        mutating func markHealCancelled() {
            lastHealTargetState = ""
            healFailureCount = 0
        }
    }

    static let maxHealRetries = 3

    private weak var lab: NSView?
    private weak var web: WKWebView?
    private weak var window: NSWindow?
    private var observation: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []
    private var pending = false
    private var healScheduled = false
    private var dedup = DedupHealState()
    private var timer: Timer?
    static let healEnabled = !CommandLine.arguments.contains("--no-focus-heal")

    var lastLoggedState: String { dedup.last }
    var healFailureCountForDiag: Int { dedup.healFailureCount }

    static func parseSnapshotJSResult(_ raw: Any?) -> SnapshotJSResult {
        let parts = (raw as? String)?.split(separator: ",").map(String.init) ?? []
        let text = parts.first == "1"
        let doc = parts.count > 1 && parts[1] == "1"
        let visCursors = parts.count > 2 ? max(0, Int(parts[2]) ?? 0) : 0
        return SnapshotJSResult(editorTextFocus: text, documentHasFocus: doc, visibleCursors: visCursors)
    }

    static func evaluateSnapshot(
        native: String,
        nativeIsEditor: Bool,
        js: SnapshotJSResult,
        appActive: Bool,
        windowKey: Bool,
        chatDiag: ChatTextView.CaretDiagnostics
    ) -> SnapshotEvaluation {
        let state = "原生=\(native) 編輯器文字焦點=\(js.editorTextFocus ? "有" : "無") 網頁有焦點=\(js.documentHasFocus ? "是" : "否") App前景=\(appActive ? "是" : "否") 視窗key=\(windowKey ? "是" : "否") 編輯器可見游標=\(js.visibleCursors) 聊天閃爍=\(chatDiag.chatBlinking ? "是" : "否") 聊天未擦除=\(chatDiag.chatUncleaned ? "是" : "否") 系統游標層=\(chatDiag.indicatorVisible ? "是" : "否")"
        let editorSuspicious = (js.editorTextFocus || js.visibleCursors > 0) && !nativeIsEditor
        let chatSuspicious = nativeIsEditor && (chatDiag.chatBlinking || chatDiag.chatUncleaned || chatDiag.indicatorVisible)
        return SnapshotEvaluation(state: state, editorSuspicious: editorSuspicious, chatSuspicious: chatSuspicious)
    }

    init(lab: NSView, web: WKWebView) {
        self.lab = lab
        self.web = web
    }

    deinit { stop() }

    func attach(to w: NSWindow?) {
        guard w !== window else { return }
        stop()
        window = w
        guard let w else { return }
        observation = w.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in self?.schedule("焦點變動") }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.schedule("App 切回") },
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.schedule("App 切走") },
            nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) { [weak self] _ in self?.schedule("視窗成為 key") },
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: w, queue: .main) { [weak self] _ in self?.schedule("視窗失去 key") },
        ]
        // 編輯器網頁自己 focus 時原生焦點不會變，沒有通知可接：每 1.5 秒巡一次（只在視窗看得到時）
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, let w = self.window, w.isVisible, let lab = self.lab, !lab.isHiddenOrHasHiddenAncestor else { return }
            self.snapshot("巡檢")
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        observation = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    private func schedule(_ why: String) {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.pending = false
            self?.snapshot(why)
        }
    }

    private func chatPane() -> ChatPane? {
        guard let lab else { return nil }
        return sequence(first: lab.superview, next: { $0?.superview }).compactMap { $0 as? ChatPane }.first
    }

    /// 原生焦點的種類（不含內容）；第二個值＝是否在編輯器網頁
    private func nativeKind() -> (String, Bool) {
        guard let w = window, let lab else { return ("無視窗", false) }
        let r = w.firstResponder
        let chat = chatPane()
        if let chat, r === chat.inputBar.textView { return ("聊天輸入框", false) }
        if let web, let v = r as? NSView, v === web || v.isDescendant(of: web) { return ("編輯器網頁", true) }
        if let v = r as? NSView, v.isDescendant(of: lab) { return ("程式碼區其他", false) }
        if let v = r as? NSView, let chat, v.isDescendant(of: chat) { return ("聊天格其他", false) }
        return (r == nil ? "無" : "別處", false)
    }

    func snapshot(_ why: String) {
        guard let web, window != nil else { return }
        let js = "(function(){try{var e=monaco.editor.getEditors()[0];var a=document.activeElement;if(!e)return 'x';var vc=(window.cl&&typeof cl.refState==='function')?(cl.refState().visibleCursors|0):0;return ((e.hasTextFocus()&&a&&a.classList.contains('inputarea'))?1:0)+','+(document.hasFocus()?1:0)+','+vc}catch(_){return 'x'}})()"
        web.evaluateJavaScript(js) { [weak self] r, _ in
            guard let self, let w = self.window else { return }
            let (native, nativeIsEditor) = self.nativeKind()
            let jsResult = Self.parseSnapshotJSResult(r)
            let chatDiag = self.chatPane()?.inputBar.textView.caretDiagnostics()
                ?? ChatTextView.CaretDiagnostics(chatBlinking: false, chatUncleaned: false, indicatorVisible: false)
            let eval = Self.evaluateSnapshot(
                native: native,
                nativeIsEditor: nativeIsEditor,
                js: jsResult,
                appActive: NSApp.isActive,
                windowKey: w.isKeyWindow,
                chatDiag: chatDiag
            )
            let action = self.dedup.record(state: eval.state, editorSuspicious: eval.editorSuspicious)
            guard action.shouldLog else { return }
            EventLog.log("焦點", "程式碼區\(eval.suspicious ? " ⚠疑似雙游標" : "")：\(eval.state)（\(why)）")
            if action.shouldHeal, Self.healEnabled { self.scheduleHeal() }
        }
    }

    /// 0.4 秒後再看一次：還是「原生不在編輯器、編輯器卻有文字焦點」才放手（避免誤傷點擊編輯器時 DOM 焦點先到、原生焦點稍後才跟上）
    private func scheduleHeal() {
        guard !healScheduled else { return }
        healScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.healScheduled = false
            guard let web = self.web else { return }
            let (_, nativeIsEditor) = self.nativeKind()
            guard !nativeIsEditor else {
                self.dedup.markHealCancelled()
                return
            }
            let js = "(function(){try{var e=monaco.editor.getEditors()[0];var a=document.activeElement;if(e&&a&&a.classList.contains('inputarea')){a.blur();return 1}return 0}catch(_){return 0}})()"
            web.evaluateJavaScript(js) { [weak self] r, _ in
                guard let self else { return }
                if (r as? Int) == 1 || (r as? NSNumber)?.intValue == 1 {
                    EventLog.log("焦點", "程式碼區：原生焦點不在編輯器，已讓編輯器網頁放掉文字焦點（避免雙游標）")
                    self.dedup.markHealSucceeded()   // 讓放手後的狀態再記一筆
                } else if self.dedup.markHealFailed() {
                    EventLog.log("焦點", "程式碼區：編輯器網頁放掉文字焦點連續失敗 \(Self.maxHealRetries) 次，暫停自動放手直到狀態改變")
                }
            }
        }
    }
}
