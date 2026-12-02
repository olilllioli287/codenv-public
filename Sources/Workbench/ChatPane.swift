import AppKit
import WebKit
import SwiftUI
import Combine

/// 對話內容的網頁元件：檔案、圖片拖進來不要讓網頁吃掉（會被當成「打開這個檔案」），交給輸入框
final class DropWebView: WKWebView {
    var onDrop: ((NSPasteboard) -> Bool)?
    private func wanted(_ pb: NSPasteboard) -> Bool {
        if DropOverlay.conversation(in: pb) != nil { return false }
        return pb.availableType(from: [.fileURL, .png, .tiff, NSPasteboard.PasteboardType("public.jpeg")]) != nil
            || pb.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
    }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { wanted(s.draggingPasteboard) ? .copy : super.draggingEntered(s) }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation { wanted(s.draggingPasteboard) ? .copy : super.draggingUpdated(s) }
    override func prepareForDragOperation(_ s: NSDraggingInfo) -> Bool { wanted(s.draggingPasteboard) ? true : super.prepareForDragOperation(s) }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        ChatTextView.dropLog("對話內容 收=\(wanted(s.draggingPasteboard))", s.draggingPasteboard)
        if wanted(s.draggingPasteboard) { return onDrop?(s.draggingPasteboard) ?? false }
        return super.performDragOperation(s)
    }

    // MARK: 拖曳選取碰到上下邊緣自動捲（畫面外的字選不到）
    // WKWebView 在這裡不會自己捲。00.05.19 在 chat.js 自己捲＋selection.extend：跟原生的拖曳選取搶，選取終點停在滑鼠上方。
    // 改成原生：拖曳中碰到邊緣就讓網頁捲一下（捲完才送下一次），再在滑鼠目前位置補一個拖曳事件，選取完全由 WebKit 延伸。
    // 按著滑鼠時 WebKit 不更新 hover（原本指著的那列會跟著內容往上跑），放開後動一下滑鼠就會恢復——Safari 也一樣
    private var autoTimer: Timer?
    private var dragging = false
    private var lastDragLocation: NSPoint?      // 視窗座標
    /// 測試用：模擬的拖曳讀不到系統按鍵狀態，測試掛鉤設成 true 代表「左鍵按著」
    static var testPressed: Bool?
    private static let edge: CGFloat = 30

    override func mouseDown(with e: NSEvent) {
        stopAutoScroll()
        let p = convert(e.locationInWindow, from: nil)
        dragging = e.clickCount == 1 && p.x < bounds.width - 16      // 右邊是捲軸
        lastDragLocation = e.locationInWindow
        super.mouseDown(with: e)
    }
    override func mouseDragged(with e: NSEvent) {
        super.mouseDragged(with: e)
        guard dragging else { return }
        lastDragLocation = e.locationInWindow
        if autoTimer == nil, autoSpeed() != 0 {
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.autoTick() }
            RunLoop.main.add(t, forMode: .common)
            autoTimer = t
        }
    }
    override func mouseUp(with e: NSEvent) {
        stopAutoScroll()
        dragging = false
        super.mouseUp(with: e)
    }
    override func viewWillMove(toWindow w: NSWindow?) {
        if w == nil { stopAutoScroll(); dragging = false }
        super.viewWillMove(toWindow: w)
    }
    private func stopAutoScroll() { autoTimer?.invalidate(); autoTimer = nil }

    /// 每一下要捲幾點（正＝往下）：剛碰到邊緣很慢（2 點），越往外越快，最快 30 點
    private func autoSpeed() -> CGFloat {
        guard let loc = lastDragLocation else { return 0 }
        let p = convert(loc, from: nil)
        let fromTop = isFlipped ? p.y : bounds.height - p.y
        let fromBottom = bounds.height - fromTop
        if fromTop < Self.edge { return -min(30, 2 + (Self.edge - fromTop) / 4) }
        if fromBottom < Self.edge { return min(30, 2 + (Self.edge - fromBottom) / 4) }
        return 0
    }

    private var scrollInFlight = false
    private func autoTick() {
        let pressed = Self.testPressed ?? (NSEvent.pressedMouseButtons & 1 != 0)
        let v = autoSpeed()
        guard pressed, dragging, v != 0, window != nil else { stopAutoScroll(); return }
        // 上一次還沒捲完就不送下一次：合成的滾輪事件會在網頁那邊排隊，放開後還一直捲（測試時遇到）
        guard !scrollInFlight else { return }
        scrollInFlight = true
        evaluateJavaScript("window.scrollBy(0, \(Int(v.rounded())));0") { [weak self] _, _ in
            guard let self else { return }
            self.scrollInFlight = false
            // 選取交給 WebKit 自己延伸：在滑鼠目前的位置補一個拖曳事件（滑鼠停著不動時不會有新事件）。
            // 00.05.19 用 JS 的 selection.extend 跟原生的拖曳選取搶，選取終點會停在滑鼠上方
            guard self.dragging, let w = self.window, let loc = self.lastDragLocation,
                  let ev = NSEvent.mouseEvent(with: .leftMouseDragged, location: loc, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            self.forwardDragged(ev)
        }
    }
    private func forwardDragged(_ e: NSEvent) { super.mouseDragged(with: e) }
}

/// 右邊一格對話要有的東西：聊天或終端機都一樣
protocol ConversationPane: NSView {
    var focusTarget: NSView { get }
    /// 右下角讓給桌寵的空間（只有畫面最右下那一格會有）
    var petReserve: NSSize { get set }
    func terminate()
    func applyTheme(_ t: Theme)
}

extension TerminalPane: ConversationPane {
    var focusTarget: NSView { terminal }
    func applyTheme(_ t: Theme) { theme = t; applyTheme() }
}

/// WKWebView 會強留 message handler，中間隔一層 weak 才不會互相抓住
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: ChatPane?
    init(_ t: ChatPane) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { target?.received(m) }
}

/// 聊天介面的一格：上面是對話內容（網頁畫面 Resources/chat），下面是原生輸入框
final class ChatPane: NSView, ConversationPane, WKNavigationDelegate {
    static func shouldFocusInputAfterQuoteChange(previousCount: Int, nextCount: Int,
                                                 sourceIsUserClick: Bool, inputLocked: Bool) -> Bool {
        sourceIsUserClick && !inputLocked && nextCount > previousCount
    }

    /// CodeLab 左側純點擊只在 App 活躍且所在視窗為 key 時交接輸入焦點；探針可注入隔離狀態。
    static var allowPlainClickFocus: (Bool, Bool) -> Bool = { appActive, keyWindow in appActive && keyWindow }
    /// --lid-interrupt-sessions 測試期間觀察聊天室送訊息呼叫；正式流程不設定此回呼。
    static var lidInterruptSendObserver: ((UUID, String, String?, Bool) -> Void)?

    let session: ChatSession
    private var web: DropWebView?
    var hasWeb: Bool { web != nil }
    var pendingNoticeCount: Int { lastNotices.count }   // 測試用：還沒被看到、記著的提示數
    var quoteCount: Int { quotes.count }                // 唯讀存取目前引用筆數（供探針與單測實際量測）
    /// 測試用（--web-probe）：畫面上的文字；網頁不在或還沒好就回說明
    func testWebText(_ done: @escaping (String) -> Void) {
        guard CommandLine.arguments.contains("--state-dir") else { return }
        guard let web else { return done("(沒有網頁)") }
        guard ready else { return done("(網頁還沒好)") }
        web.evaluateJavaScript("document.body.innerText") { r, _ in done(r as? String ?? "(讀不到)") }
    }
    /// 不在任何視窗裡才算隱藏；背景預熱只建立 ChatPane 外殼。
    private(set) var hiddenSince: Date? = Date()
    var webPID: Int {
        guard let web, web.responds(to: NSSelectorFromString("_webProcessIdentifier")) else { return -1 }
        return (web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.intValue ?? -1
    }
    let inputBar = ChatInputBar()
    /// 程式碼學習專區：右邊的程式碼區（CodeLab.swift）；其他組的對話沒有
    private(set) var codeLab: CodeLabView?
    private let codeDivider = CodeLabDivider()
    private var codeShare: CGFloat = CGFloat(appDefaults.object(forKey: "codeLabShare") as? Double ?? 0.55)
    /// 測試用唯讀存取（--codelab layoutb）：不影響正常路徑
    var codeShareForTest: CGFloat { codeShare }
    var isChatHiddenForTest: Bool { web?.isHidden ?? true }
    var chatWebFrameForTest: NSRect {
        guard let web, !web.isHidden else { return .zero }
        return web.frame
    }
    var codeDividerFrameForTest: NSRect { codeDivider.isHidden ? .zero : codeDivider.frame }
    private var theme: Theme
    private var ready = false
    private var unloadingWeb = false
    /// 網頁卸載前記下的閱讀位置（JSON 字串，重建後交給 wb.restoreAnchor）
    private var scrollAnchor: String?
    private var queued: [String] = []
    private var onReadyCallbacks: [() -> Void] = []
    private var pendingControlLines: [String] = []
    private var lastNotices: [String] = []
    /// 對話壓縮完（本機模型的自動壓縮在回答完之後才做完）：md 紀錄要再寫一次，摘要才會進去
    var onCompacted: (() -> Void)?
    /// 背景替這段對話跑的模型（nil＝沒有）：右側欄「使用中」用
    var onBackgroundModel: ((String?) -> Void)?
    var onStatus: ((ChatStatus) -> Void)?
    /// 派工跨重啟頂部提示列模型（純資料，供原生 banner 與單元測試共用）。
    struct DispatchBannerModel: Equatable {
        let messageID: String
        let sequence: Int
        let state: CommanderDispatchState
        let text: String
        let resumeButtonTitle: String?
        let requiresForceConfirm: Bool
        let discardButtonTitle: String
        let isArchived: Bool
    }

    static func dispatchBannerModel(for dispatches: [CommanderDispatch], isArchived: Bool = false) -> DispatchBannerModel? {
        let actionable = dispatches.filter { $0.effectiveState.isActionable }
        guard let latest = actionable.max(by: { lhs, rhs in
            let lTime = lhs.createdAt ?? .distantPast
            let rTime = rhs.createdAt ?? .distantPast
            if lTime != rTime { return lTime < rTime }
            return lhs.sequence < rhs.sequence
        }) else {
            return nil
        }
        let state = latest.effectiveState
        let archivedSuffix = isArchived ? L("（已封存，請先取消封存）") : ""
        switch state {
        case .interruptedUnacked:
            return DispatchBannerModel(
                messageID: latest.messageID.lowercased(),
                sequence: latest.sequence,
                state: state,
                text: L("派工 #\(latest.sequence) 在重啟前尚未送出\(archivedSuffix)"),
                resumeButtonTitle: isArchived ? nil : L("續跑"),
                requiresForceConfirm: false,
                discardButtonTitle: L("放棄"),
                isArchived: isArchived
            )
        case .interruptedMidTurn:
            return DispatchBannerModel(
                messageID: latest.messageID.lowercased(),
                sequence: latest.sequence,
                state: state,
                text: L("派工 #\(latest.sequence) 在重啟時做到一半被中斷（可能已部分執行，請檢查後手動重派）\(archivedSuffix)"),
                resumeButtonTitle: nil,
                requiresForceConfirm: false,
                discardButtonTitle: L("標為已處理"),
                isArchived: isArchived
            )
        case .interruptedUncertain:
            return DispatchBannerModel(
                messageID: latest.messageID.lowercased(),
                sequence: latest.sequence,
                state: state,
                text: L("派工 #\(latest.sequence) 送達狀態不確定（可能已執行）\(archivedSuffix)"),
                resumeButtonTitle: isArchived ? nil : L("強制續跑"),
                requiresForceConfirm: true,
                discardButtonTitle: L("放棄"),
                isArchived: isArchived
            )
        case .expired:
            return DispatchBannerModel(
                messageID: latest.messageID.lowercased(),
                sequence: latest.sequence,
                state: state,
                text: L("派工 #\(latest.sequence) 原文已超過 24 小時保存期限，無法直接重送"),
                resumeButtonTitle: nil,
                requiresForceConfirm: false,
                discardButtonTitle: L("已過期・放棄"),
                isArchived: isArchived
            )
        default:
            return nil
        }
    }

    /// 單點純函式組裝總指揮自動化派工訊息與最終 wireText，供 Step 1 落盤 outbox 與 Step 3c 送入引擎共用，保證兩邊逐字一致。
    struct AutomatedMessagePayload: Equatable {
        let displayText: String
        let wrappedText: String
        let wireText: String
        let nameNoteKey: String?
    }

    static func wrapAutomatedNotice(_ text: String, source: String, noticeID: String = UUID().uuidString.lowercased()) -> String {
        let encodedSource = Data(source.utf8).base64EncodedString()
        return "⟦codenv-auto-notice:\(noticeID):\(encodedSource):begin⟧\n" + text + "\n⟦codenv-auto-notice:\(noticeID):end⟧"
    }

    static func assembleAutomatedMessage(
        header: String,
        body: String,
        worktreePath: String?,
        automatedSource: String,
        noticeID: String = UUID().uuidString.lowercased(),
        nameNote: (note: String, name: String)? = nil
    ) -> AutomatedMessagePayload {
        let dispatchText = CommanderWorktree.dispatchText(body, worktreePath: worktreePath)
        let displayText = QuoteText.neutralize(header + dispatchText)
        let wrappedText = wrapAutomatedNotice(QuoteText.neutralize(displayText), source: automatedSource, noticeID: noticeID)
        let wireText: String
        let nameKey: String?
        if let nameNote, !wrappedText.hasPrefix("/") {
            wireText = wrappedText + "\n\n" + nameNote.note
            nameKey = nameNote.name
        } else {
            wireText = wrappedText
            nameKey = nil
        }
        return AutomatedMessagePayload(displayText: displayText, wrappedText: wrappedText, wireText: wireText, nameNoteKey: nameKey)
    }

    /// 聊天室頂部系統派工提示列（本機使用者親手點按，不經 socket）。
    var onDispatchBannerAction: ((_ messageID: String, _ forceUncertain: Bool, _ discard: Bool) -> Void)?
    /// 測試用：覆寫強制續跑確認對話框結果，避免無頭單元測試跳出模態視窗。
    var testDispatchForceConfirmHandler: ((DispatchBannerModel) -> Bool)?
    private(set) var currentDispatchBannerModel: DispatchBannerModel?
    private var dispatchBannerView: NSView?
    private var dispatchBannerLabel: NSTextField?
    private var dispatchResumeButton: NSButton?
    private var dispatchDiscardButton: NSButton?
    private static let dispatchBannerHeight: CGFloat = 34

    func updateDispatchBanner(dispatches: [CommanderDispatch], isArchived: Bool = false) {
        let model = Self.dispatchBannerModel(for: dispatches, isArchived: isArchived)
        guard model != currentDispatchBannerModel else { return }
        currentDispatchBannerModel = model
        guard let model else {
            dispatchBannerView?.isHidden = true
            needsLayout = true
            return
        }
        ensureDispatchBannerView()
        dispatchBannerLabel?.stringValue = model.text
        if let title = model.resumeButtonTitle {
            dispatchResumeButton?.title = title
            dispatchResumeButton?.isHidden = false
        } else {
            dispatchResumeButton?.isHidden = true
        }
        dispatchDiscardButton?.title = model.discardButtonTitle
        dispatchBannerView?.isHidden = false
        needsLayout = true
    }

    private func ensureDispatchBannerView() {
        guard dispatchBannerView == nil else { return }
        let bar = NSView(frame: .zero)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.16).cgColor
        let label = NSTextField(labelWithString: "")
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let resumeBtn = NSButton(title: L("續跑"), target: self, action: #selector(handleDispatchResumeClick))
        resumeBtn.bezelStyle = .rounded
        resumeBtn.controlSize = .small
        let discardBtn = NSButton(title: L("放棄"), target: self, action: #selector(handleDispatchDiscardClick))
        discardBtn.bezelStyle = .rounded
        discardBtn.controlSize = .small
        let stack = NSStackView(views: [label, resumeBtn, discardBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        addSubview(bar)
        dispatchBannerView = bar
        dispatchBannerLabel = label
        dispatchResumeButton = resumeBtn
        dispatchDiscardButton = discardBtn
    }

    @objc private func handleDispatchResumeClick() {
        guard let model = currentDispatchBannerModel, model.resumeButtonTitle != nil else { return }
        if model.requiresForceConfirm {
            let confirmed: Bool
            if let handler = testDispatchForceConfirmHandler {
                confirmed = handler(model)
            } else {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L("強制續跑可能重複執行")
                alert.informativeText = L("原派工送達狀態不確定（送出後、收到確認前遇到 codenv 重啟），強制續跑可能重複執行或重複改檔。請先確認工作區狀態，確定仍要送出原派工嗎？")
                alert.addButton(withTitle: L("強制續跑"))
                alert.addButton(withTitle: L("取消"))
                confirmed = alert.runModal() == .alertFirstButtonReturn
            }
            guard confirmed else { return }
            onDispatchBannerAction?(model.messageID, true, false)
        } else {
            onDispatchBannerAction?(model.messageID, false, false)
        }
    }

    @objc private func handleDispatchDiscardClick() {
        guard let model = currentDispatchBannerModel else { return }
        onDispatchBannerAction?(model.messageID, false, true)
    }

    /// 供單元測試直接觸發頂部派工提示列按鈕（不經 socket，走同一套確認與授權路徑）。
    func triggerDispatchBannerResumeForTest() { handleDispatchResumeClick() }
    func triggerDispatchBannerDiscardForTest() { handleDispatchDiscardClick() }

    /// 指派訊息實際回送與該輪結果，交由 Workspace 的總指揮派工追蹤器處理。
    var onCommanderDispatchEvent: ((String, [String: Any]) -> Void)?
    /// 第一次送出時給標題用
    var onFirstMessage: ((String) -> Void)?
    /// 要求變成目前這格（拖放進來時：之後切回 App 的游標也放在這格）
    var onWantFocus: (() -> Void)?
    /// 這格是哪段對話（給上下文大小用）
    var conversationID: UUID? {
        didSet {
            guard conversationID != oldValue else { return }
            DispatchQueue.main.async { [weak self] in self?.refreshContext() }
            if let old = oldValue { SessionActivity.shared.unregister(old) }
            // 只有 Claude 自己的程序才掃它底下；其他家（agy、codex…）的聊天室不是 claude 程序
            if let id = conversationID { SessionActivity.shared.register(id, pid: { [weak self] in
                guard let s = self?.session, s.agyModel == nil, s.codexModel == nil, s.copilotModel == nil, s.mlxModel == nil, s.appleModel == nil else { return nil }
                return s.pid
            }, stopTask: { [weak self] tid in self?.session.stopTask(tid) }) }
        }
    }
    /// 使用者換了模型（存到對話裡）
    var onModelChange: ((String?) -> Void)?
    /// Claude 回報實際在用的模型（右側欄顯示用）
    var onResolvedModel: ((String) -> Void)?
    var onEffortChange: ((String?) -> Void)?
    var onPermissionModeChange: ((String?) -> Void)?
    var openSettings: (() -> Void)?
    private var resolvedModel = ""
    private var sentAny = false
    private var quotes: [MessageQuote] = []

    private var draftPersistence: DraftPersistence?
    private var suppressDraftPersistence = false
    /// Isolated lifecycle probe can delay handoff writes to exercise the unchanged two-second deadline.
    var draftHandoffWriteDelayForTest: TimeInterval = 0
    var draftHandoffRollbackReachedForTest = false
    var draftHandoffRollbackTextLengthAfterAssignmentForTest: Int?
    var draftHandoffRollbackTextLengthAfterChangeForTest: Int?
    var draftHandoffRollbackWasEditableForTest: Bool?
    var draftHandoffRollbackWasKeyScanningForTest: Bool?
    var draftHandoffRollbackHadMarkedTextForTest: Bool?
    private var checkedOutbox = false
    private var recoveringOutbox = false
    private var recoveredOutboxIDs = Set<String>()
    private var recoveredOutboxDraft: (text: String, quotes: [MessageQuote], files: [String], images: [DraftPersistence.Image])?

    var draftHasPendingLargeWriteForTest: Bool {
        CommandLine.arguments.contains("--state-dir") && (draftPersistence?.hasPendingLargeWrite ?? false)
    }

    private func persistableDraftForHandoff(timeout: TimeInterval = 2) -> Bool {
        guard inputBar.hasPendingInput else { return true }
        let text = inputBar.textView.string
        guard DraftPersistence.requiresBackground(text: text), let persistence = draftPersistence else { return flushDraft() }
        return persistence.writeForHandoff(text: text, quotes: quotes, filePaths: inputBar.draftFilePaths,
                                           images: inputBar.draftImages, timeout: timeout,
                                           testWriteDelay: CommandLine.arguments.contains("--state-dir") ? draftHandoffWriteDelayForTest : 0)
    }

    func configureDraftPersistence(directory: URL) {
        guard let id = conversationID else { return }
        let persistence = DraftPersistence(directory: directory, conversationID: id)
        draftPersistence = persistence
        session.outboxPersistence = OutboxPersistence(directory: directory, conversationID: id)
        session.onOutboxError = { [weak self] message in self?.notice(message) }
        inputBar.onDraftChange = { [weak self] in
            guard let self, !self.suppressDraftPersistence else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.suppressDraftPersistence else { return }
                self.persistDraftSoon()
            }
        }
        inputBar.onPendingInputChange = { [weak self] in
            guard let self, !self.suppressDraftPersistence else { return }
            self.persistDraftSoon()
        }
        restoreSavedDraft()
    }

    func removeSavedDraft() { draftPersistence?.remove() }

    func cancelKeyGuardScanAfterPaneSwitch() {
        inputBar.invalidatePendingKeyGuardScan()
    }

    func restoreSavedDraftIfNeeded() {
        restoreSavedDraft()
        restoreOutboxIfNeeded()
    }

    /// 交接時沿用草稿的還原與存檔 API；新的一份確定落盤後才清掉舊輸入，字、圖、引用與檔案卡片一起搬。
    @discardableResult
    func moveDraft(to target: ChatPane) -> Bool {
        guard target !== self, inputBar.hasPendingInput else { return true }
        let deadline = ProcessInfo.processInfo.systemUptime + 1.9
        func remainingTime() -> TimeInterval { max(0, deadline - ProcessInfo.processInfo.systemUptime) }
        guard !target.inputBar.hasPendingInput, persistableDraftForHandoff(timeout: remainingTime()) else { return false }
        let targetTextView = target.inputBar.textView
        let targetTextBefore = targetTextView.string
        let targetAttributedTextBefore = targetTextView.textStorage.map { NSAttributedString(attributedString: $0) }
        let targetSelectionBefore = targetTextView.selectedRange()
        let targetTypingAttributesBefore = targetTextView.typingAttributes
        let targetImagesBefore = target.inputBar.draftImages
        let targetFilesBefore = target.inputBar.draftFilePaths
        let targetQuotesBefore = target.quotes
        let targetWasSuppressing = target.suppressDraftPersistence
        target.suppressDraftPersistence = true
        target.inputBar.textView.string = inputBar.textView.string
        target.inputBar.textView.undoManager?.removeAllActions()
        target.inputBar.restoreImages(inputBar.draftImages)
        target.inputBar.restoreFilePaths(inputBar.draftFilePaths)
        target.inputBar.textView.didChangeText()
        target.setQuotes(quotes, syncWeb: true)
        guard target.persistableDraftForHandoff(timeout: remainingTime()) else {
            if CommandLine.arguments.contains("--state-dir") {
                target.draftHandoffRollbackReachedForTest = true
                target.draftHandoffRollbackWasEditableForTest = target.inputBar.textView.isEditable
                target.draftHandoffRollbackWasKeyScanningForTest = target.inputBar.isKeyScanInProgress
                target.draftHandoffRollbackHadMarkedTextForTest = target.inputBar.textView.hasMarkedText()
            }
            target.draftPersistence?.cancelPendingWriteKeepingDisk()
            if let storage = targetTextView.textStorage, let targetAttributedTextBefore {
                storage.setAttributedString(targetAttributedTextBefore)
            } else {
                targetTextView.string = targetTextBefore
            }
            let restoredLength = (targetTextView.string as NSString).length
            let selectionLocation = min(targetSelectionBefore.location, restoredLength)
            let selectionLength = min(targetSelectionBefore.length, restoredLength - selectionLocation)
            targetTextView.setSelectedRange(NSRange(location: selectionLocation, length: selectionLength))
            targetTextView.typingAttributes = targetTypingAttributesBefore
            if CommandLine.arguments.contains("--state-dir") {
                target.draftHandoffRollbackTextLengthAfterAssignmentForTest = targetTextView.string.utf8.count
            }
            target.inputBar.restoreImages(targetImagesBefore)
            target.inputBar.restoreFilePaths(targetFilesBefore)
            target.inputBar.textView.didChangeText()
            if CommandLine.arguments.contains("--state-dir") {
                target.draftHandoffRollbackTextLengthAfterChangeForTest = target.inputBar.textView.string.utf8.count
            }
            target.setQuotes(targetQuotesBefore, syncWeb: true)
            target.suppressDraftPersistence = targetWasSuppressing
            return false // 目標未完整落盤時回滾目標 UI，來源原文與附件仍在。
        }
        target.suppressDraftPersistence = targetWasSuppressing
        inputBar.textView.string = ""
        inputBar.textView.didChangeText()
        inputBar.textView.undoManager?.removeAllActions()
        setQuotes([], syncWeb: true)
        return flushDraft()
    }

    private var toldOutboxWaiting = false
    private func restoreOutboxIfNeeded() {
        guard window != nil, !checkedOutbox, let outbox = session.outboxPersistence else { return }
        checkedOutbox = true
        let inFlight = session.inFlightIDs
        do {
            // 排除 isCommanderDispatch == true 的派工寄件匣，避免把派工原文倒進使用者輸入框造成誤重送。
            let pending = try outbox.reconcile(transcriptURLs: session.allTranscripts.map(\.url))
                .filter { !inFlight.contains($0.id) && $0.isCommanderDispatch != true }
            try restoreOutbox(pending, from: outbox)
        }
        catch { notice(L("寄件匣讀取或更新失敗，已保留原檔，請檢查 outbox 資料夾。")) }
    }

    private func restoreOutbox(_ records: [OutboxPersistence.Record], from outbox: OutboxPersistence) throws {
        let records = records.filter { $0.isCommanderDispatch != true }
        guard !records.isEmpty else { return }
        // 不覆蓋既有草稿、不拿焦點，也不把這些紀錄交回發送佇列。
        guard !inputBar.hasPendingInput else {
            // 原文還在寄件匣（不會丟），只是輸入框有字先不放；講清楚怎麼拿回來（agy Opus 11/6 審查）
            if !toldOutboxWaiting { notice(L("上次有訊息不確定有沒有送到；輸入框有字，先沒放回來。清空輸入框後切到別的聊天室再切回來就會放回")) }
            toldOutboxWaiting = true
            checkedOutbox = false // 下次這格回到視窗（切回來）再檢查一次
            return
        }
        notice(records.count == 1 ? L("上次有一則訊息不確定有沒有送到") : L("上次有多則訊息不確定有沒有送到"))
        var texts: [String] = [], images: [DraftPersistence.Image] = []
        for record in records {
            var text = record.text
            let source = try outbox.draftImages(record) // 缺圖就保留原檔、提示，不還原不完整的快照。
            guard source.allSatisfy({ NSImage(data: $0.data) != nil }) else { throw CocoaError(.fileReadCorruptFile) }
            // 程式代送的圖片可能沒有文字標記；restoreImages 不插字，這裡補上才能讓 textChanged 保留附件。
            for image in source where !text.contains(ChatInputBar.imageToken(image.no)) {
                text += (text.isEmpty ? "" : " ") + ChatInputBar.imageToken(image.no)
            }
            if records.count == 1 {
                images = source
            } else {
                var replacements: [Int: Int] = [:]
                for var image in source {
                    let newNo = images.count + 1
                    replacements[image.no] = newNo
                    image.no = newNo
                    images.append(image)
                }
                // 從後往前替換，避免 #1→#2 之後又被 #2→#3 替換一次。
                let ns = text as NSString
                let regex = try NSRegularExpression(pattern: #"\[Image #(\d+)\]"#)
                for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
                    if let no = Int(ns.substring(with: match.range(at: 1))), let newNo = replacements[no],
                       let range = Range(match.range, in: text) { text.replaceSubrange(range, with: ChatInputBar.imageToken(newNo)) }
                }
            }
            texts.append(text)
        }
        recoveringOutbox = true
        defer { recoveringOutbox = false }
        inputBar.textView.string = texts.joined(separator: "\n\n")
        inputBar.textView.undoManager?.removeAllActions()
        inputBar.restoreImages(images)
        inputBar.restoreFilePaths(records.flatMap(\.filePaths))
        var seen = Set<String>()
        setQuotes(records.flatMap(\.quotes).filter { seen.insert($0.qid).inserted }, syncWeb: true)
        inputBar.textView.didChangeText()
        rememberRecoveredOutbox(ids: Set(records.map(\.id)))
    }

    private func rememberRecoveredOutbox(ids: Set<String>) {
        recoveredOutboxIDs.formUnion(ids)
        recoveredOutboxDraft = (inputBar.textView.string, quotes, inputBar.draftFilePaths, inputBar.draftImages)
        flushDraft()
    }

    private var isUneditedOutboxDraft: Bool {
        guard !recoveredOutboxIDs.isEmpty, let original = recoveredOutboxDraft else { return false }
        let images = inputBar.draftImages
        return inputBar.textView.string == original.text && quotes == original.quotes
            && inputBar.draftFilePaths == original.files && images.count == original.images.count
            && zip(images, original.images).allSatisfy { a, b in
                a.data == b.data && a.mediaType == b.mediaType && a.no == b.no && a.edited == b.edited
            }
    }

    /// main.swift 的隔離測試掛鉤；seed 只寫 fixture，絕不呼叫 send 或開啟後端。
    func probeOutbox(_ action: String) throws -> String {
        guard CommandLine.arguments.contains("--state-dir"), let outbox = session.outboxPersistence else { return "" }
        let responder = window?.firstResponder
        let keyWindow = NSApp.keyWindow
        if action == "seed-key" {
            // 07-30：使用者按「仍要送出」後的明文紀錄，加上非 Claude 引擎寫進 jsonl 的遮罩版（沒有 uuid），用來測重開後 reconcile 有沒有把它當成已送達
            let directory = outbox.fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let id = UUID().uuidString.lowercased()
            let text = "金鑰探針 \(id) nvapi-Zq8Lm3Xv9Tk2Rb7Wd4Hs6Yc1Nf5Gp0Ja 請收好"   // 測試用假格式
            let transcript = directory.appendingPathComponent("probe-\(id).jsonl")
            try outbox.append(id: id, text: text, wireText: text, quotes: [], filePaths: [], images: [], transcriptURLs: [transcript])
            let row: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": text]]]]
            if let masked = Transcripts.redactedJSON(row) { try (masked + Data([0x0a])).write(to: transcript, options: .atomic) }
        }
        if action == "seed" || action == "seed-delivered" {
            let directory = outbox.fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("probe-attachment.txt")
            try "附件 fixture".write(to: file, atomically: true, encoding: .utf8)
            let id = UUID().uuidString.lowercased()
            let text = "寄件匣復原測試 \(id)\n" + TerminalPane.shellEscape(file.path) + " [Image #7]"
            let transcript = directory.appendingPathComponent("probe-\(id).jsonl")
            let image = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGOQa/rwH4QZYAwAVgwKPaFOh1UAAAAASUVORK5CYII=")!
            try outbox.append(id: id, text: text, wireText: text, quotes: [MessageQuote(qid: "probe", role: "assistant", text: "寄件匣引用測試")],
                              filePaths: [file.path], images: [(image, "image/png")], transcriptURLs: [transcript],
                              imageDrafts: [DraftPersistence.Image(data: image, mediaType: "image/png", no: 7, edited: true)])
            if action == "seed-delivered" {
                let row: [String: Any] = ["type": "user", "uuid": id, "message": ["role": "user", "content": [["type": "text", "text": text]]]]
                try (JSONSerialization.data(withJSONObject: row) + Data([0x0a])).write(to: transcript, options: .atomic)
            }
        } else if action == "recover" || action == "seed-key" {
            checkedOutbox = false
            restoreOutboxIfNeeded()
        }
        let records = try outbox.read()
        let object: [String: Any] = ["path": outbox.fileURL.path, "input": inputBar.textView.string,
                                     "quotes": quotes.map(\.qid), "filePaths": inputBar.draftFilePaths,
                                     "outboxIDs": records.map(\.id), "imagePaths": records.flatMap(\.images).map(\.path),
                                     "hasUnackedInput": session.hasUnacknowledgedInput,
                                     "imageNos": inputBar.draftImages.map(\.no), "edited": inputBar.draftImages.map(\.edited),
                                     "uneditedRecovery": isUneditedOutboxDraft,
                                     "notices": lastNotices,
                                     "focusUnchanged": responder === window?.firstResponder && keyWindow === NSApp.keyWindow]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
    }

    private func persistDraftSoon() {
        guard !suppressDraftPersistence, !recoveringOutbox, let persistence = draftPersistence else { return }
        // 原樣復原的快照仍由寄件匣保管，避免重開後先還原已送達的舊副本。
        // 使用者修改後就走既有草稿存圖，不建立第二套圖片關聯。
        if isUneditedOutboxDraft { persistence.remove(); return }
        if inputBar.hasPendingInput {
            let text = inputBar.textView.string
            let releaseIDs = recoveredOutboxIDs
            let releaseAfterSave = !releaseIDs.isEmpty && !isUneditedOutboxDraft
                && DraftPersistence.requiresBackground(text: text)
            persistence.schedule(text: text, quotes: quotes, filePaths: inputBar.draftFilePaths,
                                 images: inputBar.draftImages,
                                 completion: releaseAfterSave ? { [weak self] saved in
                                     guard let self, !releaseIDs.isEmpty,
                                           self.recoveredOutboxIDs.isSuperset(of: releaseIDs) else { return }
                                     if saved { self.removeRecoveredOutboxAfterSave(ids: releaseIDs) }
                                     else { self.notice(L("草稿存不進去（請檢查磁碟空間），寄件匣的原文先保留")) }
                                 } : nil)
        } else { persistence.remove() }
        releaseRecoveredOutbox()
    }

    /// 放回輸入框的寄件匣訊息，使用者清空了（＝丟掉）或改過了（＝改由草稿保管）：寄件匣那幾筆刪掉。
    /// 不然清空後下次開格子又被塞回來、改過後每次都跳「不確定有沒有送到」（agy Sonnet 11/6）
    private func releaseRecoveredOutbox() {
        guard !recoveredOutboxIDs.isEmpty, !isUneditedOutboxDraft else { return }
        if inputBar.hasPendingInput,
           DraftPersistence.requiresBackground(text: inputBar.textView.string) {
            // 大草稿由 debounce 背景寫入；完成回呼成功後才刪原寄件匣。
            return
        }
        // 先把改過的版本存成草稿，確定寫進去了才刪寄件匣；寫不進去就留著寄件匣（agy Argon 11/6 審查）
        if inputBar.hasPendingInput, !flushDraft() {
            notice(L("草稿存不進去（請檢查磁碟空間），寄件匣的原文先保留")); return
        }
        removeRecoveredOutboxAfterSave(ids: recoveredOutboxIDs)
    }

    private func removeRecoveredOutboxAfterSave(ids: Set<String>) {
        do {
            try session.outboxPersistence?.remove(ids: ids)
            recoveredOutboxIDs.subtract(ids)
            if recoveredOutboxIDs.isEmpty { recoveredOutboxDraft = nil }
        } catch { notice(L("寄件匣更新失敗，已保留原檔；重開時會再對照對話紀錄。")) }
    }

    /// 回傳草稿有沒有存好（沒有草稿設定、或沒東西要存都算 true）
    @discardableResult
    func flushDraft() -> Bool {
        guard let persistence = draftPersistence else { return true }
        if isUneditedOutboxDraft { persistence.remove(); return true }
        if inputBar.hasPendingInput {
            return persistence.write(text: inputBar.textView.string, quotes: quotes, filePaths: inputBar.draftFilePaths, images: inputBar.draftImages)
        }
        persistence.remove(); return true
    }

    private func restoreSavedDraft() {
        guard let persistence = draftPersistence,
              inputBar.textView.string.isEmpty, !inputBar.hasQuotes, !inputBar.hasPendingInput,
              let saved = persistence.read() else { return }
        inputBar.textView.string = saved.text
        inputBar.restoreImages(persistence.readImages(saved))
        inputBar.restoreFilePaths(saved.filePaths)
        inputBar.textView.didChangeText()
        setQuotes(saved.quotes, syncWeb: true)
        if saved.recoveredFromEmergency {
            notice(L("上次結束時大草稿尚未完成存檔，已從隔離復原快照還原。"))
        }
    }

    private func setQuotes(_ items: [MessageQuote], syncWeb: Bool = false) {
        quotes = items
        inputBar.hasQuotes = !items.isEmpty
        inputBar.onPendingInputChange?()
        if syncWeb, let data = try? JSONEncoder().encode(items), let json = String(data: data, encoding: .utf8) { js("wb.restoreQuotes(\(json))") }
    }

    /// 測試／內部路徑直接模擬網頁收到一次「quotes」訊息。
    func testApplyQuoteMessage(items: [MessageQuote], sourceIsUserClick: Bool) {
        guard CommandLine.arguments.contains("--state-dir") || NSClassFromString("XCTestCase") != nil else { return }
        let previousCount = quotes.count
        setQuotes(items)
        if Self.shouldFocusInputAfterQuoteChange(previousCount: previousCount, nextCount: items.count,
                                                 sourceIsUserClick: sourceIsUserClick, inputLocked: inputBar.isLocked) {
            focusInputAfterQuoteAdd()
        }
    }
    /// 換模型前那個模型的紀錄檔：新的模型看不到前面的對話，下一則送出時附一行告訴它去哪裡讀
    private var carryFrom: URL?
    private var carryName: String?      // 換之前的模型叫什麼（輸入框右下角顯示的名字，交接時寫給新模型看）

    var focusTarget: NSView { inputBar.textView }
    var petReserve: NSSize = .zero { didSet { if petReserve != oldValue { needsLayout = true } } }
    /// 測試用（--codelab pet=<寬度>）：僅測試掛鉤設為非 nil；正式路徑永遠為 nil、不影響既有行為。
    var testPetReserveWidth: CGFloat? { didSet { needsLayout = true } }
    var effectivePetReserveForTest: NSSize {
        if let w = testPetReserveWidth {
            let clamped = max(0, w)
            return NSSize(width: clamped, height: max(petReserve.height, clamped > 0 ? 180 : 0))
        }
        return petReserve
    }
    private var lastPetInset = NSSize.zero

    static var chatFolder: URL {
        if let u = Bundle.main.resourceURL?.appendingPathComponent("chat"), FileManager.default.fileExists(atPath: u.appendingPathComponent("index.html").path) { return u }
        // 直接跑 .build 裡的執行檔時：用原始碼旁邊的
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/chat")
    }

    init(session: ChatSession, theme: Theme) {
        self.session = session
        self.theme = theme
        super.init(frame: .zero)
        addSubview(inputBar)

        inputBar.onSend = { [weak self] text, images, now in self?.send(text: text, images: images, now: now) ?? false }
        inputBar.onModelButton = { [weak self] v in self?.showModelPanel(from: v) }
        inputBar.onToolsButton = { [weak self] v in self?.onToolsMenu?(v) }
        inputBar.onTerminalButton = { (NSApp.delegate as? AppDelegate)?.toggleFloatingTerminal() }
        inputBar.onGraphButton = { (NSApp.delegate as? AppDelegate)?.toggleGraphPanel() }
        session.onModel = { [weak self] m in self?.resolvedModel = m; self?.refreshModelTitle(); self?.onResolvedModel?(m) }
        session.onEffortNotice = { [weak self] message in self?.notice(message) }
        session.onModels = { [weak self] _ in self?.refreshModelTitle() }
        session.onCommands = { [weak self] l in self?.inputBar.commands = l }
        inputBar.onCycleMode = { [weak self] in self?.cycleMode() }
        inputBar.onSelectBypassMode = { [weak self] in self?.confirmBypassMode() }
        session.onPermissionMode = { [weak self] m in self?.refreshMode(); self?.onPermissionModeChange?(m) }
        session.onPermissionModeError = { [weak self] err in
            guard let self else { return }
            self.refreshMode()
            self.onPermissionModeChange?(self.session.permissionMode)
            self.notice(L("沒辦法換權限模式：\(err)"))
        }
        inputBar.onStop = { [weak self] in
            guard let self else { return }
            ChatTextView.dropLog("按了停止（⌃ C 或停止鍵）\(self.conversationTitleForLog)", nil)
            self.session.interrupt()
        }
        inputBar.quotesProvider = { [weak self] in self?.quotes ?? [] }
        inputBar.onRestoreQuotes = { [weak self] q in self?.setQuotes(q, syncWeb: true) }
        inputBar.onSendQueuedNow = { [weak self] in self?.js("wb.sendQueuedNow()") }
        inputBar.onBang = { [weak self] cmd in self?.runBang(cmd) ?? false }
        inputBar.onStopBang = { [weak self] in self?.stopBang() }
        inputBar.onBangCancel = { [weak self] in self?.dismissBang() }
        // 拖東西進來：工作台跳到最前面、游標進這格的輸入框，放完直接 ⌘ Enter 就能送
        inputBar.onDropped = { [weak self] in
            guard let self, !CommandLine.arguments.contains("--background") else { return }   // 背景測試不要搶走前景
            self.onWantFocus?()
            NSApp.activate()
            self.window?.makeKeyAndOrderFront(nil)
            self.focusInput()
        }
        inputBar.onBlur = { [weak self] in
            guard let self, let web = self.web else { return }
            self.window?.makeFirstResponder(web)
        }
        session.onLine = { [weak self] line, obj in
            guard let self else { return }
            let type = obj["type"] as? String
            self.markOwnActivity(final: type == "result")
            if let id = self.conversationID {
                CommanderStuck.shared.output(id, event: obj, hasUnacknowledgedInput: self.session.hasUnacknowledgedInput)
            }
            SessionActivity.shared.observe(obj, conversation: self.conversationID, directory: self.session.directory)
            // Gemini（agy）、ChatGPT（codex）、Copilot、本機模型自己不會猜下一句：每輪結束另外猜（NextGuess.swift；Hydrogen 的聊天室用 Hydrogen，其他用 Apple）
            let s = self.session
            if s.agyModel != nil || s.codexModel != nil || s.copilotModel != nil || s.mlxModel != nil || s.appleModel != nil {
                self.nextGuess.saw(obj, useHydrogen: s.agyModel?.hasPrefix("gemini-4-hydrogen") == true) { [weak self] s in
                    guard let self, self.session.status == .idle, self.inputBar.textView.string.isEmpty else { return }
                    self.inputBar.suggestion = s
                }
            }
            // 回答完 Claude 猜的下一句：放進輸入框當灰字
            if type == "prompt_suggestion" {
                if let s = obj["suggestion"] as? String, self.session.status == .idle { self.inputBar.suggestion = s }
                return
            }
            // Claude 讀進了使用者的訊息（--replay-user-messages 回送的那份）：排隊中的泡泡移到對話裡
            if type == "user", obj["isReplay"] as? Bool == true {
                if let u = obj["uuid"] as? String {
                    self.onCommanderDispatchEvent?(u.lowercased(), obj)
                    self.js("wb.userTaken(\(Self.jsString(u)))")
                }
                return
            }
            // 這一輪結束：紀錄檔到這裡都是自己寫的，同步顯示之後從這裡接（不然會把自己的訊息再貼一次）
            if type == "result", let url = self.session.transcriptURL,
               let n = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                self.followOffset = UInt64(n); self.followPartial = Data()
            }
            if type == "result" { self.onCommanderDispatchEvent?("", obj) }
            // Claude 收回權限詢問：畫面上那張卡也收掉，不要還能按
            if type == "control_cancel_request", let id = obj["request_id"] as? String {
                self.removePendingControl(id)
                self.js("wb.permissionResolved(\(Self.jsString(id)), \(Self.jsString(L("Claude 收回了這個詢問"))))")
            }
            if type == "control_request", self.web == nil { self.pendingControlLines.append(line) }
            self.js("wb.event(\(line))")
            ContextMonitor.shared.observe(obj, conversation: self.conversationID)
            if obj["type"] as? String == "system", obj["subtype"] as? String == "status" {
                self.onBackgroundModel?(obj["status"] as? String == "compacting" ? L("Claude Haiku・背景整理摘要") : nil)
            }
            if obj["type"] as? String == "system", obj["subtype"] as? String == "compact_boundary",
               let m = obj["compact_metadata"] as? [String: Any] {
                let pre = (m["pre_tokens"] as? NSNumber)?.intValue ?? 0, post = (m["post_tokens"] as? NSNumber)?.intValue ?? 0
                self.notice(L("已壓縮對話：\(ContextMonitor.text(pre)) → \(ContextMonitor.text(post)) token（原本的紀錄檔還在）"))
                self.onCompacted?()
            }
        }
        session.onStatus = { [weak self] s in
            guard let self else { return }
            // 網頁卸載後在背景開始忙（排程、交接、背景工作回報）：先把網頁建回來，串流事件才不會被丟掉（agy Argon 11/6）
            if s != .idle, self.web == nil, self.codeLab?.mode != .noAI { self.ensureWeb() }
            self.inputBar.busy = s != .idle
            self.js("wb.setBusy(\(s != .idle))")
            self.onStatus?(s)
        }
        session.onLost = { [weak self] lost in
            guard let self else { return }
            guard let outbox = self.session.outboxPersistence else { return }
            do {
                let pending = try outbox.reconcile(transcriptURLs: self.session.allTranscripts.map(\.url))
                let uncertain = Set(pending.map(\.id))
                for m in lost {
                    self.js(uncertain.contains(m.uuid) ? "wb.unsend(\(Self.jsString(m.uuid)))" : "wb.userTaken(\(Self.jsString(m.uuid)))")
                }
                let ids = Set(lost.map(\.uuid))
                try self.restoreOutbox(pending.filter { ids.contains($0.id) && $0.isCommanderDispatch != true }, from: outbox)
            } catch {
                for m in lost { self.js("wb.unsend(\(Self.jsString(m.uuid)))") }
                self.notice(L("寄件匣讀取或更新失敗，已保留原檔，請檢查 outbox 資料夾。"))
            }
        }
        // 主動結束也清活動紀錄：不清的話舊程序的背景清單會在同一格開新程序後又被當真，格子永遠收不掉（Codex 11/6）
        session.onTerminated = { [weak self] in
            if let id = self?.conversationID { SessionActivity.shared.clear(id) }
        }
        session.onExit = { [weak self] code, err in
            guard let self else { return }
            self.pendingControlLines.removeAll()
            let who = self.agentName
            self.js("wb.resolveAllPermissions(\(Self.jsString(L("\(who) 已經結束，這個詢問作廢了"))))")
            self.js("wb.flushQueued()")
            self.js("wb.setBackgroundCount(0)")
            if let id = self.conversationID { SessionActivity.shared.clear(id) }   // 程序沒了，還沒回答的詢問也作廢
            guard code != 0 && code != 15 else { return }
            let tail = err.split(separator: "\n").suffix(3).joined(separator: " / ")
            self.notice(L("\(who) 結束了（\(code)）\(tail.isEmpty ? "" : "：" + tail)。再送一則訊息會重新接上。"))
        }
        wantsLayer = true
        applyTheme(theme)
        // 整體文字大小：對話內容用網頁縮放、輸入框換字級
        applyScale()
        scaleSink = UIScale.shared.$factor.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.applyScale() }
        // 輸入框下面那行的上下文大小：數字一變（回覆的 usage、壓縮完）就跟著更新
        ctxSink = ContextMonitor.shared.$tokens.receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshContext() }
        // 設定頁換了程式碼顏色或程式碼區 AI 位置：馬上套用
        prefsSink = Prefs.shared.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyTheme(self.theme)
                self.inputBar.needsLayout = true
                self.needsLayout = true
            }
        }
    }

    private var scaleSink: AnyCancellable?
    private var ctxSink: AnyCancellable?
    private var ctxLoadRequested: UUID?
    /// 輸入框下面那行：這段聊天的上下文大小（紀錄檔還沒讀過就讀一次）。上限：本機模型讀 config.json、Claude 用設定的自動壓縮門檻、其他家不知道就只顯示數字
    func refreshContext() {
        guard let id = conversationID else { inputBar.setContext(tokens: nil, limit: nil); return }
        let n = ContextMonitor.shared.tokens[id]
        if n == nil, ctxLoadRequested != id, let u = session.transcriptURL { ctxLoadRequested = id; ContextMonitor.shared.load(id: id, url: u) }
        inputBar.setContext(tokens: n, limit: contextLimit)
    }
    private var contextLimit: Int? {
        if let m = session.mlxModel { return LocalCompact.contextWindow(m) }
        if session.agyModel != nil || session.codexModel != nil || session.copilotModel != nil || session.appleModel != nil || session.localEndpoint != nil { return nil }
        // Claude：用設定裡的自動壓縮門檻當上限（使用者設 64 萬；細條＝離自動壓縮還多遠），不寫死模型上限
        return Prefs.shared.cloudCompactTokens
    }
    private var prefsSink: AnyCancellable?
    private func applyScale() {
        web?.pageZoom = UIScale.shared.f
        inputBar.setFontScale(UIScale.shared.f)
        needsLayout = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hiddenSince = Date()
            clearWebEditing()
        } else {
            hiddenSince = nil
            unloadingWeb = false
            if web != nil, ready { lastNotices.removeAll() }   // 隱藏時記著的提示已經在這頁上了，現在看得到＝看過
            deliverPendingMigrationNoticeIfVisible()
            restoreOutboxIfNeeded()
            if codeLab?.mode != .noAI { ensureWeb() }
        }
    }

    /// 網頁的 WebContent 程序崩潰（記憶體壓力、WebKit 自己的 bug）：畫面會變白，ready 還是 true，之後送進去的 JS 全丟進死網頁、權限卡也看不到。
    /// 標成還沒好（之後的指令先排隊）、重新載入，網頁再送一次 ready，會從紀錄重畫並放行排隊的東西
    private var webCrashTimes: [Date] = []
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard web === webView else { return }
        resetWebDocumentState()
        // 崩潰若是某段歷史內容造成，重載→ready→載歷史→又崩潰會無限循環：1 分鐘內最多重載 3 次，之後停手並告知
        let now = Date()
        webCrashTimes = webCrashTimes.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard webCrashTimes.count <= 3 else {
            NSLog("AI 工作台：聊天網頁 1 分鐘內崩潰超過 3 次，不再自動重載")
            ready = false
            showCrashOverlay()      // 網頁已經是白的，提示要用原生元件顯示（lastNotices 要等網頁 ready 才會播，永遠看不到）
            return
        }
        NSLog("AI 工作台：聊天網頁的 WebContent 程序結束了，重新載入")
        ready = false
        older = nil
        lastPetInset = .zero
        webView.reload()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard web === webView else { return }
        resetWebDocumentState()
    }

    private var crashOverlay: NSView?
    /// 網頁一直崩潰、不再自動重載時，蓋在網頁位置上的原生提示和「重新載入」按鈕
    private func showCrashOverlay() {
        guard crashOverlay == nil, let w = web else { return }
        let box = NSView(frame: w.frame)
        let label = NSTextField(wrappingLabelWithString: L("聊天畫面一直崩潰（1 分鐘內超過 3 次），沒有再自動重新載入。你的對話紀錄都還在。"))
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        let button = NSButton(title: L("重新載入"), target: self, action: #selector(reloadAfterCrash))
        button.bezelStyle = .rounded
        let stack = NSStackView(views: [label, button])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: box.widthAnchor, constant: -48),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
        addSubview(box, positioned: .above, relativeTo: w)
        crashOverlay = box
    }

    @objc private func reloadAfterCrash() {
        crashOverlay?.removeFromSuperview(); crashOverlay = nil
        webCrashTimes = []
        ready = false
        resetWebDocumentState()
        web?.reload()
    }

    var crashOverlayShownForTest: Bool { crashOverlay != nil }
    func pressReloadAfterCrashForTest() { reloadAfterCrash() }

    /// 測試用（--web-crash-probe）：網頁現在算不算已好、把它的 WebContent 程序殺掉
    var webReadyForTest: Bool { ready }
    private(set) var readyCountForTest = 0      // 網頁「ready」成立過幾次（崩潰後重載回來會再加一次）
    func killWebProcessForTest() {
        // 用 WKWebView 的 _webProcessIdentifier 找到這個網頁自己的 WebContent 程序，SIGKILL（只殺這一個）
        guard let pid = (web?.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 1 else { return }
        kill(pid, SIGKILL)
    }
    func webTextLengthForTest(_ done: @escaping (Int) -> Void) {
        guard let web else { return done(-1) }
        web.evaluateJavaScript("document.body ? document.body.innerText.length : -1") { r, _ in done((r as? Int) ?? -1) }
    }

    func ensureWeb() {
        // 背景建回（代送、轉忙）：隱藏時間重新起算，閒下來不會馬上又被卸載（agy Sonnet 11/6）
        if web == nil, window == nil { hiddenSince = Date() }
        guard web == nil else { return }
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        // Markdown 裡的本機圖片仍只透過 codenv-img:// 讀取。
        config.setURLSchemeHandler(LocalImageScheme.shared, forURLScheme: LocalImageScheme.scheme)
        config.userContentController.add(WeakHandler(self), name: "wb")
        if codeLab != nil {
            config.userContentController.addUserScript(WKUserScript(source: Self.plainClickFocusScript,
                                                                     injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        if I18n.isEnglish { config.userContentController.addUserScript(WKUserScript(source: "window.__LOCALE=\(I18n.tableJSON);", injectionTime: .atDocumentStart, forMainFrameOnly: true)) }
        let w = DropWebView(frame: .zero, configuration: config)
        resetWebDocumentState()
        web = w
        w.navigationDelegate = self
        w.onDrop = { [weak self] pb in self?.inputBar.takeDrop(pb) ?? false }
        w.setValue(false, forKey: "drawsBackground")
        w.pageZoom = UIScale.shared.f
        addSubview(w, positioned: .below, relativeTo: inputBar)
        lastPetInset = .zero
        needsLayout = true
        applyTheme(theme)
        // 非 Claude 引擎不一定會送 system/init；在任何忙碌狀態送入前，先用 Swift 的實際引擎同步標籤。
        syncAgent()
        w.loadFileURL(Self.chatFolder.appendingPathComponent("index.html"), allowingReadAccessTo: Self.chatFolder)
    }

    var canUnloadWeb: Bool {
        guard web != nil, ready, !unloadingWeb, onReadyCallbacks.isEmpty else { return false }
        if session.status != .idle || inputBar.busy || session.hasUnacknowledgedInput { return false }
        if inputBar.hasPendingInput || !quotes.isEmpty || webEditing || isBangRunning { return false }
        if carryFrom != nil || !pendingControlLines.isEmpty { return false }
        return true
    }

    func unloadWeb() {
        guard canUnloadWeb, let w = web else { return }
        unloadingWeb = true
        w.evaluateJavaScript("wb.scrollAnchor()") { [weak self, weak w] obj, _ in
            guard let self, let w, self.web === w, self.unloadingWeb else { return }
            self.unloadingWeb = false
            guard self.window == nil, self.canUnloadWeb else { return }
            self.scrollAnchor = Self.scrollAnchorJSON(obj)
            self.finishUnloadWeb(w)
        }
    }

    private func finishUnloadWeb(_ w: DropWebView) {
        // 同步顯示的鎖定由 checkLive 在重建後重新判斷，避免別處結束後留下舊鎖。
        if followTimer != nil { inputBar.setLocked(nil) }
        followTimer?.invalidate()
        followTimer = nil
        followPartial = Data()
        w.configuration.userContentController.removeScriptMessageHandler(forName: "wb")
        w.navigationDelegate = nil
        w.onDrop = nil
        resetWebDocumentState()
        w.stopLoading()
        w.removeFromSuperview()
        crashOverlay?.removeFromSuperview(); crashOverlay = nil
        web = nil
        ready = false
        queued.removeAll()
        older = nil
        lastPetInset = .zero
    }

    private static func scrollAnchorJSON(_ obj: Any?) -> String? {
        guard let dict = obj as? [String: Any],
              JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    struct CodeLabLayoutResult: Equatable {
        let codeFrame: NSRect
        let dividerFrame: NSRect
        let chatX: CGFloat
        let chatWidth: CGFloat
        let inputX: CGFloat
        let inputWidth: CGFloat
        let chatHidden: Bool
    }

    /// 計算 CodeLab 開啟時程式碼區、分隔條、聊天區與輸入框的座標（純邏輯，只換 x 座標不重建 view）。
    static func computeCodeLabLayout(
        boundsWidth: CGFloat,
        boundsHeight: CGFloat = 600,
        codeShare: CGFloat,
        aiOnRight: Bool,
        petReserveWidth: CGFloat,
        noAI: Bool
    ) -> CodeLabLayoutResult {
        if noAI {
            return CodeLabLayoutResult(
                codeFrame: NSRect(x: 0, y: 0, width: boundsWidth, height: boundsHeight),
                dividerFrame: .zero,
                chatX: 0,
                chatWidth: 0,
                inputX: 0,
                inputWidth: 0,
                chatHidden: true
            )
        }
        if aiOnRight {
            let splitX = (boundsWidth * codeShare).rounded()
            let codeWidth = max(0, splitX - 3)
            let codeFrame = NSRect(x: 0, y: 0, width: codeWidth, height: boundsHeight)
            let dividerFrame = NSRect(x: splitX - 3, y: 0, width: 6, height: boundsHeight)
            let chatX = splitX + 3
            let chatWidth = max(0, boundsWidth - chatX)
            let inputWidth = max(0, chatWidth - petReserveWidth)
            return CodeLabLayoutResult(
                codeFrame: codeFrame,
                dividerFrame: dividerFrame,
                chatX: chatX,
                chatWidth: chatWidth,
                inputX: chatX,
                inputWidth: inputWidth,
                chatHidden: false
            )
        }
        // AI 在左（舊版）：逐區與原版相同
        let splitX = (boundsWidth * (1 - codeShare)).rounded()
        let dividerFrame = NSRect(x: splitX - 3, y: 0, width: 6, height: boundsHeight)
        let codeFrame = NSRect(x: splitX + 3, y: 0, width: max(0, boundsWidth - splitX - 3), height: boundsHeight)
        let chatWidth = max(0, splitX - 3)
        return CodeLabLayoutResult(
            codeFrame: codeFrame,
            dividerFrame: dividerFrame,
            chatX: 0,
            chatWidth: chatWidth,
            inputX: 0,
            inputWidth: chatWidth,
            chatHidden: false
        )
    }

    /// 拖曳分隔條時依局部 x 座標與 AI 位置換算程式區佔比（夾在 0.25–0.75）。
    static func codeShareForDividerDrag(localX: CGFloat, boundsWidth: CGFloat, aiOnRight: Bool) -> CGFloat {
        let ratio = localX / max(1, boundsWidth)
        let raw = aiOnRight ? ratio : (1 - ratio)
        return max(0.25, min(0.75, raw))
    }

    override func layout() {
        super.layout()
        // 有桌寵空位：輸入框讓出右邊；對話區高度不變（空位疊在它右下角），只有內容最底下多留一段，最新的字停在桌寵上面
        let r = testPetReserveWidth != nil ? effectivePetReserveForTest : petReserve
        // 不用 AI 的版面：程式碼區佔滿整格，聊天先收起來（換回別的版面就回來）
        let noAI = codeLab?.mode == .noAI
        if window != nil, web == nil, !noAI { ensureWeb() }
        web?.isHidden = noAI
        [inputBar, codeDivider].forEach { $0.isHidden = noAI }
        let bannerH: CGFloat = (dispatchBannerView?.isHidden == false && !noAI) ? Self.dispatchBannerHeight : 0
        if let lab = codeLab {
            let plan = Self.computeCodeLabLayout(
                boundsWidth: bounds.width,
                boundsHeight: bounds.height,
                codeShare: codeShare,
                aiOnRight: Prefs.shared.codeLabAIOnRight,
                petReserveWidth: r.width,
                noAI: noAI
            )
            lab.frame = plan.codeFrame
            if plan.chatHidden { dispatchBannerView?.isHidden = true; return }
            codeDivider.frame = plan.dividerFrame
            let h = inputBar.fittingHeight(width: plan.inputWidth)
            inputBar.frame = NSRect(x: plan.inputX, y: 0, width: plan.inputWidth, height: h)
            if bannerH > 0 {
                dispatchBannerView?.frame = NSRect(x: plan.chatX, y: max(h, bounds.height - bannerH), width: plan.chatWidth, height: bannerH)
            }
            web?.frame = NSRect(x: plan.chatX, y: h, width: plan.chatWidth, height: max(0, bounds.height - h - bannerH))
            crashOverlay?.frame = web?.frame ?? .zero
            let inset = r == .zero ? NSSize.zero : NSSize(width: r.width, height: max(0, r.height - h))
            if inset != lastPetInset {
                lastPetInset = inset
                js("wb.setPetInset(\(Int(inset.width)), \(Int(inset.height)))")
            }
            return
        }
        // 不開 CodeLab 的路徑：無提示列時與原版逐像素相同
        let cw = bounds.width
        let h = inputBar.fittingHeight(width: cw - r.width)
        inputBar.frame = NSRect(x: 0, y: 0, width: cw - r.width, height: h)
        if bannerH > 0 {
            dispatchBannerView?.frame = NSRect(x: 0, y: max(h, bounds.height - bannerH), width: cw, height: bannerH)
        }
        web?.frame = NSRect(x: 0, y: h, width: cw, height: max(0, bounds.height - h - bannerH))
        crashOverlay?.frame = web?.frame ?? .zero
        let inset = r == .zero ? NSSize.zero : NSSize(width: r.width, height: max(0, r.height - h))
        if inset != lastPetInset {
            lastPetInset = inset
            js("wb.setPetInset(\(Int(inset.width)), \(Int(inset.height)))")
        }
    }

    /// 開程式碼區（程式放在 directory）
    func attachCodeLab(directory: String, key: String) {
        guard codeLab == nil else { return }
        let lab = CodeLabView(directory: directory, key: key, theme: theme)
        codeLab = lab
        installPlainClickFocusScriptIfNeeded()
        addSubview(codeDivider)
        addSubview(lab)
        lab.onModeChange = { [weak self] in self?.needsLayout = true }
        lab.onAskAI = { [weak self] text in
            guard let self else { return false }
            self.inputBar.setDraft(text)
            return true
        }
        codeDivider.onDrag = { [weak self] x in
            guard let self else { return }
            let local = self.convert(NSPoint(x: x, y: 0), from: nil).x
            self.codeShare = Self.codeShareForDividerDrag(
                localX: local,
                boundsWidth: self.bounds.width,
                aiOnRight: Prefs.shared.codeLabAIOnRight
            )
            appDefaults.set(Double(self.codeShare), forKey: "codeLabShare")
            self.needsLayout = true
        }
        needsLayout = true
    }

    /// 測試用（--codelab dragdiv=<local x>）：將 ChatPane 局部座標轉為視窗座標，呼叫同一個 codeDivider.onDrag。
    func testDragCodeDivider(local x: CGFloat) {
        let winX = convert(NSPoint(x: x, y: 0), to: nil).x
        codeDivider.onDrag?(winX)
        appDefaults.synchronize()
        layoutSubtreeIfNeeded()
    }

    func applyTheme(_ t: Theme) {
        codeLab?.applyTheme(t)
        theme = t
        let pal = t.palette(for: effectiveAppearance)
        let darkAppearance = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = pal.bg.cgColor
        inputBar.applyTheme(pal, mono: t.font)
        refreshMode()
        let dark = darkAppearance
        var obj: [String: Any] = ["fg": pal.fg.hex, "bg": pal.bg.hex, "ansi": pal.ansi.map(\.hex),
                                  "monoFont": t.font.fontName, "monoSize": t.font.pointSize, "dark": dark]
        // 對話文字跟終端機一樣：同一個字型、粗細；大小在預設的介面縮放下剛好等於終端機的點數
        let chatFont = Prefs.shared.chatFont
        let termText = chatFont == "terminal"
        if termText {
            obj["bodyFont"] = t.font.familyName ?? t.font.fontName
            obj["bodyWeight"] = Self.cssWeight(t.font)
            obj["bodySize"] = Double(t.font.pointSize) / UIScale.defaultFactor
        } else if chatFont == "interface" {
            let family = InterfaceFont.effectiveFamily
            obj["interfaceFont"] = family == "system" ? "" : family
        }
        inputBar.textFont = termText ? t.font : (chatFont == "interface" ? InterfaceFont.resolvedFont : nil)
        if I18n.isEnglish { js("wb.setLocale(\(I18n.tableJSON))") }     // 英文介面：chat.js 的 L() 用同一份對照表（要在 setTheme 之前，畫面才一開始就是英文）
        if let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) { js("wb.setTheme(\(s))") }
        js(CodeColors.js(palette: pal, dark: dark))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme(theme)
    }

    func terminate() {
        inputBar.invalidatePendingKeyGuardScan()
        followTimer?.invalidate()
        resetWebDocumentState()
        let draftText = inputBar.textView.string
        if DraftPersistence.requiresBackground(text: draftText), draftPersistence?.hasPendingLargeWrite == true {
            draftPersistence?.preserveIncompleteLargeDraft(text: draftText, quotes: quotes,
                                                             filePaths: inputBar.draftFilePaths, images: inputBar.draftImages)
        } else if !DraftPersistence.requiresBackground(text: draftText) {
            flushDraft()   // 小草稿維持原本同步收尾。
        }
        // 跑到一半的 ! 指令：格子一關 ChatPane 就放掉了，結束的回呼（bangEnd 才存檔）永遠不會來，已經收到的輸出會整段消失。先把目前收到的存下來、標成已停止
        if isBangRunning { for i in bangRecords.indices where bangRecords[i].running { bangRecords[i].status = "stopped" }; saveBang() }
        stopBang(); session.terminate()
    }   // 跑到一半的 ! 指令也停掉，不然它的程序群組會留在背景跑到逾時

    func pendingMessagesForLidInterrupt() -> LidInterruptPendingMessages {
        session.pendingMessagesForLidInterrupt()
    }

    var isDrainingForLidInterrupt: Bool {
        let bang = lidBangDrain ?? bangRun
        let draining = session.isDrainingForLidInterrupt || (bang?.isDrainingForLidInterrupt ?? false)
        if !draining { lidBangDrain = nil }
        return draining
    }

    var lidInterruptForceKillOccurred: Bool {
        session.lidInterruptForceKillOccurred || ((lidBangDrain ?? bangRun)?.lidInterruptForceKillOccurred ?? false)
    }

    @discardableResult
    func forceKillDrainingForLidInterrupt() -> Bool {
        let sessionKilled = session.forceKillDrainingForLidInterrupt()
        let bangKilled = (lidBangDrain ?? bangRun)?.forceKillForLidInterrupt() ?? false
        return sessionKilled || bangKilled
    }

    var lidInterruptBangDescription: String? {
        bangRun.map { "! \($0.cmd)" }
    }

    /// 闔蓋專用：不 flush 輸入草稿、不還原寄件匣文字；! 指令與聊天室程序都在這裡終止。
    func terminateForLidInterrupt(pendingIDs: Set<String>) {
        session.terminateForLidInterrupt(pendingIDs: pendingIDs)
        terminateBangForLidInterrupt()
    }

    /// 本機模型不屬於第一版終止範圍，但該聊天室正在執行的 ! 指令仍需停止。
    func terminateBangForLidInterrupt() {
        guard bangRun != nil else { return }
        lidBangDrain = bangRun
        suppressBangReplyForLidInterrupt = true
        for i in bangRecords.indices where bangRecords[i].running { bangRecords[i].status = "stopped" }
        saveBang()
        bangRun?.terminateForLidInterrupt()
    }

    // MARK: 模型

    /// 這格實際在跑的是誰（提示文字用）
    var agentName: String {
        session.agyModel != nil ? "agy" : session.codexModel != nil ? "Codex" : session.copilotModel != nil ? "Copilot"
            : session.appleModel != nil ? L("Apple 模型")
            : session.mlxModel != nil || session.localEndpoint != nil ? L("本機模型") : "Claude"
    }

    func refreshModelTitle() {
        refreshModelName()
        syncAgent()
        // 沒自己選過強度就顯示預設的（跟模型面板拉桿停的位置一樣）
        guard session.localEndpoint == nil else { return }
        let selectedEffort: String?
        if let model = session.codexModel {
            let levels = CodexBridge.levels(for: model)
            selectedEffort = session.effort.flatMap { levels.contains($0) ? $0 : nil } ?? CodexBridge.defaultLevel(for: model)
        } else {
            selectedEffort = session.effort ?? defaultEffortNow
        }
        guard let e = selectedEffort else { return }
        // agy 的強度換模型名稱尾巴；Hydrogen 另有 xhigh。
        let few: [String]?
        if let model = session.agyModel { few = AgyBridge.levels(for: model) }
        else if let model = session.codexModel { few = CodexBridge.levels(for: model) }
        else if session.copilotModel != nil { few = CopilotBridge.levels }
        else if session.mlxModel != nil { few = LocalBridge.levels(session.mlxModel) }
        else if session.appleModel != nil { few = [] }
        else { few = nil }
        if few?.contains(e) ?? true { inputBar.modelTitle += " · " + Effort.name(e) }
    }

    private func syncAgent() {
        if let data = try? JSONSerialization.data(withJSONObject: [agentName]), let encoded = String(data: data, encoding: .utf8) {
            js("wb.setAgent(\(String(encoded.dropFirst().dropLast())))")
        }
    }

    /// 沒選過強度時實際用的那段：各家的預設，Claude 看 settings.json 裡這個模型的 effortLevel
    private var defaultEffortNow: String? {
        if let m = session.agyModel { return AgyBridge.level(m) }
        if let model = session.codexModel { return CodexBridge.defaultLevel(for: model) }
        if session.copilotModel != nil { return CopilotBridge.defaultLevel }
        if session.appleModel != nil { return nil }
        if session.mlxModel != nil { return LocalBridge.defaultLevel(session.mlxModel) }
        let choice = currentChoice
        return ClaudeSettings.effort(for: choice?.resolved.isEmpty == false ? choice!.resolved : resolvedModel)
    }

    /// 目前選的模型（給思考強度選單看它支援哪幾段）
    private var currentChoice: ModelChoice? {
        let known = ModelChoice.known
        if let m = session.model { return known.first { $0.value == m } }
        if !resolvedModel.isEmpty { return known.first { $0.resolved == resolvedModel } }
        return known.first { $0.value == "default" }
    }

    private func refreshModelName() {
        setModelName()
        refreshContext()
        // 右邊「正在跑」那區在聊天室名字後面標模型（Activity.swift）：用按鈕上同一個名字
        if let id = conversationID { SessionActivity.shared.setModel(id, inputBar.modelTitle) }
    }

    private func setModelName() {
        if let local = session.localEndpoint { inputBar.modelTitle = local.name; return }
        if let m = session.agyModel { inputBar.modelTitle = AgyBridge.name(m); return }
        if let m = session.codexModel { inputBar.modelTitle = CodexBridge.name(m); return }
        if let m = session.copilotModel { inputBar.modelTitle = CopilotBridge.name(m); return }
        if let m = session.mlxModel { inputBar.modelTitle = LocalBridge.name(m); return }
        if let m = session.appleModel { inputBar.modelTitle = AppleBridge.name(m); return }
        let known = ModelChoice.known
        if let m = session.model, m != "default" {
            inputBar.modelTitle = known.first { $0.value == m }?.name ?? m
            return
        }
        // 沒選模型（預設）：Claude 實際回報的 → 上次預設實際跑出來的（還沒跑起來時）→ 清單上說預設是哪個
        // （清單說預設是 Sonnet，實際卻可能是 Opus）
        let d = known.first { $0.value == "default" }
        let live = [resolvedModel, appDefaults.string(forKey: "lastDefaultModel") ?? "", d?.resolved ?? ""].first { !$0.isEmpty } ?? ""
        inputBar.modelTitle = known.first { $0.resolved == live && $0.value != "default" }?.name ?? (live.isEmpty ? (d?.name ?? L("預設模型")) : live)
    }

    private var panel: FloatingPanel?
    private let panelModel = ModelPanelModel()
    private let nextGuess = NextGuess.Tracker()   // 不是 Claude 的聊天室：每輪結束猜下一句
    private var panelHost: NSHostingView<ModelPanel>?
    private var lastPanelClose = Date.distantPast

    /// 右下角按下去：思考強度拉桿＋模型清單（自己畫的浮動面板，右緣對齊輸入框，不會伸進桌寵的格子）
    private func showModelPanel(from v: NSView) {
        if let p = panel, p.isVisible { p.close(); return }
        // 點按鈕想關掉：面板在按下時已經自己關了，放開時別又打開
        if Date().timeIntervalSince(lastPanelClose) < 0.4 { return }
        refreshPanel()
        panelModel.showingModels = false
        panelModel.onEffort = { [weak self] e in
            guard let self else { return }
            self.applyEffort(e)
            self.onEffortChange?(e)
            self.refreshPanel()
        }
        panelModel.onPickModel = { [weak self] value in
            guard let self else { return }
            self.selectModelFromMenu(value)
        }
        panelModel.onLocalSettings = { [weak self] in self?.panel?.close(); self?.openSettings?() }
        panelModel.onSetDefault = { [weak self] e in
            guard let self else { return }
            self.panelModel.defaultNote = L("存檔中…")
            self.session.saveDefaultEffort(e) { [weak self] ok in
                guard let self else { return }
                if ok { self.panelModel.defaultEffort = e }
                self.panelModel.defaultNote = ok ? L("已設為預設：") + Effort.name(e) : L("存不進去，再試一次")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.panelModel.defaultNote = nil }
            }
        }
        panelModel.onSizeChange = { [weak self] in DispatchQueue.main.async { self?.placePanel(animated: true) } }
        let host = NSHostingView(rootView: ModelPanel(m: panelModel))
        host.sizingOptions = []          // 不要讓它自己撐大視窗（它會固定上緣往下長）；大小由 placePanel 算
        panelHost = host
        let p = FloatingPanel(content: host)
        p.onClose = { [weak self] in self?.panel = nil; self?.lastPanelClose = Date() }
        panel = p
        placePanel()
        p.closeWhenMouseLeaves()
        window?.addChildWindow(p, ordered: .above)
        p.orderFront(nil)
    }

    func testShowModelList() { panelModel.showingModels = true; placePanel() }

    /// 面板的位置：右緣對齊輸入框右緣、貼在輸入框上面；換頁（大小變了）也照這個重擺
    private func placePanel(animated: Bool = false) {
        guard let p = panel, let host = panelHost, let win = window else { return }
        // 顯示用的那個關掉了自動撐大，量不到大小：另外用一個不顯示的副本量
        let size = NSHostingView(rootView: ModelPanel(m: panelModel)).fittingSize
        _ = host
        let box = win.convertToScreen(inputBar.boxRectInWindow)
        var x = box.maxX - size.width, y = box.maxY + 8
        // 輸入框實際在哪個螢幕就用哪個螢幕的範圍，左右上都不超出去（太靠上就往下擠）
        let mid = NSPoint(x: box.midX, y: box.midY)
        if let vf = (NSScreen.screens.first { $0.frame.contains(mid) } ?? win.screen)?.visibleFrame {
            x = min(max(vf.minX + 8, x), vf.maxX - size.width - 8)
            if y + size.height > vf.maxY - 8 { y = vf.maxY - 8 - size.height }
        }
        let frame = NSRect(x: x, y: y, width: size.width, height: size.height)
        // 換頁、換分頁：大小用動畫慢慢變（下緣貼著輸入框不動），裡面的內容跟著每一格重排，不會先跳一下再改大小
        if animated, p.isVisible, p.frame.size != frame.size {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                p.animator().setFrame(frame, display: true)
            }
        } else {
            p.setFrame(frame, display: true)
        }
    }

    private func refreshPanel() {
        refreshModelName()
        panelModel.canSetDefault = false   // 只有 Claude 那段會打開
        panelModel.modelName = inputBar.modelTitle
        panelModel.isLocal = session.localEndpoint != nil
        if let m = session.agyModel {
            // agy：強度在模型名字尾巴，拉桿換的是尾巴（下一則訊息生效）
            let levels = AgyBridge.levels(for: m)
            panelModel.levels = AgyBridge.level(m) != nil ? levels : []
            panelModel.effort = session.effort.flatMap { levels.contains($0) ? $0 : nil }
            panelModel.defaultEffort = AgyBridge.level(m)
            panelModel.sections = modelSections(currentResolved: "")
        } else if let model = session.codexModel {
            let levels = CodexBridge.levels(for: model)
            panelModel.levels = levels
            panelModel.effort = session.effort.flatMap { levels.contains($0) ? $0 : nil }
            panelModel.defaultEffort = CodexBridge.defaultLevel(for: model)
            panelModel.sections = modelSections(currentResolved: "")
        } else if session.copilotModel != nil {
            // Copilot Auto：拉桿是 Auto 的偏好（省／平衡／聰明），下一則訊息生效
            panelModel.levels = CopilotBridge.levels
            panelModel.effort = session.effort.flatMap { CopilotBridge.levels.contains($0) ? $0 : nil }
            panelModel.defaultEffort = CopilotBridge.defaultLevel
            panelModel.sections = modelSections(currentResolved: "")
        } else if session.appleModel != nil {
            // Apple 模型：沒有強度可調
            panelModel.isLocal = true
            panelModel.levels = []
            panelModel.effort = nil
            panelModel.defaultEffort = nil
            panelModel.sections = modelSections(currentResolved: "")
        } else if session.mlxModel != nil {
            // 本機 MLX：拉桿是要不要先想（低＝直接答、高＝先想再答），下一則訊息生效；不會思考的模型沒有拉桿
            let levels = LocalBridge.levels(session.mlxModel)
            panelModel.isLocal = levels.isEmpty
            panelModel.levels = levels
            panelModel.effort = session.effort.flatMap { levels.contains($0) ? $0 : nil }
            panelModel.defaultEffort = LocalBridge.defaultLevel(session.mlxModel)
            panelModel.sections = modelSections(currentResolved: "")
        } else {
            let choice = currentChoice
            panelModel.levels = Effort.order.filter { (choice?.efforts ?? Effort.order).contains($0) }
            panelModel.effort = session.effort
            let resolved = choice?.resolved.isEmpty == false ? choice!.resolved : resolvedModel
            panelModel.defaultEffort = ClaudeSettings.effort(for: resolved)
            panelModel.canSetDefault = true
            panelModel.sections = modelSections(currentResolved: resolved)
        }
        refreshModelTitle()
    }

    /// 模型清單：同一系列一組（新的在前），系列照 Claude 給的順序；最後一組是本機模型
    private func modelSections(currentResolved: String) -> [[ModelRow]] {
        let known = ModelChoice.known.filter { $0.value != "default" }
        var families: [String] = []
        var byFamily: [String: [ModelChoice]] = [:]
        for c in known {
            let fam = String(c.name.split(separator: " ").first ?? Substring(c.name))
            if byFamily[fam] == nil { families.append(fam) }
            byFamily[fam, default: []].append(c)
        }
        func version(_ c: ModelChoice) -> Double { Double(c.name.split(separator: " ").dropFirst().first ?? "0") ?? 0 }
        var checkedDone = session.localEndpoint != nil || session.agyModel != nil || session.codexModel != nil || session.copilotModel != nil || session.mlxModel != nil || session.appleModel != nil
        // 精簡清單（設定沒勾「列出全部」）：只留 Opus／Sonnet／Haiku 5.5 (cc)、Gemini 4 Hydrogen、本機模型全部；這格正在用的照列
        let all = Prefs.shared.allModels
        func keep(_ rows: [ModelRow], _ common: (ModelRow) -> Bool = { _ in false }) -> [ModelRow] {
            all ? rows : rows.filter { $0.checked || common($0) }
        }
        var out: [[ModelRow]] = families.map { fam in
            byFamily[fam]!.sorted { version($0) > version($1) }.map { c in
                let on = !checkedDone && (session.model.map { $0 == c.value } ?? (c.resolved == currentResolved))
                if on { checkedDone = true }
                return ModelRow(id: c.value, title: c.name, tip: c.detail, checked: on)
            }
        }.map { keep($0) { ["opus", "sonnet", "haiku"].contains($0.id) } }.filter { !$0.isEmpty }
        // 本機模型：可啟動的排前面；能辨識但引擎無法執行的對話模型列灰字供辨識，不可選取。
        let mlx = LocalBridge.available.map { m in
            let engine = m.engine == .omlx ? "oMLX" : "MLX"
            return ModelRow(id: "local:mlx:" + m.id, title: m.name,
                            tip: L("本機 \(engine) · 約 \(m.gb) GB 記憶體 · 不花額度") + (m.gb >= 15 ? L(" · 跑的時候先關掉其他本機模型") : ""),
                            checked: session.mlxModel == m.id)
        }
        let unsupported = (LocalBridge.hasModelEnvironment ? LocalBridge.unsupported : []).map { item in
            ModelRow(id: "local:mlx-unsupported:" + item.id, title: "\(item.name) — 不支援（\(item.reason)）",
                     tip: L("不支援（\(item.reason)）"), checked: session.mlxModel == item.id, disabled: true)
        }
        // Apple 內建的模型：系統夠新、Apple Intelligence 開著才列
        let apple = AppleBridge.available
            ? [ModelRow(id: "local:apple:" + AppleBridge.model, title: AppleBridge.name(AppleBridge.model), tip: L("macOS 內建 · 不佔額外記憶體 · 上下文約 8K"), checked: session.appleModel != nil)]
            : []
        let locals = apple + mlx + unsupported + LocalModel.all.map { l in   // 本機的不花額度，精簡清單也全列
            ModelRow(id: "local:" + l.id.uuidString, title: l.name, tip: "\(l.baseURL) · \(l.model)", checked: session.localEndpoint?.id == l.id)
        }
        if !locals.isEmpty { out.append(locals) }
        // Gemini：有裝 agy（Google 的 Antigravity 命令列工具）才列
        if AgyBridge.enabled, AgyBridge.installed {
            let rows = keep(AgyBridge.models.map { m in
                ModelRow(id: "agy:" + m.id, title: m.name, tip: L("經 agy（Antigravity）· 用你的 Google AI 訂閱"), checked: session.agyModel.map(AgyBridge.base) == AgyBridge.base(m.id))
            }) { AgyBridge.base($0.id) == "agy:gemini-4-hydrogen" }
            if !rows.isEmpty { out.append(rows) }
        }
        // ChatGPT：有裝 codex（OpenAI 的命令列工具，用 ChatGPT 帳號登入）才列
        if CodexBridge.installed {
            let rows = keep(CodexBridge.models.map { m in
                ModelRow(id: "codex:" + m.id, title: m.name, tip: L("經 Codex · 用你的 ChatGPT 帳號"), checked: session.codexModel == m.id)
            })
            if !rows.isEmpty { out.append(rows) }
        }
        // GitHub Copilot：有裝 copilot（GitHub 的命令列工具，用 GitHub 帳號登入）才列
        if CopilotBridge.installed {
            let rows = keep(CopilotBridge.models.map { m in
                ModelRow(id: "copilot:" + m.id, title: m.name, tip: L("經 Copilot CLI · 用你的 GitHub Copilot 額度"), checked: session.copilotModel == m.id)
            })
            if !rows.isEmpty { out.append(rows) }
        }
        return out
    }

    @objc private func openLocalSettings() { openSettings?() }

    // MARK: 權限模式

    func applyPermissionMode(_ m: String?) {
        session.permissionMode = m
        refreshMode()
    }
    private var currentMode: String { session.permissionMode ?? Prefs.shared.permissionMode ?? "default" }
    private func refreshMode() {
        inputBar.permissionEngineForHint = session.agyModel != nil ? .agy : session.codexModel != nil ? .codex : session.copilotModel != nil ? .copilot : .claude
        inputBar.permissionMode = currentMode
    }
    private var bypassModeConfirmed = false
    /// ⇧ Tab 或按輸入框上的模式按鈕：換到下一個模式
    func cycleMode() {
        let next = PermissionMode.next(after: currentMode)
        if next == "bypassPermissions" {
            confirmBypassMode()
            return
        }
        if PermissionMode.isSilentAuto(engine: inputBar.permissionEngineForHint, mode: next) {
            confirmSilentAuto()
            return
        }
        session.setPermissionMode(next)
        refreshMode()
        onPermissionModeChange?(next)
    }

    func testSetPermissionMode(_ mode: String) {
        guard mode == "bypassPermissions" else { return }
        confirmBypassMode()
    }

    /// 確認視窗要寫的引擎名字（不能寫死 Codex：Claude／agy／Copilot／本機模型的聊天室也會跳這個視窗）
    var bypassEngineName: String {
        if session.codexModel != nil { return "Codex" }
        if session.agyModel != nil { return "agy" }
        if session.copilotModel != nil { return "Copilot" }
        if session.mlxModel != nil || session.localEndpoint != nil { return L("本機模型") }
        if session.appleModel != nil { return L("Apple 模型") }
        return "Claude"
    }

    private func confirmBypassMode() {
        if bypassModeConfirmed {
            session.setPermissionMode("bypassPermissions")
            refreshMode()
            onPermissionModeChange?("bypassPermissions")
            return
        }
        let alert = NSAlert()
        alert.messageText = L("開啟「全部不問」？")
        alert.informativeText = PermissionMode.bypassConfirmText(engineName: bypassEngineName)
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("全部不問"))
        alert.addButton(withTitle: L("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else {
            refreshMode()
            return
        }
        bypassModeConfirmed = true
        session.setPermissionMode("bypassPermissions")
        refreshMode()
        onPermissionModeChange?("bypassPermissions")
    }

    private var silentAutoConfirmed = false
    /// Copilot／agy 的 auto 實際是全部放行：切過去前先確認（確認過一次這個聊天室就不再問）
    private func confirmSilentAuto() {
        if !silentAutoConfirmed {
            let alert = NSAlert()
            alert.messageText = L("開啟「全都不問」？")
            alert.informativeText = PermissionMode.confirmText
            alert.alertStyle = .warning
            alert.addButton(withTitle: L("全都不問"))
            alert.addButton(withTitle: L("取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { refreshMode(); return }
            silentAutoConfirmed = true
        }
        session.setPermissionMode("auto")
        refreshMode()
        onPermissionModeChange?("auto")
    }

    func applyEffort(_ v: String?) {
        session.setEffort(v)
        refreshModelTitle()
    }

    /// 模型選單與隔離探針共用的使用者點選入口。
    func selectModelFromMenu(_ value: String) {
            let effectiveValue = AgyBridge.carbonModel(forLegacyArgon: value) ?? value
            let previousModel = self.selectedModelIdentity
            let wasCodex = self.session.codexModel != nil
            self.applyModel(effectiveValue)
            self.onModelChange?(effectiveValue == "default" ? nil : effectiveValue)
            self.refreshPanel()
            if previousModel != self.selectedModelIdentity {
                self.setModelName()
                let name = self.inputBar.modelTitle
                // applyModel 的跨引擎／agy／Copilot 路徑會終止程序，等下一次送出才啟動。
                let restarts = !(wasCodex && self.session.codexModel != nil)
                    && (self.session.codexModel != nil || self.session.agyModel != nil || self.session.copilotModel != nil
                        || previousModel.hasPrefix("agy:") || previousModel.hasPrefix("copilot:") || previousModel.hasPrefix("codex:"))
                self.refreshModelTitle()
                self.notice(restarts ? L("下一則訊息起改用 \(name)（會重開）") : L("下一則訊息起改用 \(name)"))
            }
    }

    var modelSelectionProbeNotices: [String] { lastNotices }

    private var selectedModelIdentity: String {
        if let m = session.codexModel { return "codex:" + m }
        if let m = session.agyModel { return "agy:" + m }
        if let m = session.copilotModel { return "copilot:" + m }
        if let m = session.appleModel { return "local:apple:" + m }
        if let m = session.mlxModel { return "local:mlx:" + m }
        if let m = session.localEndpoint { return "local:" + m.id.uuidString }
        return session.model ?? "default"
    }

    /// 套用對話存的模型；本機和 Claude 之間切換要重開程序（下次送出時用 --resume 接回）
    func applyModel(_ value: String?) {
        let wasLocal = session.localEndpoint != nil
        let before = session.transcriptURL
        let beforeName = inputBar.modelTitle.components(separatedBy: " · ").first
        defer {
            // 換到另一套（紀錄檔不同）而且前面真的聊過：記下來，送下一則時附上
            if let before, before != session.transcriptURL,
               ((try? before.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) > 0 { carryFrom = before; carryName = beforeName }
        }
        if let v = value, v.hasPrefix("codex:") {
            // ChatGPT（codex）：同一個程序裡換模型就好；從別的換過來要重開
            let m = String(v.dropFirst(6))
            if session.codexModel == nil { session.terminate() }
            session.agyModel = nil
            session.copilotModel = nil
            session.mlxModel = nil
            session.appleModel = nil
            session.localEndpoint = nil
            session.model = nil
            session.setCodexModel(m)
        } else if let v = value, v.hasPrefix("copilot:") {
            // GitHub Copilot：模型只能開的時候指定
            let m = String(v.dropFirst(8))
            if session.copilotModel != m { session.terminate() }
            session.agyModel = nil
            session.codexModel = nil
            session.mlxModel = nil
            session.appleModel = nil
            session.copilotModel = m
            session.localEndpoint = nil
            session.model = nil
        } else if let v = value, v.hasPrefix("agy:") {
            // Gemini（agy）：換成另一個程式，模型也只能開的時候指定；若傳入舊 Argon 字串則於執行期自動正規化為 Carbon
            let rawModel = String(v.dropFirst(4))
            let migrated = AgyBridge.carbonModel(forLegacyArgon: rawModel)
            let m = migrated ?? rawModel
            if session.agyModel != m || session.codexModel != nil || session.copilotModel != nil || session.mlxModel != nil || session.appleModel != nil { session.terminate() }
            session.codexModel = nil
            session.copilotModel = nil
            session.mlxModel = nil
            session.appleModel = nil
            session.agyModel = m
            session.localEndpoint = nil
            session.model = nil
            if migrated != nil {
                let safeEffort = AgyBridge.sanitizedEffort(for: m, effort: session.effort)
                if safeEffort != session.effort { session.setEffort(safeEffort) }
            }
        } else if value?.hasPrefix("local:apple:") == true {
            // Apple 模型：從別的換過來要重開（不是同一套）
            if session.appleModel == nil { session.terminate() }
            session.agyModel = nil
            session.codexModel = nil
            session.copilotModel = nil
            session.mlxModel = nil
            session.appleModel = AppleBridge.model
            session.localEndpoint = nil
            session.model = nil
        } else if let v = value, v.hasPrefix("local:mlx:") {
            // 本機 MLX：從別的換過來要重開（不是同一套）
            let m = String(v.dropFirst(10))
            if session.mlxModel != m || session.appleModel != nil { session.terminate() }
            session.agyModel = nil
            session.codexModel = nil
            session.copilotModel = nil
            session.mlxModel = m
            session.appleModel = nil
            session.localEndpoint = nil
            session.model = nil
        } else if let v = value, v.hasPrefix("local:"), let l = LocalModel.all.first(where: { "local:" + $0.id.uuidString == v }) {
            if session.localEndpoint?.id != l.id || session.agyModel != nil || session.codexModel != nil || session.copilotModel != nil || session.mlxModel != nil || session.appleModel != nil { session.terminate() }
            session.agyModel = nil
            session.codexModel = nil
            session.copilotModel = nil
            session.mlxModel = nil
            session.appleModel = nil
            session.localEndpoint = l
            session.model = nil
        } else {
            if wasLocal || session.agyModel != nil || session.codexModel != nil || session.copilotModel != nil || session.mlxModel != nil || session.appleModel != nil { session.terminate() }
            session.agyModel = nil
            session.codexModel = nil
            session.copilotModel = nil
            session.mlxModel = nil
            session.appleModel = nil
            session.localEndpoint = nil
            session.setModel(value == "default" ? nil : value)
        }
        refreshModelTitle()
        refreshMode()
    }

    /// 回傳有沒有真的送出（被「別處進行中」「agy 沒網」擋下就是 false）。restore＝使用者從輸入框送出；失敗時輸入框保持原樣（程式代送為 false）
    private var lastBlockedNotice = Date.distantPast
    @discardableResult
    private func send(text: String, images: [(data: Data, mediaType: String)], now: Bool = false, messageID: String? = nil, restore: Bool = true, deliveryTimeout: TimeInterval? = 60, onDelivery: ((Bool) -> Void)? = nil, automatedSource: String? = nil) -> Bool {
        let uuid = messageID?.lowercased() ?? UUID().uuidString.lowercased()
        let activeDispatchContext: DispatchDeliveryContext? = {
            guard automatedSource != nil,
                  let ctx = DispatchDeliveryContext.current,
                  ctx.messageID == uuid else { return nil }
            ctx.markConsumed()
            return ctx
        }()
        // 不在這裡清 lastNotices：網頁卸載時程式代送會把使用者還沒看到的錯誤提示清掉；放上畫面後才清
        // 送出前再確認一次：這段對話如果正在別處進行，不要兩邊同時寫同一份紀錄
        if !session.isRunning, session.forkFrom == nil, liveElsewhere() != nil {
            // 程式代送（排程每 30 秒重試）不要一直洗版：使用者自己送的每次都講，代送的 5 分鐘內只講一次
            if restore || Date().timeIntervalSince(lastBlockedNotice) > 300 {
                lastBlockedNotice = Date()
                notice(L("這段對話剛好在別處進行中，這則沒有送出（避免兩邊同時寫同一份紀錄）。可以等那邊結束，或按「在這裡接手」複製一份。"))
            }
            checkLive()
            return false
        }
        // Gemini（agy）還沒開、系統說沒網路：不送，字放回輸入框（斷網時開 agy 會一直跳瀏覽器登入頁，AgyNet.swift）
        if session.agyModel != nil, !session.isRunning, !AgyNet.quickOK {
            notice(AgyNet.offlineMessage)
            return false
        }
        // 網頁卸載中被程式代送：先建回網頁，排隊泡泡與之後的串流先排進 queued，loadHistory 後再畫（跟第一次打開同一條路）。
        // 放在「別處進行中」「沒網路」這些會擋下的檢查之後，擋下時不白建（agy Sonnet 11/6）
        if web == nil, codeLab?.mode != .noAI { ensureWeb() }
        // 斜線指令（/compact…）整則要以「/」開頭 Claude 才認得：不附任何額外內容（引用也不附，輸入框裡的引用留著給下一則），也不消耗要附一次的東西
        let isSlash = text.hasPrefix("/")
        let selectedQuotes = restore && !isSlash ? quotes : []
        let bang = (isSlash || activeDispatchContext != nil) ? nil : takeBangAttachment()
        let dataURLs = images.map { "data:\($0.mediaType);base64,\($0.data.base64EncodedString())" }
        var takenNotice: String?
        if !isSlash, activeDispatchContext == nil, let id = conversationID, let n = CollabBoardModel.takeNotices(for: id) { takenNotice = n }
        // Claude 還在做：先排在下面，等它真的讀進去（回送）再移進對話
        let queued = session.isRunning && session.status != .idle
        if let d = try? JSONSerialization.data(withJSONObject: ["text": text, "images": dataURLs, "uuid": uuid, "queued": queued, "now": now, "bang": bang?.count ?? 0, "quotes": selectedQuotes.map(\.preview), "notice": takenNotice ?? "", "automatedSource": automatedSource ?? ""] as [String: Any]), let s = String(data: d, encoding: .utf8) {
            js(automatedSource == nil ? "wb.localUser(\(s))" : "wb.localAutomatedNotice(\(s))")
        }
        if !sentAny { sentAny = true; onFirstMessage?(text) }
        nextGuess.sent(text, uuid: uuid)
        // 程式碼區開著：附一行告訴 Claude 你在看哪個檔案哪一行（畫面上的泡泡只顯示你打的字）
        // 使用者自己打的字裡若有〔codenv 開頭的字樣，先中和：不然重載歷史時會被當成附加區塊的開頭，從那裡截掉
        var full = QuoteText.append(to: QuoteText.neutralize(text), quotes: selectedQuotes)
        if !isSlash, activeDispatchContext == nil, let line = codeLab?.contextLine() { full += "\n\n" + line }
        // 看板／監督提示仍送進同一則模型輸入，但用界標讓聊天畫面與歷史紀錄能獨立顯示。
        if let n = takenNotice {
            let noticeID = UUID().uuidString.lowercased()
            full = "⟦codenv-notice:\(noticeID):begin⟧\n\(n)\n⟦codenv-notice:\(noticeID):end⟧\n\n" + full
        }
        if let source = automatedSource, activeDispatchContext == nil {
            full = Self.wrapAutomatedNotice(full, source: source)
        }
        if let b = bang { full = b.text + full }      // 前面用 ! 跑的指令結果（只附這一次；畫面上泡泡不顯示，旁邊有小標）
        // 剛換到另一家的模型：附上交接（最近的對話＋精簡全文檔，ModelCarry.swift）。又換回原本那個就不用附。
        // 換到 Apple 模型不附（它做不了事，不用交接）
        let carried = carryFrom
        if !isSlash, activeDispatchContext == nil, let from = carryFrom {
            carryFrom = nil
            if from != session.transcriptURL, session.appleModel == nil,
               let note = ModelCarry.note(from: from, session: session.claudeSession, model: carryName, limit: 6000, canRead: true) {
                full += note
            }
        }
        // 觀察所有送訊息呼叫（包含送出失敗）；闔蓋期間此清單應保持空白。
        Self.lidInterruptSendObserver?(session.claudeSession, text, automatedSource, now)
        if !session.send(text: full, images: images, uuid: uuid, now: now, displayText: text, quotes: selectedQuotes,
                         filePaths: restore ? inputBar.draftFilePaths : [], imageDrafts: restore ? inputBar.draftImages : [],
                         deliveryTimeout: deliveryTimeout, onDelivery: onDelivery,
                         outboxAlreadyPersisted: activeDispatchContext?.outboxAlreadyPersisted ?? false,
                         preassembledWireText: activeDispatchContext?.preassembledWireText,
                         preassembledNameNoteKey: activeDispatchContext?.preassembledNameNoteKey,
                         onBeforeWrite: activeDispatchContext.map { ctx in { ctx.enterSendingBoundary() } }) {
            // 沒送出去（啟動失敗、claude 剛好結束）：! 指令結果和模型交接還沒用掉，放回去，重送時才不會漏
            if let b = bang { for i in b.indices where i < bangRecords.count { bangRecords[i].attached = false }; saveBang(); inputBar.bangCount = bangRecords.filter { !$0.attached && !$0.running }.count }
            carryFrom = carried
            if let n = takenNotice, let id = conversationID { CollabBoardModel.restoreNotices(for: id, text: n) }     // 看板提示已經從檔案抽走：沒送出去要放回去，不然這則提示就丟了（07-33）
            js("wb.unsend(\(Self.jsString(uuid)))")      // 剛畫的泡泡收回來（字放回輸入框，重送才不會有兩個泡泡）
            if restore, let records = try? session.outboxPersistence?.read(), records.contains(where: { $0.id == uuid }) {
                // 管線失敗仍可能寫入了一部分：輸入框保持原樣，由已落盤的快照保管。
                rememberRecoveredOutbox(ids: [uuid])
            }
            return false      // 沒送出去：呼叫端（排程、瀏覽器回報、交接）靠這個知道，不能回成功
        }
        if restore {
            // 新版本先落盤後才取代使用者重送的舊快照；刪除失敗就繼續保留。
            do {
                try session.outboxPersistence?.remove(ids: recoveredOutboxIDs)
                recoveredOutboxIDs.removeAll()
                recoveredOutboxDraft = nil
            } catch { notice(L("寄件匣更新失敗，已保留原檔；重開時會再對照對話紀錄。")) }
            inputBar.clearAttempt()
            if !isSlash { setQuotes([]); js("wb.clearQuotes()") }
            draftPersistence?.remove()
        }
        scrollAnchor = nil
        NotificationCenter.default.post(name: ChatPane.didSend, object: session.claudeSession)   // 草稿聊過了，留下來（Drafts.swift）
        return true
    }

    // MARK: ! 指令（Bang.swift、docs/bang-command-spec.md）

    private var bangRun: BangRun?
    private var lidBangDrain: BangRun?
    private var suppressBangReplyForLidInterrupt = false
    /// ! 指令是否正在跑
    var isBangRunning: Bool { bangRun?.isRunning == true }
    private var bangRecords: [BangRecord] = []
    private var bangLoaded = false
    private var bangFloor = Date.distantFuture      // 歷史載到哪（再更舊的卡片等往上捲載入更早的時才補）
    private var bangBuf: [(String, Bool)] = []
    private var bangFlushing = false
    private static let bangISO: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()

    private func loadBang() {
        guard !bangLoaded else { return }
        bangLoaded = true
        bangRecords = BangStore.load(session.claudeSession)
        inputBar.bangCount = bangRecords.filter { !$0.attached && !$0.running }.count
    }
    private func saveBang() { BangStore.save(session.claudeSession, bangRecords) }

    /// 給 chat.js 的一筆（卡片）
    private func bangDict(_ r: BangRecord) -> [String: Any] {
        ["id": r.id, "cmd": r.cmd, "ts": Self.bangISO.string(from: r.at), "status": r.status, "secs": r.secs, "truncated": r.truncated,
         "code": r.code as Any? ?? NSNull(), "fullOutputPath": r.fullOutputPath as Any? ?? NSNull(),
         "fullOutputSaveFailed": r.fullOutputSaveFailed ?? false,
         "segs": r.segs.map { ["e": $0.e, "t": $0.t] }]
    }
    private func bangJSON(_ obj: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// inputBar：Enter 執行。回傳 false＝沒執行（上一個還在跑），字留在輸入框
    func runBang(_ cmd: String) -> Bool {
        loadBang()
        if bangRun?.isRunning == true {
            notice(L("上一個指令還在跑"))
            return false
        }
        let rec = BangRecord(id: String(UUID().uuidString.lowercased().prefix(8)), cmd: cmd, cwd: session.directory, at: Date())
        bangRecords.append(rec)
        saveBang()
        scrollAnchor = nil
        js("wb.bangStart(\(bangJSON(bangDict(rec))))")
        let run = BangRun(id: rec.id, cmd: cmd, dir: session.directory)
        run.onChunk = { [weak self] s, e in self?.bangChunk(rec.id, s, e) }
        run.onEnd = { [weak self] code, status, secs in self?.bangEnd(rec.id, code, status, secs) }
        bangRun = run
        inputBar.bangRunning = true
        run.start()
        return true
    }

    private func bangChunk(_ id: String, _ s: String, _ isErr: Bool) {
        guard let i = bangRecords.firstIndex(where: { $0.id == id }) else { return }
        let used = bangRecords[i].segs.reduce(0) { $0 + $1.t.utf8.count }
        let streamLength = isErr ? bangRecords[i].stderr.count : bangRecords[i].stdout.count
        let attachmentWouldClip = streamLength + s.count > Bang.attachLimit
        let fullSegment = BangSeg(e: isErr, t: s)
        if let path = bangRecords[i].fullOutputPath, bangRecords[i].fullOutputSaveFailed != true {
            if !BangStore.appendFullOutput(fullSegment, to: path) { bangRecords[i].fullOutputSaveFailed = true }
        } else if bangRecords[i].fullOutputSaveFailed != true,
                  (used + s.utf8.count > Bang.maxBytes || attachmentWouldClip) {
            let allOutput = bangRecords[i].segs + [fullSegment]
            if let url = BangStore.writeFullOutput(session.claudeSession, id, segments: allOutput) {
                bangRecords[i].fullOutputPath = url.path
            } else {
                bangRecords[i].fullOutputSaveFailed = true
            }
        }
        var text = s
        if used >= Bang.maxBytes { bangRecords[i].truncated = true; return }
        if used + text.utf8.count > Bang.maxBytes {
            text = String(decoding: Array(text.utf8.prefix(Bang.maxBytes - used)), as: UTF8.self)
            bangRecords[i].truncated = true
        }
        if bangRecords[i].segs.last?.e == isErr { bangRecords[i].segs[bangRecords[i].segs.count - 1].t += text }
        else { bangRecords[i].segs.append(BangSeg(e: isErr, t: text)) }
        bangBuf.append((text, isErr))
        guard !bangFlushing else { return }
        bangFlushing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.bangFlush(id) }
    }
    private func bangFlush(_ id: String) {
        bangFlushing = false
        guard !bangBuf.isEmpty else { return }
        // 連續同一種的併成一次
        var parts: [(String, Bool)] = []
        for (t, e) in bangBuf { if let l = parts.last, l.1 == e { parts[parts.count - 1].0 += t } else { parts.append((t, e)) } }
        bangBuf = []
        for (t, e) in parts { js("wb.bangOut(\(Self.jsString(id)), \(Self.jsString(t)), \(e))") }
    }

    private func bangEnd(_ id: String, _ code: Int?, _ status: String, _ secs: Double) {
        let suppressReply = suppressBangReplyForLidInterrupt
        if suppressReply { suppressBangReplyForLidInterrupt = false }
        bangFlush(id)
        if let i = bangRecords.firstIndex(where: { $0.id == id }) {
            bangRecords[i].code = code; bangRecords[i].status = status; bangRecords[i].secs = secs
            js("wb.bangEnd(\(bangJSON(bangDict(bangRecords[i]))))")
        }
        bangRun = nil
        inputBar.bangRunning = false
        saveBang()
        inputBar.bangCount = bangRecords.filter { !$0.attached && !$0.running }.count
        if suppressReply { return }
        // 一般 Enter 與 ⌘ Enter 都走同一條 ! 指令路徑；完成後立即把尚未附上的指令結果送進目前引擎。
        // 指令卡片仍留在畫面上，訊息泡泡只說明這是剛執行的結果；Bang.attachment 會帶上命令、stdout、stderr、結束碼。
        if send(text: L("使用者剛執行了這個指令，請看結果並回覆。"), images: [], restore: false) == false {
            notice(L("指令已完成，但結果沒有送到模型；下一則訊息仍會附上這個結果。"))
        }
    }

    func stopBang() { bangRun?.stop() }

    /// 卡片上的「停止」
    private func bangStopFromCard(_ id: String) { if bangRun?.id == id { bangRun?.stop() } }

    /// ✕：這次不附上（這些結果就不再提示、也不會附給模型；卡片還在）
    func dismissBang() {
        loadBang()   // 網頁還沒回報 ready 就按 ✕ 時紀錄還沒載入：先載入再存，不然會拿空陣列蓋掉磁碟上的紀錄
        for i in bangRecords.indices where !bangRecords[i].attached && !bangRecords[i].running { bangRecords[i].attached = true; bangRecords[i].dismissed = true }
        saveBang()
        inputBar.bangCount = 0
    }

    /// 送出一般訊息時：還沒附的結果依序附在最前面（附過就標起來，只附一次）
    private func takeBangAttachment() -> (text: String, count: Int, indices: [Int])? {
        loadBang()
        let idx = bangRecords.indices.filter { !bangRecords[$0].attached && !bangRecords[$0].running }
        guard !idx.isEmpty else { return nil }
        let text = Bang.attachment(idx.map { bangRecords[$0] })
        for i in idx { bangRecords[i].attached = true }
        saveBang()
        inputBar.bangCount = bangRecords.filter { !$0.attached && !$0.running }.count
        return (text, idx.count, idx)
    }

    /// 測試用（--bang-dump）：這個聊天室的指令紀錄
    var bangDump: String {
        loadBang()
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return (try? e.encode(bangRecords)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
    /// 這個聊天室的指令紀錄（好讀紀錄用）
    var bangForTranscript: [BangRecord] { loadBang(); return bangRecords.filter { !$0.running } }

    private static func lineTime(_ s: String) -> Date? {
        guard let r = s.range(of: "\"timestamp\":\"") else { return nil }
        let rest = s[r.upperBound...]
        guard let q = rest.firstIndex(of: "\"") else { return nil }
        return bangISO.date(from: String(rest[..<q]))
    }

    /// 歷史這一頁（舊到新）裡插進時間在範圍內的指令卡片：[lo, hi)。more＝前面還有更舊的頁（這一頁最舊那則之前的卡片留給下一頁）
    private func mergeBang(_ lines: [String], records: [BangRecord], hi: Date, more: Bool) -> (lines: [String], lo: Date) {
        let firstTime = lines.lazy.compactMap { Self.lineTime($0) }.first
        let lo: Date = more ? (firstTime ?? .distantPast) : .distantPast
        let pick = records.filter { $0.at >= lo && $0.at < hi && !$0.running }.sorted { $0.at < $1.at }
        guard !pick.isEmpty else { return (lines, lo) }
        var out: [String] = []
        var j = 0
        for line in lines {
            while j < pick.count, let t = Self.lineTime(line), pick[j].at < t {
                out.append(bangJSON(["type": "wbBang", "rec": bangDict(pick[j])])); j += 1
            }
            out.append(line)
        }
        while j < pick.count { out.append(bangJSON(["type": "wbBang", "rec": bangDict(pick[j])])); j += 1 }
        return (out, lo)
    }

    /// 送出一則訊息（object：Claude 的對話編號）
    static let didSend = Notification.Name("ChatPaneDidSend")

    /// 畫面上一行系統提示（交接進度之類）
    func notice(_ s: String) {
        // 格子看不到（隱藏）或網頁不在：先記著，等使用者真的看到才算數。網頁在背景會被重建又卸載，
        // 「放上網頁」不等於「看過」（Codex 11/6：背景重建時清掉，再卸載後使用者就看不到失敗提示）
        if web == nil || window == nil {
            lastNotices.append(s)
            lastNotices = Array(lastNotices.suffix(3))
        }
        // 網頁好了才直接放；還在載入的不放（ready 時會統一重播記著的，免得同一頁出現兩次）
        if web != nil, ready { js("wb.notice(\(Self.jsString(s)))") }
        else if web != nil, window != nil, !lastNotices.contains(s) { lastNotices.append(s) }
    }

    private var pendingMigrationNotice: (text: String, onShown: () -> Void)?
    private(set) var migrationNoticeDisplayedCountForTest = 0
    var hasPendingMigrationNoticeForTest: Bool { pendingMigrationNotice != nil }

    /// 掛載一次性的舊模型遷移提示：只在該格真正進入可見視窗且網頁就緒、送出 wb.notice 後才呼叫 onShown 清除持久化標記。
    func showOneTimeMigrationNotice(_ text: String, onShown: @escaping () -> Void) {
        pendingMigrationNotice = (text, onShown)
        deliverPendingMigrationNoticeIfVisible()
    }

    /// 僅當格子位於視窗內且網頁就緒時送出並消耗一次性遷移提示；背景建格先保留，待使用者切入畫面才顯示。
    @discardableResult
    func deliverPendingMigrationNoticeIfVisible() -> Bool {
        guard window != nil, web != nil, ready, let pending = pendingMigrationNotice else { return false }
        pendingMigrationNotice = nil
        migrationNoticeDisplayedCountForTest += 1
        js("wb.notice(\(Self.jsString(pending.text)))")
        pending.onShown()
        return true
    }

    /// 僅供單元測試於無頭環境模擬網頁已就緒時驗證一次性遷移提示的可見時機與去重生命週期。
    @discardableResult
    func testDeliverPendingMigrationNoticeAssumingWebReady() -> Bool {
        guard window != nil, let pending = pendingMigrationNotice else { return false }
        pendingMigrationNotice = nil
        migrationNoticeDisplayedCountForTest += 1
        if web != nil, ready { js("wb.notice(\(Self.jsString(pending.text)))") }
        pending.onShown()
        return true
    }

    private func removePendingControl(_ id: String) {
        pendingControlLines.removeAll { line in
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            return obj["request_id"] as? String == id
        }
    }
    /// 程式幫忙送一則訊息（交接的第一則）
    @discardableResult
    func sendText(_ text: String, uuid: String? = nil, now: Bool = false, deliveryTimeout: TimeInterval? = 60, onDelivery: ((Bool) -> Void)? = nil) -> Bool {
        send(text: text, images: [], now: now, messageID: uuid, restore: false, deliveryTimeout: deliveryTimeout, onDelivery: onDelivery)
    }      // 程式代送的：被擋下不要把字塞進使用者的輸入框
    @discardableResult
    func sendAutomatedText(_ text: String, source: String, uuid: String? = nil, now: Bool = false, deliveryTimeout: TimeInterval? = 60, onDelivery: ((Bool) -> Void)? = nil) -> Bool {
        send(text: text, images: [], now: now, messageID: uuid, restore: false, deliveryTimeout: deliveryTimeout, onDelivery: onDelivery, automatedSource: source)
    }
    /// 程式幫忙送一則附圖的訊息（瀏覽器格的截圖回報）
    func sendReport(text: String, images: [(data: Data, mediaType: String)]) -> Bool { send(text: text, images: images, restore: false) }
    /// 橘色收納鈕按下去：由 Workspace 給選單（BrowserTools.swift）
    var onToolsMenu: ((NSView) -> Void)?

    // MARK: 網頁

    /// CodeLab 左欄：只有一次純點擊（同座標按下／放開、無文字選取）才通知 Swift 取回輸入焦點。
    private static let plainClickFocusScript = """
    (() => {
      if (window.__codenvPlainClickFocusInstalled) return;
      window.__codenvPlainClickFocusInstalled = true;
      let down = null;
      const interactive = 'a[href],button,input,textarea,select,option,details,summary,img,.lightbox,[contenteditable]:not([contenteditable="false"]),[role="button"],[role="link"],[role="tab"],[role="menuitem"],[role="checkbox"],[role="switch"],[aria-haspopup],.copy,.turn-copy,.path[data-path]';
      const isInteractive = (target) => target instanceof Element && !!target.closest(interactive);
      window.__codenvCodeLabFocusEnabled = true;
      document.addEventListener('mousedown', (e) => {
        if (e.button !== 0) { down = null; return; }
        down = { x: e.clientX, y: e.clientY, interactive: isInteractive(e.target) };
      }, true);
      document.addEventListener('mouseup', (e) => {
        const start = down;
        down = null;
        if (!start || e.button !== 0 || Math.hypot(start.x - e.clientX, start.y - e.clientY) > 3 ||
            start.interactive || isInteractive(e.target)) return;
        setTimeout(() => {
          const selection = window.getSelection();
          if (window.__codenvCodeLabFocusEnabled !== true || (selection && !selection.isCollapsed)) return;
          try { window.webkit.messageHandlers.wb.postMessage({ type: 'focusInputAfterPlainClick' }); } catch (_) {}
        }, 0);
      });
    })();
    """

    private static let jsIdentRegex = try? NSRegularExpression(pattern: #"^[A-Za-z_$][A-Za-z0-9_$.]*"#)

    /// 提取 JS 程式碼開頭的識別碼（最多 40 字），只取 wb.xxx 等安全識別碼；取不到就記 eval，避免洩漏內容
    private static func jsIdentifier(from code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = trimmed as NSString
        let checkLen = min(ns.length, 40)
        if let match = jsIdentRegex?.firstMatch(in: trimmed, range: NSRange(location: 0, length: checkLen)),
           match.range.length > 0 {
            return ns.substring(with: match.range)
        }
        return "eval"
    }

    private func js(_ code: String) {
        // 沒有網頁時由下次 loadHistory 從紀錄還原，不能再排隊重畫一次。
        guard let web else { return }
        guard ready else { queued.append(code); return }
        web.evaluateJavaScript(code) { _, err in
            if let err {
                let ns = err as NSError
                let fn = Self.jsIdentifier(from: code)
                NSLog("AI 工作台 JS 錯誤：\(fn)（\(ns.domain) \(ns.code)）")      // 不記程式碼本身：裡面有使用者的訊息、模型的回答
                EventLog.log("聊天畫面", "JS 執行錯誤：\(fn)（\(ns.domain) \(ns.code)）")
            }
        }
    }

    fileprivate func received(_ m: WKScriptMessage) {
        guard let web, m.webView === web else { return }
        guard let o = m.body as? [String: Any], let type = o["type"] as? String else { return }
        switch type {
        case "focusInputAfterPlainClick":
            guard codeLab != nil else { return }
            // mouseUp 事件完成後再到下一個主執行緒循環檢查前景，避免第一次啟用 App 的點擊被吞掉。
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let focused = self.focusInputAfterPlainConversationClick()
                if let completion = self.focusPlainClickProbeCompletion {
                    self.focusPlainClickProbeCompletion = nil
                    completion(focused, self.window?.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "nil")
                }
            }
        case "quotes":
            guard let items = o["items"] as? [[String: Any]] else { return }
            let previousCount = quotes.count
            let next: [MessageQuote] = items.compactMap { item in
                guard let qid = item["qid"] as? String, !qid.isEmpty,
                      let role = item["role"] as? String, ["user", "assistant"].contains(role),
                      let text = item["text"] as? String else { return nil }
                return MessageQuote(qid: qid, role: role, text: text)
            }
            setQuotes(next)
            let sourceIsUserClick = (o["source"] as? String) == "user-click"
            if Self.shouldFocusInputAfterQuoteChange(previousCount: previousCount, nextCount: next.count,
                                                     sourceIsUserClick: sourceIsUserClick, inputLocked: inputBar.isLocked) {
                focusInputAfterQuoteAdd()
            }
        case "ready":
            let docId = (o["docId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let docId, docId == webDocId { return }
            webDocId = docId
            lastWebEditingSequence = 0
            webEditing = false
            // 先把舊紀錄畫上去，再放行排隊中的東西（不然 wb.history 會把剛送出的訊息、權限卡片清掉）
            loadBang()
            loadHistory(docId: docId) { [weak self, weak web] in
                guard let self, let web, self.web === web, self.webDocId == docId else { return }
                self.ready = true
                self.readyCountForTest += 1
                self.refreshWebEditingFromPage()
                self.installPlainClickFocusScriptIfNeeded()
                let q = self.queued; self.queued = []
                q.forEach(self.js)
                self.setQuotes(self.quotes, syncWeb: true)
                self.pendingControlLines.forEach { self.js("wb.event(\($0))") }
                self.lastNotices.forEach { self.js("wb.notice(\(Self.jsString($0)))") }
                // 格子在視窗裡才算看過、清掉；背景重建的不清，等切回來（Codex 11/6）。清掉才不會每次重載都再出現（agy Opus 11/6）
                if self.window != nil { self.lastNotices.removeAll() }
                self.deliverPendingMigrationNoticeIfVisible()
                if let anchor = self.scrollAnchor {
                    self.scrollAnchor = nil
                    self.js("wb.restoreAnchor(\(anchor))")
                }
                if self.session.status != .idle { self.js("wb.setBusy(true)") }
                if let id = self.conversationID, let n = SessionActivity.shared.background[id]?.count, n > 0 { self.js("wb.setBackgroundCount(\(n))") }
                self.checkLive()
                let callbacks = self.onReadyCallbacks
                self.onReadyCallbacks.removeAll()
                callbacks.forEach { $0() }
            }
        case "scrollLog":
            // chat.js：跟到底被關掉／需要補貼的原因（查「沒有貼底」用，寫進 drop.log）
            if let t = o["text"] as? String { ChatTextView.dropLog("捲動 " + t, nil) }
        case "permission", "answer":
            guard let id = o["request_id"] as? String else { return }
            let behavior = type == "answer" ? "allow" : (o["behavior"] as? String ?? "deny")
            // 查「明明沒按卻被拒絕」用：每次回覆權限詢問都記一筆
            ChatTextView.dropLog("權限回覆：\(behavior)（\(type)）\(conversationTitleForLog)", nil)
            session.answerPermission(requestID: id, behavior: behavior, updatedInput: o["updatedInput"],
                                     updatedPermissions: o["updatedPermissions"], message: o["message"] as? String)
            removePendingControl(id)
            window?.makeFirstResponder(inputBar.textView)
        case "open":
            if var p = o["path"] as? String {
                // chat.js 已經拿掉行號；這裡再保險一次（file.swift:42、:42:7、#L42）
                p = p.replacingOccurrences(of: #"(:\d+(:\d+)?|#L\d+(-L?\d+)?)$"#, with: "", options: .regularExpression)
                let ex = (p as NSString).expandingTildeInPath
                let full = ex.hasPrefix("/") ? ex : (session.directory as NSString).appendingPathComponent(ex)
                Self.revealInFinder(URL(fileURLWithPath: full))
            }
        case "pathCheck":
            // chat.js 問「這些路徑在不在」：只有檔名、相對路徑、沒包反引號的路徑，要真的存在才做成連結
            guard let items = o["items"] as? [[String: Any]] else { return }
            let dir = session.directory
            let out: [[String: Any]] = items.compactMap { it in
                guard let key = it["key"] as? String, let p = it["path"] as? String else { return nil }
                let hit = (it["prefix"] as? Bool ?? false) ? Self.existingPrefix(p, in: dir) : (Self.pathExists(p, in: dir) ? p : nil)
                return ["key": key, "hit": hit ?? NSNull()]
            }
            if let d = try? JSONSerialization.data(withJSONObject: out), let s = String(data: d, encoding: .utf8) { js("wb.pathsChecked(\(s))") }
        case "editing":
            guard let docId = o["docId"] as? String, !docId.isEmpty,
                  let webDocId, docId == webDocId,
                  let sequence = o["sequence"] as? Int,
                  sequence > lastWebEditingSequence else { return }
            lastWebEditingSequence = sequence
            webEditing = o["on"] as? Bool ?? false
        case "sendNow":
            if let u = o["uuid"] as? String { session.sendNow(u) }
        case "loadOlder":
            loadOlder()
        case "bangStop":
            if let id = o["id"] as? String { bangStopFromCard(id) }
        case "openURL":
            // 網頁（對話內容）送來的網址：只開網頁和寄信，file:、自訂 scheme 會去開本機檔案或別的 App
            if let s = o["url"] as? String, let u = URL(string: s), ["http", "https", "mailto"].contains(u.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(u) }
        default: break
        }
    }

    /// 一次最多載入幾則（長對話的紀錄檔可能有上百 MB）
    static var historyLimit: Int { Prefs.shared.historyLimit }
    private var followOffset: UInt64 = 0
    private var followTimer: Timer?
    private var followPartial = Data()

    struct HistoryBatchResult {
        let lines: [String]
        let seenUserUUIDs: Set<String>
        let seenQueuedUUIDs: Set<String>
        let convertedLineIndices: Set<Int>
    }

    private static let userKey = Data("\"type\":\"user\"".utf8)
    private static let userKeySpaced = Data("\"type\": \"user\"".utf8)
    private static let assistantKey = Data("\"type\":\"assistant\"".utf8)
    private static let assistantKeySpaced = Data("\"type\": \"assistant\"".utf8)
    private static let queuedCommandKey = Data("\"queued_command\"".utf8)

    /// 這行是使用者／Claude 的訊息嗎（先用位元組粗篩，含中途吸收的 queued_command 使用者訊息）
    private static func isMessage(_ raw: Data.SubSequence) -> Bool {
        isMessageBytes(raw)
    }

    /// 紀錄檔（~/.claude/projects/*.jsonl）是不可信資料（沙盒內的 Claude 寫得進去）：拼進 JS 前先解析成 JSON 物件、再重新編碼，
    /// 不是合法 JSON 物件的行丟掉；重新編碼後的字串才嵌進 wb.history(...)，原始行裡夾帶的東西進不了 JS
    static func safeHistoryLine(_ line: String, annotateReplyTime: Bool = false, now: Date = Date()) -> String? {
        guard let d = line.data(using: .utf8), var o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
        if annotateReplyTime {
            o = ReplyTimeFormat.annotateRecord(o, now: now)
        }
        guard let out = try? JSONSerialization.data(withJSONObject: o), let r = String(data: out, encoding: .utf8) else { return nil }
        return r
    }

    private static func normalizedUUID(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }

    /// 判斷並轉換「Claude 工作中吸收的使用者 queued_command 附件」為標準 type: "user" 紀錄。
    /// 只接受 type == "attachment"、attachment.type == "queued_command"、commandMode == "prompt"、無 origin 且 prompt 非空；
    /// task-notification 與 origin.kind == "peer" 等一律回傳 nil，不顯示成使用者泡泡。
    static func normalizeQueuedCommandAttachment(_ obj: [String: Any]) -> (record: [String: Any], uuids: Set<String>)? {
        guard obj["type"] as? String == "attachment",
              obj["isSidechain"] as? Bool != true,
              obj["isMeta"] as? Bool != true,
              let att = obj["attachment"] as? [String: Any],
              att["type"] as? String == "queued_command",
              att["commandMode"] as? String == "prompt" else { return nil }

        // 有 origin（例如 origin.kind == "peer" 的跨聊天室訊息）不當成使用者泡泡
        if let origin = att["origin"], !(origin is NSNull) { return nil }
        if let origin = obj["origin"], !(origin is NSNull) { return nil }

        let content: Any
        if let text = att["prompt"] as? String {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            content = text
        } else if let blocks = att["prompt"] as? [[String: Any]] {
            let hasContent = blocks.contains { block in
                switch block["type"] as? String {
                case "text":
                    return !((block["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                case "image":
                    return block["source"] is [String: Any]
                default:
                    return false
                }
            }
            guard hasContent else { return nil }
            content = blocks
        } else {
            return nil
        }

        let sourceUUID = normalizedUUID(att["source_uuid"])
            ?? normalizedUUID(att["sourceUuid"])
            ?? normalizedUUID(obj["source_uuid"])
            ?? normalizedUUID(obj["sourceUuid"])
        let topUUID = normalizedUUID(obj["uuid"])
        let canonicalUUID = sourceUUID ?? topUUID
        let uuids = Set([sourceUUID, topUUID].compactMap { $0 })

        var record: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": content],
        ]
        if let canonicalUUID { record["uuid"] = canonicalUUID }
        if let ts = obj["timestamp"] as? String, !ts.isEmpty { record["timestamp"] = ts }
        if let cwd = obj["cwd"] as? String, !cwd.isEmpty { record["cwd"] = cwd }
        return (record, uuids)
    }

    /// 判斷這筆 type: "user" 紀錄是否會實際顯示成使用者泡泡，若是則回傳可供去重比對的 UUID 集合。
    private static func visibleUserUUIDs(in obj: [String: Any]) -> Set<String> {
        guard obj["type"] as? String == "user",
              obj["isMeta"] as? Bool != true,
              obj["isSidechain"] as? Bool != true,
              obj["isVisibleInTranscriptOnly"] as? Bool != true,
              obj["isCompactSummary"] as? Bool != true else { return [] }
        if let parent = obj["parent_tool_use_id"], !(parent is NSNull) { return [] }
        guard let msg = obj["message"] as? [String: Any], let content = msg["content"] else { return [] }
        if let text = content as? String {
            if text.isEmpty { return [] }
        } else if let blocks = content as? [[String: Any]] {
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return [] }
            let hasVisible = blocks.contains { b in
                (b["type"] as? String == "text" && !((b["text"] as? String)?.isEmpty ?? true))
                    || (b["type"] as? String == "image" && b["source"] != nil)
            }
            if !hasVisible { return [] }
        } else {
            return []
        }
        return Set([
            normalizedUUID(obj["uuid"]),
            normalizedUUID(obj["source_uuid"]),
            normalizedUUID(obj["sourceUuid"]),
        ].compactMap { $0 })
    }

    static func isMessageBytes(_ raw: Data.SubSequence) -> Bool {
        guard raw.count > 20 else { return false }
        if raw.range(of: userKey) != nil || raw.range(of: assistantKey) != nil ||
           raw.range(of: userKeySpaced) != nil || raw.range(of: assistantKeySpaced) != nil {
            return true
        }
        guard raw.range(of: queuedCommandKey) != nil,
              let obj = (try? JSONSerialization.jsonObject(with: Data(raw))) as? [String: Any] else { return false }
        return normalizeQueuedCommandAttachment(obj) != nil
    }

    /// 歷史批次前處理：驗證 JSON、將符合條件的 queued_command 轉成 type: "user"，並與同批／既有 type: "user" 以 source_uuid／uuid 去重。
    static func prepareHistoryLines(
        _ rawLines: [String],
        existingUserUUIDs: Set<String> = [],
        existingQueuedUUIDs: Set<String> = []
    ) -> HistoryBatchResult {
        var parsed: [[String: Any]] = []
        parsed.reserveCapacity(rawLines.count)
        for line in rawLines {
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            parsed.append(obj)
        }

        // 第一輪先收齊這批裡所有會顯示的 type: "user" UUID，避免 attachment 排在 user 前面時重複顯示。
        var knownUserUUIDs = existingUserUUIDs
        for obj in parsed where obj["type"] as? String == "user" {
            knownUserUUIDs.formUnion(visibleUserUUIDs(in: obj))
        }

        var outLines: [String] = []
        outLines.reserveCapacity(parsed.count)
        var convertedIndices = Set<Int>()
        var seenUserUUIDs = knownUserUUIDs
        var seenQueuedUUIDs = existingQueuedUUIDs

        for obj in parsed {
            let type = obj["type"] as? String
            if type == "attachment" {
                guard let (record, uuids) = normalizeQueuedCommandAttachment(obj) else { continue }
                if !uuids.isEmpty, (!uuids.isDisjoint(with: knownUserUUIDs) || !uuids.isDisjoint(with: seenQueuedUUIDs)) {
                    continue
                }
                guard let encoded = try? JSONSerialization.data(withJSONObject: record),
                      let encodedStr = String(data: encoded, encoding: .utf8) else { continue }
                convertedIndices.insert(outLines.count)
                outLines.append(encodedStr)
                seenQueuedUUIDs.formUnion(uuids)
                seenUserUUIDs.formUnion(uuids)
                continue
            }
            if type == "user" {
                let uIDs = visibleUserUUIDs(in: obj)
                // 跨頁時若較新頁已由 queued_command 顯示過同一則訊息，較舊頁的回送 user 行不再重複顯示。
                if !uIDs.isEmpty, !uIDs.isDisjoint(with: existingQueuedUUIDs) {
                    continue
                }
                seenUserUUIDs.formUnion(uIDs)
            }
            guard let encoded = try? JSONSerialization.data(withJSONObject: obj),
                  let encodedStr = String(data: encoded, encoding: .utf8) else { continue }
            outLines.append(encodedStr)
        }
        return HistoryBatchResult(
            lines: outLines,
            seenUserUUIDs: seenUserUUIDs,
            seenQueuedUUIDs: seenQueuedUUIDs,
            convertedLineIndices: convertedIndices
        )
    }

    /// 給純邏輯測試與 --dump-history-records 使用：走與 loadHistory／loadOlder 相同的讀取與去重管線。
    static func dumpHistoryRecordsForTest(url: URL, limit: Int = 400, paged: Bool = false) -> [String: Any] {
        func summarize(_ line: String, fromQueued: Bool) -> [String: Any]? {
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            let type = obj["type"] as? String ?? ""
            let uuid = normalizedUUID(obj["uuid"]) ?? ""
            let timestamp = obj["timestamp"] as? String ?? ""
            var text = ""
            var imageCount = 0
            var imageMediaTypes: [String] = []
            if let msg = obj["message"] as? [String: Any], let content = msg["content"] {
                if let s = content as? String {
                    text = s
                } else if let blocks = content as? [[String: Any]] {
                    var texts: [String] = []
                    for b in blocks {
                        switch b["type"] as? String {
                        case "text":
                            if let t = b["text"] as? String { texts.append(t) }
                        case "image":
                            imageCount += 1
                            let mt = (b["source"] as? [String: Any])?["media_type"] as? String ?? ""
                            imageMediaTypes.append(mt)
                        default: break
                        }
                    }
                    text = texts.joined(separator: "\n")
                }
            }
            return [
                "type": type,
                "uuid": uuid,
                "timestamp": timestamp,
                "text": text,
                "imageCount": imageCount,
                "imageMediaTypes": imageMediaTypes,
                "fromQueuedCommand": fromQueued,
                "raw": obj,
            ]
        }

        let reader = ChainReader([(url, "Claude")])
        let safeLimit = max(1, limit)
        var seenUserUUIDs = Set<String>()
        var seenQueuedUUIDs = Set<String>()
        var allSummaries: [[String: Any]] = []
        var pages: [[String: Any]] = []
        var pageIndex = 0
        var hasMore = false

        repeat {
            let taken = reader.take(safeLimit, where: Self.isMessageBytes)
            hasMore = reader.hasMore
            let prepared = Self.prepareHistoryLines(taken, existingUserUUIDs: seenUserUUIDs, existingQueuedUUIDs: seenQueuedUUIDs)
            seenUserUUIDs = prepared.seenUserUUIDs
            seenQueuedUUIDs = prepared.seenQueuedUUIDs

            var pageSummaries: [[String: Any]] = []
            var pageUUIDs: [String] = []
            for (idx, line) in prepared.lines.enumerated() {
                guard let safe = Self.safeHistoryLine(line),
                      let item = summarize(safe, fromQueued: prepared.convertedLineIndices.contains(idx)) else { continue }
                pageSummaries.append(item)
                if let u = item["uuid"] as? String, !u.isEmpty { pageUUIDs.append(u) }
            }
            if paged {
                // loadOlder 往前讀的較舊頁會插在前面，維持整份紀錄舊到新順序。
                allSummaries = pageSummaries + allSummaries
                pages.append([
                    "pageIndex": pageIndex,
                    "count": pageSummaries.count,
                    "hasMore": hasMore,
                    "uuids": pageUUIDs,
                ])
                pageIndex += 1
            } else {
                allSummaries = pageSummaries
                break
            }
        } while hasMore

        var payload: [String: Any] = [
            "count": allSummaries.count,
            "hasMore": hasMore,
            "records": allSummaries,
            "seenUserUUIDs": seenUserUUIDs.sorted(),
            "seenQueuedUUIDs": seenQueuedUUIDs.sorted(),
        ]
        if paged { payload["pages"] = pages }
        return payload
    }

    /// 從紀錄檔尾巴往前讀：第一次讀最後 400 則，往上捲再接著往前讀 300 則（長對話幾百 MB，不整份掃）
    private var older: ChainReader?
    private let olderQueue = DispatchQueue(label: "AI 工作台 載入紀錄")
    private var historySeenUserUUIDs = Set<String>()
    private var historySeenQueuedUUIDs = Set<String>()

    private func loadHistory(docId: String?, _ done: @escaping () -> Void) {
        guard let web else { done(); return }
        let reader = ChainReader(session.allTranscripts)
        followOffset = reader.size
        followPartial = Data()
        historySeenUserUUIDs.removeAll()
        historySeenQueuedUUIDs.removeAll()
        let bangs = bangRecords
        guard reader.hasMore || !bangs.isEmpty else { done(); return }
        older = reader
        let debug = ProcessInfo.processInfo.environment["AI_WORKBENCH_DEBUG"] != nil
        olderQueue.async { [weak self, weak web] in
            let t0 = Date()
            let taken = reader.take(Self.historyLimit, where: Self.isMessageBytes)
            let more = reader.hasMore
            let prepared = Self.prepareHistoryLines(taken)
            let merged = self?.mergeBang(prepared.lines, records: bangs, hi: .distantFuture, more: more) ?? (lines: prepared.lines, lo: Date.distantPast)
            let now = Date()
            let lines = merged.lines.compactMap { Self.safeHistoryLine($0, annotateReplyTime: true, now: now) }
            let code = lines.isEmpty ? nil : "wb.history([" + lines.joined(separator: ",") + "])"
            let tPick = Date()
            DispatchQueue.main.async {
                guard let self, let web, self.web === web, self.webDocId == docId else { return }
                self.bangFloor = merged.lo
                self.followOffset = reader.size
                self.historySeenUserUUIDs = prepared.seenUserUUIDs
                self.historySeenQueuedUUIDs = prepared.seenQueuedUUIDs
                if let code {
                    self.sentAny = true
                    web.evaluateJavaScript(code) { [weak self, weak web] _, err in
                        guard let self, let web, self.web === web, self.webDocId == docId else { return }
                        if let err {
                            let ns = err as NSError
                            NSLog("AI 工作台 載入紀錄失敗：\(err.localizedDescription)")
                            EventLog.log(L("聊天畫面"), L("載入紀錄失敗（\(ns.domain) \(ns.code)）"))
                        }
                        if more { self.js("wb.moreAbove()") }
                        if debug { FileHandle.standardError.write(Data(String(format: "載入紀錄 %.0f MB：挑訊息 %.2fs、畫面 %.2fs\n", Double(reader.size) / 1e6, tPick.timeIntervalSince(t0), Date().timeIntervalSince(tPick)).utf8)) }
                        done()
                    }
                } else {
                    done()
                }
            }
        }
    }

    /// 畫面捲到頂端附近要更早的
    private func loadOlder() {
        guard let reader = older else { js("wb.noMoreAbove()"); return }
        let bangs = bangRecords, hi = bangFloor
        let existingUser = historySeenUserUUIDs, existingQueued = historySeenQueuedUUIDs
        olderQueue.async { [weak self] in
            let taken = reader.take(300, where: Self.isMessageBytes)
            let more = reader.hasMore
            let prepared = Self.prepareHistoryLines(taken, existingUserUUIDs: existingUser, existingQueuedUUIDs: existingQueued)
            let merged = self?.mergeBang(prepared.lines, records: bangs, hi: hi, more: more) ?? (lines: prepared.lines, lo: Date.distantPast)
            let now = Date()
            let lines = merged.lines.compactMap { Self.safeHistoryLine($0, annotateReplyTime: true, now: now) }
            let code = lines.isEmpty ? "wb.noMoreAbove()" : "wb.historyPrepend([" + lines.joined(separator: ",") + "], \(more))"
            DispatchQueue.main.async {
                guard let self, self.older === reader else { return }
                self.bangFloor = merged.lo
                self.historySeenUserUUIDs.formUnion(prepared.seenUserUUIDs)
                self.historySeenQueuedUUIDs.formUnion(prepared.seenQueuedUUIDs)
                self.js(code)
            }
        }
    }

    // MARK: 同步顯示：這段對話還開在 iTerm／tmux 裡

    /// 最後一次收到自己（工作台這邊的 Claude）的東西：紀錄檔在這之後被改，才算別人改的
    /// 也存起來：重開 App、關掉再開這格時，自己剛寫的紀錄檔不要被當成別人在用
    private lazy var lastOwnActivity: Date = Self.ownActivity(session.claudeSession)
    private var lastOwnSaved = Date.distantPast
    private func markOwnActivity(final: Bool = false) {
        lastOwnActivity = Date()
        guard final || Date().timeIntervalSince(lastOwnSaved) > 5 else { return }
        lastOwnSaved = Date()
        var all = appDefaults.dictionary(forKey: "ownActivity") as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        all = all.filter { now - $0.value < 3600 }   // 只留一小時內的
        all[session.claudeSession.uuidString] = now
        appDefaults.set(all, forKey: "ownActivity")
    }
    private static func ownActivity(_ id: UUID) -> Date {
        guard let t = (appDefaults.dictionary(forKey: "ownActivity") as? [String: Double])?[id.uuidString] else { return .distantPast }
        return Date(timeIntervalSince1970: t)
    }

    /// 紀錄裡用的「這是哪一格」
    var conversationTitleForLog: String { conversationID.map { "［\($0.uuidString.prefix(8))］" } ?? "" }

    func liveElsewhere() -> LiveSession? {
        if let l = ClaudeSessions.live()[session.claudeSession], l.pid != session.pid { return l }
        // 登記檔查不到，但紀錄檔最近 3 分鐘被別的程式改過（例如那邊正在重新啟動）：保守一點，也當成還在別處進行
        // 只看「訊息」的時間：claude 結束時會在尾巴補寫幾行記帳資料，那不算有人在用
        if let url = session.transcriptURL,
           let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           Date().timeIntervalSince(m) < 180,
           let last = Self.lastMessageDate(url), Date().timeIntervalSince(last) < 180, last.timeIntervalSince(lastOwnActivity) > 5 {
            return LiveSession(pid: 0, tmux: "", kind: "recent")
        }
        return nil
    }

    /// 紀錄檔最後一則使用者／Claude 訊息的時間（只讀尾巴 512 KB）
    private static func lastMessageDate(_ url: URL) -> Date? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 512_000 ? size - 512_000 : 0)
        guard let tail = try? h.readToEnd() else { return nil }
        let key = Data("\"timestamp\":\"".utf8)
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for raw in tail.split(separator: 0x0a).reversed() where isMessageBytes(raw) {
            guard let r = raw.range(of: key) else { continue }
            let rest = raw[r.upperBound...]
            guard let q = rest.firstIndex(of: 0x22), let s = String(data: rest[..<q], encoding: .utf8) else { continue }
            if let d = iso.date(from: s) { return d }
        }
        return nil
    }

    private func checkLive() {
        // 這格自己的 claude 已經在跑（例如打開 App 時自動接回）：紀錄檔剛被寫過是自己寫的，不算在別處
        guard !session.isRunning, let l = liveElsewhere() else { return }
        let whereText = l.kind == "recent" ? L("別處（紀錄檔剛剛還在更新）") : (l.tmux.isEmpty ? L("另一個終端機") : L("tmux（\(l.tmux)）"))
        inputBar.setLocked(L("這段對話正在\(whereText)裡進行，這裡同步顯示。在那邊結束後就能在這裡接著聊；也可以複製一份在這裡繼續（那邊不受影響）。"),
                           button: L("在這裡接手（複製一份）")) { [weak self] in self?.takeOver() }
        followTimer?.invalidate()
        var tick = 0
        followTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.session.isRunning { self.stopFollowing(); return }   // 這格自己接上了
            self.pullNewLines()
            tick += 1
            // 別處停下來（登記檔查不到、紀錄檔 2 分鐘沒動）才解鎖
            if tick % 3 == 0, self.liveElsewhere() == nil, self.quietFor(120) {
                self.stopFollowing()
                self.notice(L("那邊的對話已經結束，可以在這裡接著聊了。"))
            }
        }
    }

    private func quietFor(_ seconds: TimeInterval) -> Bool {
        guard let url = session.transcriptURL,
              let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return true }
        return Date().timeIntervalSince(m) >= seconds
    }

    /// 紀錄檔新長出來的部分接到畫面後面
    private func pullNewLines() {
        guard let url = session.transcriptURL, let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        if end < followOffset { followOffset = 0; followPartial = Data() }
        guard end > followOffset else { return }
        try? h.seek(toOffset: followOffset)
        let chunk = followPartial + ((try? h.readToEnd()) ?? Data())
        followOffset = (try? h.offset()) ?? end      // 讀到哪就記到哪（seekToEnd 之後檔案又長了，不能記舊的檔尾，不然下次會再讀一次）
        // 最後一行可能還沒寫完：留到下次
        if let last = chunk.lastIndex(of: 0x0a) {
            followPartial = chunk[(last + 1)...]
            let rawLines = chunk[..<last].split(separator: 0x0a).compactMap { raw -> String? in
                guard Self.isMessage(raw) else { return nil }
                return String(data: raw, encoding: .utf8)
            }
            let prepared = Self.prepareHistoryLines(
                rawLines,
                existingUserUUIDs: historySeenUserUUIDs,
                existingQueuedUUIDs: historySeenQueuedUUIDs
            )
            historySeenUserUUIDs.formUnion(prepared.seenUserUUIDs)
            historySeenQueuedUUIDs.formUnion(prepared.seenQueuedUUIDs)
            let now = Date()
            let lines = prepared.lines.compactMap { Self.safeHistoryLine($0, annotateReplyTime: true, now: now) }
            if !lines.isEmpty { js("wb.historyAppend([" + lines.joined(separator: ",") + "])") }
        } else {
            followPartial = chunk
        }
    }

    /// 網頁裡正在打字（選擇題的「其他」欄位之類）：這時候按 / 不要搶走
    private(set) var webEditing = false
    /// 目前已載入聊天文件代號；換頁或卸載期間為 nil，丟棄舊頁延遲回報。
    private var webDocId: String?
    private var lastWebEditingSequence = 0

    /// 換頁、卸載或 WebContent 終止時清掉文件代號、序號與網頁編輯狀態，避免舊頁延遲回報或與從 0 開始的序號錯亂。
    private func resetWebDocumentState() {
        webDocId = nil
        lastWebEditingSequence = 0
        webEditing = false
    }

    func clearWebEditing() {
        webEditing = false
        web?.evaluateJavaScript("window.__codenvResetEditing && window.__codenvResetEditing()")
    }

    /// 選回聊天室後以頁面當下的焦點重新同步；避免 Swift 清除快取後 JS 的去重旗標仍停在 on。
    func refreshWebEditingFromPage() {
        guard ready else { return }
        web?.evaluateJavaScript("window.__codenvResetEditing && window.__codenvResetEditing()")
    }

    /// 闔隔離探針使用，正式呼叫端不可改變第一回應者。
    func makeWebFirstResponderForSlashProbe() -> Bool {
        guard CommandLine.arguments.contains("--state-dir"), let web, let window else { return false }
        return window.makeFirstResponder(web)
    }

    /// 在這格裡點了輸入框以外（對話內容）：輸入框失效。點在輸入框、縮圖、按鈕、/ 選單上不算
    /// 每次點擊加一：點了對話內容又馬上點回輸入框時，前一次排好的「把焦點交給網頁」要作廢
    private(set) var clickGeneration = 0
    /// 探針只在隔離視窗收結果；正式執行時為 nil。
    var focusPlainClickProbeCompletion: ((Bool, String) -> Void)?
    func clickedInside(_ e: NSEvent) {
        clickGeneration += 1
        let gen = clickGeneration
        if let lab = codeLab, !lab.isHidden, lab.bounds.contains(lab.convert(e.locationInWindow, from: nil)) { return }
        let inBar = inputBar.bounds.contains(inputBar.convert(e.locationInWindow, from: nil))
        let inMenu = !inputBar.slash.isHidden && inputBar.slash.bounds.contains(inputBar.slash.convert(e.locationInWindow, from: nil))
        guard !inBar, !inMenu else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.clickGeneration == gen, let web = self.web, let w = self.window, w.firstResponder === self.inputBar.textView else { return }
            w.makeFirstResponder(web)
        }
    }

    /// CodeLab 左側紀錄區的純點擊：完成點擊判斷後沿用聊天輸入框的既有焦點路徑。
    @discardableResult
    func focusInputAfterPlainConversationClick() -> Bool {
        guard codeLab != nil, !inputBar.isLocked, let w = window,
              Self.allowPlainClickFocus(NSApp.isActive, w.isKeyWindow) else { return false }
        clickGeneration += 1      // 取消 clickedInside 排定的「把焦點交回對話網頁」
        return focusInput()
    }

    @discardableResult
    private func focusInputAfterQuoteAdd() -> Bool {
        guard !inputBar.isLocked, let w = window,
              Self.allowPlainClickFocus(NSApp.isActive, w.isKeyWindow) else { return false }
        clickGeneration += 1
        return focusInput()
    }

    private func installPlainClickFocusScriptIfNeeded() {
        guard codeLab != nil, ready, let web else { return }
        web.evaluateJavaScript(Self.plainClickFocusScript)
    }

    /// 游標放進輸入框（鎖住時不動）
    @discardableResult
    func focusInput() -> Bool {
        guard !inputBar.isLocked, let w = window else { return false }
        if w.firstResponder !== inputBar.textView { w.makeFirstResponder(inputBar.textView) }
        return true
    }

    /// 自己的 claude 開起來了：如果先前以為「在別處進行」而鎖住輸入框，解開
    func ownSessionStarted() {
        guard followTimer != nil, session.isRunning else { return }
        stopFollowing()
    }

    private func stopFollowing() {
        followTimer?.invalidate()
        followTimer = nil
        inputBar.setLocked(nil)
        // 解鎖是計時器／自動接回觸發的，不是使用者點的：只有焦點本來就在這格（或沒人拿著）才放回輸入框，
        // 不然使用者正在別格打字，游標會被搶過來
        guard let w = window else { return }
        let r = w.firstResponder
        if r == nil || r === w || (r as? NSView)?.isDescendant(of: self) == true { w.makeFirstResponder(inputBar.textView) }
    }

    /// 複製一份在這裡繼續：下一則訊息用 --fork-session 開新的對話編號
    private func takeOver() {
        pullNewLines()
        session.forkFrom = session.claudeSession
        stopFollowing()
        notice(L("已經準備好在這裡接手：送出下一則訊息時會複製一份新的對話，原本那段在那邊照常進行。"))
    }

    /// 對話裡點檔案路徑：一律在 Finder 裡把那個檔案選起來，不用預設 App 打開。
    /// 資料夾直接在 Finder 打開（看裡面有什麼）；檔案不存在就打開最近一層存在的資料夾
    static func revealInFinder(_ url: URL) {
        let t = finderTarget(url)
        if t.select { NSWorkspace.shared.activateFileViewerSelecting([t.url]) } else { NSWorkspace.shared.open(t.url) }
    }
    /// 路徑在不在（去掉 :行號、#L行號；~ 換成家目錄；相對路徑接在工作目錄後面）
    static func pathExists(_ p: String, in dir: String) -> Bool {
        var p = p.replacingOccurrences(of: #"(:\d+(:\d+)?|#L\d+(-L?\d+)?)$"#, with: "", options: .regularExpression)
        if p.hasPrefix("./") { p.removeFirst(2) }
        let ex = (p as NSString).expandingTildeInPath
        guard !ex.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: ex.hasPrefix("/") ? ex : (dir as NSString).appendingPathComponent(ex))
    }
    /// 一般文字裡的路徑候選（後面可能黏著中文或標點）：從尾巴一個字一個字縮，回傳最長的存在前綴。
    /// 剩下的字要是「斷得乾淨」的地方（中文、標點），不然 ~/Desktop/打錯.md 會變成只連到 ~/Desktop
    static func existingPrefix(_ cand: String, in dir: String) -> String? {
        let cand = String(cand.prefix(400))
        var t = cand
        while t.count > 2 {
            let rest = cand.dropFirst(t.count)
            // 剩下的字開頭是英數、_-/，或「. 後面接英數」（~/foo 存在但 ~/foo.md 不存在）都算沒斷乾淨
            let pathy = { (c: Character?) in c.map { $0.isASCII && ($0.isLetter || $0.isNumber || "_-/".contains($0)) } ?? false }
            let clean = rest.isEmpty || (!t.hasSuffix("/") && !pathy(rest.first) && !(rest.first == "." && pathy(rest.dropFirst().first)))
            if clean, pathExists(t, in: dir) { return t }
            t.removeLast()
        }
        return nil
    }
    /// Finder 要怎麼顯示：(要打開或選起來的位置, true＝選起來 / false＝打開資料夾)
    static func finderTarget(_ url: URL) -> (url: URL, select: Bool) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            // .app 這類套件也是資料夾，但要選起來，不要打開（打開 Finder 會直接執行 App）
            return isDir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: url.path) ? (url, false) : (url, true)
        }
        var dir = url.deletingLastPathComponent()
        while dir.path != "/", !fm.fileExists(atPath: dir.path) { dir = dir.deletingLastPathComponent() }
        return (dir, false)
    }

    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // 頁面裡點到外面的連結：交給瀏覽器，不在這格裡打開
        if a.navigationType == .linkActivated, let u = a.request.url {
            if u.isFileURL { Self.revealInFinder(u) } else { NSWorkspace.shared.open(u) }   // 網址用預設瀏覽器
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }

    /// 右鍵「壓縮這段對話」：送 /compact（Claude 把前面的內容濃縮成摘要；原本的紀錄檔還在）
    func compact() {
        send(text: "/compact", images: [], restore: false)
    }

    /// 測試用：把聊天網頁拍成 PNG（背景視窗 screencapture 拍不到網頁內容，WebKit 自己的快照拍得到）
    func snapshotWeb(to path: String) {
        whenWebReady { [weak self] in
            self?.web?.takeSnapshot(with: nil) { img, _ in
                guard let img, let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
    }

    /// 測試用：在畫面裡跑一段 JS，結果當字串回來
    func evaluate(_ code: String, _ done: @escaping (String) -> Void) {
        whenWebReady { [weak self] in
            self?.web?.evaluateJavaScript(code) { r, e in done(r.map { "\($0)" } ?? L("錯誤：\(e?.localizedDescription ?? "?")")) }
        }
    }

    private func whenWebReady(_ action: @escaping () -> Void) {
        unloadingWeb = false
        ensureWeb()
        if ready { action() } else { onReadyCallbacks.append(action) }
    }

    /// NSFont 的粗細換成 CSS 的 font-weight（更紗黑體 SemiBold → 600）
    static func cssWeight(_ f: NSFont) -> Int {
        let w = (f.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat ?? 0
        switch w {
        case ..<(-0.5): return 200
        case ..<(-0.2): return 300
        case ..<0.1: return 400
        case ..<0.25: return 500
        case ..<0.45: return 600
        case ..<0.6: return 700
        default: return 800
        }
    }

    static func jsString(_ s: String) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: d, as: UTF8.self).dropFirst().dropLast())
    }
}

extension NSColor {
    var hex: String {
        guard let c = usingColorSpace(.sRGB) else { return "#000000" }
        return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}

/// 從檔案尾巴往前一段一段讀行，可以接著讀（記住讀到哪）
/// 換過模型的對話：各家的紀錄檔接起來往前讀（目前這家在最後面），兩份中間插一則「以下換成 …」的分隔線（wbDivider）
/// 各家紀錄沒有共同的時間，只能整份接：來回換過好幾次的，同一家的幾段會併在一起
final class ChainReader {
    private var parts: [(reader: BackwardReader, name: String)]
    /// 目前這家紀錄檔讀到哪（同步顯示從這裡接著讀）
    let size: UInt64

    init(_ files: [(url: URL, name: String)]) {
        // 目前這家的檔可能還沒有（剛換模型、還沒聊）
        let current = files.first.flatMap { BackwardReader(url: $0.url) }
        parts = (current.map { [($0, files[0].name)] } ?? []) + files.dropFirst().compactMap { f in BackwardReader(url: f.url).map { ($0, f.name) } }
        size = current?.size ?? 0
    }

    var hasMore: Bool { parts.contains { $0.reader.hasMore } }

    /// 往前再拿 n 行，回傳時是舊到新
    func take(_ n: Int, where ok: (Data.SubSequence) -> Bool) -> [String] {
        var out: [String] = []
        while out.count < n, let p = parts.first {
            out = p.reader.take(n - out.count, where: ok) + out
            guard !p.reader.hasMore else { break }
            parts.removeFirst()
            if !parts.isEmpty, let d = try? JSONSerialization.data(withJSONObject: ["type": "wbDivider", "text": "以下換成 \(p.name)"]),
               let s = String(data: d, encoding: .utf8) { out.insert(s, at: 0) }
        }
        return out
    }
}

final class BackwardReader {
    let size: UInt64
    private let handle: FileHandle
    private var pos: UInt64
    private var tail = Data()           // 上一塊開頭那行還沒讀完整的部分
    private var pending: [Data] = []    // 已經切好、還沒交出去的行（新到舊）
    private let chunk: UInt64 = 8 * 1024 * 1024

    init?(url: URL) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        handle = h
        var end = (try? h.seekToEnd()) ?? 0
        // 最後一行可能還在寫（別處正在進行）：只讀到最後一個換行，剩下的交給同步顯示接著讀
        if end > 0 {
            let look = min(end, 4 * 1024 * 1024)
            try? h.seek(toOffset: end - look)
            if let tail = try? h.read(upToCount: Int(look)), let nl = tail.lastIndex(of: 0x0a) {
                end = end - look + UInt64(tail.distance(from: tail.startIndex, to: nl)) + 1
            }
        }
        size = end
        pos = end
    }
    deinit { try? handle.close() }

    var hasMore: Bool { pos > 0 || !tail.isEmpty || !pending.isEmpty }

    /// 往前再拿 n 行符合條件的，回傳時是舊到新
    func take(_ n: Int, where ok: (Data.SubSequence) -> Bool) -> [String] {
        var out: [Data] = []
        while out.count < n {
            if pending.isEmpty {
                if pos == 0 {
                    if !tail.isEmpty { pending = [tail]; tail = Data() } else { break }
                } else {
                    let len = min(chunk, pos)
                    pos -= len
                    try? handle.seek(toOffset: pos)
                    var buf = (try? handle.read(upToCount: Int(len))) ?? Data()
                    buf.append(tail)
                    var start = buf.startIndex
                    if pos > 0, buf.firstIndex(of: 0x0a) == nil { tail = buf; continue }      // 整塊都在同一行裡（超長一行）：整塊留著繼續往前讀，不能當成完整的一行
                    if pos > 0, let nl = buf.firstIndex(of: 0x0a) { tail = Data(buf[buf.startIndex..<nl]); start = buf.index(after: nl) } else { tail = Data() }
                    pending = buf[start...].split(separator: 0x0a).reversed().map { Data($0) }
                    continue
                }
            }
            let line = pending.removeFirst()
            if ok(line[...]) { out.append(line) }
        }
        return out.reversed().compactMap { String(data: $0, encoding: .utf8) }
    }
}
