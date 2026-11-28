import AppKit
import Combine
import CryptoKit
import WebKit

// 程式碼學習專區：聊天格右邊的「程式碼區」。上面 Monaco 寫程式（Resources/codelab/editor.html），下面執行結果（RunPanel，可以輸入）。
// 沿用舊 codenv 的習慣：⌘ S 存檔、F9 存檔＋檢查（錯的地方畫紅線、訊息寫「第 N 行」）、F10 存檔＋編譯執行，執行檔放 bin/。
// 左邊的 Claude 看得到這裡：送出訊息時附一行「正在看哪個檔案第幾行、選了什麼、最後一次執行結果在哪」（contextLine）。
// 四種版面（Mode，⌘ , 設預設、工具列臨時換）：執行結果放下面、F10 整塊換成執行畫面、F10 跳出執行視窗、不用 AI（左程式碼右結果）。
// 執行完按任意鍵回到程式碼（換畫面、視窗的版面會收起來）；按著 ⌘ ⌥ ⌃ 的不算，才能先複製結果。

extension Store {
    static let codeLabGroupName = "程式碼學習專區"
    /// 這段對話要不要開程式碼區：在「程式碼學習專區」這一組
    func wantsCodeLab(_ c: Conversation) -> Bool {
        guard let g = groupOf(c) else { return false }
        return group(g)?.name == Store.codeLabGroupName
    }
    /// 側欄最下面放「程式碼學習專區」這一組（只建一次；使用者自己刪掉就不再建）
    func ensureCodeLabGroup() {
        let key = "codeLabGroupCreated"
        guard !appDefaults.bool(forKey: key), !groups.isEmpty else { return }
        appDefaults.set(true, forKey: key)
        guard !groups.contains(where: { $0.name == Store.codeLabGroupName }) else { return }
        addGroup(named: Store.codeLabGroupName)
    }
}

extension MainWindowController {
    /// 練習的程式放這裡（另選過資料夾就用選的，否則用 Edition.practiceFolder）
    static var codeLabFolder: String { CodeLabSetup.practiceFolder.path }

    /// 「新的練習」：準備好資料夾與範例檔、在程式碼學習專區開新聊天室（草稿：一句都沒聊就自動刪），第一次進來順便在背景檢查開發工具
    func newCodeLabConversation() {
        CodeLabSetup.preparePracticeFolder(from: window) { [weak self] folder in
            guard let self, let path = folder else { return }
            if !self.store.groups.contains(where: { $0.name == Store.codeLabGroupName }) { self.store.addGroup(named: Store.codeLabGroupName) }
            guard let g = self.store.groups.first(where: { $0.name == Store.codeLabGroupName }) else { return }
            CodeLabSetup.seedExamplesIfEmpty(in: path)
            let pid = self.store.projects.first(where: { $0.path == path })?.id ?? self.store.addProject(path: path).id
            let c = self.store.createConversation(in: pid, draft: true)
            self.store.move(c.id, toGroup: g.id)
            self.store.rename(c.id, to: "練習", byUser: false)
            self.store.show(c.id)
            CodeLabSetup.checkToolchainOnFirstEntry(from: self.window)
        }
    }
}

private final class CodeLabHandler: NSObject, WKScriptMessageHandler {
    weak var target: CodeLabView?
    init(_ t: CodeLabView) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { target?.received(m) }
}

final class CodeLabView: NSView, WKNavigationDelegate, NSSplitViewDelegate, NSWindowDelegate, NSMenuDelegate {
    enum Mode: Int, CaseIterable {
        case below = 1, swap, popup, noAI
        var title: String { [L("上下分"), L("F10 換畫面"), L("F10 開視窗"), L("不用 AI")][rawValue - 1] }
        var detail: String { detail(aiOnRight: Prefs.shared.codeLabAIOnRight) }
        func detail(aiOnRight: Bool) -> String {
            if aiOnRight {
                return [
                    L("左上程式碼、左下執行結果，右邊 AI"),
                    L("左邊程式碼、右邊 AI；F10 整塊換成執行畫面，跑完按任意鍵回來"),
                    L("左邊程式碼、右邊 AI；F10 跳出執行視窗，跑完按任意鍵關掉"),
                    L("不用 AI：左邊程式碼、右邊執行結果"),
                ][rawValue - 1]
            }
            return [
                L("左邊 AI，右上程式碼、右下執行結果"),
                L("左邊 AI，右邊程式碼；F10 整塊換成執行畫面，跑完按任意鍵回來"),
                L("左邊 AI，右邊程式碼；F10 跳出執行視窗，跑完按任意鍵關掉"),
                L("不用 AI：左邊程式碼、右邊執行結果"),
            ][rawValue - 1]
        }
    }
    let directory: String
    private let fileKey: String
    private let web: WKWebView
    let runPanel: RunPanel
    private let split = NSSplitView()
    private let fileBar = CodeLabFileBarView(frame: .zero)
    private let fileBarDivider = CodeLabFileBarDivider(frame: .zero)
    private let dragRefOverlay = CodeLabDragRefOverlayView(frame: .zero)
    private lazy var dragRefController = CodeLabDragRefController(
        directory: directory,
        overlay: dragRefOverlay,
        hasCurrentFile: { [weak self] in self?.file != nil },
        isShowingRun: { [weak self] in self?.showingRun ?? false },
        isAppActive: { CodeLabView.isAppForegroundForDragRefFocus() },
        isFocusInsideHost: { [weak self] in self?.isFocusInsideCodeLabView() ?? false },
        openRefAtPath: { [weak self] path in self?.openRefFile(path, persist: true) ?? false },
        focusEditor: { [weak self] in self?.focusEditor() },
        onInvalidWorkspacePath: { [weak self] in self?.setStatus(RefError.notFound.message) },
        onDragFinished: { [weak self] in self?.restoreFileBarSelectionAfterDragRef() }
    )
    private var resignActiveSink: AnyCancellable?
    private var fileBarUserCollapsed: Bool
    private var fileBarUserWidth: CGFloat?
    private var fileBarAutoCollapsed = false
    private var fileBarEffectiveCollapsed = false
    private var fileBarLastThreshold: CGFloat = 0
    private var fileBarScanTruncated = false
    private var fileBarScanCapExceeded = false
    private var fileBarScanLimit = CodeLabFileBarModel.defaultMaxFiles
    private var knownFileRelativePaths: Set<String> = []
    private var activeReusableScan: CodeLabFileScanResult?
    private var fileScanCount = 0
    private let bar = NSView()
    private let filePopup = NSPopUpButton()
    private let checkButton = NSButton()
    private let runButton = NSButton()
    private let backButton = NSButton()     // F10 換畫面：執行畫面蓋著時，提供可見的按鈕切回程式碼
    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let inputPopup = NSPopUpButton(frame: .zero, pullsDown: true)   // 下拉式：按鈕上顯示短標題，選單裡是完整說明
    private let moreButton = NSButton()    // 「⋯」：視窗太窄時收不下的放這裡
    private let moreMenu = NSMenu()
    private var scaleSink: AnyCancellable?
    private var fontSink: AnyCancellable?
    private var moreKey = ""
    private var inputFullTitle = L("輸入資料：打字")
    private var inputUsingFile = false
    // MARK: 對照打字狀態
    private let refKey: String
    private let lastRefKey: String
    private let refPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private var refFullTitle = L("對照範例")
    private(set) var refFile: String?
    private(set) var refFromClipboard = false
    private var lastRefClipboardText: String?
    var refActive: Bool { refFile != nil || refFromClipboard }
    private var activeSink: AnyCancellable?
    private var lastRefExistenceCheck: TimeInterval = 0
    /// 測試：snap= 動作把圖寫到這裡（--codelab-snap-path 給）
    var snapPath: String { CommandLine.arguments.firstIndex(of: "--codelab-snap-path").flatMap { $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil } ?? "/tmp/codelab-snap.png" }
    /// 工具列目前收到第幾級（測試用）：0 全部（圖示＋文字）、1 收文字留圖示、2 版面進 ⋯、3 輸入資料與對照範例也進 ⋯
    private(set) var barLevel = 0
    private let askButton = NSButton()
    /// 「問 AI」按下去：把整理好的訊息交給旁邊的聊天室放進輸入框；回傳 false＝沒有聊天室可放
    var onAskAI: ((String) -> Bool)?
    /// 最近一次失敗（執行不是 0、或檢查有錯誤）
    private var problem: (what: String, text: String)? {
        didSet { updateAskButton() }
    }
    /// 目前開啟的檔案是否剛以代碼 0 執行完（讓答案算錯時也能按「問 AI」）
    private var hasCleanRun = false {
        didSet { if hasCleanRun != oldValue { updateAskButton() } }
    }
    /// 最近一次執行拿來當 stdin 的檔（nil＝自己打字）；問 AI 的訊息會寫進去
    private(set) var lastInput: String?
    private let status = NSTextField(labelWithString: "")
    private(set) var file: String? {
        didSet {
            if file != oldValue { updateAskButton() }
            if file == nil { dragRefController.handleCurrentFileChanged(false) }
        }
    }
    private var ready = false
    private var cursorLine = 1
    private var selection = "" {
        didSet { if selection != oldValue { updateAskButton() } }
    }
    private var dirty = false {
        didSet { if dirty != oldValue { updateDirtyIndicator() } }
    }
    private var diskBaseline: String?
    private var editorToken = UUID().uuidString
    /// 測試用唯讀存取（--codelab layoutb）：確認切換設定時未重建編輯器／未重開檔。
    var editorTokenForTest: String { editorToken }
    private struct RecoveryCopy: Codable {
        let path: String
        let text: String
        let savedAt: Date
        let diskModificationDate: Date?
        let diskSize: UInt64?
        // 保留原本的比對基準：還原後也要能偵測旁邊 AI 在當掉前後改過檔案。
        let baseline: String?
    }
    private var pendingRecovery: RecoveryCopy?
    private var reloadingWebProcess = false
    private var reloadedExternalChange = false
    static var conflictAnswer: String? = {
        let args = CommandLine.arguments
        guard args.contains("--state-dir"), let i = args.firstIndex(of: "--codelab-conflict-answer"),
              i + 1 < args.count, ["load", "keep", "cancel"].contains(args[i + 1]) else { return nil }
        return args[i + 1]
    }()
    private var isSwitchingFile = false
    /// 換檔存檔途中（isSwitchingFile）要求關閉的：等換檔做完再照新的狀態跑一次 saveForClose
    private var afterSwitch: [() -> Void] = []
    /// 關掉格子時：程式還在跑就不收（收掉會殺程式）；有沒存的修改先存再收（saveForClose）
    var isProgramRunning: Bool { runPanel.isRunning }
    /// 換檔途中也算：舊檔還在存，dirty 可能已經被新檔的 open 清掉，不能當成「沒東西要存」
    var hasUnsaved: Bool { dirty || isSwitchingFile }

    private var lastCanAskAI = false
    private var canAskAI: Bool {
        guard file != nil else { return false }
        if problem != nil || hasCleanRun { return true }
        return !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private func updateAskButton() {
        let canAsk = canAskAI
        moreKey = ""
        if canAsk != lastCanAskAI {
            lastCanAskAI = canAsk
            needsLayout = true
        }
        if barLevel < 3 {
            let hide = !canAsk
            if askButton.isHidden != hide {
                askButton.isHidden = hide
                needsLayout = true
            }
        } else if !askButton.isHidden {
            askButton.isHidden = true
        }
    }

    /// 解析 cl.text() 回傳的 { path, text }
    private static func unpackText(_ r: Any?) -> (path: String, text: String)? {
        guard let d = r as? [String: Any], let p = d["path"] as? String, let t = d["text"] as? String else { return nil }
        return (p, t)
    }

    /// 關掉格子、要收掉之前：改過的先存。done(true)＝沒改過、還沒開檔、或存好了，可以收；done(false)＝存不了（唯讀檔、編輯器還沒好），留著
    /// interactive：false＝背景自動收（沒人在看），遇到檔案被別處改過的衝突不跳視窗，直接不存、格子留著
    func saveForClose(interactive: Bool = true, _ done: @escaping (Bool) -> Void) {
        // 正在換檔（saveIfDirty 還在等 cl.text()）：這時讀編輯器可能讀到新檔，dirty 也可能已被新檔的 open 清成 false，
        // 照當下狀態判斷會讓舊檔沒存的修改跟著格子一起丟掉。排到換檔之後：換檔存好了就照新檔的狀態判斷，換檔失敗就留在舊檔再存一次
        if isSwitchingFile {
            afterSwitch.append { [weak self] in
                guard let self else { return done(true) }
                self.saveForClose(interactive: interactive, done)
            }
            return
        }
        // 還在問要不要還原：編輯器是唯讀、內容就是磁碟檔，不用存；副本留著下次開檔再問。
        // 不放行的話 Big5 檔（開檔就算改過）會因 save() 擋住而關不掉格子（agy Flash 11/6 審查）
        if pendingRecovery != nil { return done(true) }
        guard dirty, let target = file else { return done(true) }
        guard ready else { return done(false) }
        let token = editorToken
        web.evaluateJavaScript("cl.text()") { [weak self] r, _ in
            guard let self, let u = Self.unpackText(r) else { return done(false) }
            if self.editorToken != token { return self.saveForClose(interactive: interactive, done) }
            if u.path != target {
                // 等回呼的期間換了檔（file 變了）：照現在開著的檔和 dirty 重來一次。
                // file 沒變卻對不上＝編輯器狀態不明，寧可先不關，也不要憑 dirty 放行而丟掉修改
                if self.file != target { return self.saveForClose(interactive: interactive, done) }
                self.setStatus(L("讀不到編輯器裡的內容，先不關掉（修改還沒存）"))
                return done(false)
            }
            let previous = self.interactiveSave
            self.interactiveSave = interactive
            defer { self.interactiveSave = previous }
            done(self.save(u.text, from: u.path, to: target))
        }
    }
    /// 目前這次存檔能不能跳衝突視窗（saveForClose(interactive: false) 時為 false）
    private var interactiveSave = true
    private var showingConflict = false
    private var splitPlaced = false
    private var theme: Theme
    private(set) var mode: Mode
    /// 版面換了（不用 AI 的版面要 ChatPane 把聊天收起來）
    var onModeChange: (() -> Void)?
    private var showingRun = false {    // F10 換畫面：執行畫面正蓋在程式碼上
        didSet {
            if showingRun != oldValue {
                moreKey = ""
                needsLayout = true
                if showingRun { dragRefController.handleShowingRunChanged(true) }
            }
        }
    }
    private var runWindow: NSWindow?    // F10 開視窗
    private var keyMonitor: Any?        // 執行完等「任意鍵」
    private var prefsSink: AnyCancellable?
    /// 測試用：執行完（finished 做完）通知
    var onRunFinished: ((Int32) -> Void)?

    static var folder: URL {
        if let u = Bundle.main.resourceURL?.appendingPathComponent("codelab"), FileManager.default.fileExists(atPath: u.appendingPathComponent("editor.html").path) { return u }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/codelab")
    }

    /// directory：程式放哪（這段對話的資料夾）；key：記住上次打開哪個檔（每段對話一個）
    init(directory: String, key: String, theme: Theme) {
        self.directory = directory
        self.fileKey = "codelab.file." + key
        self.refKey = Self.refPersistenceKey(prefix: "codelab.ref.", chatKey: key)
        self.lastRefKey = Self.refPersistenceKey(prefix: "codelab.lastRef.", chatKey: key)
        self.theme = theme
        self.fileBarUserCollapsed = CodeLabFileBarPrefs.readCollapsed()
        self.fileBarUserWidth = CodeLabFileBarPrefs.readWidth()
        mode = Mode(rawValue: Prefs.shared.codeLabLayout) ?? .below
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        web = WKWebView(frame: .zero, configuration: config)
        runPanel = RunPanel(theme: theme)
        super.init(frame: .zero)
        wantsLayer = true
        focusDiag = CodeLabFocusDiag(lab: self, web: web)
        config.userContentController.add(CodeLabHandler(self), name: "codelab")
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        web.loadFileURL(Self.folder.appendingPathComponent("editor.html"), allowingReadAccessTo: Self.folder)

        // 工具列：檔案下拉（含新檔案）、▶ 執行 F10（唯一實心綠／執行中變紅 ■ 停止）、✓ 檢查 F9、輸入資料、⇆ 對照範例、問 AI、最右 ⧉ 版面（或 ⋯）
        filePopup.bezelStyle = .inline
        filePopup.autoenablesItems = false
        filePopup.target = self
        filePopup.action = #selector(pickFile)
        filePopup.menu?.delegate = self
        filePopup.toolTip = L("切換檔案或建立新檔案")
        filePopup.setAccessibilityIdentifier("codelab.file")
        bar.addSubview(filePopup)

        runButton.isBordered = false
        runButton.setButtonType(.momentaryChange)
        (runButton.cell as? NSButtonCell)?.highlightsBy = .contentsCellMask
        runButton.target = self
        runButton.setAccessibilityIdentifier("codelab.run")
        bar.addSubview(runButton)

        for (b, title, sym, sel, tip, aid) in [(checkButton, L("檢查 F9"), "checkmark.circle", #selector(check), L("存檔並檢查有沒有打錯（F9）"), "codelab.check"),
                                               (backButton, L("返回程式碼"), "chevron.backward", #selector(backToCode), L("收起執行畫面，回到程式碼編輯器"), "codelab.back"),
                                               (askButton, L("問 AI"), "questionmark.bubble", #selector(askAI), L("把目前的錯誤、執行結果或選取的程式碼整理進聊天框（看過、改過再送出）"), "codelab.ask")] {
            b.title = title
            b.image = Self.symbolImage(sym, size: 12.5 * sc, description: title)
            b.imagePosition = .imageLeading
            b.bezelStyle = .inline
            b.target = self
            b.action = sel
            b.toolTip = tip
            b.setAccessibilityIdentifier(aid)
            bar.addSubview(b)
        }
        backButton.isHidden = true
        askButton.isHidden = true

        inputPopup.bezelStyle = .inline
        inputPopup.imagePosition = .imageLeading
        inputPopup.toolTip = L("執行時的輸入：用檔案當輸入（<檔名>.in 或 input.txt，在程式旁邊），或自己在執行結果裡打字")
        inputPopup.menu?.delegate = self
        inputPopup.setAccessibilityIdentifier("codelab.input")
        bar.addSubview(inputPopup)

        refPopup.bezelStyle = .inline
        refPopup.imagePosition = .imageLeading
        refPopup.toolTip = L("對照打字：左邊顯示唯讀範本、右邊照著打並即時標出差異")
        refPopup.menu?.delegate = self
        refPopup.setAccessibilityIdentifier("codelab.ref")
        bar.addSubview(refPopup)

        modePopup.bezelStyle = .inline
        modePopup.imagePosition = .imageLeading
        modePopup.menu?.delegate = self
        modePopup.setAccessibilityIdentifier("codelab.mode")
        bar.addSubview(modePopup)

        moreButton.bezelStyle = .inline
        moreButton.image = Self.symbolImage("ellipsis.circle", size: 12.5 * sc, description: L("更多"))
        moreButton.imagePosition = .imageOnly
        moreButton.target = self
        moreButton.action = #selector(showMore)
        moreButton.isHidden = true
        moreButton.toolTip = L("更多")
        moreButton.setAccessibilityIdentifier("codelab.more")
        bar.addSubview(moreButton)
        moreMenu.delegate = self
        moreMenu.autoenablesItems = false
        // 狀態文字自己一行（在工具列下面），完整顯示；太長時滑鼠停上去看全文
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        addSubview(status)
        applyBarFonts()
        scaleSink = UIScale.shared.$factor.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.applyBarFonts(); self?.needsLayout = true
        }
        fontSink = Prefs.shared.$interfaceFont.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.applyBarFonts(); self?.needsLayout = true
        }
        addSubview(bar)

        fileBar.onSelectFile = { [weak self] rel in
            self?.switchToFile(relativePath: rel, focusAfter: true)
        }
        fileBar.onToggleCollapse = { [weak self] in
            self?.userToggleFileBar()
        }
        fileBar.onRefresh = { [weak self] in
            self?.refreshFileBarByUser()
        }
        fileBar.onDragBegan = { [weak self] rel in
            self?.beginDragRef(relativePath: rel)
        }
        fileBar.onDragEnded = { [weak self] _ in
            self?.endDragRef()
        }
        fileBarDivider.onDrag = { [weak self] winX in
            guard let self else { return }
            let localX = self.convert(NSPoint(x: winX, y: 0), from: nil).x
            self.userResizeFileBar(to: localX)
        }
        addSubview(fileBar)
        addSubview(fileBarDivider)

        split.isVertical = false
        split.dividerStyle = .thin
        split.delegate = self
        addSubview(split)
        addSubview(dragRefOverlay)
        _ = dragRefController
        arrange()
        runPanel.onFinish = { [weak self] code in self?.finished(code) }
        // ⌘ , 改了預設版面：每個練習跟著換
        prefsSink = Prefs.shared.$codeLabLayout.dropFirst().receive(on: RunLoop.main).sink { [weak self] v in
            if let m = Mode(rawValue: v) { self?.setMode(m) }
        }
        reloadFiles()
        refreshInput()
        refreshRefMenu()
        refreshModeMenu()
        applyRunButtonStyle(iconOnly: false)
        applyRefPopupStyle()
        setupRefObservers()
        setupDragRefObservers()
    }

    /// 診斷：聊天輸入框與編輯器同時有游標（CodeLabFocusDiag.swift）
    private(set) var focusDiag: CodeLabFocusDiag?

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if runPanel.isRunning { runPanel.stop() }
        // 解除主視窗對子視窗的強引用，避免刪除對話後 RunPanel 與背景程式留在記憶體裡殺不掉
        if let w = runWindow {
            w.delegate = nil
            w.parent?.removeChildWindow(w)
            w.orderOut(nil)
        }
        runPanel.removeFromSuperview()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            handleWillLeaveWindowForDragRef()
            // 切到別的對話分頁或收起格子時，把浮在主視窗上的執行視窗一起收起來
            stopWaiting()
            closeRunWindow(focus: false)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusDiag?.attach(to: window)   // 雙游標診斷（CodeLabFocusDiag.swift）
        if window != nil {
            checkRefStillExists()   // 對照範本檔是否被刪
            reloadFiles()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme(theme)
    }

    // MARK: 版面

    func setMode(_ m: Mode) {
        guard m != mode else { return }
        mode = m
        arrange()
        onModeChange?()
        window?.makeFirstResponder(web)
        js("cl.focus()")
    }

    private func refreshModeMenu() {
        moreKey = ""
        modePopup.removeAllItems()
        let iconOnly = barLevel >= 1
        modePopup.addItem(withTitle: iconOnly ? "" : L("版面"))
        modePopup.item(at: 0)?.image = Self.symbolImage("square.on.square", size: 12.5 * sc, description: L("版面"))
        modePopup.imagePosition = iconOnly ? .imageOnly : .imageLeading
        for md in Mode.allCases {
            let item = NSMenuItem(title: md.title, action: #selector(pickModeItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = md.rawValue
            item.toolTip = md.detail
            item.state = md == mode ? .on : .off
            modePopup.menu?.addItem(item)
        }
        modePopup.menu?.font = barFont
        modePopup.toolTip = L("版面：\(mode.title)") + "\n" + L("版面（預設在 ⌘ , 的「對話」頁改）")
    }

    /// 照版面把程式碼、執行結果排進分隔視圖：上下分＝上下、不用 AI＝左右、另外兩種只有程式碼（執行時才拿出來）
    private func arrange() {
        refreshModeMenu()
        for v in split.arrangedSubviews { split.removeArrangedSubview(v); v.removeFromSuperview() }
        runPanel.removeFromSuperview()
        closeRunWindow(focus: false)
        showingRun = false
        stopWaiting()
        split.isVertical = mode == .noAI
        split.addArrangedSubview(web)
        if mode == .below || mode == .noAI {
            split.addArrangedSubview(runPanel)
            // 視窗變大變小：多出來的空間給程式碼，執行結果那塊盡量維持
            split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
            split.setHoldingPriority(.defaultLow + 10, forSubviewAt: 1)
        }
        splitPlaced = false
        needsLayout = true
    }

    /// 執行畫面拿出來：換畫面＝蓋在程式碼上、開視窗＝跳出一個 codenv 的視窗
    private func showRun() {
        switch mode {
        case .swap:
            showingRun = true
            addSubview(runPanel)
            runPanel.frame = split.frame
        case .popup:
            openRunWindow()
        default:
            break
        }
    }

    private func openRunWindow() {
        let w = runWindow ?? {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.isRestorable = false
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.minSize = NSSize(width: 320, height: 200)
            w.contentView = NSView()
            runWindow = w
            return w
        }()
        w.title = L("執行：") + ((file as NSString?)?.lastPathComponent ?? "")
        runPanel.frame = w.contentView!.bounds
        runPanel.autoresizingMask = [.width, .height]
        w.contentView!.addSubview(runPanel)
        if let parent = window, w.parent == nil {
            // 擺在主視窗正中間；當子視窗跟著主視窗（不會跑到後面去）
            let f = parent.frame
            w.setFrameOrigin(NSPoint(x: f.midX - w.frame.width / 2, y: f.midY - w.frame.height / 2))
            parent.addChildWindow(w, ordered: .above)
        }
        w.makeKeyAndOrderFront(nil)
    }

    private func closeRunWindow(focus: Bool) {
        guard let w = runWindow, w.isVisible || w.parent != nil else { return }
        w.parent?.removeChildWindow(w)
        w.orderOut(nil)
        runPanel.removeFromSuperview()
        runPanel.autoresizingMask = []
        if focus { window?.makeKeyAndOrderFront(nil) }
    }

    /// 按執行視窗的紅色叉叉：還在跑就停掉
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if runPanel.isRunning { runPanel.stop(); updateRunButton() }
        dismissRun(rerun: false)
        return false
    }

    private func applyRunButtonStyle(iconOnly: Bool) {
        let running = runPanel.isRunning
        let fullTitle = running ? L("停止") : L("執行 F10")
        let sym = running ? "stop.fill" : "play.fill"
        runButton.image = Self.symbolImage(sym, size: 12.5 * sc, weight: .semibold, description: fullTitle)
        runButton.imagePosition = iconOnly ? .imageOnly : .imageLeading
        runButton.action = running ? #selector(stopRun) : #selector(run)
        runButton.toolTip = running ? L("停掉正在執行的程式") : L("存檔、編譯並執行，結果在下面（F10）")
        runButton.contentTintColor = .white
        let displayTitle = iconOnly ? "" : fullTitle
        runButton.attributedTitle = NSAttributedString(
            string: displayTitle,
            attributes: [.font: barFont, .foregroundColor: NSColor.white]
        )
        runButton.wantsLayer = true
        runButton.layer?.cornerRadius = (6 * min(sc, 1.35)).rounded()
        runButton.layer?.masksToBounds = true
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let bg: NSColor = running
            ? (dark ? NSColor(srgbRed: 0.82, green: 0.22, blue: 0.22, alpha: 1) : NSColor(srgbRed: 0.84, green: 0.20, blue: 0.18, alpha: 1))
            : (dark ? NSColor(srgbRed: 0.14, green: 0.56, blue: 0.27, alpha: 1) : NSColor(srgbRed: 0.12, green: 0.56, blue: 0.26, alpha: 1))
        runButton.layer?.backgroundColor = bg.cgColor
    }

    private func applyRefPopupStyle() {
        refPopup.wantsLayer = true
        refPopup.layer?.cornerRadius = (6 * min(sc, 1.35)).rounded()
        refPopup.layer?.masksToBounds = true
        if refActive {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                refPopup.layer?.borderWidth = 1.5
                refPopup.layer?.borderColor = NSColor.controlAccentColor.cgColor
                refPopup.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
            }
        } else {
            refPopup.layer?.borderWidth = 0
            refPopup.layer?.borderColor = nil
            refPopup.layer?.backgroundColor = nil
        }
    }

    private func updateRunButton() {
        applyRunButtonStyle(iconOnly: barLevel >= 1)
        needsLayout = true
    }

    @objc private func stopRun() {
        runPanel.stop()
        updateRunButton()
    }

    @objc private func backToCode() {
        dismissRun(rerun: false)
    }

    // MARK: 執行完等任意鍵

    private func sendMarkers(_ diags: [CodeDiagnostic]) {
        let list = diags.map { ["line": $0.line, "column": $0.column, "severity": $0.severity, "message": $0.message] as [String: Any] }
        if let d = try? JSONSerialization.data(withJSONObject: list), let s = String(data: d, encoding: .utf8) {
            js("cl.markers(\(s))")
        }
    }

    private func finished(_ code: Int32) {
        updateRunButton()
        // 用 RunPanel 記住的目標檔案讀紀錄；只有在它仍是目前開著的檔時才畫紅線與更新問 AI 狀態，避免切檔後污染新檔
        let ranFile = runPanel.currentFile
        let isCurrent = (ranFile != nil && ranFile == self.file)
        if runPanel.stoppedForOutputLimit {
            if isCurrent { hasCleanRun = false }
            // 10 MB 是保護硬碟的上限，不代表程式一定寫錯：可能是無限迴圈，也可能本來就要印很多，所以不下「無限迴圈」的結論
            runPanel.terminal.feed(text: "\r\n\u{1b}[31m" + L("—— 輸出超過 10 MB，為了避免塞爆硬碟先停下來 ——") + "\u{1b}[0m\r\n")
            setStatus(L("已停止：輸出超過 10 MB，為了避免塞爆硬碟先停下來；如果是正常的大量輸出，請改成寫檔或減少輸出"))
            if let ranFile {
                let tail = Self.logTail(CodeRunner.lastRunLog(for: ranFile))
                if isCurrent {
                    problem = (L("執行時輸出超過 10 MB，被自動停下來（可能是無限迴圈，也可能只是輸出太多）"), tail)
                }
            }
        } else if runPanel.stoppedByUser {
            if isCurrent {
                hasCleanRun = false
                problem = nil
            }
            setStatus(L("已停止"))
        } else if code == 0 {
            if isCurrent {
                hasCleanRun = true
                problem = nil
            }
            setStatus(L("執行完（代碼 0）"))
        } else {
            if isCurrent { hasCleanRun = false }
            let logText = ranFile.map { Self.readLogTail(CodeRunner.lastRunLog(for: $0)) ?? "" } ?? ""
            if let explain = CodeRunner.describeExit(code: code, log: logText) {
                var statusLine = explain
                if code == 86, let ranFile {
                    // 代碼 86 有兩種：「檔名:行:字: runtime error:」（除以 0、越界）和 sanitizer 抓到的 SEGV（例如寫進空指標），紅線的來源不同
                    let fault = CodeRunner.isSanitizerMemoryFault(logText)
                    let rts = fault ? CodeRunner.parseMemoryFault(logText, file: ranFile) : CodeRunner.parseRuntimeErrors(logText, file: ranFile)
                    if !rts.isEmpty {
                        if isCurrent { sendMarkers(rts) }
                        statusLine = explain + " — " + rts[0].message
                    } else if fault {
                        statusLine = explain + CodeRunner.memoryFaultHint(logText)   // 找不到行號（stack 沒有「檔名:行」）：不畫紅線，至少把空指標的提示講出來
                    }
                }
                setStatus(statusLine)
                if isCurrent, ranFile != nil { problem = (L("執行時失敗了（\(explain)）"), Self.tail(logText)) }
            } else {
                setStatus(L("執行結束（代碼 \(code)）"))
                if isCurrent, let ranFile { markCompileErrors(for: ranFile) }
                if isCurrent, ranFile != nil { problem = (L("執行時失敗了（結束代碼 \(code)）"), Self.tail(logText)) }
            }
        }
        let runVisible = mode == .below || mode == .noAI || (mode == .swap && showingRun) || (mode == .popup && runWindow?.isVisible == true)
        if runVisible {
            runPanel.terminal.feed(text: "\r\n\u{1b}[2m" + L("按任意鍵回到程式碼（⌘ C 可以先複製）") + "\u{1b}[0m")
        }
        runPanel.terminal.needsDisplay = true   // 搬過家的終端機（換畫面、開視窗）不一定自己重畫
        // 執行區仍顯示時才提示並等待按鍵；上下分、不用 AI 返回時保留結果。
        // waitForKey 只攔執行區的按鍵，焦點已在編輯器或聊天時不吃鍵、不搶焦點
        if runVisible { waitForKey() }
        onRunFinished?(code)
    }

    /// 編譯失敗（或 Python 語法錯）：跟 F9 一樣在程式碼上畫紅線；若語法檢查通過（只是程式自己 return 非 0），就不蓋掉狀態列
    private func markCompileErrors(for targetFile: String) {
        CodeRunner.check(file: targetFile) { [weak self] status, diags, msg in
            guard let self, self.file == targetFile, status == .failed else { return }
            if !diags.isEmpty { self.sendMarkers(diags) }
            let errors = diags.filter { $0.severity == "error" }.count
            let first = msg.split(separator: "\n").map(String.init).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if errors > 0 {
                self.setStatus(L("編譯失敗：\(errors) 個錯誤（程式碼上畫了紅線）") + (first.map { "：" + $0 } ?? ""))
            } else if let first {
                self.setStatus(L("編譯失敗：") + first)
            }
        }
    }

    /// 游標在執行結果裡時，下一個沒按著 ⌘ ⌥ ⌃ 的鍵＝回到程式碼（F10＝回去再跑一次）
    private func waitForKey() {
        stopWaiting()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, let w = e.window else { return e }
            let inRun = w === self.runWindow || (w === self.window && w.firstResponder === self.runPanel.terminal)
            guard inRun, e.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return e }
            self.dismissRun(rerun: e.keyCode == 109)   // 109＝F10
            return nil
        }
    }

    private func stopWaiting() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    enum FocusMoveAction: Equatable {
        case none
        case focusEditor
        case focusRun
        case focusChatInput
        case focusFiles
    }

    /// ⌃ A 方向鍵在聊天、檔案欄、編輯器與執行結果間的焦點移動決策（純邏輯，依 AI 在左／右自動調整水平方向）。
    static func resolveFocusMove(
        dx: Int,
        dy: Int,
        inCodeLab: Bool,
        inChat: Bool,
        inRun: Bool,
        runShown: Bool,
        splitIsVertical: Bool,
        chatShown: Bool,
        aiOnRight: Bool,
        inFiles: Bool = false,
        filesShown: Bool = false
    ) -> FocusMoveAction {
        let toCodeDX = aiOnRight ? -1 : 1
        let toChatDX = -toCodeDX
        if !inCodeLab {
            guard chatShown, inChat, (toCodeDX > 0 ? dx > 0 : dx < 0) else { return .none }
            return .focusEditor
        }
        if inFiles {
            if dx > 0 { return .focusEditor }
            if dx < 0, chatShown, toChatDX < 0 { return .focusChatInput }
            return .none
        }
        if runShown, !inRun, splitIsVertical ? dx > 0 : dy > 0 { return .focusRun }
        if runShown, inRun, splitIsVertical ? dx < 0 : dy < 0 { return .focusEditor }
        if chatShown, (toChatDX > 0 ? dx > 0 : dx < 0) { return .focusChatInput }
        if !inRun, filesShown, dx < 0 { return .focusFiles }
        return .none
    }

    /// ⌃ A 方向鍵在聊天和程式碼區之間移動：依 AI 在右／左決定進入與離開程式碼區的水平方向；
    /// 檔案欄在最左：焦點在檔案欄按 → 先進編輯器（不跳過編輯器）；編輯器和執行結果之間照版面（上下分是上下、不用 AI 是左右）。回傳 false＝這個方向出了這一格，交給外面切到隔壁格
    func moveFocus(dx: Int, dy: Int, chat: ChatPane) -> Bool {
        guard let w = window, let v = w.firstResponder as? NSView else { return false }
        let inCodeLab = v.isDescendant(of: self)
        let inFiles = inCodeLab && (v === fileBar || v.isDescendant(of: fileBar))
        let filesShown = !fileBarEffectiveCollapsed && !fileBar.isHidden && fileBar.frame.width > 0
        let action = Self.resolveFocusMove(
            dx: dx,
            dy: dy,
            inCodeLab: inCodeLab,
            inChat: v.isDescendant(of: chat),
            inRun: inCodeLab && v.isDescendant(of: runPanel),
            runShown: runPanel.superview === split,
            splitIsVertical: split.isVertical,
            chatShown: mode != .noAI,
            aiOnRight: Prefs.shared.codeLabAIOnRight,
            inFiles: inFiles,
            filesShown: filesShown
        )
        switch action {
        case .none: return false
        case .focusEditor: focusEditor(); return true
        case .focusRun: w.makeFirstResponder(runPanel.terminal); return true
        case .focusChatInput: return chat.focusInput()
        case .focusFiles: return fileBar.focusOutlineView()
        }
    }

    func focusEditor() {
        window?.makeFirstResponder(web)
        js("cl.focus()")
    }

    /// 游標回到程式碼；換畫面、開視窗收起執行畫面，上下分、不用 AI 保留結果
    private func dismissRun(rerun: Bool) {
        stopWaiting()
        if mode == .swap || mode == .popup {
            if showingRun { showingRun = false; runPanel.removeFromSuperview() }
            closeRunWindow(focus: true)
        }
        focusEditor()
        if rerun { run() }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: 工具列字型與排版純邏輯（可單測，寬度門檻隨字型與 UIScale 動態計算）

    enum ToolbarControlID: Hashable, CaseIterable {
        case file, run, check, back, input, ref, ask, mode, more
    }

    struct ToolbarLayoutInput {
        var availableWidth: CGFloat
        var scale: CGFloat
        var font: NSFont
        var runTitle: String
        var checkTitle: String
        var backTitle: String
        var askTitle: String
        var inputTitle: String
        var refTitle: String
        var modeTitle: String
        var showBack: Bool
        var showAsk: Bool
        /// AppKit 實際量測到的最小寬度下限（選填）
        var minControlWidths: [ToolbarControlID: CGFloat] = [:]
    }

    struct ToolbarLayoutItem: Equatable {
        let id: ToolbarControlID
        let frame: NSRect
        let iconOnly: Bool
    }

    struct ToolbarLayoutResult: Equatable {
        /// 0 全部（圖示＋文字）、1 收文字留圖示、2 版面進 ⋯、3 輸入資料與對照範例也進 ⋯
        let barLevel: Int
        let iconOnly: Bool
        let barHeight: CGFloat
        let controlHeight: CGFloat
        let items: [ToolbarLayoutItem]

        func item(_ id: ToolbarControlID) -> ToolbarLayoutItem? {
            items.first { $0.id == id }
        }
    }

    struct ToolbarReportControl: Codable, Equatable {
        let id: String
        let hidden: Bool
        let title: String
        let frame: [String: Double]
    }

    struct ToolbarReportRunState: Codable, Equatable {
        let running: Bool
        let title: String
        let fullTitle: String
        let solidColor: String
        let layerBackgroundColor: String

        init(running: Bool, title: String, fullTitle: String, solidColor: String, layerBackgroundColor: String = "") {
            self.running = running
            self.title = title
            self.fullTitle = fullTitle
            self.solidColor = solidColor
            self.layerBackgroundColor = layerBackgroundColor
        }
    }

    struct ToolbarReportMenuItem: Codable, Equatable {
        let title: String
        let checked: Bool
        let items: [ToolbarReportMenuItem]?
    }

    struct ToolbarReport: Codable, Equatable {
        let width: Double
        let scale: Double
        let font: String
        let barLevel: Int
        let iconOnly: Bool
        let runState: ToolbarReportRunState
        let refBorderActive: Bool
        let hasOverlap: Bool
        let hasOverflow: Bool
        let rightmostId: String
        let controls: [ToolbarReportControl]
        let filePopupItems: [String]
        let moreMenuItems: [ToolbarReportMenuItem]
        let modeTitle: String
        let showBack: Bool
        let showAsk: Bool

        init(
            width: Double,
            scale: Double,
            font: String,
            barLevel: Int,
            iconOnly: Bool,
            runState: ToolbarReportRunState,
            refBorderActive: Bool,
            hasOverlap: Bool,
            hasOverflow: Bool,
            rightmostId: String,
            controls: [ToolbarReportControl],
            filePopupItems: [String],
            moreMenuItems: [ToolbarReportMenuItem],
            modeTitle: String = "",
            showBack: Bool = false,
            showAsk: Bool = false
        ) {
            self.width = width
            self.scale = scale
            self.font = font
            self.barLevel = barLevel
            self.iconOnly = iconOnly
            self.runState = runState
            self.refBorderActive = refBorderActive
            self.hasOverlap = hasOverlap
            self.hasOverflow = hasOverflow
            self.rightmostId = rightmostId
            self.controls = controls
            self.filePopupItems = filePopupItems
            self.moreMenuItems = moreMenuItems
            self.modeTitle = modeTitle
            self.showBack = showBack
            self.showAsk = showAsk
        }
    }

    /// 讀取真實 CALayer 背景色並分類（不從 isRunning 反推），用於工具列探針驗證實心綠／紅。
    static func describeLayerColor(_ cgColor: CGColor?) -> (name: String, hex: String) {
        guard let cgColor,
              let color = NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB),
              color.alphaComponent >= 0.8 else {
            return ("none", "none")
        }
        let r = color.redComponent
        let g = color.greenComponent
        let b = color.blueComponent
        let hex = String(
            format: "#%02X%02X%02X",
            Int((max(0, min(1, r)) * 255).rounded()),
            Int((max(0, min(1, g)) * 255).rounded()),
            Int((max(0, min(1, b)) * 255).rounded())
        )
        if g >= 0.45 && g > r * 1.5 && g > b * 1.3 {
            return ("green", hex)
        }
        if r >= 0.65 && r > g * 1.5 && r > b * 1.5 {
            return ("red", hex)
        }
        return ("other", hex)
    }

    static func toolbarReportJSON(_ report: ToolbarReport) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(report),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json.replacingOccurrences(of: "\n", with: "")
    }

    private func menuItemReport(_ menu: NSMenu) -> [ToolbarReportMenuItem] {
        menu.items.map { item in
            ToolbarReportMenuItem(
                title: item.isSeparatorItem ? "---" : item.title,
                checked: item.state == .on,
                items: item.submenu.map { menuItemReport($0) }
            )
        }
    }

    static func toolbarFont(scale: CGFloat, fontName: String? = nil) -> NSFont {
        let size = 13 * scale
        let name = (fontName ?? InterfaceFont.postScriptName).trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, let custom = NSFont(name: name, size: size) {
            return custom
        }
        return NSFont.systemFont(ofSize: size)
    }

    static func statusFont(scale: CGFloat, fontName: String? = nil) -> NSFont {
        let size = 12.5 * scale
        let name = (fontName ?? InterfaceFont.postScriptName).trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, let custom = NSFont(name: name, size: size) {
            return custom
        }
        return NSFont.systemFont(ofSize: size)
    }

    static func symbolImage(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular, description: String? = nil) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: description) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: max(10, size), weight: weight)
        return base.withSymbolConfiguration(cfg) ?? base
    }

    static func measureTextWidth(_ text: String, font: NSFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    static func toolbarMetrics(scale: CGFloat, font: NSFont) -> (barHeight: CGFloat, controlHeight: CGFloat, iconExtent: CGFloat) {
        let lineH = ceil(font.ascender - font.descender + font.leading)
        let ctl = max((26 * scale).rounded(), lineH + (8 * scale).rounded())
        let barH = max((34 * scale).rounded(), ctl + (8 * scale).rounded())
        // 寬型 SF Symbol（如 keyboard）在 12.5*scale 下寬約 19*scale，以此當圖示寬基準避免窄版裁切
        let iconExtent = ceil(19 * scale)
        return (barH, ctl, iconExtent)
    }

    /// 最窄情境（level 3，如 1.55＋Sarasa、寬 240）下檔案下拉仍保留的最小可用寬度。
    static let minToolbarFileWidth: CGFloat = 48

    /// 計算工具列排版：寬度夠就圖示＋文字全放；不夠就先去文字留圖示（level 1），再收版面（level 2）、再收輸入資料／對照範例／返回程式碼／問 AI（level 3）進「⋯」。
    /// 寬度與門檻完全由字型實際量測與 scale 算出，不寫死像素門檻。
    static func computeToolbarLayout(_ input: ToolbarLayoutInput) -> ToolbarLayoutResult {
        let scale = max(0.5, input.scale)
        let font = input.font
        let metrics = toolbarMetrics(scale: scale, font: font)
        let margin: CGFloat = 8
        let gap: CGFloat = 6
        let avail = max(0, input.availableWidth - margin * 2)
        let iconExtent = metrics.iconExtent

        let iconOnlyButtonW = max(ceil(32 * scale), iconExtent + ceil(16 * scale))
        let iconOnlyPopupW = max(ceil(48 * scale), iconExtent + ceil(28 * scale))
        let moreW = max(ceil(36 * scale), iconExtent + ceil(16 * scale))

        func solidButtonW(_ id: ToolbarControlID, title: String, iconOnly: Bool) -> CGFloat {
            let base = iconOnly ? iconOnlyButtonW : (measureTextWidth(title, font: font) + iconExtent + ceil(20 * scale))
            return max(base, input.minControlWidths[id] ?? 0)
        }
        func secondaryButtonW(_ id: ToolbarControlID, title: String, iconOnly: Bool) -> CGFloat {
            let base = iconOnly ? iconOnlyButtonW : (measureTextWidth(title, font: font) + iconExtent + ceil(20 * scale))
            return max(base, input.minControlWidths[id] ?? 0)
        }
        func popupW(_ id: ToolbarControlID, title: String, iconOnly: Bool) -> CGFloat {
            let base = iconOnly ? iconOnlyPopupW : (measureTextWidth(title, font: font) + iconExtent + ceil(36 * scale))
            return max(base, input.minControlWidths[id] ?? 0)
        }

        let fileIdeal = min(260 * scale, max(130 * scale, input.availableWidth * 0.28))
        let fileMin = (110 * scale).rounded()

        var chosenLevel = 3
        var chosenFileW: CGFloat = minToolbarFileWidth
        var chosenMargin: CGFloat = margin
        var chosenGap: CGFloat = gap
        var chosenMain: [(ToolbarControlID, CGFloat)] = []
        var chosenTrailing: (ToolbarControlID, CGFloat) = (.more, moreW)

        for level in 0...3 {
            let icons = level >= 1
            var main: [(ToolbarControlID, CGFloat)] = []
            main.append((.run, solidButtonW(.run, title: input.runTitle, iconOnly: icons)))
            main.append((.check, secondaryButtonW(.check, title: input.checkTitle, iconOnly: icons)))
            if input.showBack && level < 3 {
                main.append((.back, secondaryButtonW(.back, title: input.backTitle, iconOnly: icons)))
            }
            if level < 3 {
                main.append((.input, popupW(.input, title: input.inputTitle, iconOnly: icons)))
                main.append((.ref, popupW(.ref, title: input.refTitle, iconOnly: icons)))
            }
            if input.showAsk && level < 3 {
                main.append((.ask, secondaryButtonW(.ask, title: input.askTitle, iconOnly: icons)))
            }
            let trailing: (ToolbarControlID, CGFloat) = level < 2
                ? (.mode, popupW(.mode, title: input.modeTitle, iconOnly: icons))
                : (.more, max(moreW, input.minControlWidths[.more] ?? 0))

            // 總固定寬度含所有間距：main (k 個) ＋ trailing (1 個) ＝ k+1 個項目，恰對應 file 後方起算的 k+1 個 gap
            let fixed = main.reduce(0) { $0 + $1.1 + gap } + trailing.1 + gap
            let candidateFileW = min(fileIdeal, avail - fixed)
            if candidateFileW >= fileMin {
                chosenLevel = level
                chosenMain = main
                chosenTrailing = trailing
                chosenMargin = margin
                chosenGap = gap
                chosenFileW = candidateFileW
                break
            }
            if level == 3 {
                chosenLevel = 3
                var effMargin = margin
                var effGap = gap
                var effMain = main
                var effTrailing = trailing
                var effAvail = avail
                var effFixed = fixed

                // level 3 兜底：若標準間距下檔案下拉低於 minToolbarFileWidth（如 1.55＋寬 240），先縮緊邊距與間距，
                // 仍不足時才在不裁切圖示的前提下微調按鈕留白，確保檔案下拉保留最小寬且整列絕不超界。
                if effAvail - effFixed < minToolbarFileWidth {
                    effMargin = 6
                    effGap = 4
                    effAvail = max(0, input.availableWidth - effMargin * 2)
                    effFixed = effMain.reduce(0) { $0 + $1.1 + effGap } + effTrailing.1 + effGap
                }
                if effAvail - effFixed < minToolbarFileWidth {
                    let compactFloor = iconExtent + ceil(8 * scale)
                    var deficit = minToolbarFileWidth - (effAvail - effFixed)
                    let shrinkTargets = effMain.count + 1
                    if shrinkTargets > 0 && deficit > 0 {
                        for idx in effMain.indices where deficit > 0 {
                            let floorW = max(compactFloor, input.minControlWidths[effMain[idx].0] ?? 0)
                            let reducible = max(0, effMain[idx].1 - floorW)
                            let cut = min(reducible, ceil(deficit / CGFloat(shrinkTargets)))
                            effMain[idx].1 -= cut
                            deficit -= cut
                        }
                        if deficit > 0 {
                            let floorW = max(compactFloor, input.minControlWidths[effTrailing.0] ?? 0)
                            let reducible = max(0, effTrailing.1 - floorW)
                            let cut = min(reducible, deficit)
                            effTrailing.1 -= cut
                        }
                        effFixed = effMain.reduce(0) { $0 + $1.1 + effGap } + effTrailing.1 + effGap
                    }
                }

                chosenMain = effMain
                chosenTrailing = effTrailing
                chosenMargin = effMargin
                chosenGap = effGap
                chosenFileW = max(0, min(fileIdeal, effAvail - effFixed))
                break
            }
        }

        let icons = chosenLevel >= 1
        let y = ((metrics.barHeight - metrics.controlHeight) / 2).rounded()
        var x = chosenMargin
        var positioned: [ToolbarLayoutItem] = []
        positioned.append(ToolbarLayoutItem(id: .file, frame: NSRect(x: x, y: y, width: chosenFileW, height: metrics.controlHeight), iconOnly: false))
        x += chosenFileW + chosenGap
        for (id, w) in chosenMain {
            positioned.append(ToolbarLayoutItem(id: id, frame: NSRect(x: x, y: y, width: w, height: metrics.controlHeight), iconOnly: icons))
            x += w + chosenGap
        }
        // 版面（或「⋯」）放最右：右邊有餘裕時貼齊右緣，緊湊時緊接前項、絕不重疊
        let trailingX = max(x, input.availableWidth - chosenMargin - chosenTrailing.1)
        positioned.append(ToolbarLayoutItem(id: chosenTrailing.0, frame: NSRect(x: trailingX, y: y, width: chosenTrailing.1, height: metrics.controlHeight), iconOnly: icons))

        return ToolbarLayoutResult(
            barLevel: chosenLevel,
            iconOnly: icons,
            barHeight: metrics.barHeight,
            controlHeight: metrics.controlHeight,
            items: positioned
        )
    }

    /// 工具列和狀態列的字級：跟整體文字大小（UIScale）與介面字型（InterfaceFont）一起更新
    private var sc: CGFloat { UIScale.shared.f }
    private var barFont: NSFont { Self.toolbarFont(scale: sc) }
    private func applyBarFonts() {
        let f = barFont
        for c in [filePopup, modePopup, inputPopup, refPopup] { c.font = f }
        for b in [checkButton, runButton, backButton, askButton] { b.font = f }
        status.font = Self.statusFont(scale: sc)
        filePopup.menu?.font = f
        modePopup.menu?.font = f
        inputPopup.menu?.font = f
        refPopup.menu?.font = f
        checkButton.image = Self.symbolImage("checkmark.circle", size: 12.5 * sc, description: L("檢查 F9"))
        backButton.image = Self.symbolImage("chevron.backward", size: 12.5 * sc, description: L("返回程式碼"))
        askButton.image = Self.symbolImage("questionmark.bubble", size: 12.5 * sc, description: L("問 AI"))
        moreButton.image = Self.symbolImage("ellipsis.circle", size: 12.5 * sc, description: L("更多"))
        applyRunButtonStyle(iconOnly: barLevel >= 1)
        refreshInput()
        refreshRefMenu()
        refreshModeMenu()
        fileBar.applyScaleAndFont(scale: sc, font: Self.statusFont(scale: sc))
        dragRefOverlay.applyScaleAndFont(scale: sc, font: barFont)
    }

    override func layout() {
        super.layout()
        let metrics = Self.toolbarMetrics(scale: sc, font: barFont)
        let barH = metrics.barHeight, statusH = (22 * sc).rounded(), ctl = metrics.controlHeight
        bar.frame = NSRect(x: 0, y: bounds.height - barH, width: bounds.width, height: barH)
        status.frame = NSRect(x: 12, y: bounds.height - barH - statusH + (3 * sc).rounded(), width: max(0, bounds.width - 24), height: (18 * sc).rounded())
        layoutBar(controlHeight: ctl, barHeight: barH)
        let contentH = max(0, bounds.height - barH - statusH)
        let fbPlan = CodeLabFileBarLayout.compute(CodeLabFileBarLayout.Input(
            availableWidth: bounds.width,
            contentHeight: contentH,
            scale: sc,
            font: barFont,
            userCollapsed: fileBarUserCollapsed,
            userWidth: fileBarUserWidth,
            refActive: refActive,
            isNoAI: mode == .noAI
        ))
        fileBarAutoCollapsed = fbPlan.autoCollapsed
        fileBarEffectiveCollapsed = fbPlan.effectiveCollapsed
        fileBarLastThreshold = fbPlan.thresholdWidth
        fileBar.setCollapsed(fbPlan.effectiveCollapsed)
        fileBar.frame = fbPlan.fileBarFrame
        fileBarDivider.isHidden = fbPlan.effectiveCollapsed || fbPlan.dividerFrame.width <= 0
        fileBarDivider.frame = fbPlan.dividerFrame
        split.frame = fbPlan.splitFrame
        dragRefController.updateOverlayFrame(splitFrame: split.frame)
        if showingRun { runPanel.frame = split.frame }
        // 第一次有夠大的空間才放分隔線（上下分：上 62% 程式碼；不用 AI：左右各半）；之後照使用者拖的
        let total = split.isVertical ? split.frame.width : split.frame.height
        if !splitPlaced, split.arrangedSubviews.count == 2, total > 200 {
            splitPlaced = true
            split.adjustSubviews()
            split.setPosition((total * (split.isVertical ? 0.5 : 0.62)).rounded(), ofDividerAt: 0)
        }
    }

    /// 工具列排版：委派給純邏輯 computeToolbarLayout，並套用圖示／文字切換與「⋯」選單
    private func layoutBar(controlHeight ctl: CGFloat, barHeight: CGFloat) {
        let askShown = canAskAI
        lastCanAskAI = askShown
        let backShown = showingRun
        let runFullTitle = runPanel.isRunning ? L("停止") : L("執行 F10")
        let input = ToolbarLayoutInput(
            availableWidth: bounds.width,
            scale: sc,
            font: barFont,
            runTitle: runFullTitle,
            checkTitle: L("檢查 F9"),
            backTitle: L("返回程式碼"),
            askTitle: L("問 AI"),
            inputTitle: inputFullTitle,
            refTitle: refFullTitle,
            modeTitle: L("版面"),
            showBack: backShown,
            showAsk: askShown
        )
        let result = Self.computeToolbarLayout(input)
        barLevel = result.barLevel
        let icons = result.iconOnly

        let viewMap: [ToolbarControlID: NSView] = [
            .file: filePopup,
            .run: runButton,
            .check: checkButton,
            .back: backButton,
            .input: inputPopup,
            .ref: refPopup,
            .ask: askButton,
            .mode: modePopup,
            .more: moreButton,
        ]
        for v in viewMap.values { v.isHidden = true }

        applyRunButtonStyle(iconOnly: icons)
        let secondaryTitles: [(NSButton, String)] = [
            (checkButton, L("檢查 F9")),
            (backButton, L("返回程式碼")),
            (askButton, L("問 AI")),
        ]
        for (b, full) in secondaryTitles {
            b.imagePosition = icons ? .imageOnly : .imageLeading
            b.title = icons ? "" : full
        }
        inputPopup.imagePosition = icons ? .imageOnly : .imageLeading
        inputPopup.item(at: 0)?.title = icons ? "" : inputFullTitle
        refPopup.imagePosition = icons ? .imageOnly : .imageLeading
        refPopup.item(at: 0)?.title = icons ? "" : refFullTitle
        modePopup.imagePosition = icons ? .imageOnly : .imageLeading
        modePopup.item(at: 0)?.title = icons ? "" : L("版面")

        for item in result.items {
            guard let v = viewMap[item.id] else { continue }
            v.isHidden = false
            v.frame = item.frame
        }
        if result.barLevel >= 2 { rebuildMore(level: result.barLevel) }
    }

    private func toolbarReport(width: CGFloat) -> ToolbarReport {
        if let m = filePopup.menu { menuNeedsUpdate(m) }
        refreshInput()
        refreshRefMenu()
        if barLevel >= 2 { moreKey = ""; rebuildMore(level: barLevel) }

        let viewMap: [ToolbarControlID: NSView] = [
            .file: filePopup,
            .run: runButton,
            .check: checkButton,
            .back: backButton,
            .input: inputPopup,
            .ref: refPopup,
            .ask: askButton,
            .mode: modePopup,
            .more: moreButton,
        ]
        let idMap: [ToolbarControlID: String] = [
            .file: "codelab.file",
            .run: "codelab.run",
            .check: "codelab.check",
            .back: "codelab.back",
            .input: "codelab.input",
            .ref: "codelab.ref",
            .ask: "codelab.ask",
            .mode: "codelab.mode",
            .more: "codelab.more",
        ]
        var controls: [ToolbarReportControl] = []
        var visibleFrames: [(String, NSRect)] = []
        for id in ToolbarControlID.allCases {
            guard let view = viewMap[id] else { continue }
            let frame = view.frame
            let reportTitle: String
            switch id {
            case .file:
                reportTitle = filePopup.titleOfSelectedItem ?? ""
            case .run:
                reportTitle = runPanel.isRunning ? L("停止") : L("執行 F10")
            case .check:
                reportTitle = L("檢查 F9")
            case .back:
                reportTitle = L("返回程式碼")
            case .input:
                reportTitle = inputFullTitle
            case .ref:
                reportTitle = refFullTitle
            case .ask:
                reportTitle = L("問 AI")
            case .mode:
                reportTitle = L("版面")
            case .more:
                reportTitle = L("更多")
            }
            controls.append(ToolbarReportControl(
                id: idMap[id] ?? String(describing: id),
                hidden: view.isHidden,
                title: reportTitle,
                frame: [
                    "x": Double(round(frame.minX * 100) / 100),
                    "y": Double(round(frame.minY * 100) / 100),
                    "w": Double(round(frame.width * 100) / 100),
                    "h": Double(round(frame.height * 100) / 100),
                ]
            ))
            if !view.isHidden { visibleFrames.append((idMap[id] ?? "", frame)) }
        }
        let sorted = visibleFrames.sorted { $0.1.minX < $1.1.minX }
        var hasOverlap = false
        for i in 0..<(sorted.count > 0 ? sorted.count - 1 : 0) {
            if sorted[i].1.maxX > sorted[i + 1].1.minX { hasOverlap = true }
        }
        let hasOverflow = visibleFrames.contains {
            $0.1.minX < 0 || $0.1.maxX > width
        }
        let rightmostId = sorted.last?.0 ?? ""
        let running = runPanel.isRunning
        let fullRunTitle = running ? L("停止") : L("執行 F10")
        let fileItems = filePopup.menu?.items.map { $0.isSeparatorItem ? "---" : $0.title } ?? []
        let moreItems = barLevel >= 2 ? menuItemReport(moreMenu) : []
        let fontName = barFont.fontName
        let runLayerColor = Self.describeLayerColor(runButton.layer?.backgroundColor)

        return ToolbarReport(
            width: Double(round(width * 100) / 100),
            scale: Double(round(sc * 100) / 100),
            font: fontName,
            barLevel: barLevel,
            iconOnly: barLevel >= 1,
            runState: ToolbarReportRunState(
                running: running,
                title: runButton.title,
                fullTitle: fullRunTitle,
                solidColor: runLayerColor.name,
                layerBackgroundColor: runLayerColor.hex
            ),
            refBorderActive: (refPopup.layer?.borderWidth ?? 0) > 0,
            hasOverlap: hasOverlap,
            hasOverflow: hasOverflow,
            rightmostId: rightmostId,
            controls: controls,
            filePopupItems: fileItems,
            moreMenuItems: moreItems,
            modeTitle: mode.title,
            showBack: showingRun,
            showAsk: canAskAI
        )
    }

    struct MoreMenuState {
        let level: Int
        let mode: Mode
        let showingRun: Bool
        let canAskAI: Bool
        let hasFile: Bool
        let refEnabled: Bool
        let scale: CGFloat
        let font: NSFont
        let backToolTip: String?
        let askToolTip: String?
    }

    static func populateMoreMenu(
        _ menu: NSMenu,
        state: MoreMenuState,
        target: AnyObject?,
        inputItems: () -> [NSMenuItem],
        refItems: () -> [NSMenuItem]
    ) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        menu.font = state.font
        if state.level >= 3 {
            var addedAction = false
            if state.showingRun {
                let b = NSMenuItem(title: L("返回程式碼"), action: #selector(CodeLabView.backToCode), keyEquivalent: "")
                b.target = target
                b.image = symbolImage("chevron.backward", size: 12.5 * state.scale, description: L("返回程式碼"))
                b.toolTip = state.backToolTip
                menu.addItem(b)
                addedAction = true
            }
            if state.canAskAI {
                let a = NSMenuItem(title: L("問 AI"), action: #selector(CodeLabView.askAI), keyEquivalent: "")
                a.target = target
                a.image = symbolImage("questionmark.bubble", size: 12.5 * state.scale, description: L("問 AI"))
                a.toolTip = state.askToolTip
                menu.addItem(a)
                addedAction = true
            }
            if addedAction { menu.addItem(.separator()) }
            let it = NSMenuItem(title: L("輸入資料"), action: nil, keyEquivalent: "")
            if state.hasFile {
                let sub = NSMenu()
                sub.autoenablesItems = false
                sub.font = state.font
                for i in inputItems() { sub.addItem(i) }
                it.submenu = sub
            }
            it.isEnabled = state.hasFile
            menu.addItem(it)
            let refIt = NSMenuItem(title: L("對照範例"), action: nil, keyEquivalent: "")
            if state.refEnabled {
                let refSub = NSMenu()
                refSub.autoenablesItems = false
                refSub.font = state.font
                for i in refItems() { refSub.addItem(i) }
                refIt.submenu = refSub
            }
            refIt.isEnabled = state.refEnabled
            menu.addItem(refIt)
        }
        let layout = NSMenuItem(title: L("版面"), action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        sub.font = state.font
        for md in Mode.allCases {
            let i = NSMenuItem(title: md.title, action: #selector(CodeLabView.pickModeItem(_:)), keyEquivalent: "")
            i.target = target
            i.tag = md.rawValue
            i.toolTip = md.detail
            i.state = md == state.mode ? .on : .off
            sub.addItem(i)
        }
        layout.submenu = sub
        menu.addItem(layout)
    }

    /// 「⋯」選單：收進來的返回程式碼、問 AI、輸入資料、對照範例、版面（有選項的做成子選單，目前的打勾）
    private func rebuildMore(level: Int) {
        let key = "\(level)|\(mode.rawValue)|\(showingRun)|\(canAskAI)|\(file ?? "")|\(inputFullTitle)|\(refActive)|\(refFile ?? "")|\(refFromClipboard)|\(refPopup.isEnabled)|\(UIScale.shared.factor)|\(InterfaceFont.postScriptName)|\(Prefs.shared.codeLabAIOnRight)"
        guard key != moreKey else { return }
        moreKey = key
        Self.populateMoreMenu(
            moreMenu,
            state: MoreMenuState(
                level: level,
                mode: mode,
                showingRun: showingRun,
                canAskAI: canAskAI,
                hasFile: file != nil,
                refEnabled: refPopup.isEnabled,
                scale: sc,
                font: barFont,
                backToolTip: backButton.toolTip,
                askToolTip: askButton.toolTip
            ),
            target: self,
            inputItems: { self.inputMenuItems() },
            refItems: { self.refMenuItems() }
        )
    }

    private func refreshMoreMenu() {
        refreshInput()
        refreshRefMenu()
        moreKey = ""
        rebuildMore(level: barLevel)
    }

    @objc private func showMore() {
        // moreMenu.delegate = self：popUp 彈出前會觸發 menuNeedsUpdate(moreMenu)，重掃輸入／對照檔並強制重建
        moreMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 2), in: moreButton)
    }

    @objc private func pickModeItem(_ i: NSMenuItem) { if let md = Mode(rawValue: i.tag) { setMode(md) } }

    func splitView(_ s: NSSplitView, constrainMinCoordinate p: CGFloat, ofSubviewAt i: Int) -> CGFloat { 80 }
    func splitView(_ s: NSSplitView, constrainMaxCoordinate p: CGFloat, ofSubviewAt i: Int) -> CGFloat { (s.isVertical ? s.frame.width : s.frame.height) - 60 }

    func applyTheme(_ t: Theme) {
        theme = t
        runPanel.theme = t
        applyRunButtonStyle(iconOnly: barLevel >= 1)
        applyRefPopupStyle()
        fileBar.applyTheme(t)
        dragRefOverlay.applyTheme(t)
        fileBarDivider.needsDisplay = true
        guard ready else { return }
        let pal = t.palette(for: effectiveAppearance)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        js("cl.theme(\(dark), \(Self.jsString(pal.bg.hex)), \(Self.jsString(pal.fg.hex)), \(Self.jsString(t.font.fontName + ", Menlo, monospace")), \(Int(t.font.pointSize)))")
    }

    // MARK: 檔案

    private static let exts = ["cpp", "cc", "cxx", "c", "h", "hpp", "py", "txt", "in"]
    static let supportedExtensions: Set<String> = Set(exts)
    /// 編輯器可開啟的檔案上限（2 MB）：避免幾十 MB 的競賽測資 .in／輸出 .txt 塞進 Monaco 卡死主執行緒
    static let maxOpenBytes: UInt64 = 2 * 1024 * 1024

    private static func canAutoOpen(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
              let sz = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value else { return false }
        return sz <= maxOpenBytes
    }

    private func preferredInitialFile() -> String? {
        let candidates = sourceFiles().filter { Self.canAutoOpen((directory as NSString).appendingPathComponent($0)) }
        return candidates.first(where: { CodeRunner.isRunnable($0) }) ?? candidates.first
    }

    /// 單次掃描練習資料夾（排除資料夾／工作區外 symlink、單次 stat、筆數上限）；filePopup 與檔案欄共用同一份結果。
    private func scanSourceFiles() -> CodeLabFileScanResult {
        fileScanCount += 1
        return CodeLabFileBarModel.scanSourceFiles(
            in: directory,
            extensions: Self.supportedExtensions,
            limit: CodeLabFileBarModel.defaultMaxFiles,
            currentFilePath: file
        )
    }

    /// 資料夾裡的程式檔（相對路徑）：最上層加往下一層子資料夾（programming_language 是 c++／python 分開放；bin 是執行檔不算）
    private func sourceFiles() -> [String] {
        (activeReusableScan ?? scanSourceFiles()).entries.map(\.relativePath)
    }

    private func relativePath(of path: String) -> String {
        CodeLabFileBarModel.relativePath(of: path, in: directory)
    }

    private func reloadFiles(from existingScan: CodeLabFileScanResult? = nil, scrollToCurrent: Bool = false) {
        filePopup.removeAllItems()
        let rawScan = existingScan ?? scanSourceFiles()
        let scan = existingScan != nil
            ? CodeLabFileBarModel.ensuringCurrentFile(
                in: rawScan,
                currentFilePath: file,
                directory: directory,
                extensions: Self.supportedExtensions
            )
            : rawScan
        fileBarScanTruncated = scan.truncated
        fileBarScanCapExceeded = scan.sawMoreThanScanCap
        fileBarScanLimit = scan.limit
        let files = scan.entries.map(\.relativePath)
        knownFileRelativePaths = Set(files)
        let cur = file.map(relativePath(of:))
        if files.isEmpty {
            filePopup.addItem(withTitle: L("（還沒有程式檔，點此開新檔案）"))
            filePopup.lastItem?.isEnabled = false
            filePopup.selectItem(at: 0)
        } else {
            for f in files {
                let isCur = cur != nil && CodeLabFileBarModel.isSameRelativePath(f, cur!)
                filePopup.addItem(withTitle: (isCur && dirty) ? "● " + f : f)
                filePopup.lastItem?.representedObject = f
                filePopup.lastItem?.isEnabled = true
                if isCur, let item = filePopup.lastItem { filePopup.select(item) }
            }
        }
        filePopup.menu?.addItem(.separator())
        let newItem = NSMenuItem(title: L("新檔案…"), action: #selector(newFileFromMenu), keyEquivalent: "")
        newItem.target = self
        newItem.isEnabled = true
        newItem.image = Self.symbolImage("doc.badge.plus", size: 12.5 * sc, description: L("新檔案"))
        filePopup.menu?.addItem(newItem)
        filePopup.menu?.font = barFont

        let tree = CodeLabFileBarModel.buildTree(from: scan.entries)
        fileBar.update(
            tree: tree,
            currentRelativePath: cur,
            dirty: dirty,
            truncated: scan.truncated,
            sawMoreThanScanCap: scan.sawMoreThanScanCap,
            limit: scan.limit,
            scrollToCurrent: scrollToCurrent
        )
    }

    private func syncFileSelection(scrollToVisible: Bool) {
        let cur = file.map(relativePath(of:))
        if let cur {
            for item in filePopup.itemArray {
                if let rel = item.representedObject as? String, CodeLabFileBarModel.isSameRelativePath(rel, cur) {
                    filePopup.select(item)
                    break
                }
            }
        }
        fileBar.selectFile(relativePath: cur, scrollToVisible: scrollToVisible)
    }

    @objc private func newFileFromMenu() {
        reloadFiles()
        newFile()
    }

    /// 未存檔標記：在檔案選單目前那一項前面加「● 」，存好就拿掉（只改選單標題，不每次打字都重掃磁碟）
    private func updateDirtyIndicator() {
        let cur = file.map(relativePath(of:))
        for item in filePopup.itemArray {
            guard let rel = item.representedObject as? String else { continue }
            let isCur = cur != nil && CodeLabFileBarModel.isSameRelativePath(rel, cur!)
            item.title = (isCur && dirty) ? "● " + rel : rel
        }
        filePopup.needsDisplay = true
        fileBar.updateDirtyState(currentRelativePath: cur, dirty: dirty)
    }

    /// 點開檔案／輸入／對照／版面／更多下拉選單時重新掃描並同步打勾
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === filePopup.menu { reloadFiles() }
        else if menu === inputPopup.menu { refreshInput() }
        else if menu === refPopup.menu { refreshRefMenu() }
        else if menu === modePopup.menu { refreshModeMenu() }
        else if menu === moreMenu { refreshMoreMenu() }
    }

    // MARK: 問 AI

    static let askLines = 40
    /// 去掉終端機的顏色碼和 \r，只留最後 askLines 行（太長再截尾巴）
    static func tail(_ raw: String) -> String {
        var t = raw.replacingOccurrences(of: "\u{1b}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression).replacingOccurrences(of: "\r", with: "")
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = t.components(separatedBy: "\n")
        t = lines.suffix(askLines).joined(separator: "\n")
        return t.count > 4000 ? "…" + t.suffix(4000) : t
    }
    /// 只讀紀錄檔尾巴（最多 64 KB），避免死迴圈幾百 MB 輸出卡死主執行緒；寬容 UTF-8 解碼避免 C 亂碼 byte 讓整份輸出變空
    static func readLogTail(_ path: String, maxBytes: UInt64 = 65_536) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        let end = fh.seekToEndOfFile()
        fh.seek(toFileOffset: end > maxBytes ? end - maxBytes : 0)
        let data = fh.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }
    static func logTail(_ path: String) -> String { tail(readLogTail(path) ?? "") }

    /// 問 AI 的訊息：有錯誤問錯誤；沒錯誤但選取了程式碼就問那段；剛跑完代碼 0（例如答案跟預期不同）就附輸出請 AI 引導
    func askMessage() -> String? {
        guard let file else { return nil }
        let name = (file as NSString).lastPathComponent
        let input = lastInput.map { L("用 \(($0 as NSString).lastPathComponent) 當輸入") } ?? L("沒有用輸入檔（自己在執行畫面打字，或不需要輸入）")
        if let p = problem {
            return L("我在寫作業，\(name) \(p.what)。\n輸入：\(input)\n\n錯誤輸出（最後 \(Self.askLines) 行以內）：\n```\n\(p.text)\n```\n\n請不要直接給我完整答案或改好的程式碼。先用白話告訴我這個錯誤大概代表什麼，再用一兩個問題引導我自己找出原因，我想自己想出怎麼改。")
        }
        if !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("我在看 \(name)（游標在第 \(cursorLine) 行附近），想請教我選取的這段程式碼：\n```\n\(selection)\n```\n\n請用白話和引導的方式解釋這段在做什麼（如果是作業的一部分，請不要直接幫我寫出完整答案）。")
        }
        if hasCleanRun {
            let out = Self.logTail(CodeRunner.lastRunLog(for: file))
            return L("我在寫作業，\(name) 編譯和執行都沒報錯（代碼 0），但跑出來的結果跟預期的不一樣。\n輸入：\(input)\n\n最後一次輸出（最後 \(Self.askLines) 行以內）：\n```\n\(out)\n```\n\n我的預期結果／題目要求是：（請在這裡補上）\n\n請不要直接給我完整答案或改好的程式碼。先幫我看看目前的輸出可能哪裡邏輯有落差，再用一兩個問題引導我自己找出原因。")
        }
        return nil
    }

    @objc private func askAI() {
        guard let msg = askMessage() else { return }
        if mode == .noAI { setStatus(L("「不用 AI」版面沒有聊天室，先換成其他版面再問")); return }
        if onAskAI?(msg) == true {
            setStatus(problem != nil ? L("已把錯誤放進聊天框，看過、改過再送出") : L("已把問題放進聊天框，補上說明或看過後再送出"))
        } else {
            setStatus(L("旁邊沒有聊天室，先開一個再問"))
        }
    }

    // MARK: 輸入檔（stdin）

    /// 工具列的「輸入資料：…」選單：自己打字／自動找到的檔（<檔名>.in、input.txt）／使用者指定的檔／選擇輸入檔…。選擇照檔案記
    private func refreshInput() {
        moreKey = ""     // ⋯ 選單裡的輸入子選單跟著重建
        inputPopup.removeAllItems()
        let f = barFont
        let iconOnly = barLevel >= 1
        guard let file else {
            inputFullTitle = L("輸入資料：打字")
            inputUsingFile = false
            inputPopup.addItem(withTitle: iconOnly ? "" : inputFullTitle)
            inputPopup.item(at: 0)?.image = Self.symbolImage("keyboard", size: 12.5 * sc, description: L("輸入資料"))
            inputPopup.imagePosition = iconOnly ? .imageOnly : .imageLeading
            inputPopup.isEnabled = false
            inputPopup.toolTip = L("執行時的輸入：用檔案當輸入（<檔名>.in 或 input.txt，在程式旁邊），或自己在執行結果裡打字") + "\n" + inputFullTitle
            needsLayout = true
            return
        }
        inputPopup.isEnabled = true
        let choice = appDefaults.string(forKey: CodeRunner.inputChoiceKey(file))
        let auto = CodeRunner.autoInput(for: file)
        func name(_ p: String) -> String { (p as NSString).lastPathComponent }
        // 按鈕上的短標題：目前這個檔案的輸入是什麼
        var shortTitle = L("輸入資料：打字")
        var usingFile = false
        if choice != "typing" {
            if let c = choice, c != "auto", !c.isEmpty, FileManager.default.fileExists(atPath: c) {
                shortTitle = L("輸入資料：\(name(c))")
                usingFile = true
            } else if let a = auto {
                shortTitle = L("輸入資料：\(name(a))")
                usingFile = true
            }
        }
        inputFullTitle = shortTitle
        inputUsingFile = usingFile
        inputPopup.addItem(withTitle: iconOnly ? "" : shortTitle)      // 下拉式按鈕的第一項＝按鈕上的字
        inputPopup.item(at: 0)?.image = Self.symbolImage(usingFile ? "doc.text" : "keyboard", size: 12.5 * sc, description: L("輸入資料"))
        inputPopup.imagePosition = iconOnly ? .imageOnly : .imageLeading
        for i in inputMenuItems() { inputPopup.menu?.addItem(i) }
        inputPopup.menu?.font = f
        inputPopup.toolTip = L("執行時的輸入：用檔案當輸入（<檔名>.in 或 input.txt，在程式旁邊），或自己在執行結果裡打字") + "\n" + shortTitle
        needsLayout = true
    }

    /// 輸入選單的選項（完整說明；目前的打勾）。工具列的下拉和「⋯」裡的子選單共用
    private func inputMenuItems() -> [NSMenuItem] {
        guard let file else { return [] }
        let choice = appDefaults.string(forKey: CodeRunner.inputChoiceKey(file))
        let auto = CodeRunner.autoInput(for: file)
        func name(_ p: String) -> String { (p as NSString).lastPathComponent }
        var out: [NSMenuItem] = []
        func add(_ title: String, tag: Int, on: Bool, enabled: Bool = true) {
            let i = NSMenuItem(title: title, action: #selector(pickInputItem(_:)), keyEquivalent: "")
            i.target = self; i.tag = tag; i.state = on ? .on : .off; i.isEnabled = enabled
            out.append(i)
        }
        var customShown = false
        var custom: String?
        if let c = choice, c != "typing", c != "auto", !c.isEmpty, FileManager.default.fileExists(atPath: c) { customShown = true; custom = c }
        add(L("自己打字（在執行結果裡輸入）"), tag: 0, on: choice == "typing" || (!customShown && auto == nil))   // 沒有可用的輸入檔時實際上就是自己打字
        add(auto.map { L("用 \(name($0)) 當輸入") } ?? L("沒有 input.txt 或 <檔名>.in 可用"), tag: 1, on: choice != "typing" && !customShown && auto != nil, enabled: auto != nil)
        if let c = custom { add(L("用 \(name(c)) 當輸入（你選的）"), tag: 2, on: true) }
        out.append(.separator())
        add(L("選擇輸入檔…"), tag: 3, on: false)
        return out
    }

    private func setInputChoice(_ v: String?) {
        guard let file else { return }
        if let v { appDefaults.set(v, forKey: CodeRunner.inputChoiceKey(file)) } else { appDefaults.removeObject(forKey: CodeRunner.inputChoiceKey(file)) }
        refreshInput()
    }

    @objc private func pickInputItem(_ item: NSMenuItem) {
        guard let file else { return }
        switch item.tag {
        case 0: setInputChoice("typing")
        case 1: setInputChoice(nil)
        case 3:
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.directoryURL = URL(fileURLWithPath: (file as NSString).deletingLastPathComponent)
            panel.message = L("選一個文字檔當程式的輸入（stdin）")
            if panel.runModal() == .OK, let u = panel.url { setInputChoice(u.path) } else { refreshInput() }
        default: break
        }
    }

    /// 工具列檔案下拉與左側檔案欄共用的換檔入口：走 saveIfDirty＋isSwitchingFile 防重入；
    /// 僅 focusAfter=true 且成功開檔／同檔才把焦點交回編輯器；任何失敗／取消／重入／同檔路徑皆還原檔案欄反白。
    func switchToFile(relativePath: String, focusAfter: Bool, completion: ((CodeLabFileSwitchOutcome) -> Void)? = nil) {
        if isSwitchingFile {
            syncFileSelection(scrollToVisible: false)
            completion?(.reentryBlocked)
            return
        }
        let scan = scanSourceFiles()
        guard let entry = scan.entries.first(where: { CodeLabFileBarModel.isSameRelativePath($0.relativePath, relativePath) }) else {
            setStatus(L("檔案不見了"))
            reloadFiles(from: scan)
            completion?(.deleted)
            return
        }
        let target = entry.fullPath
        if let cur = file, CodeLabFileBarModel.isSameNormalizedPath(target, cur) {
            syncFileSelection(scrollToVisible: false)
            if focusAfter { focusEditor() }
            completion?(.sameFile)
            return
        }
        saveIfDirty(failed: { [weak self] in
            self?.reloadFiles(from: scan)
            completion?(.saveFailed)
        }) { [weak self] in
            guard let self else {
                completion?(.openFailed)
                return
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir), !isDir.boolValue else {
                self.setStatus(L("檔案不見了"))
                self.reloadFiles()
                completion?(.deleted)
                return
            }
            let opened = self.open(target, existingScan: scan)
            if opened {
                if focusAfter { self.focusEditor() }
                completion?(.switched)
            } else {
                self.syncFileSelection(scrollToVisible: false)
                completion?(.openFailed)
            }
        }
    }

    @objc private func pickFile() {
        let raw = (filePopup.selectedItem?.representedObject as? String) ?? filePopup.titleOfSelectedItem
        guard let name = raw else { reloadFiles(); return }
        switchToFile(relativePath: name, focusAfter: true)
    }

    private func userToggleFileBar() {
        // 窄寬自動收合中（使用者偏好仍是展開）：不把 userCollapsed 翻成 true，避免拉寬後回不去
        if fileBarAutoCollapsed && !fileBarUserCollapsed {
            setStatus(L("視窗較窄，先拉寬再展開檔案欄"))
            return
        }
        fileBarUserCollapsed.toggle()
        CodeLabFileBarPrefs.writeCollapsed(fileBarUserCollapsed)
        needsLayout = true
    }

    private func userResizeFileBar(to localX: CGFloat) {
        let clamped = CodeLabFileBarLayout.clampUserWidth(localX, scale: sc)
        fileBarUserWidth = clamped
        CodeLabFileBarPrefs.writeWidth(clamped)
        needsLayout = true
    }

    private func refreshFileBarByUser() {
        reloadFiles()
        if fileBarScanTruncated {
            setStatus(CodeLabFileBarModel.truncationNotice(
                truncated: fileBarScanTruncated,
                sawMoreThanScanCap: fileBarScanCapExceeded,
                limit: fileBarScanLimit
            ))
        }
    }

    private static func starterTemplate(for ext: String) -> String {
        switch ext {
        case "cpp", "cc", "cxx":
            return "#include <iostream>\nusing namespace std;\n\nint main() {\n    \n    return 0;\n}\n"
        case "c":
            return "#include <stdio.h>\n\nint main(void) {\n    \n    return 0;\n}\n"
        default:
            return ""
        }
    }

    @objc private func newFile() {
        let a = NSAlert()
        a.messageText = L("新檔案")
        a.informativeText = L("檔名（例如 hw1.cpp、test.py、c++/hw2.cpp；沒寫副檔名就是 .cpp）")
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        a.accessoryView = tf
        a.addButton(withTitle: L("建立"))
        a.addButton(withTitle: L("取消"))
        a.window.initialFirstResponder = tf
        guard AlertFieldFocus.runModal(a, field: tf) == .alertFirstButtonReturn else { return }
        var name = tf.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let rawParts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !name.hasPrefix("/"), !rawParts.contains(""), !rawParts.contains("."), !rawParts.contains(".."), rawParts.count <= 2 else {
            setStatus(L("檔名格式不對：請輸入檔名（或「子資料夾/檔名」，最多一層子資料夾）"))
            return
        }
        guard !rawParts.contains(where: { $0.hasPrefix(".") }), rawParts.first != "bin" else {
            setStatus(L("不能建立「.」開頭的隱藏檔，也不能放在 bin 資料夾（bin 是放執行檔的）"))
            return
        }
        if (name as NSString).pathExtension.isEmpty { name += ".cpp" }
        let ext = (name as NSString).pathExtension.lowercased()
        guard Self.exts.contains(ext) else {
            setStatus(L("這裡只支援 C／C++（.cpp、.c、.h）、Python（.py）與輸入檔（.in、.txt）"))
            return
        }
        let path = (directory as NSString).appendingPathComponent(name)
        // 子資料夾可能是指到工作區外的 symlink：解析真正的位置，不在工作區裡就不建
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path + "/"
        var probe = URL(fileURLWithPath: path).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: probe.path), probe.path.count > 1 { probe.deleteLastPathComponent() }
        guard (probe.resolvingSymlinksInPath().path + "/").hasPrefix(root) else { setStatus(L("這個位置在工作資料夾外面，沒有建立")); return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) {
            let starter = Self.starterTemplate(for: ext)
            try? starter.write(toFile: path, atomically: true, encoding: .utf8)
        }
        saveIfDirty { [weak self] in self?.open(path); self?.reloadFiles() }
    }

    /// 打開檔案：UTF-8 讀不懂就當 Big5（老師給的 Windows 檔），存檔時轉成 UTF-8
    @discardableResult
    func open(_ path: String, existingScan: CodeLabFileScanResult? = nil) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            setStatus(L("打不開 \(path)"))
            reloadFiles()
            return false
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if size > Self.maxOpenBytes {
            let name = (path as NSString).lastPathComponent
            let mb = String(format: "%.1f MB", Double(size) / 1_048_576)
            setStatus(L("檔案太大（\(mb)），不載入編輯器：\(name)（仍可選為輸入檔）"))
            reloadFiles(from: existingScan)
            return false
        }
        guard let data = FileManager.default.contents(atPath: path) else { setStatus(L("打不開 \(path)")); reloadFiles(from: existingScan); return false }
        let decoded = Self.decodeFile(data)
        let text = decoded?.text
        var note = ""
        if decoded?.big5 == true { note = L("這個檔案的中文是 Windows 的 Big5 編碼，存檔時會轉成 UTF-8") }
        // UTF-8 和 Big5 都讀不出來（二進位檔、別的編碼、壞掉的檔）：不開，也不換掉現在開著的檔——
        // 開成空白再讓人存檔，會把原檔蓋成空的。這裡 return 之後這個檔完全沒被碰過
        guard let text else {
            let name = (path as NSString).lastPathComponent
            setStatus(L("這個檔案的編碼讀不出來，不開啟：\(name)"))
            reloadFiles(from: existingScan)       // 下拉選單選回現在開著的檔
            if appDefaults === UserDefaults.standard {
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = L("這個檔案的編碼讀不出來，不開啟")
                a.informativeText = L("\(name) 不是 UTF-8，也不是 Big5，可能是二進位檔或壞掉的檔案。為了不蓋掉原檔，這裡不會打開它。")
                a.runModal()
            }
            return false
        }
        // 換檔前解除執行結束後的按鍵監聽；換畫面也收起舊終端機，避免擋住新開的程式碼
        if !runPanel.isRunning {
            stopWaiting()
            if showingRun {
                if reloadingWebProcess {
                    showingRun = false
                    runPanel.removeFromSuperview()
                    closeRunWindow(focus: false)
                } else { dismissRun(rerun: false) }
            }
        }
        file = path
        pendingRecovery = nil
        diskBaseline = text
        hasCleanRun = false
        problem = nil
        appDefaults.set(path, forKey: fileKey)
        dirty = false      // Big5 檔只是打開沒改：不算已修改，不然換檔／關格會悄悄用 UTF-8 覆蓋原檔；真的改了編輯器會送 dirty 過來（存檔才轉 UTF-8，開檔時狀態列有說明）
        loadEditor(text, path: path)
        cursorLine = 1; selection = ""
        let scanForOpen = existingScan ?? scanSourceFiles()
        let prevReusableScan = activeReusableScan
        activeReusableScan = scanForOpen
        defer { activeReusableScan = prevReusableScan }
        reloadFiles(from: scanForOpen, scrollToCurrent: true)
        refreshInput()
        setStatus(note.isEmpty ? (path as NSString).lastPathComponent : note)
        offerRecovery(path: path, diskText: text, diskDate: attrs[.modificationDate] as? Date)
        handleRightFileOpened(path)
        return true
    }

    /// 檔案內容解碼：UTF-8，不行再當 Big5（老師給的 Windows 檔）。都不行回 nil（二進位檔、別的編碼）。開檔和存檔前比對磁碟共用，兩邊對「讀得懂」的定義才一致
    static func decodeFile(_ data: Data) -> (text: String, big5: Bool)? {
        if let t = String(data: data, encoding: .utf8) { return (t, false) }
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosChineseTrad.rawValue)))
        if let t = String(data: data, encoding: big5) { return (t, true) }
        return nil
    }

    /// 比較時忽略換行格式與結尾多餘的換行。
    private static func comparableText(_ text: String) -> String {
        var value = text.replacingOccurrences(of: "\r\n", with: "\n")
        while value.hasSuffix("\n") { value.removeLast() }
        return value
    }

    private func loadDiskVersion(_ text: String, path: String) {
        pendingRecovery = nil
        loadEditor(text, path: path)
        diskBaseline = text
        dirty = false
        removeRecovery(for: path)
    }

    private func loadEditor(_ text: String, path: String) {
        editorToken = UUID().uuidString
        let ext = (path as NSString).pathExtension.lowercased()
        let lang = ext == "py" ? "python" : (["cpp", "cc", "cxx", "c", "h", "hpp"].contains(ext) ? "cpp" : "plaintext")
        js("cl.open(\(Self.jsString(path)), \(Self.jsString(text)), \(Self.jsString(lang)), \(Self.jsString(editorToken)))")
    }

    private static var recoveryDirectory: URL {
        let args = CommandLine.arguments
        let root = args.firstIndex(of: "--state-dir").flatMap {
            $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1], isDirectory: true) : nil
        } ?? Edition.supportDir
        return root.appendingPathComponent("codelab/recovery", isDirectory: true)
    }

    private static func recoveryURL(for path: String) -> URL {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        let hash = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        return recoveryDirectory.appendingPathComponent(hash + ".json")
    }

    @discardableResult private func removeRecovery(for path: String) -> Bool {
        let url = Self.recoveryURL(for: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        do { try FileManager.default.removeItem(at: url); return true }
        catch { setStatus(L("復原副本刪除失敗：\(error.localizedDescription)")); return false }
    }

    private func writeRecovery(_ text: String, path: String) {
        guard path == file, dirty, pendingRecovery == nil,
              text.utf8.count <= Int(Self.maxOpenBytes) else { return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let copy = RecoveryCopy(path: path, text: text, savedAt: Date(),
                                diskModificationDate: attrs?[.modificationDate] as? Date,
                                diskSize: (attrs?[.size] as? NSNumber)?.uint64Value,
                                baseline: diskBaseline)
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            try FileManager.default.createDirectory(at: Self.recoveryDirectory, withIntermediateDirectories: true)
            try encoder.encode(copy).write(to: Self.recoveryURL(for: path), options: .atomic)
        } catch { setStatus(L("復原副本寫入失敗：\(error.localizedDescription)")) }
    }

    private func offerRecovery(path: String, diskText: String, diskDate: Date?) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let data = try? Data(contentsOf: Self.recoveryURL(for: path)),
              let copy = try? decoder.decode(RecoveryCopy.self, from: data), copy.path == path,
              copy.text.utf8.count <= Int(Self.maxOpenBytes) else { return }
        // 原檔已存成相同內容（例如寫完原檔、還沒刪副本就當掉），不用再問。
        if copy.text == diskText { removeRecovery(for: path); return }
        // 副本比磁碟檔舊（之後別人或 AI 又改過這個檔）也要問：不問的話一打字就把唯一的副本蓋掉（agy Sonnet 11/6 審查）。
        // 還原後存檔時照樣走外部修改的衝突比對（baseline 是當時的磁碟內容）
        let diskNewer = copy.savedAt <= (diskDate ?? .distantPast)
        pendingRecovery = copy
        let msg = diskNewer ? L("上次有沒存的修改，但這個檔之後又被改過。要還原嗎？（存檔時會再比對兩邊）") : L("上次有沒存的修改，要還原嗎？")
        js("cl.offerRecovery(\(Self.jsString(msg)), \(Self.jsString(L("還原"))), \(Self.jsString(L("丟掉"))))")
    }

    private func chooseRecovery(restore: Bool) {
        guard let copy = pendingRecovery, copy.path == file else { return }
        if restore {
            pendingRecovery = nil
            diskBaseline = copy.baseline ?? diskBaseline
            loadEditor(copy.text, path: copy.path)
            dirty = true
            setStatus(L("已還原上次沒存的修改（尚未存檔）"))
        } else {
            // 只丟復原副本；原始磁碟檔案與開檔時的編碼提示維持原狀。
            guard removeRecovery(for: copy.path) else { return }
            pendingRecovery = nil
            loadEditor(diskBaseline ?? "", path: copy.path)
            setStatus(L("已丟掉復原副本"))
        }
    }

    /// 明確選擇「不存，直接結束」才刪；一般關閉／背景收格失敗仍保留副本。
    func discardRecoveryForQuit() {
        guard let file else { return }
        removeRecovery(for: file)
        dirty = false
        editorToken = UUID().uuidString // 拒收已排進橋接佇列的舊備份
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        reloadingWebProcess = true
        // 最近一次已收到的內容在副本裡；重載後走同一個還原提示，不叫出視窗或設焦點。
        webView.reload()
    }

    /// 存進指定的 targetFile；核對路徑，避免非同步切檔把 A 檔寫進 B 檔。
    private func save(_ text: String, from sourcePath: String, to targetFile: String) -> Bool {
        reloadedExternalChange = false
        guard !targetFile.isEmpty else { setStatus(L("先選一個檔案或按「新檔案」")); return false }
        guard sourcePath == targetFile else { return false }
        guard pendingRecovery == nil else { setStatus(L("上次有沒存的修改，要還原嗎？")); return false }
        do {
            // 磁碟上的檔案已經不是我們上次讀／寫的樣子（旁邊的 AI 改過）。檔案被刪掉就照舊寫回去；讀不出來（不是 UTF-8 也不是 Big5）算有衝突，不能無聲蓋掉
            var diskText: String?
            var diskChanged = false
            if file == targetFile, let baseline = diskBaseline, let raw = FileManager.default.contents(atPath: targetFile) {
                if let d = Self.decodeFile(raw) { diskText = d.text; diskChanged = Self.comparableText(d.text) != Self.comparableText(baseline) }
                else { diskChanged = true }
            }
            if diskChanged, let baseline = diskBaseline {
                // 只看內容有沒有跟基準不同（dirty 旗標來自另一條非同步路徑，可能還沒更新，不能靠它）
                if let disk = diskText, Self.comparableText(text) == Self.comparableText(baseline) {
                    loadDiskVersion(disk, path: targetFile)
                    reloadedExternalChange = true
                    setStatus(L("檔案被別處改過，已載入新版"))
                    return false
                }
                let answer: String
                if !interactiveSave {
                    setStatus(L("\((targetFile as NSString).lastPathComponent) 被別處改過，你也有修改：先不自動收，請回來處理"))
                    return false
                }
                if showingConflict { return false }
                if let automatic = Self.conflictAnswer, CommandLine.arguments.contains("--state-dir") {
                    answer = automatic
                } else {
                    showingConflict = true
                    defer { showingConflict = false }
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = L("「\((targetFile as NSString).lastPathComponent)」被別處改過，你也有修改")
                    alert.informativeText = L("請選擇要保留的版本。載入新版前會先另存你的修改。")
                    alert.addButton(withTitle: diskText == nil ? L("我的修改另存一份（編輯器不動）") : L("載入新版（我的修改另存一份）"))
                    alert.addButton(withTitle: L("用我的覆蓋"))
                    alert.addButton(withTitle: L("取消"))
                    let response = alert.runModal()
                    answer = response == .alertFirstButtonReturn ? "load" : (response == .alertSecondButtonReturn ? "keep" : "cancel")
                }
                if answer == "load" {
                    let path = targetFile as NSString
                    let ext = path.pathExtension
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = "yyyyMMdd-HHmmss"
                    let stem = (path.lastPathComponent as NSString).deletingPathExtension
                    let name = "\(stem).我的修改-\(formatter.string(from: Date()))" + (ext.isEmpty ? "" : ".\(ext)")
                    let backup = (path.deletingLastPathComponent as NSString).appendingPathComponent(name)
                    try text.write(toFile: backup, atomically: true, encoding: .utf8)
                    if let disk = diskText {
                        loadDiskVersion(disk, path: targetFile)
                        setStatus(L("已載入新版，你的修改存在 \(backup)"))
                    } else {
                        setStatus(L("磁碟上的版本讀不出來，編輯器沒動；你的修改另存在 \(backup)"))
                    }
                    return false
                }
                guard answer == "keep" else { return false }
            }
            try text.write(toFile: targetFile, atomically: true, encoding: .utf8)
            removeRecovery(for: targetFile)
            if file == targetFile {
                diskBaseline = text; dirty = false
                js("cl.saved(\(Self.jsString(editorToken)), \(Self.jsString(text)))")
            }
            if CodeLabFileBarModel.shouldReloadAfterSave(
                savedPath: targetFile,
                directory: directory,
                existingRelativePaths: knownFileRelativePaths
            ) {
                reloadFiles()
            } else {
                updateDirtyIndicator()
            }
            return true
        } catch {
            setStatus(L("存檔失敗：\(error.localizedDescription)"))
            return false
        }
    }

    /// 換檔案前：改過的先存（明確鎖定當下的檔案路徑，並用 isSwitchingFile 防止連續換檔重入）
    /// 讀不到編輯器的字、或存檔失敗（save 已經在狀態列寫原因）就不繼續：換檔會丟掉沒存的修改。failed＝不換時要還原什麼（例如檔案選單）
    private func saveIfDirty(failed: (() -> Void)? = nil, _ then: @escaping () -> Void) {
        guard !isSwitchingFile else { failed?(); return }
        // 還在問要不要還原時換檔：同上，編輯器唯讀＝磁碟內容，直接換；副本留著
        guard dirty, pendingRecovery == nil, let target = file else { dirty = false; return then() }
        guard ready else {
            setStatus(L("讀不到編輯器裡的內容，沒有換檔案"))
            failed?()
            return
        }
        isSwitchingFile = true
        let token = editorToken
        web.evaluateJavaScript("cl.text()") { [weak self] r, _ in
            guard let self else { return }
            self.isSwitchingFile = false
            // then()／failed() 做完（新檔已開、或留在舊檔）才放行排著的關閉，它們才看得到換檔後的 file 和 dirty
            defer { self.runAfterSwitch() }
            if self.editorToken == token, let u = Self.unpackText(r), u.path == target {
                if self.save(u.text, from: u.path, to: target) { then() } else { failed?() }
                return
            }
            self.setStatus(L("讀不到編輯器裡的內容，沒有換檔案"))
            failed?()
        }
    }

    private func runAfterSwitch() {
        let q = afterSwitch
        afterSwitch = []
        q.forEach { $0() }
    }

    // MARK: 檢查、執行

    @objc private func check() { startCheck(retrying: false) }
    private func startCheck(retrying: Bool) {
        if !runPanel.isRunning { stopWaiting() }
        withText { [weak self] text, target in self?.doCheck(text, targetFile: target, retrying: retrying) }
    }
    @objc private func run() { startRun(retrying: false) }
    private func startRun(retrying: Bool) {
        withText { [weak self] text, target in self?.doRun(text, targetFile: target, retrying: retrying) }
    }
    private func withText(_ f: @escaping (String, String) -> Void) {
        guard let expected = file, !expected.isEmpty else {
            setStatus(L("先選一個檔案或按「新檔案」"))
            return
        }
        guard ready else { return }
        let token = editorToken
        web.evaluateJavaScript("cl.text()") { [weak self] r, _ in
            guard let self, self.editorToken == token,
                  let u = Self.unpackText(r), u.path == expected, self.file == expected else { return }
            f(u.text, expected)
        }
    }

    /// 偵測是否用到 Windows 專屬相容寫法（conio.h、system("pause")／system("cls")），交作業前提醒留意學校環境
    private static func usesWindowsCompat(_ code: String, file: String) -> Bool {
        guard CodeRunner.isCpp(file) else { return false }
        if code.range(of: #"#\s*include\s*[<"]conio\.h[>"]"#, options: .regularExpression) != nil { return true }
        return code.range(of: #"system\s*\(\s*"(pause|cls)""#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 等工具偵測／引導的時候使用者可能還在打字：存檔前重新拿編輯器現在的字，不然會把按鍵當下的舊字寫回去、還把「沒存」的記號清掉
    private func freshText(_ old: String, targetFile: String, _ then: @escaping (String) -> Void) {
        guard ready else { then(old); return }
        let token = editorToken
        web.evaluateJavaScript("cl.text()") { [weak self] r, _ in
            guard let self, self.editorToken == token else { return }
            if let u = Self.unpackText(r), u.path == targetFile { then(u.text) } else { then(old) }      // performCheck／performRun 自己會擋已經換檔的
        }
    }

    private func doCheck(_ text: String, targetFile: String, retrying: Bool = false) {
        // 該檔案要用的工具還沒就緒（沒裝 Xcode 命令列工具之類）：跳引導、不往下跑
        CodeLabSetup.ensureReady(for: targetFile, from: window) { [weak self] ok in
            guard ok, let self else { return }
            self.freshText(text, targetFile: targetFile) { self.performCheck($0, targetFile: targetFile, retrying: retrying) }
        }
    }

    private func performCheck(_ text: String, targetFile: String, retrying: Bool) {
        // 等待期間使用者切到別的檔：不存檔也不檢查，避免狀態列誤報
        guard self.file == targetFile else {
            setStatus(L("已切換檔案，這次檢查取消"))
            return
        }
        guard save(text, from: targetFile, to: targetFile) else {
            if reloadedExternalChange && !retrying { startCheck(retrying: true) }
            return
        }
        if !runPanel.isRunning {
            stopWaiting()
            if showingRun { dismissRun(rerun: false) }
        }
        setStatus(L("檢查中…"))
        let compatUsed = Self.usesWindowsCompat(text, file: targetFile)
        CodeRunner.check(file: targetFile) { [weak self] status, diags, msg in
            guard let self, self.file == targetFile else { return }
            switch status {
            case .unsupported:
                self.js("cl.markers([])")
                self.problem = nil
                self.setStatus(msg)
            case .failed:
                self.sendMarkers(diags)
                self.lastInput = nil     // 檢查沒有用到輸入檔，問 AI 的訊息不要殘留上一次執行的
                let errors = diags.filter { $0.severity == "error" }.count
                let firstLine = msg.split(separator: "\n").map(String.init).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? L("檢查失敗")
                if errors > 0 {
                    self.problem = (L("檢查時發現 \(errors) 個錯誤"), Self.tail(msg))
                    self.setStatus(L("\(errors) 個錯誤：") + firstLine)
                } else {
                    self.problem = (L("檢查時發現錯誤"), Self.tail(msg))
                    self.setStatus(L("檢查失敗：") + firstLine)
                }
            case .ok:
                self.sendMarkers(diags)
                self.problem = nil
                if diags.isEmpty {
                    self.setStatus(compatUsed
                        ? L("檢查完：沒有發現錯誤（提醒：程式用到了 Windows 專用寫法，交作業前請確認學校環境是否支援）")
                        : L("檢查完：沒有發現錯誤"))
                } else {
                    let firstLine = msg.split(separator: "\n").first.map(String.init) ?? ""
                    self.setStatus(L("警告：") + firstLine)
                }
            }
        }
    }

    private func doRun(_ text: String, targetFile: String, retrying: Bool = false) {
        CodeLabSetup.ensureReady(for: targetFile, from: window) { [weak self] ok in
            guard ok, let self else { return }
            self.freshText(text, targetFile: targetFile) { self.performRun($0, targetFile: targetFile, retrying: retrying) }
        }
    }

    private func performRun(_ text: String, targetFile: String, retrying: Bool) {
        // 等待期間使用者切到別的檔：不存檔也不執行，避免清掉新檔紅線或跑舊檔
        guard self.file == targetFile else {
            setStatus(L("已切換檔案，這次執行取消"))
            return
        }
        guard save(text, from: targetFile, to: targetFile) else {
            if reloadedExternalChange && !retrying { startRun(retrying: true) }
            return
        }
        if CodeRunner.isHeader(targetFile) {
            setStatus(L("這是標頭檔（.h／.hpp），不能單獨執行；請切到 .c 或 .cpp 主程式檔再按執行"))
            return
        }
        if !CodeRunner.isRunnable(targetFile) {
            setStatus(L("這是文字／輸入檔，不能執行；請切到程式檔（.cpp、.c、.py）再按執行"))
            return
        }
        js("cl.markers([])")
        problem = nil
        hasCleanRun = false
        stopWaiting()
        let input = CodeRunner.effectiveInput(for: targetFile, choice: appDefaults.string(forKey: CodeRunner.inputChoiceKey(targetFile)))
        lastInput = input
        if let input { setStatus(L("執行中…（輸入：\((input as NSString).lastPathComponent)）")) }
        else { setStatus(mode == .below ? L("執行中…（下面可以輸入）") : L("執行中…（執行畫面可以輸入）")) }
        refreshInput()
        showRun()
        runPanel.layoutSubtreeIfNeeded()   // 剛放進去還沒排版：終端機大小是 0，程式開起來的輸出會畫不出來
        runPanel.run(file: targetFile, input: input)
        updateRunButton()
        runPanel.window?.makeFirstResponder(runPanel.terminal)
    }

    // MARK: 給 AI 的上下文

    /// 送出訊息時附給 Claude 的一行；沒打開檔案就 nil
    func contextLine() -> String? {
        guard let file else { return nil }
        var s = ModelCarry.codeLabMarker + "我正在看 \(file) 第 \(cursorLine) 行"
        if !selection.isEmpty { s += "，選取了：\n```\n\(selection)\n```\n" } else { s += "。" }
        let logPath = CodeRunner.lastRunLog(for: file)
        if FileManager.default.fileExists(atPath: logPath) {
            s += "最後一次執行的畫面紀錄在 \(logPath)（需要時自己讀）。"
        }
        if dirty { s += L("（檔案還有沒存的修改）") }
        return s
    }

    // MARK: 網頁傳來的

    fileprivate func received(_ m: WKScriptMessage) {
        guard let o = m.body as? [String: Any], let type = o["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            defer { reloadingWebProcess = false }
            applyTheme(theme)
            // 上次打開的檔：還在、在這段對話的資料夾裡、且不超過編輯器大小上限才開；否則優先挑可執行的程式檔
            let dirPrefix = (directory as NSString).standardizingPath + "/"
            if let last = appDefaults.string(forKey: fileKey),
               (last as NSString).standardizingPath.hasPrefix(dirPrefix),
               Self.canAutoOpen(last) {
                open(last)
            } else if let pick = preferredInitialFile() {
                open((directory as NSString).appendingPathComponent(pick))
            } else {
                setStatus(L("按「新檔案」開始寫程式（資料夾：\(ClaudeEnvs.tilde(directory))）"))
            }
            restoreSavedRefIfNeeded()
        case "changed":
            guard o["path"] as? String == file, o["token"] as? String == editorToken,
                  pendingRecovery == nil else { break }
            dirty = true
            throttledCheckRefExists()
        case "recovery":
            guard o["path"] as? String == file, o["token"] as? String == editorToken,
                  let path = file, let text = o["text"] as? String else { break }
            writeRecovery(text, path: path)
        case "recoveryTooLarge":
            guard o["path"] as? String == file, o["token"] as? String == editorToken else { break }
            setStatus(L("內容超過 2 MB，暫停復原備份；請手動存檔"))
        case "recoveryChoice":
            guard o["path"] as? String == file, o["token"] as? String == editorToken,
                  let restore = o["restore"] as? Bool else { break }
            chooseRecovery(restore: restore)
        case "cursor":
            cursorLine = o["line"] as? Int ?? cursorLine
            selection = o["selection"] as? String ?? ""
        case "save":
            // 訊息帶著發出它的檔案：切檔之後才送到的舊訊息，不能存進現在選的檔
            guard let sent = o["path"] as? String, !sent.isEmpty else { setStatus(L("先選一個檔案或按「新檔案」")); break }
            guard sent == file, o["token"] as? String == editorToken else { break }
            if let t = o["text"] as? String, save(t, from: sent, to: sent) { setStatus(L("已存檔")) }
        case "check":
            guard let sent = o["path"] as? String, !sent.isEmpty else { setStatus(L("先選一個檔案或按「新檔案」")); break }
            guard sent == file, o["token"] as? String == editorToken else { break }
            if let t = o["text"] as? String { doCheck(t, targetFile: sent) }
        case "run":
            guard let sent = o["path"] as? String, !sent.isEmpty else { setStatus(L("先選一個檔案或按「新檔案」")); break }
            guard sent == file, o["token"] as? String == editorToken else { break }
            if let t = o["text"] as? String { doRun(t, targetFile: sent) }
        case "toggleRef":
            _ = toggleRef(focusEditor: true)
        case "closeRef":
            closeRef(clearSaved: true, focusEditor: true)
        case "log": NSLog("codelab: \(o["text"] ?? "")")
        default: break
        }
    }

    private func setStatus(_ s: String) { status.stringValue = s; status.toolTip = s; onStatus?(s) }
    var onStatus: ((String) -> Void)?

    /// main.swift 的隔離測試：不需要聊天室／視窗，也不設焦點。edit 走真正的 Monaco change＋2 秒防抖。
    func recoveryProbe(path: String, action: String, attempt: Int = 0, done: @escaping (String) -> Void) {
        guard CommandLine.arguments.contains("--state-dir") else { return }
        guard ready else {
            guard attempt < 100 else { done("error=editor not ready\n"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.recoveryProbe(path: path, action: action, attempt: attempt + 1, done: done)
            }
            return
        }
        open(path)
        js("cl.text()") { [weak self] value in
            guard let self else { return }
            guard self.file == path, Self.unpackText(value)?.path == path else {
                done("error=open failed\n"); return
            }
            switch action {
            case "edit":
                guard self.pendingRecovery == nil else {
                    self.dumpRecoveryProbe(path: path, done: done); return
                }
                let text = (Self.unpackText(value)?.text ?? "") + "\n// CodeLab recovery probe：未存的修改\n"
                self.js("monaco.editor.getEditors()[0].getModel().setValue(\(Self.jsString(text)))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    self?.dumpRecoveryProbe(path: path, done: done)
                }
            case "restore", "discard":
                self.chooseRecovery(restore: action == "restore")
                self.dumpRecoveryProbe(path: path, done: done)
            case "save":
                // 模擬先還原再正常存檔；外部修改仍走原來的衝突檢查。
                self.chooseRecovery(restore: true)
                self.withText { [weak self] text, target in
                    guard let self else { return }
                    let previous = self.interactiveSave
                    self.interactiveSave = false // 無視窗測試遇到衝突只回報，不能跳出 modal 搶焦點
                    defer { self.interactiveSave = previous }
                    _ = self.save(text, from: target, to: target)
                    self.dumpRecoveryProbe(path: path, done: done)
                }
            case "close":
                // 模擬關格子（非互動）：回報能不能關，副本要留著
                self.saveForClose(interactive: false) { [weak self] ok in
                    self?.dumpRecoveryProbe(path: path) { done("closeAllowed=\(ok)\n" + $0) }
                }
            default:
                self.dumpRecoveryProbe(path: path, done: done)
            }
        }
    }

    private func dumpRecoveryProbe(path: String, done: @escaping (String) -> Void) {
        js("cl.text()") { [weak self] value in
            guard let self else { return }
            let url = Self.recoveryURL(for: path)
            let copy = (try? String(contentsOf: url, encoding: .utf8)) ?? "(no recovery copy)"
            let editor = Self.unpackText(value)?.text ?? "(unavailable)"
            done("path=\(url.path)\ndirty=\(self.dirty) pendingRecovery=\(self.pendingRecovery != nil)\nstatus=\(self.status.stringValue)\n--recovery--\n\(copy)\n--editor--\n\(editor)\n")
        }
    }

    /// 測試用（main.swift 的 --codelab）：按檢查／執行，等狀態列有結果再回報；context＝給 Claude 的那行
    func testAction(_ act: String, _ done: @escaping (String) -> Void) {
        if act == "pasteboard-write-count" {
            done(AppPasteboard.writeCountHookJSON(args: ProcessInfo.processInfo.arguments))
            return
        }
        if act == "toolbar" || act.hasPrefix("toolbar=") {
            let w = act == "toolbar" ? bounds.width : CGFloat(Double(String(act.dropFirst("toolbar=".count))) ?? 800)
            let saved = frame
            frame.size.width = w
            layoutSubtreeIfNeeded()
            let metrics = Self.toolbarMetrics(scale: sc, font: barFont)
            layoutBar(controlHeight: metrics.controlHeight, barHeight: metrics.barHeight)
            refreshInput()
            refreshRefMenu()
            if barLevel >= 2 { moreKey = ""; rebuildMore(level: barLevel) }
            needsDisplay = true
            displayIfNeeded()

            let report = toolbarReport(width: w)
            frame = saved
            needsLayout = true
            DispatchQueue.main.async { [weak self] in self?.needsLayout = true }
            done(Self.toolbarReportJSON(report))
            return
        }
        // switch=<路徑>：走跟下拉選檔一樣的路（改過的先存再換），給 Big5 考題用
        if act.hasPrefix("switch=") {
            let target = String(act.dropFirst("switch=".count))
            return saveIfDirty { [weak self] in self?.open(target); done("switched") }
        }
        switch act {
        case "dirty": dirty = true; done("dirty")
        case "edit":   // 改編輯器內容（跟打字一樣會回報「改過了」）
            js("monaco.editor.getEditors()[0].getModel().setValue('int main(){ return 7; }\\n')")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in done("dirty=\(self?.dirty == true)") }
        case _ where act.hasPrefix("open="):   // 測試：直接開某個檔（open=/絕對路徑），回報開完後的 file 和狀態列
            open(String(act.dropFirst(5)))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in done("file=\(self?.file ?? "nil") dirty=\(self?.dirty == true) status=\(self?.status.stringValue ?? "")") }
        case _ where act.hasPrefix("input="):   // 測試：選輸入檔（input=typing／auto／絕對路徑）
            setInputChoice(act.dropFirst(6) == "auto" ? nil : String(act.dropFirst(6)))
            done("choice=\(file.flatMap { appDefaults.string(forKey: CodeRunner.inputChoiceKey($0)) } ?? "nil") menu=\(inputPopup.itemTitles) button=\(inputPopup.title)")
        case "ask":     // 測試：按「問 AI」，回報組出來的訊息和按鈕狀態
            let m = askMessage()
            askAI()
            let draft = ((superview as? ChatPane)?.inputBar.textView.string) ?? "（沒有 ChatPane）"
            done("button=\(askButton.isHidden ? "隱藏" : "顯示") status=\(status.stringValue)\n--msg--\n\(m ?? "nil")\n--draft-same=\(draft == m)")
        case _ where act.hasPrefix("snap="):   // 測試：把學習區暫時調成某個寬度拍成圖（snap=寬度|圖檔），回報工具列收到第幾級
            let arg = act.dropFirst(5).split(separator: "|", maxSplits: 1).map(String.init)
            let w = CGFloat(Double(arg.first ?? "") ?? 800)
            let snapOut = arg.count > 1 ? arg[1] : snapPath
            let saved = frame
            frame.size.width = w
            layoutSubtreeIfNeeded()
            let level = barLevel
            // 等一下讓畫面真的重畫（不然離螢幕渲染會拿到沒更新的按鈕圖）。背景是透明的：墊深色背景，用 layer 渲染
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                self.wantsLayer = true
                let oldBG = self.layer?.backgroundColor
                self.layer?.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor
                for v in self.bar.subviews { v.needsDisplay = true }
                self.needsDisplay = true
                self.displayIfNeeded()
                CATransaction.flush()
                let sc2 = 2
                if let ctx = CGContext(data: nil, width: Int(self.bounds.width) * sc2, height: Int(self.bounds.height) * sc2, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let l = self.layer {
                    ctx.scaleBy(x: CGFloat(sc2), y: CGFloat(sc2))
                    l.render(in: ctx)
                    if let img = ctx.makeImage() {
                        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: snapOut))
                    }
                }
                self.layer?.backgroundColor = oldBG
                self.frame = saved
                self.needsLayout = true
                done("titles=\([self.runButton, self.checkButton, self.askButton].map { $0.title }) width=\(Int(w)) level=\(level) status=\(self.status.stringValue) askShown=\(!self.askButton.isHidden)")
            }
        // ── 測試專用（codenv_2 加的）：編輯器內容、紅線、按鈕狀態、停止、起手式模板 ──
        case _ where act.hasPrefix("js="):     // 在編輯器網頁跑一段 JS，回報結果（例如 js=JSON.stringify(monaco.editor.getModelMarkers({}).map(m=>[m.startLineNumber,m.message])) ）
            js(String(act.dropFirst(3))) { r in done("js→ \(r.map { "\($0)" } ?? "nil")") }
        case _ where act.hasPrefix("settext="):   // 把編輯器內容換成某個文字檔的內容（跟打字一樣會回報「改過了」）；檔案路徑給絕對路徑
            let t = (try? String(contentsOfFile: String(act.dropFirst(8)), encoding: .utf8)) ?? ""
            js("monaco.editor.getEditors()[0].getModel().setValue(\(Self.jsString(t)))")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in done("dirty=\(self?.dirty == true)") }
        case "ui":
            done("執行鈕=\(runButton.title)/\(runPanel.isRunning ? "跑中" : "沒在跑") 問AI=\(askButton.isHidden ? "隱藏" : "顯示") 返回程式碼=\(backButton.isHidden ? "隱藏" : "顯示") dirty=\(dirty) 檔案選單=\(filePopup.titleOfSelectedItem ?? "nil") file=\(file ?? "nil") status=\(status.stringValue)")
        case "stop": stopRun(); done("已按停止 running=\(runPanel.isRunning)")
        case "menu":   // 假裝點開檔案選單（觸發重新掃描），回報選單項目
            if let m = filePopup.menu { menuNeedsUpdate(m) }
            done("檔案選單項目=\(filePopup.itemTitles)")
        case _ where act.hasPrefix("starter="): done("模板(\(act.dropFirst(8)))：\(Self.starterTemplate(for: String(act.dropFirst(8))).prefix(60).replacingOccurrences(of: "\n", with: "⏎"))")
        case "context": done("file=\(file ?? "nil") ready=\(ready)\n" + (contextLine() ?? "nil"))
        case "check":
            onStatus = { s in if !s.hasSuffix("…") { done(L("狀態：") + s) } }
            check()
        case "run":
            onRunFinished = { [weak self] code in
                self?.onRunFinished = nil
                let ran = self?.runPanel.currentFile ?? self?.file
                let log = ran.flatMap { Self.readLogTail(CodeRunner.lastRunLog(for: $0)) } ?? L("（沒有紀錄）")
                done(L("代碼 \(code)\n") + log)
            }
            run()
        case "mode1", "mode2", "mode3", "mode4":
            setMode(Mode(rawValue: Int(act.dropFirst(4))!)!)
            done("mode=\(mode.rawValue)")
        case _ where act == "select" || act.hasPrefix("select="):
            let text = act.hasPrefix("select=") ? String(act.dropFirst("select=".count)) : "int main()"
            selection = text
            let endCol = max(2, text.count + 1)
            js("(() => { const ed = monaco.editor.getEditors()[0]; if (ed && ed.getModel()) { const m = ed.getModel(); ed.setSelection(new monaco.Selection(1, 1, 1, Math.min(m.getLineMaxColumn(1), \(endCol)))); } })()")
            done("selectionLength=\(selection.count) canAskAI=\(canAskAI)")
        case "runstart":
            run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                done("running=\(self.runPanel.isRunning) showingRun=\(self.showingRun)")
            }
        case _ where act.hasPrefix("edkey="):   // 測試：聊天室有灰字建議、游標在編輯器時按 Tab 或 /，回報焦點和輸入框有沒有被搶
            guard let w = window, let c = sequence(first: superview, next: { $0?.superview }).compactMap({ $0 as? ChatPane }).first else { done("找不到聊天室"); return }
            c.inputBar.textView.string = ""
            c.inputBar.suggestion = "灰字建議"
            if act == "edkey=chat" {   // 對照組：焦點在聊天內容上，Tab 仍要採用建議
                func webs(_ v: NSView) -> [WKWebView] { v === self ? [] : (v as? WKWebView).map { [$0] } ?? v.subviews.flatMap(webs) }
                if let chat = webs(c).first { w.makeFirstResponder(chat) }
            } else {
                w.makeFirstResponder(web)
                js("cl.focus()")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                let tab = act != "edkey=slash"
                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                            context: nil, characters: tab ? "\t" : "/", charactersIgnoringModifiers: tab ? "\t" : "/", isARepeat: false, keyCode: tab ? 48 : 44) { NSApp.sendEvent(e) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let inEditor = (w.firstResponder as? NSView).map { $0 === self?.web || $0.isDescendant(of: self?.web ?? $0) && self?.web != nil } ?? false
                    let head = "焦點在編輯器=\(inEditor) 焦點=\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") 輸入框=[\(c.inputBar.textView.string)]"
                    self?.js("monaco.editor.getEditors()[0].getValue().length") { r in done(head + " 編輯器字數=\(r.map { "\($0)" } ?? "nil")") }
                }
            }
        case "key", "cmdc":
            // 在執行結果上按一個鍵（a，或 ⌘ C），走跟真的按鍵一樣的 sendEvent（監聽器看得到）
            let w = runWindow?.isVisible == true ? runWindow : window
            let cmd = act == "cmdc"
            if let w, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: cmd ? .command : [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: cmd ? "c" : "a", charactersIgnoringModifiers: cmd ? "c" : "a", isARepeat: false, keyCode: cmd ? 8 : 0) {
                NSApp.sendEvent(e)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.testAction("state", done) }
        case "state":
            let fr = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            js("monaco.editor.getModelMarkers({}).length") { [weak self] r in
                guard let self else { return }
                done("mode=\(self.mode.rawValue) split=\(self.split.isVertical ? "左右" : "上下")×\(self.split.arrangedSubviews.count) showingRun=\(self.showingRun) runWindow=\(self.runWindow?.isVisible == true) waiting=\(self.keyMonitor != nil) focus=\(fr) markers=\(r ?? "?") lab=\(Int(self.frame.width))x\(Int(self.frame.height)) term=\(Int(self.runPanel.terminal.frame.width))x\(Int(self.runPanel.terminal.frame.height)) text=\(self.runPanel.terminal.withTerminalPublic { t in (0..<min(t.rows, 5)).map { r in (0..<min(t.cols, 40)).compactMap { t.getText(col: $0, row: r) }.joined().trimmingCharacters(in: .whitespaces) }.joined(separator: "⏎") }) chatHidden=\(self.superview?.subviews.first { $0 is WKWebView }?.isHidden ?? false) status=\(self.status.stringValue)")
            }
        default:
            if handleLayoutBTestAction(act, done) { return }
            if handleRefTestAction(act, done) { return }
            if handleRefToggleTestAction(act, done) { return }
            if handleFileBarTestAction(act, done) { return }
            if handleDragRefTestAction(act, done) { return }
            done(L("不認得 \(act)"))
        }
    }

    // MARK: 版面 B 測試掛鉤（--codelab layoutb / aipos= / typetext= / undo / dragdiv= / pet= / focusmove= / focus= / mode=）

    struct LayoutBSnapshot: Equatable {
        let aiOnRight: Bool
        let mode: Int
        let codeShare: CGFloat
        let paneWidth: CGFloat
        let labFrame: NSRect
        let chatWebFrame: NSRect
        let inputFrame: NSRect
        let dividerFrame: NSRect
        let petReserveW: CGFloat
        let editorToken: String
        let file: String?
        let dirty: Bool
        let hasToolbar: Bool
        let runPanelFrame: NSRect
        let webFrame: NSRect
        let isRunShown: Bool
        let toolbarFrame: NSRect
        let chatHidden: Bool
    }

    static func parseAIPosArgument(_ raw: String) -> Bool? {
        switch raw {
        case "right": return true
        case "left": return false
        default: return nil
        }
    }

    static func parseFocusMoveDirection(_ raw: String) -> (dx: Int, dy: Int)? {
        switch raw {
        case "h": return (-1, 0)
        case "l": return (1, 0)
        case "j": return (0, 1)
        case "k": return (0, -1)
        default: return nil
        }
    }

    static func classifyFirstResponder(isChatInput: Bool, inEditor: Bool, inRun: Bool, inFiles: Bool = false) -> String {
        if isChatInput { return "chatInput" }
        if inEditor { return "editor" }
        if inRun { return "run" }
        if inFiles { return "files" }
        return "other"
    }

    private static func finiteRound(_ v: CGFloat, places: Double = 100) -> Double {
        let d = Double(v)
        guard d.isFinite else { return 0 }
        let r = (d * places).rounded() / places
        return r == 0 ? 0 : r
    }

    static func rectDict(_ rect: NSRect) -> [String: Double] {
        [
            "x": finiteRound(rect.minX),
            "y": finiteRound(rect.minY),
            "w": finiteRound(rect.width),
            "h": finiteRound(rect.height),
        ]
    }

    private static func encodeJSONLine(_ obj: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json.replacingOccurrences(of: "\n", with: "")
    }

    static func layoutBSnapshotJSON(_ snapshot: LayoutBSnapshot, extra: [String: Any] = [:]) -> String {
        var obj: [String: Any] = [
            "aiOnRight": snapshot.aiOnRight,
            "mode": snapshot.mode,
            "codeShare": finiteRound(snapshot.codeShare, places: 10000),
            "paneWidth": finiteRound(snapshot.paneWidth),
            "labFrame": rectDict(snapshot.labFrame),
            "chatWebFrame": rectDict(snapshot.chatWebFrame),
            "inputFrame": rectDict(snapshot.inputFrame),
            "dividerFrame": rectDict(snapshot.dividerFrame),
            "petReserveW": finiteRound(snapshot.petReserveW),
            "editorToken": snapshot.editorToken,
            "dirty": snapshot.dirty,
            "hasToolbar": snapshot.hasToolbar,
            "runPanelFrame": rectDict(snapshot.runPanelFrame),
            "webFrame": rectDict(snapshot.webFrame),
            "isRunShown": snapshot.isRunShown,
            "toolbarFrame": rectDict(snapshot.toolbarFrame),
            "chatHidden": snapshot.chatHidden,
        ]
        if let file = snapshot.file {
            obj["file"] = file
        } else {
            obj["file"] = NSNull()
        }
        for (k, v) in extra {
            obj[k] = v
        }
        return encodeJSONLine(obj)
    }

    private func enclosingChatPane() -> ChatPane? {
        sequence(first: superview, next: { $0?.superview }).compactMap { $0 as? ChatPane }.first
    }

    private func viewRectInChatPane(_ view: NSView, chatPane: ChatPane) -> NSRect {
        guard !view.isHidden, view.superview != nil, view.window === chatPane.window else { return .zero }
        return chatPane.convert(view.bounds, from: view)
    }

    private func currentFirstResponderKind(in chatPane: ChatPane) -> String {
        guard let fr = window?.firstResponder else { return "other" }
        let inputTV = chatPane.inputBar.textView
        let isChatInput = fr === inputTV || ((fr as? NSView)?.isDescendant(of: inputTV) ?? false)
        let inEditor = (fr as? NSView).map { $0 === web || $0.isDescendant(of: web) } ?? false
        let inRun = (fr as? NSView).map { $0 === runPanel.terminal || $0.isDescendant(of: runPanel) } ?? false
        let inFiles = (fr as? NSView).map { $0 === fileBar || $0.isDescendant(of: fileBar) } ?? false
        return Self.classifyFirstResponder(isChatInput: isChatInput, inEditor: inEditor, inRun: inRun, inFiles: inFiles)
    }

    private func buildLayoutBSnapshot(in chatPane: ChatPane) -> LayoutBSnapshot {
        let barVisible = !bar.isHidden && bar.superview != nil && bar.frame.width > 0 && bar.frame.height > 0
        let runCoversBar = showingRun && !runPanel.isHidden && runPanel.superview === self && runPanel.frame.intersects(bar.frame)
        return LayoutBSnapshot(
            aiOnRight: Prefs.shared.codeLabAIOnRight,
            mode: mode.rawValue,
            codeShare: chatPane.codeShareForTest,
            paneWidth: chatPane.bounds.width,
            labFrame: chatPane.convert(bounds, from: self),
            chatWebFrame: chatPane.chatWebFrameForTest,
            inputFrame: chatPane.inputBar.isHidden ? .zero : chatPane.inputBar.frame,
            dividerFrame: chatPane.codeDividerFrameForTest,
            petReserveW: chatPane.effectivePetReserveForTest.width,
            editorToken: editorTokenForTest,
            file: file,
            dirty: dirty,
            hasToolbar: barVisible && !runCoversBar,
            runPanelFrame: viewRectInChatPane(runPanel, chatPane: chatPane),
            webFrame: viewRectInChatPane(web, chatPane: chatPane),
            isRunShown: showingRun,
            toolbarFrame: viewRectInChatPane(bar, chatPane: chatPane),
            chatHidden: chatPane.isChatHiddenForTest
        )
    }

    private func emitLayoutB(in chatPane: ChatPane, includeText: Bool = true, extra: [String: Any] = [:], done: @escaping (String) -> Void) {
        chatPane.layoutSubtreeIfNeeded()
        layoutSubtreeIfNeeded()
        let snapshot = buildLayoutBSnapshot(in: chatPane)
        guard includeText else {
            done(Self.layoutBSnapshotJSON(snapshot, extra: extra))
            return
        }
        js("typeof cl !== 'undefined' ? cl.text() : null") { value in
            var merged = extra
            if let unpacked = Self.unpackText(value) {
                merged["text"] = unpacked.text
            } else if merged["text"] == nil {
                merged["text"] = ""
            }
            done(Self.layoutBSnapshotJSON(snapshot, extra: merged))
        }
    }

    static func layoutBHookAllowed(args: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        args.contains("--state-dir")
    }

    private func handleLayoutBTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {
        let isLayoutBAct = act == "layoutb"
            || act == "undo"
            || act.hasPrefix("aipos=")
            || act.hasPrefix("typetext=")
            || act.hasPrefix("dragdiv=")
            || act.hasPrefix("pet=")
            || act.hasPrefix("focusmove=")
            || act.hasPrefix("focus=")
            || act.hasPrefix("mode=")
        guard isLayoutBAct else { return false }
        let writesPrefs = act.hasPrefix("aipos=") || act.hasPrefix("dragdiv=") || act.hasPrefix("mode=")
            || act.hasPrefix("typetext=") || act == "undo"   // 會改編輯器內容（2 秒後寫進復原檔、可能被自動存檔），一併要求 --state-dir
        if writesPrefs && !Self.layoutBHookAllowed(args: ProcessInfo.processInfo.arguments) {
            done(Self.encodeJSONLine([
                "error": "需要 --state-dir 才能執行寫入偏好的測試掛鉤",
                "action": act,
            ]))
            return true
        }
        guard let chatPane = enclosingChatPane() else {
            done(Self.encodeJSONLine(["error": "找不到 ChatPane"]))
            return true
        }
        if act == "layoutb" {
            emitLayoutB(in: chatPane, includeText: true, done: done)
            return true
        }
        if act.hasPrefix("aipos=") {
            let arg = String(act.dropFirst("aipos=".count))
            guard let onRight = Self.parseAIPosArgument(arg) else {
                done(Self.encodeJSONLine(["error": "invalid aipos: \(arg)"]))
                return true
            }
            Prefs.shared.codeLabAIOnRight = onRight
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.emitLayoutB(in: chatPane, includeText: true, done: done)
            }
            return true
        }
        if act.hasPrefix("typetext=") {
            let payload = String(act.dropFirst("typetext=".count))
            let script = """
            (() => {
              const ed = monaco.editor.getEditors()[0];
              if (!ed) return false;
              const m = ed.getModel();
              if (!m) return false;
              const line = m.getLineCount();
              const col = m.getLineMaxColumn(line);
              ed.pushUndoStop();
              ed.executeEdits('test', [{ range: new monaco.Range(line, col, line, col), text: \(Self.jsString(payload)), forceMoveMarkers: true }]);
              ed.pushUndoStop();
              return true;
            })()
            """
            js(script)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.emitLayoutB(in: chatPane, includeText: true, done: done)
            }
            return true
        }
        if act == "undo" {
            js("(() => { const ed = monaco.editor.getEditors()[0]; if (ed) ed.trigger('test', 'undo', null); })()")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self else { return }
                self.emitLayoutB(in: chatPane, includeText: true, done: done)
            }
            return true
        }
        if act.hasPrefix("dragdiv=") {
            let arg = String(act.dropFirst("dragdiv=".count))
            guard let x = Double(arg), x.isFinite else {
                done(Self.encodeJSONLine(["error": "invalid dragdiv: \(arg)"]))
                return true
            }
            chatPane.testDragCodeDivider(local: CGFloat(x))
            emitLayoutB(in: chatPane, includeText: false, done: done)
            return true
        }
        if act.hasPrefix("pet=") {
            let arg = String(act.dropFirst("pet=".count))
            guard let w = Double(arg), w.isFinite else {
                done(Self.encodeJSONLine(["error": "invalid pet: \(arg)"]))
                return true
            }
            chatPane.testPetReserveWidth = max(0, CGFloat(w))
            chatPane.needsLayout = true
            chatPane.layoutSubtreeIfNeeded()
            layoutSubtreeIfNeeded()
            emitLayoutB(in: chatPane, includeText: false, done: done)
            return true
        }
        if act.hasPrefix("focusmove=") {
            let arg = String(act.dropFirst("focusmove=".count))
            guard let dir = Self.parseFocusMoveDirection(arg) else {
                done(Self.encodeJSONLine(["error": "invalid focusmove: \(arg)"]))
                return true
            }
            let moved = moveFocus(dx: dir.dx, dy: dir.dy, chat: chatPane)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                let kind = self.currentFirstResponderKind(in: chatPane)
                self.emitLayoutB(in: chatPane, includeText: false, extra: ["firstResponderKind": kind, "moved": moved], done: done)
            }
            return true
        }
        if act.hasPrefix("focus=") {
            let arg = String(act.dropFirst("focus=".count))
            switch arg {
            case "chatInput": _ = chatPane.focusInput()
            case "editor": focusEditor()
            case "run": window?.makeFirstResponder(runPanel.terminal)
            default:
                done(Self.encodeJSONLine(["error": "invalid focus: \(arg)"]))
                return true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                let kind = self.currentFirstResponderKind(in: chatPane)
                self.emitLayoutB(in: chatPane, includeText: false, extra: ["firstResponderKind": kind], done: done)
            }
            return true
        }
        if act.hasPrefix("mode=") {
            let arg = String(act.dropFirst("mode=".count))
            guard let raw = Int(arg), let target = Mode(rawValue: raw) else {
                done(Self.encodeJSONLine(["error": "invalid mode: \(arg)"]))
                return true
            }
            setMode(target)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                self.emitLayoutB(in: chatPane, includeText: false, done: done)
            }
            return true
        }
        return false
    }

    // MARK: 檔案欄測試掛鉤（--codelab filebar / fbclick= / fbreentry= / fbsave / fbtoggle / fbwidth= / fbresize= / fbrefresh / fbactivate / fbfocus / fbf10 / fbcollapsefolder= / fbextwrite= / fbextdel= / fbdisk= / fbsnap=）

    static func fileBarTestActionRequiresStateDir(_ act: String) -> Bool {
        if act == "filebar" { return false }
        return act == "fbtoggle"
            || act == "fbrefresh"
            || act == "fbactivate"
            || act == "fbfocus"
            || act == "fbf10"
            || act == "fbsave"
            || act.hasPrefix("fbclick=")
            || act.hasPrefix("fbreentry=")
            || act.hasPrefix("fbwidth=")
            || act.hasPrefix("fbresize=")
            || act.hasPrefix("fbcollapsefolder=")
            || act.hasPrefix("fbextwrite=")
            || act.hasPrefix("fbextdel=")
            || act.hasPrefix("fbdisk=")
            || act.hasPrefix("fbsnap=")
    }

    private static func rectsOverlapForDiag(_ a: NSRect, _ b: NSRect) -> Bool {
        guard a.width > 0.5, a.height > 0.5, b.width > 0.5, b.height > 0.5 else { return false }
        let inter = a.intersection(b)
        return !inter.isNull && inter.width > 0.5 && inter.height > 0.5
    }

    private func buildFileBarSnapshotDict() -> [String: Any] {
        layoutSubtreeIfNeeded()
        fileBar.layoutSubtreeIfNeeded()
        let rawPopup = filePopup.menu?.items.map { $0.isSeparatorItem ? "---" : $0.title } ?? []
        let cleanedPopup = CodeLabFileBarModel.cleanFilePopupItems(rawPopup)
        let fbFrame = fileBar.frame
        let divFrame = fileBarDivider.isHidden ? .zero : fileBarDivider.frame
        let runRect: NSRect
        if showingRun && runPanel.superview === self {
            runRect = runPanel.frame
        } else if runPanel.superview === split {
            runRect = convert(runPanel.bounds, from: runPanel)
        } else {
            runRect = .zero
        }
        let hasOverlap = Self.rectsOverlapForDiag(fbFrame, split.frame)
            || Self.rectsOverlapForDiag(fbFrame, bar.frame)
            || Self.rectsOverlapForDiag(fbFrame, status.frame)
            || (showingRun && Self.rectsOverlapForDiag(fbFrame, runRect))
            || Self.rectsOverlapForDiag(divFrame, split.frame)
            || Self.rectsOverlapForDiag(divFrame, fbFrame)
        let frKind = enclosingChatPane().map { currentFirstResponderKind(in: $0) } ?? "other"
        let frIsWeb = (window?.firstResponder as? NSView).map { $0 === web || $0.isDescendant(of: web) } ?? false
        let defaultsCollapsedObj = appDefaults.object(forKey: CodeLabFileBarPrefs.collapsedKey)
        let defaultsWidthObj = appDefaults.object(forKey: CodeLabFileBarPrefs.widthKey)
        let defaultsCollapsedVal: Any = defaultsCollapsedObj != nil ? (CodeLabFileBarPrefs.readCollapsed() as Any) : NSNull()
        let defaultsWidthVal: Any = CodeLabFileBarPrefs.readWidth().map { Self.finiteRound($0) as Any } ?? NSNull()
        return [
            "renderedFiles": fileBar.renderedFilePaths(),
            "renderedRows": fileBar.renderedRowSummaries(),
            "selectedRow": fileBar.selectedRowIndex,
            "selectedFile": fileBar.selectedRelativePath.map { $0 as Any } ?? NSNull(),
            "rawPopupItems": rawPopup,
            "popupFiles": cleanedPopup,
            "file": file.map { $0 as Any } ?? NSNull(),
            "currentRelativePath": file.map { relativePath(of: $0) as Any } ?? NSNull(),
            "dirty": dirty,
            "status": status.stringValue,
            "editorToken": editorToken,
            "refActive": refActive,
            "refFile": refFile.map { $0 as Any } ?? NSNull(),
            "mode": mode.rawValue,
            "aiOnRight": Prefs.shared.codeLabAIOnRight,
            "showingRun": showingRun,
            "scale": Self.finiteRound(sc),
            "font": barFont.fontName,
            "labWidth": Self.finiteRound(bounds.width),
            "labHeight": Self.finiteRound(bounds.height),
            "userCollapsed": fileBarUserCollapsed,
            "autoCollapsed": fileBarAutoCollapsed,
            "effectiveCollapsed": fileBarEffectiveCollapsed,
            "fileBarWidth": Self.finiteRound(fbFrame.width),
            "userWidth": fileBarUserWidth.map { Self.finiteRound($0) as Any } ?? NSNull(),
            "thresholdWidth": Self.finiteRound(fileBarLastThreshold),
            "fileBarFrame": Self.rectDict(fbFrame),
            "dividerFrame": Self.rectDict(divFrame),
            "splitFrame": Self.rectDict(split.frame),
            "barFrame": Self.rectDict(bar.frame),
            "statusFrame": Self.rectDict(status.frame),
            "runPanelFrame": Self.rectDict(runRect),
            "hasFileBarOverlap": hasOverlap,
            "truncated": fileBarScanTruncated,
            "sawMoreThanScanCap": fileBarScanCapExceeded,
            "scanCount": fileScanCount,
            "truncationNotice": fileBar.truncationNoticeText,
            "truncationBannerVisible": fileBar.isTruncationBannerVisible,
            "collapsedFolders": fileBar.collapsedFolderNames,
            "defaultsCollapsedExists": defaultsCollapsedObj != nil,
            "defaultsCollapsedValue": defaultsCollapsedVal,
            "defaultsWidthExists": defaultsWidthObj != nil,
            "defaultsWidthValue": defaultsWidthVal,
            "firstResponderKind": frKind,
            "firstResponderIsWeb": frIsWeb,
        ]
    }

    private func emitFileBarSnapshot(includeText: Bool = false, extra: [String: Any] = [:], done: @escaping (String) -> Void) {
        var base = buildFileBarSnapshotDict()
        for (k, v) in extra { base[k] = v }
        guard ready else {
            base["edFocus"] = false
            if includeText && base["text"] == nil { base["text"] = "" }
            done(Self.encodeJSONLine(base))
            return
        }
        let script = includeText
            ? "typeof cl !== 'undefined' ? ({ edFocus: !!(cl.refState && cl.refState().edFocus), text: (cl.text && cl.text().text) || '' }) : null"
            : "typeof cl !== 'undefined' ? ({ edFocus: !!(cl.refState && cl.refState().edFocus) }) : null"
        js(script) { value in
            var merged = base
            if let d = value as? [String: Any] {
                merged["edFocus"] = (d["edFocus"] as? Bool) ?? (d["edFocus"] as? NSNumber)?.boolValue ?? false
                if includeText, let t = d["text"] as? String {
                    merged["text"] = t
                }
            } else {
                merged["edFocus"] = false
                if includeText && merged["text"] == nil { merged["text"] = "" }
            }
            done(Self.encodeJSONLine(merged))
        }
    }

    /// canonicalPath 會把 /private/tmp 轉成 /tmp，兩種前綴都接受（仍限在 codenv-test 底下）
    static func isUnderTestTempRoot(_ path: String) -> Bool {
        path.hasPrefix("/private/tmp/codenv-test/") || path.hasPrefix("/tmp/codenv-test/")
    }

    private func handleFileBarTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {
        let isFileBarAct = act == "filebar" || Self.fileBarTestActionRequiresStateDir(act)
        guard isFileBarAct else { return false }

        if Self.fileBarTestActionRequiresStateDir(act) && !Self.layoutBHookAllowed(args: ProcessInfo.processInfo.arguments) {
            done(Self.encodeJSONLine([
                "error": "需要 --state-dir 才能執行寫入測試掛鉤",
                "action": act,
            ]))
            return true
        }

        if act == "filebar" {
            emitFileBarSnapshot(includeText: true, done: done)
            return true
        }
        if act.hasPrefix("fbclick=") {
            let rel = String(act.dropFirst("fbclick=".count))
            let scanBefore = fileScanCount
            fileBar.prepareSimulatedClick(relativePath: rel)
            switchToFile(relativePath: rel, focusAfter: true) { [weak self] outcome in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    let delta = self.fileScanCount - scanBefore
                    self.emitFileBarSnapshot(
                        includeText: true,
                        extra: ["switchOutcome": outcome.rawValue, "scanDelta": delta],
                        done: done
                    )
                }
            }
            return true
        }
        if act == "fbsave" {
            guard ready, let target = file else {
                done(Self.encodeJSONLine(["error": "editor not ready or no current file"]))
                return true
            }
            let scanBefore = fileScanCount
            withText { [weak self] text, expected in
                guard let self else { return }
                let saved = self.save(text, from: expected, to: target)
                let delta = self.fileScanCount - scanBefore
                self.emitFileBarSnapshot(
                    includeText: false,
                    extra: ["saved": saved, "scanDelta": delta],
                    done: done
                )
            }
            return true
        }
        if act.hasPrefix("fbreentry=") {
            let parts = act.dropFirst("fbreentry=".count).split(separator: ";", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                done(Self.encodeJSONLine(["error": "invalid fbreentry: \(act)"]))
                return true
            }
            let rel1 = parts[0], rel2 = parts[1]
            var firstOutcome: String?
            var secondOutcome: String?
            var secondSelectedAfterReject: String?
            var finished = false
            func tryFinish() {
                guard !finished, let o1 = firstOutcome, let o2 = secondOutcome else { return }
                finished = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.emitFileBarSnapshot(
                        includeText: false,
                        extra: [
                            "firstOutcome": o1,
                            "secondOutcome": o2,
                            "selectedAfterSecondReject": secondSelectedAfterReject.map { $0 as Any } ?? NSNull(),
                        ],
                        done: done
                    )
                }
            }
            fileBar.prepareSimulatedClick(relativePath: rel1)
            switchToFile(relativePath: rel1, focusAfter: true) { outcome in
                firstOutcome = outcome.rawValue
                tryFinish()
            }
            fileBar.prepareSimulatedClick(relativePath: rel2)
            switchToFile(relativePath: rel2, focusAfter: true) { [weak self] outcome in
                secondOutcome = outcome.rawValue
                secondSelectedAfterReject = self?.fileBar.selectedRelativePath
                tryFinish()
            }
            return true
        }
        if act == "fbtoggle" {
            userToggleFileBar()
            appDefaults.synchronize()
            layoutSubtreeIfNeeded()
            emitFileBarSnapshot(includeText: false, done: done)
            return true
        }
        if act.hasPrefix("fbwidth=") {
            let arg = String(act.dropFirst("fbwidth=".count))
            guard let w = Double(arg), w.isFinite, w > 0 else {
                done(Self.encodeJSONLine(["error": "invalid fbwidth: \(arg)"]))
                return true
            }
            userResizeFileBar(to: CGFloat(w))
            appDefaults.synchronize()
            layoutSubtreeIfNeeded()
            emitFileBarSnapshot(includeText: false, done: done)
            return true
        }
        if act.hasPrefix("fbresize=") {
            let arg = String(act.dropFirst("fbresize=".count))
            guard let w = Double(arg), w.isFinite, w >= 0 else {
                done(Self.encodeJSONLine(["error": "invalid fbresize: \(arg)"]))
                return true
            }
            frame.size.width = CGFloat(w)
            needsLayout = true
            layoutSubtreeIfNeeded()
            emitFileBarSnapshot(includeText: false, done: done)
            return true
        }
        if act == "fbrefresh" {
            refreshFileBarByUser()
            layoutSubtreeIfNeeded()
            emitFileBarSnapshot(includeText: false, done: done)
            return true
        }
        if act == "fbactivate" {
            handleAppDidBecomeActive()
            layoutSubtreeIfNeeded()
            emitFileBarSnapshot(includeText: false, done: done)
            return true
        }
        if act == "fbfocus" {
            let focused = fileBar.focusOutlineView()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                self.emitFileBarSnapshot(includeText: false, extra: ["focused": focused], done: done)
            }
            return true
        }
        if act == "fbf10" {
            guard let w = window else {
                done(Self.encodeJSONLine(["error": "window is nil"]))
                return true
            }
            let beforeKind = enclosingChatPane().map { currentFirstResponderKind(in: $0) } ?? "other"
            let beforeIsWeb = (w.firstResponder as? NSView).map { $0 === web || $0.isDescendant(of: web) } ?? false
            js("typeof cl !== 'undefined' ? !!(cl.refState && cl.refState().edFocus) : false") { [weak self] edFocusVal in
                guard let self else { return }
                let beforeEdFocus = (edFocusVal as? Bool) ?? (edFocusVal as? NSNumber)?.boolValue ?? false
                var completed = false
                let prevHandler = self.onRunFinished
                self.onRunFinished = { [weak self] code in
                    guard let self, !completed else { return }
                    completed = true
                    self.onRunFinished = prevHandler
                    let ranFile = self.runPanel.currentFile ?? self.file
                    let out = ranFile.flatMap { Self.readLogTail(CodeRunner.lastRunLog(for: $0)) } ?? ""
                    done(Self.encodeJSONLine([
                        "ran": true,
                        "exitCode": Int(code),
                        "beforeFirstResponderKind": beforeKind,
                        "beforeFirstResponderIsWeb": beforeIsWeb,
                        "beforeEdFocus": beforeEdFocus,
                        "runOutput": out,
                        "status": self.status.stringValue,
                    ]))
                }
                if let e = NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [.function],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: w.windowNumber,
                    context: nil,
                    characters: "\u{F70D}",
                    charactersIgnoringModifiers: "\u{F70D}",
                    isARepeat: false,
                    keyCode: 109
                ) {
                    NSApp.sendEvent(e)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                    guard let self, !completed else { return }
                    completed = true
                    self.onRunFinished = prevHandler
                    done(Self.encodeJSONLine([
                        "ran": false,
                        "exitCode": NSNull(),
                        "beforeFirstResponderKind": beforeKind,
                        "beforeFirstResponderIsWeb": beforeIsWeb,
                        "beforeEdFocus": beforeEdFocus,
                        "runOutput": "",
                        "status": self.status.stringValue,
                    ]))
                }
            }
            return true
        }
        if act.hasPrefix("fbcollapsefolder=") {
            let name = String(act.dropFirst("fbcollapsefolder=".count))
            let toggled = fileBar.simulateToggleFolder(named: name)
            emitFileBarSnapshot(includeText: false, extra: ["toggled": toggled], done: done)
            return true
        }
        if act.hasPrefix("fbextwrite=") {
            guard Self.isUnderTestTempRoot(CodeLabFileBarModel.canonicalPath(directory)) else {
                done(Self.encodeJSONLine(["error": "fbextwrite 只允許在 /private/tmp/codenv-test/ 內執行"]))
                return true
            }
            let parts = act.dropFirst("fbextwrite=".count).split(separator: ";", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, !parts[0].hasPrefix("/"), !parts[0].contains("..") else {
                done(Self.encodeJSONLine(["error": "invalid fbextwrite: \(act)"]))
                return true
            }
            let target = (directory as NSString).appendingPathComponent(parts[0])
            guard CodeLabFileBarModel.isInsideWorkspace(target, directory: directory) else {
                done(Self.encodeJSONLine(["error": "target outside workspace"]))
                return true
            }
            let parent = (target as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            let content = parts[1].replacingOccurrences(of: "\\n", with: "\n")
            do {
                try content.write(toFile: target, atomically: true, encoding: .utf8)
                done(Self.encodeJSONLine(["ok": true, "relativePath": parts[0]]))
            } catch {
                done(Self.encodeJSONLine(["error": error.localizedDescription]))
            }
            return true
        }
        if act.hasPrefix("fbdisk=") {
            guard Self.isUnderTestTempRoot(CodeLabFileBarModel.canonicalPath(directory)) else {
                done(Self.encodeJSONLine(["error": "fbdisk 只允許在 /private/tmp/codenv-test/ 內執行"]))
                return true
            }
            let rel = String(act.dropFirst("fbdisk=".count))
            let parts = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains(".."), !parts.contains("") else {
                done(Self.encodeJSONLine(["error": "invalid fbdisk: \(act)"]))
                return true
            }
            let target = (directory as NSString).appendingPathComponent(rel)
            guard CodeLabFileBarModel.isInsideWorkspace(target, directory: directory) else {
                done(Self.encodeJSONLine(["error": "target outside workspace"]))
                return true
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir), !isDir.boolValue else {
                done(Self.encodeJSONLine(["error": "file not found", "relativePath": rel]))
                return true
            }
            do {
                let content = try String(contentsOfFile: target, encoding: .utf8)
                let mtime = (try? FileManager.default.attributesOfItem(atPath: target)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                done(Self.encodeJSONLine([
                    "ok": true,
                    "relativePath": rel,
                    "content": content,
                    "mtime": mtime,
                ]))
            } catch {
                done(Self.encodeJSONLine(["error": error.localizedDescription, "relativePath": rel]))
            }
            return true
        }
        if act.hasPrefix("fbextdel=") {
            guard Self.isUnderTestTempRoot(CodeLabFileBarModel.canonicalPath(directory)) else {
                done(Self.encodeJSONLine(["error": "fbextdel 只允許在 /private/tmp/codenv-test/ 內執行"]))
                return true
            }
            let rel = String(act.dropFirst("fbextdel=".count))
            guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("..") else {
                done(Self.encodeJSONLine(["error": "invalid fbextdel: \(act)"]))
                return true
            }
            let target = (directory as NSString).appendingPathComponent(rel)
            guard CodeLabFileBarModel.isInsideWorkspace(target, directory: directory) else {
                done(Self.encodeJSONLine(["error": "target outside workspace"]))
                return true
            }
            do {
                try FileManager.default.removeItem(atPath: target)
                done(Self.encodeJSONLine(["ok": true, "relativePath": rel]))
            } catch {
                done(Self.encodeJSONLine(["error": error.localizedDescription]))
            }
            return true
        }
        if act.hasPrefix("fbsnap=") {
            let outPath = String(act.dropFirst("fbsnap=".count))
            let canonOut = CodeLabFileBarModel.canonicalPath(outPath)
            guard Self.isUnderTestTempRoot(canonOut) else {
                done(Self.encodeJSONLine(["error": "fbsnap 輸出路徑必須在 /private/tmp/codenv-test/ 內"]))
                return true
            }
            layoutSubtreeIfNeeded()
            fileBar.layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.layoutSubtreeIfNeeded()
                let targetView: NSView = self.enclosingChatPane() ?? self
                targetView.wantsLayer = true
                targetView.needsDisplay = true
                targetView.displayIfNeeded()
                CATransaction.flush()
                let w = max(1, Int(targetView.bounds.width))
                let h = max(1, Int(targetView.bounds.height))
                let sc2 = 2
                var bytesWritten = 0
                if let ctx = CGContext(
                    data: nil,
                    width: w * sc2,
                    height: h * sc2,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ), let layer = targetView.layer {
                    ctx.scaleBy(x: CGFloat(sc2), y: CGFloat(sc2))
                    layer.render(in: ctx)
                    if let img = ctx.makeImage(),
                       let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                        try? FileManager.default.createDirectory(
                            at: URL(fileURLWithPath: outPath).deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        try? png.write(to: URL(fileURLWithPath: outPath))
                        bytesWritten = png.count
                    }
                }
                self.emitFileBarSnapshot(
                    includeText: false,
                    extra: ["snapPath": outPath, "snapBytes": bytesWritten],
                    done: done
                )
            }
            return true
        }
        return false
    }

    // MARK: 拖曳設範例（②c）與測試掛鉤（寫入類一律走 layoutBHookAllowed，需要 --state-dir）

    /// 拖曳主動結束是否視為前景可還原編輯器焦點：正式執行嚴格要求 NSApp.isActive；
    /// 隔離背景考卷（--state-dir + --background）刻意不 activate App，仍允許還原視窗內第一回應者（不搶前景）。
    static func isAppForegroundForDragRefFocus(
        appActive: Bool? = nil,
        args: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        let active = appActive ?? (NSApp?.isActive ?? false)
        return active || (layoutBHookAllowed(args: args) && args.contains("--background"))
    }

    private func setupDragRefObservers() {
        resignActiveSink = NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.handleAppDidResignActiveForDragRef() }
    }

    func beginDragRef(relativePath: String) {
        dragRefController.handleDragBegan(relativePath: relativePath, splitFrame: split.frame)
    }

    func endDragRef() {
        dragRefController.handleDragEnded()
    }

    private func restoreFileBarSelectionAfterDragRef() {
        let cur = file.map(relativePath(of:))
        fileBar.selectFile(relativePath: cur, scrollToVisible: false)
    }

    private func handleAppDidResignActiveForDragRef() {
        dragRefController.handleResignActive()
    }

    private func handleWillLeaveWindowForDragRef() {
        dragRefController.handleWillLeaveWindow()
    }

    /// 走與真實 performDragOperation 相同的覆蓋層放置守門（獨立命名 NSPasteboard + evaluatePrepareForDrag + evaluatePerformDrag）。
    private func performDragRefDropViaOverlay(relativePath: String) -> (prepared: Bool, accepted: Bool) {
        let pb = NSPasteboard(name: .init("codenv-test-dragref-drop-\(UUID().uuidString)"))
        pb.clearContents()
        defer { pb.releaseGlobally() }
        _ = pb.writeObjects([CodeLabDragRef.makePasteboardItem(relativePath: relativePath)])
        let prepared = dragRefOverlay.evaluatePrepareForDrag(pasteboard: pb)
        let accepted = dragRefOverlay.evaluatePerformDrag(pasteboard: pb)
        return (prepared, accepted)
    }

    @discardableResult
    func handleDragRefDrop(relativePath: String) -> Bool {
        performDragRefDropViaOverlay(relativePath: relativePath).accepted
    }

    /// 測試用唯讀存取：驗證 web (WKWebView) 與宿主 CodeLabView 執行期皆未註冊自訂拖曳型別。
    var webRegisteredDraggedTypesForTest: [NSPasteboard.PasteboardType] { web.registeredDraggedTypes }
    var hostRegisteredDraggedTypesForTest: [NSPasteboard.PasteboardType] { registeredDraggedTypes }
    var dragRefOverlayRegisteredDraggedTypesForTest: [NSPasteboard.PasteboardType] { dragRefOverlay.registeredDraggedTypes }

    static func isDragRefTestAction(_ act: String) -> Bool {
        act == "dragref-state"
            || act == "dragref-end"
            || act == "dragref-resign"
            || act == "dragref-leave"
            || act.hasPrefix("dragref-begin=")
            || act.hasPrefix("dragref-drop=")
            || act.hasPrefix("dragref-dropoff=")
    }

    static func isDragRefWriteAction(_ act: String) -> Bool {
        isDragRefTestAction(act) && act != "dragref-state"
    }

    private static func rect(_ inner: NSRect, isWithin outer: NSRect, tolerance: CGFloat = 0.5) -> Bool {
        guard inner.width > 0, inner.height > 0, outer.width > 0, outer.height > 0 else { return false }
        return inner.minX >= outer.minX - tolerance
            && inner.minY >= outer.minY - tolerance
            && inner.maxX <= outer.maxX + tolerance
            && inner.maxY <= outer.maxY + tolerance
    }

    private func dragRefHitView(atLocalPoint pt: NSPoint) -> NSView? {
        if let parent = superview {
            return hitTest(convert(pt, to: parent))
        }
        return subviews.reversed().compactMap { $0.hitTest(pt) }.first
    }

    private func buildDragRefBaseSnapshotDict() -> [String: Any] {
        layoutSubtreeIfNeeded()
        dragRefController.updateOverlayFrame(splitFrame: split.frame)
        let ovFrame = dragRefOverlay.frame
        let fbFrame = fileBar.frame
        let spFrame = split.frame
        let ovCenter = NSPoint(x: ovFrame.midX, y: ovFrame.midY)
        let webRect: NSRect
        if web.superview != nil, web.window === window {
            webRect = convert(web.bounds, from: web)
        } else {
            webRect = spFrame
        }
        let webCenter = NSPoint(x: webRect.midX, y: webRect.midY)
        let ovHit = dragRefHitView(atLocalPoint: ovCenter)
        let webHit = dragRefHitView(atLocalPoint: webCenter)
        let ovHitIsOverlay = ovHit.map { $0 === dragRefOverlay || $0.isDescendant(of: dragRefOverlay) } ?? false
        let ovHitIsWeb = ovHit.map { $0 === web || $0.isDescendant(of: web) } ?? false
        let webHitIsOverlay = webHit.map { $0 === dragRefOverlay || $0.isDescendant(of: dragRefOverlay) } ?? false
        let webHitIsWeb = webHit.map { $0 === web || $0.isDescendant(of: web) } ?? false
        let inWeb = (window?.firstResponder as? NSView).map { $0 === web || $0.isDescendant(of: web) } ?? false
        let frKind: String = {
            if let chatPane = enclosingChatPane() {
                return currentFirstResponderKind(in: chatPane)
            }
            guard let fr = window?.firstResponder as? NSView else { return "other" }
            let inRun = fr === runPanel.terminal || fr.isDescendant(of: runPanel)
            let inFiles = fr === fileBar || fr.isDescendant(of: fileBar)
            return Self.classifyFirstResponder(isChatInput: false, inEditor: inWeb, inRun: inRun, inFiles: inFiles)
        }()
        var obj: [String: Any] = [
            "overlayHidden": dragRefOverlay.isHidden,
            "overlayVisible": !dragRefOverlay.isHidden,
            "dragInProgress": dragRefController.isDragging,
            "overlayFrame": Self.rectDict(ovFrame),
            "fileBarFrame": Self.rectDict(fbFrame),
            "splitFrame": Self.rectDict(spFrame),
            "overlayOverlapsFileBar": Self.rectsOverlapForDiag(ovFrame, fbFrame),
            "overlayWithinSplit": Self.rect(ovFrame, isWithin: spFrame),
            "overlayCenterHitClass": ovHit.map { String(describing: type(of: $0)) } ?? "nil",
            "overlayCenterHitIsOverlay": ovHitIsOverlay,
            "overlayCenterHitIsWeb": ovHitIsWeb,
            "webCenterHitClass": webHit.map { String(describing: type(of: $0)) } ?? "nil",
            "webCenterHitIsOverlay": webHitIsOverlay,
            "webCenterHitIsWeb": webHitIsWeb,
            "showingRun": showingRun,
            "mode": mode.rawValue,
            "editorToken": editorToken,
            "isDirty": dirty,
            "dirty": dirty,
            "refActive": refActive,
            "refFromClipboard": refFromClipboard,
            "status": status.stringValue,
            "firstResponderInWeb": inWeb,
            "firstResponderKind": frKind,
            "selectedRow": fileBar.selectedRowIndex,
            "webRegisteredDraggedTypes": web.registeredDraggedTypes.map(\.rawValue),
            "hostRegisteredDraggedTypes": registeredDraggedTypes.map(\.rawValue),
            "overlayRegisteredDraggedTypes": dragRefOverlay.registeredDraggedTypes.map(\.rawValue),
        ]
        obj["dragSourceRelativePath"] = dragRefController.sourceRelativePath.map { $0 as Any } ?? NSNull()
        obj["file"] = file.map { $0 as Any } ?? NSNull()
        obj["currentRelativePath"] = file.map { relativePath(of: $0) as Any } ?? NSNull()
        obj["selectedFile"] = fileBar.selectedRelativePath.map { $0 as Any } ?? NSNull()
        obj["refFile"] = refFile.map { $0 as Any } ?? NSNull()
        obj["savedRefKey"] = appDefaults.string(forKey: refKey).map { $0 as Any } ?? NSNull()
        obj["lastRefKey"] = appDefaults.string(forKey: lastRefKey).map { $0 as Any } ?? NSNull()
        return obj
    }

    private func collectDragRefSnapshot(extra: [String: Any] = [:], done: @escaping ([String: Any]) -> Void) {
        var base = buildDragRefBaseSnapshotDict()
        guard ready else {
            base["editorText"] = ""
            base["jsToken"] = ""
            base["domActive"] = false
            base["refText"] = ""
            base["edFocus"] = false
            base["refFocus"] = false
            base["diffDecorations"] = 0
            base["diffDecorationCount"] = 0
            base["altVersionId"] = NSNull()
            for (k, v) in extra { base[k] = v }
            done(base)
            return
        }
        let script = """
        typeof cl !== 'undefined' ? JSON.stringify({
          ref: cl.refState ? cl.refState() : null,
          text: cl.text ? cl.text() : null,
          altVersionId: (() => {
            const ed = typeof monaco !== 'undefined' && monaco.editor.getEditors()[0];
            const m = ed && ed.getModel();
            return m && typeof m.getAlternativeVersionId === 'function' ? m.getAlternativeVersionId() : null;
          })()
        }) : null
        """
        js(script) { r in
            var obj = base
            let parsed = Self.parseJSJSONObject(r)
            // cl.text() 回傳 { path, text, token }，文字在內層
            if let textObj = parsed["text"] as? [String: Any], let text = textObj["text"] as? String {
                obj["editorText"] = text
                obj["jsToken"] = (textObj["token"] as? String) ?? ""
            } else {
                obj["editorText"] = ""
                obj["jsToken"] = ""
            }
            if let ref = parsed["ref"] as? [String: Any] {
                obj["domActive"] = ref["active"] ?? false
                obj["refText"] = ref["refText"] ?? ""
                obj["edFocus"] = ref["edFocus"] ?? false
                obj["refFocus"] = ref["refFocus"] ?? false
                let diffCount = (ref["diffDecorationCount"] as? Int)
                    ?? (ref["diffDecorationCount"] as? NSNumber)?.intValue
                    ?? 0
                obj["diffDecorations"] = diffCount
                obj["diffDecorationCount"] = diffCount
                if (obj["jsToken"] as? String ?? "").isEmpty, let tok = ref["token"] as? String {
                    obj["jsToken"] = tok
                }
            } else {
                obj["domActive"] = false
                obj["refText"] = ""
                obj["edFocus"] = false
                obj["refFocus"] = false
                obj["diffDecorations"] = 0
                obj["diffDecorationCount"] = 0
            }
            obj["altVersionId"] = parsed["altVersionId"] ?? NSNull()
            for (k, v) in extra { obj[k] = v }
            done(obj)
        }
    }

    private func handleDragRefTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {
        guard Self.isDragRefTestAction(act) else { return false }
        if Self.isDragRefWriteAction(act) && !Self.layoutBHookAllowed(args: ProcessInfo.processInfo.arguments) {
            done(Self.encodeJSONLine([
                "error": "需要 --state-dir 才能執行寫入測試掛鉤",
                "action": act,
            ]))
            return true
        }
        if act == "dragref-state" {
            collectDragRefSnapshot { done(Self.encodeJSONLine($0)) }
            return true
        }
        if act.hasPrefix("dragref-begin=") {
            let rel = String(act.dropFirst("dragref-begin=".count))
            fileBar.prepareSimulatedClick(relativePath: rel)
            beginDragRef(relativePath: rel)
            layoutSubtreeIfNeeded()
            collectDragRefSnapshot { done(Self.encodeJSONLine($0)) }
            return true
        }
        if act.hasPrefix("dragref-drop=") {
            let rel = String(act.dropFirst("dragref-drop=".count))
            collectDragRefSnapshot { [weak self] before in
                guard let self else { return }
                let result = self.performDragRefDropViaOverlay(relativePath: rel)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self else { return }
                    self.collectDragRefSnapshot(extra: [
                        "dropped": result.accepted,
                        "dropAccepted": result.accepted,
                        "dropPrepared": result.prepared,
                        "before": before,
                    ]) { after in
                        done(Self.encodeJSONLine(after))
                    }
                }
            }
            return true
        }
        if act.hasPrefix("dragref-dropoff=") {
            let rel = String(act.dropFirst("dragref-dropoff=".count))
            collectDragRefSnapshot { [weak self] before in
                guard let self else { return }
                // 模擬真實「endedAt 未被覆蓋層接受」路徑：走與 outlineView(_:draggingSession:endedAt:operation:) 同一個內部函式
                self.fileBar.handleOutlineDragEnded(operation: [])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.collectDragRefSnapshot(extra: [
                        "dropped": false,
                        "dropAccepted": false,
                        "dropoffPath": rel,
                        "before": before,
                    ]) { after in
                        done(Self.encodeJSONLine(after))
                    }
                }
            }
            return true
        }
        switch act {
        case "dragref-end":
            endDragRef()
            layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.collectDragRefSnapshot { done(Self.encodeJSONLine($0)) }
            }
            return true
        case "dragref-resign":
            handleAppDidResignActiveForDragRef()
            layoutSubtreeIfNeeded()
            collectDragRefSnapshot { done(Self.encodeJSONLine($0)) }
            return true
        case "dragref-leave":
            handleWillLeaveWindowForDragRef()
            layoutSubtreeIfNeeded()
            collectDragRefSnapshot { done(Self.encodeJSONLine($0)) }
            return true
        default:
            return false
        }
    }
    private func js(_ s: String) { web.evaluateJavaScript(s, completionHandler: nil) }
    private func js(_ s: String, _ done: @escaping (Any?) -> Void) { web.evaluateJavaScript(s) { r, _ in done(r) } }
    private static func jsString(_ s: String) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: [s]), let a = String(data: d, encoding: .utf8) else { return "\"\"" }
        return String(a.dropFirst().dropLast())
    }

    // MARK: 對照打字

    enum RefActiveSource: Equatable {
        case none
        case file(String)
        case clipboard(String)
    }

    struct RefToggleState: Equatable {
        var active: RefActiveSource = .none
        /// 對應 appDefaults[refKey]：只有目前開著資料夾範本檔時有值；關閉後必為 nil（確保重開維持關閉）
        var savedOpenRefPath: String? = nil
        /// 對應 appDefaults[lastRefKey]：最近一次資料夾範本檔路徑；切到剪貼簿範本或檔案被刪時清空
        var lastRefFilePath: String? = nil
        /// 對應記憶體內 lastRefClipboardText：同行程內最近一次剪貼簿範本；重開 App 後自然歸 nil
        var lastClipboardText: String? = nil

        var isActive: Bool {
            if case .none = active { return false }
            return true
        }
    }

    enum RefToggleDecision: Equatable {
        case closeCurrent
        case recallFile(String)
        case recallClipboard(String)
        case errorNoCurrentFile
        case noRefToRecall
    }

    static func refPersistenceKey(prefix: String, chatKey: String) -> String {
        prefix + chatKey
    }

    static func normalizedCanonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func refStateAfterOpenFile(_ state: RefToggleState, path: String, persist: Bool) -> RefToggleState {
        var next = state
        next.active = .file(path)
        if persist { next.savedOpenRefPath = path }
        next.lastRefFilePath = path
        next.lastClipboardText = nil
        return next
    }

    static func refStateAfterOpenClipboard(_ state: RefToggleState, text: String) -> RefToggleState {
        var next = state
        next.active = .clipboard(text)
        next.savedOpenRefPath = nil
        next.lastRefFilePath = nil
        next.lastClipboardText = text
        return next
    }

    static func refStateAfterClose(_ state: RefToggleState, clearSaved: Bool, clearLastMemory: Bool = false) -> RefToggleState {
        var next = state
        if clearLastMemory {
            next.lastRefFilePath = nil
            next.lastClipboardText = nil
        } else {
            switch state.active {
            case .file(let path):
                next.lastRefFilePath = path
                next.lastClipboardText = nil
            case .clipboard(let text):
                next.lastClipboardText = text
                next.lastRefFilePath = nil
            case .none:
                break
            }
        }
        next.active = .none
        if clearSaved { next.savedOpenRefPath = nil }
        return next
    }

    static func refStateAfterRelaunch(savedOpenRefPath: String?, lastRefFilePath: String?) -> RefToggleState {
        RefToggleState(
            active: .none,
            savedOpenRefPath: savedOpenRefPath,
            lastRefFilePath: lastRefFilePath,
            lastClipboardText: nil
        )
    }

    static func decideRefToggle(state: RefToggleState, hasCurrentFile: Bool) -> RefToggleDecision {
        if state.isActive { return .closeCurrent }
        guard hasCurrentFile else { return .errorNoCurrentFile }
        if let clip = state.lastClipboardText, !clip.isEmpty {
            return .recallClipboard(clip)
        }
        if let path = state.lastRefFilePath, !path.isEmpty {
            return .recallFile(path)
        }
        return .noRefToRecall
    }

    static func shouldClearLastRefOnMissingFile(missingPath: String, lastRefFilePath: String?) -> Bool {
        guard let last = lastRefFilePath, !last.isEmpty else { return false }
        return isSameCanonicalFile(missingPath, last)
    }

    static func isRefToggleTestAction(_ act: String) -> Bool {
        act == "reftogglestate"
            || act == "f7key"
            || act == "f7composing"
            || act == "f7repeat"
            || act == "f7reverse"
            || act == "refclosebtn"
            || act == "reftoggleclose"
            || act == "reftogglefocusref"
            || act == "reftogglefocusweb"
            || act == "reftogglepaste"
            || act.hasPrefix("reftogglepaste=")
            || act.hasPrefix("reftoggleopen=")
            || act.hasPrefix("reftoggleopenright=")
    }

    static func isRefToggleWriteAction(_ act: String) -> Bool {
        isRefToggleTestAction(act) && act != "reftogglestate"
    }

    enum RefError: Error, Equatable {
        case noCurrentFile
        case sameAsCurrentFile
        case notFound
        case tooLarge(UInt64)
        case unreadableEncoding
        case emptyClipboard

        var message: String {
            switch self {
            case .noCurrentFile: return L("先開一個檔")
            case .sameAsCurrentFile: return L("不能拿目前正在編輯的檔案當對照範本")
            case .notFound: return L("找不到範本檔，無法開啟對照")
            case .tooLarge(let bytes):
                let mb = String(format: "%.1f MB", Double(bytes) / 1_048_576)
                return L("範本內容太大（\(mb)），超過 2 MB 上限，不開啟對照")
            case .unreadableEncoding: return L("這個範本檔的編碼讀不出來（可能是二進位檔），不開啟對照")
            case .emptyClipboard: return L("剪貼簿沒有文字")
            }
        }
    }

    static func isSameCanonicalFile(_ a: String, _ b: String) -> Bool {
        let ua = URL(fileURLWithPath: a).standardizedFileURL.resolvingSymlinksInPath().path
        let ub = URL(fileURLWithPath: b).standardizedFileURL.resolvingSymlinksInPath().path
        return ua == ub
    }

    static func validateRefClipboardText(_ text: String?, maxBytes: Int = Int(CodeLabView.maxOpenBytes)) -> Result<String, RefError> {
        guard let text, !text.isEmpty else { return .failure(.emptyClipboard) }
        let byteCount = text.utf8.count
        if byteCount > maxBytes { return .failure(.tooLarge(UInt64(byteCount))) }
        return .success(text)
    }

    static func validateRefFile(at path: String, currentFile: String?) -> Result<(text: String, big5: Bool), RefError> {
        guard let currentFile, !currentFile.isEmpty else { return .failure(.noCurrentFile) }
        if isSameCanonicalFile(path, currentFile) { return .failure(.sameAsCurrentFile) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return .failure(.notFound)
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if size > maxOpenBytes { return .failure(.tooLarge(size)) }
        guard let data = FileManager.default.contents(atPath: path) else { return .failure(.notFound) }
        guard let decoded = decodeFile(data) else { return .failure(.unreadableEncoding) }
        return .success(decoded)
    }

    private static func languageId(for path: String?) -> String {
        guard let path else { return "plaintext" }
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "py" ? "python" : (["cpp", "cc", "cxx", "c", "h", "hpp"].contains(ext) ? "cpp" : "plaintext")
    }

    private static func effectivePasteboard(overrideName: String? = nil) -> NSPasteboard {
        if let name = overrideName, !name.isEmpty {
            return NSPasteboard(name: .init(name))
        }
        let args = CommandLine.arguments
        if args.contains("--state-dir") {
            if let i = args.firstIndex(of: "--codelab-pasteboard"), i + 1 < args.count, !args[i + 1].isEmpty {
                return NSPasteboard(name: .init(args[i + 1]))
            }
            if let env = ProcessInfo.processInfo.environment["CODENV_TEST_PASTEBOARD"], !env.isEmpty {
                return NSPasteboard(name: .init(env))
            }
        }
        return AppPasteboard.readForPaste()
    }

    private func setupRefObservers() {
        activeSink = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.handleAppDidBecomeActive() }
    }

    private func handleAppDidBecomeActive() {
        checkRefStillExists()
        if window != nil && !isHiddenOrHasHiddenAncestor {
            reloadFiles()
        }
        guard refActive, ready, let w = window else { return }
        if let v = w.firstResponder as? NSView, v === web || v.isDescendant(of: web) {
            js("cl.focus()")
        }
    }

    private func refreshRefMenu() {
        moreKey = ""
        refPopup.removeAllItems()
        let title: String
        if refFromClipboard {
            title = L("對照範例：剪貼簿")
        } else if let rf = refFile {
            title = L("對照範例：\((rf as NSString).lastPathComponent)")
        } else {
            title = L("對照範例")
        }
        refFullTitle = title
        let iconOnly = barLevel >= 1
        refPopup.addItem(withTitle: iconOnly ? "" : title)
        refPopup.item(at: 0)?.image = Self.symbolImage("arrow.left.arrow.right", size: 12.5 * sc, description: L("對照範例"))
        refPopup.imagePosition = iconOnly ? .imageOnly : .imageLeading
        for item in refMenuItems() { refPopup.menu?.addItem(item) }
        refPopup.menu?.font = barFont
        refPopup.toolTip = L("對照打字：左邊顯示唯讀範本、右邊照著打並即時標出差異") + "\n" + title
        applyRefPopupStyle()
        needsLayout = true
    }

    private func refMenuItems() -> [NSMenuItem] {
        var out: [NSMenuItem] = []
        let closeItem = NSMenuItem(title: L("關閉對照"), action: #selector(pickRefClose), keyEquivalent: "")
        closeItem.target = self
        closeItem.state = refActive ? .off : .on
        closeItem.isEnabled = refActive
        out.append(closeItem)

        let pasteItem = NSMenuItem(title: L("從剪貼簿貼上"), action: #selector(pickRefClipboard), keyEquivalent: "")
        pasteItem.target = self
        pasteItem.state = refFromClipboard ? .on : .off
        out.append(pasteItem)

        out.append(.separator())
        let files = sourceFiles()
        var addedFile = false
        for rel in files {
            let full = (directory as NSString).appendingPathComponent(rel)
            if let cur = file, Self.isSameCanonicalFile(full, cur) { continue }
            let it = NSMenuItem(title: rel, action: #selector(pickRefFileItem(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = full
            it.state = (refFile != nil && Self.isSameCanonicalFile(refFile!, full)) ? .on : .off
            out.append(it)
            addedFile = true
        }
        if !addedFile {
            let empty = NSMenuItem(title: L("（資料夾裡沒有其他檔案）"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            out.append(empty)
        }
        return out
    }

    private func isFocusInsideCodeLabView() -> Bool {
        guard let fr = window?.firstResponder as? NSView else { return false }
        return fr === self || fr.isDescendant(of: self)
    }

    private func currentRefToggleState() -> RefToggleState {
        let active: RefActiveSource
        if let rf = refFile {
            active = .file(rf)
        } else if refFromClipboard {
            active = .clipboard(lastRefClipboardText ?? "")
        } else {
            active = .none
        }
        return RefToggleState(
            active: active,
            savedOpenRefPath: appDefaults.string(forKey: refKey),
            lastRefFilePath: appDefaults.string(forKey: lastRefKey),
            lastClipboardText: lastRefClipboardText
        )
    }

    @objc private func pickRefClose() { closeRef(clearSaved: true, focusEditor: isFocusInsideCodeLabView()) }
    @objc private func pickRefClipboard() { _ = openRefFromClipboard() }
    @objc private func pickRefFileItem(_ item: NSMenuItem) {
        guard let full = item.representedObject as? String else { return }
        _ = openRefFile(full, persist: true)
    }

    @discardableResult
    func openRefFile(_ path: String, persist: Bool = true) -> Bool {
        let resolved = path.hasPrefix("/") ? path : (directory as NSString).appendingPathComponent(path)
        switch Self.validateRefFile(at: resolved, currentFile: file) {
        case .failure(let err):
            setStatus(err.message)
            refreshRefMenu()
            return false
        case .success(let decoded):
            let nextState = Self.refStateAfterOpenFile(currentRefToggleState(), path: resolved, persist: persist)
            refFile = resolved
            refFromClipboard = false
            lastRefClipboardText = nextState.lastClipboardText
            if persist { appDefaults.set(resolved, forKey: refKey) }
            if let lastPath = nextState.lastRefFilePath {
                appDefaults.set(lastPath, forKey: lastRefKey)
            }
            let title = (resolved as NSString).lastPathComponent
            let lang = Self.languageId(for: resolved)
            if ready {
                js("cl.openRef(\(Self.jsString(title)), \(Self.jsString(decoded.text)), \(Self.jsString(lang)))")
            }
            refreshRefMenu()
            setStatus(L("已開啟對照：\(title)"))
            return true
        }
    }

    @discardableResult
    private func openRefClipboardText(_ text: String) -> Bool {
        guard file != nil else {
            setStatus(RefError.noCurrentFile.message)
            refreshRefMenu()
            return false
        }
        switch Self.validateRefClipboardText(text) {
        case .failure(let err):
            setStatus(err.message)
            refreshRefMenu()
            return false
        case .success(let validText):
            let nextState = Self.refStateAfterOpenClipboard(currentRefToggleState(), text: validText)
            refFile = nil
            refFromClipboard = true
            lastRefClipboardText = nextState.lastClipboardText
            appDefaults.removeObject(forKey: refKey)
            appDefaults.removeObject(forKey: lastRefKey)
            let lang = Self.languageId(for: file)
            if ready {
                js("cl.openRef(\(Self.jsString(L("剪貼簿"))), \(Self.jsString(validText)), \(Self.jsString(lang)))")
            }
            refreshRefMenu()
            setStatus(L("已開啟對照：剪貼簿"))
            return true
        }
    }

    @discardableResult
    func openRefFromClipboard(pasteboardName: String? = nil) -> Bool {
        guard file != nil else {
            setStatus(RefError.noCurrentFile.message)
            refreshRefMenu()
            return false
        }
        let raw = Self.effectivePasteboard(overrideName: pasteboardName).string(forType: .string)
        guard let text = raw, !text.isEmpty else {
            setStatus(RefError.emptyClipboard.message)
            refreshRefMenu()
            return false
        }
        return openRefClipboardText(text)
    }

    func closeRef(clearSaved: Bool = true, statusMessage: String? = nil, focusEditor: Bool? = nil, clearLastMemory: Bool = false) {
        let wasActive = refActive
        let shouldFocus = focusEditor ?? isFocusInsideCodeLabView()
        let nextState = Self.refStateAfterClose(currentRefToggleState(), clearSaved: clearSaved, clearLastMemory: clearLastMemory)
        refFile = nil
        refFromClipboard = false
        lastRefClipboardText = nextState.lastClipboardText
        if clearSaved { appDefaults.removeObject(forKey: refKey) }
        if let lastPath = nextState.lastRefFilePath {
            appDefaults.set(lastPath, forKey: lastRefKey)
        } else {
            appDefaults.removeObject(forKey: lastRefKey)
        }
        if ready {
            js("cl.closeRef(\(shouldFocus ? "true" : "false"))")
        }
        if shouldFocus, let w = window {
            let inWeb = (w.firstResponder as? NSView).map { $0 === web || $0.isDescendant(of: web) } ?? false
            if !inWeb {
                w.makeFirstResponder(web)
            }
        }
        refreshRefMenu()
        if let msg = statusMessage {
            setStatus(msg)
        } else if wasActive {
            setStatus(L("已關閉對照"))
        }
    }

    @discardableResult
    func toggleRef(focusEditor: Bool? = nil) -> Bool {
        let decision = Self.decideRefToggle(state: currentRefToggleState(), hasCurrentFile: file != nil)
        switch decision {
        case .closeCurrent:
            closeRef(clearSaved: true, focusEditor: focusEditor)
            return true
        case .recallClipboard(let text):
            return openRefClipboardText(text)
        case .recallFile(let path):
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                appDefaults.removeObject(forKey: lastRefKey)
                refreshRefMenu()
                setStatus(RefError.notFound.message)
                return false
            }
            return openRefFile(path, persist: true)
        case .errorNoCurrentFile:
            setStatus(RefError.noCurrentFile.message)
            refreshRefMenu()
            return false
        case .noRefToRecall:
            setStatus(L("沒有範例可叫回"))
            refreshRefMenu()
            return false
        }
    }

    private func handleRightFileOpened(_ path: String) {
        if let rf = refFile, Self.isSameCanonicalFile(rf, path) {
            closeRef(clearSaved: true, statusMessage: L("已關閉對照（與正在編輯的檔案相同）"), focusEditor: false)
            return
        }
        checkRefStillExists()
        refreshRefMenu()
    }

    func checkRefStillExists() {
        guard let rf = refFile else { return }
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: rf, isDirectory: &isDir) || isDir.boolValue {
            closeRef(clearSaved: true, statusMessage: L("範本檔已不存在，已關閉對照"), focusEditor: false, clearLastMemory: true)
        }
    }

    private func throttledCheckRefExists() {
        guard refFile != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastRefExistenceCheck >= 2.0 else { return }
        lastRefExistenceCheck = now
        checkRefStillExists()
    }

    private func restoreSavedRefIfNeeded() {
        guard let saved = appDefaults.string(forKey: refKey), !saved.isEmpty else { return }
        guard let cur = file else { return }
        if Self.isSameCanonicalFile(saved, cur) {
            appDefaults.removeObject(forKey: refKey)
            setStatus(L("已關閉對照（與正在編輯的檔案相同）"))
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: saved, isDirectory: &isDir), !isDir.boolValue else {
            appDefaults.removeObject(forKey: refKey)
            if Self.shouldClearLastRefOnMissingFile(missingPath: saved, lastRefFilePath: appDefaults.string(forKey: lastRefKey)) {
                appDefaults.removeObject(forKey: lastRefKey)
            }
            setStatus(L("範本檔已不存在，已關閉對照"))
            return
        }
        _ = openRefFile(saved, persist: false)
    }

    // MARK: F7 開關範例測試掛鉤（寫入類一律走 layoutBHookAllowed，需要 --state-dir）

    private static func parseJSJSONObject(_ r: Any?) -> [String: Any] {
        guard let raw = r as? String,
              let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private func emitRefToggleState(extra: [String: Any] = [:], done: @escaping (String) -> Void) {
        let checkedItems = refPopup.menu?.items.dropFirst().filter { $0.state == .on }.map { $0.title } ?? []
        let closeEnabled = refPopup.menu?.items.first(where: { $0.action == #selector(pickRefClose) })?.isEnabled ?? false
        let borderWidth = Double(refPopup.layer?.borderWidth ?? 0)
        let inWeb = (window?.firstResponder as? NSView).map { $0 === web || $0.isDescendant(of: web) } ?? false
        var obj: [String: Any] = [
            "refActive": refActive,
            "refFromClipboard": refFromClipboard,
            "hasLastClipboard": lastRefClipboardText != nil,
            "refPopupBorderWidth": borderWidth,
            "refPopupBorderActive": borderWidth > 0,
            "refPopupTitle": refPopup.item(at: 0)?.title ?? "",
            "refPopupFullTitle": refFullTitle,
            "refPopupCheckedItems": checkedItems,
            "refPopupCloseEnabled": closeEnabled,
            "status": status.stringValue,
            "editorToken": editorToken,
            "dirty": dirty,
            "firstResponderInWeb": inWeb,
        ]
        if let rf = refFile { obj["refFile"] = rf } else { obj["refFile"] = NSNull() }
        if let saved = appDefaults.string(forKey: refKey) { obj["savedRefKey"] = saved } else { obj["savedRefKey"] = NSNull() }
        if let last = appDefaults.string(forKey: lastRefKey) { obj["lastRefKey"] = last } else { obj["lastRefKey"] = NSNull() }
        if let curFile = file { obj["file"] = curFile } else { obj["file"] = NSNull() }

        js("typeof cl !== 'undefined' ? JSON.stringify({ ref: cl.refState(), text: cl.text() }) : null") { [weak self] r in
            guard self != nil else { return }
            let parsed = Self.parseJSJSONObject(r)
            // cl.text() 回的是 { path, text, token }，文字在內層
            if let textObj = parsed["text"] as? [String: Any], let text = textObj["text"] as? String {
                obj["editorText"] = text
            }
            if let ref = parsed["ref"] as? [String: Any] {
                obj["domActive"] = ref["active"] ?? false
                obj["domTitle"] = ref["title"] ?? ""
                obj["refText"] = ref["refText"] ?? ""
                obj["edFocus"] = ref["edFocus"] ?? false
                obj["refFocus"] = ref["refFocus"] ?? false
                obj["diffDecorationCount"] = ref["diffDecorationCount"] ?? 0
                obj["diffLineMarksCount"] = (ref["diffLineMarks"] as? [Any])?.count ?? 0
                obj["diffCharMarksCount"] = (ref["diffCharMarks"] as? [Any])?.count ?? 0
                obj["refPaneHidden"] = ref["refPaneHidden"] ?? true
                obj["hasCloseButton"] = ref["hasCloseButton"] ?? false
                obj["imeComposing"] = ref["imeComposing"] ?? false
                obj["jsToken"] = ref["token"] ?? ""
            }
            for (k, v) in extra { obj[k] = v }
            done(Self.encodeJSONLine(obj))
        }
    }

    private func handleRefToggleTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {
        guard Self.isRefToggleTestAction(act) else { return false }
        if Self.isRefToggleWriteAction(act) && !Self.layoutBHookAllowed(args: ProcessInfo.processInfo.arguments) {
            done(Self.encodeJSONLine([
                "error": "需要 --state-dir 才能執行寫入測試掛鉤",
                "action": act,
            ]))
            return true
        }
        if act == "reftogglestate" {
            emitRefToggleState(done: done)
            return true
        }
        if act.hasPrefix("reftoggleopen=") {
            let p = String(act.dropFirst("reftoggleopen=".count))
            let ok = openRefFile(p, persist: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.emitRefToggleState(extra: ["opened": ok], done: done)
            }
            return true
        }
        if act == "reftogglepaste" || act.hasPrefix("reftogglepaste=") {
            let name = act.hasPrefix("reftogglepaste=") ? String(act.dropFirst("reftogglepaste=".count)) : nil
            let ok = openRefFromClipboard(pasteboardName: name)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.emitRefToggleState(extra: ["opened": ok], done: done)
            }
            return true
        }
        if act.hasPrefix("reftoggleopenright=") {
            let p = String(act.dropFirst("reftoggleopenright=".count))
            let resolved = p.hasPrefix("/") ? p : (directory as NSString).appendingPathComponent(p)
            open(resolved)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.emitRefToggleState(done: done)
            }
            return true
        }
        switch act {
        case "reftoggleclose":
            pickRefClose()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.emitRefToggleState(done: done)
            }
            return true
        case "reftogglefocusweb":
            window?.makeFirstResponder(web)
            js("cl.focus()")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                self.emitRefToggleState(done: done)
            }
            return true
        case "reftogglefocusref":
            let alreadyInWeb = (window?.firstResponder as? NSView).map { $0 === web || $0.isDescendant(of: web) } ?? false
            let delay: TimeInterval = alreadyInWeb ? 0.05 : 0.4
            if !alreadyInWeb {
                window?.makeFirstResponder(web)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.js("cl.focusRef()")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self else { return }
                    self.emitRefToggleState(done: done)
                }
            }
            return true
        case "f7key":
            let script = #"""
            (() => {
              const eds = monaco.editor.getEditors();
              const ed = eds[0], refEd = eds[1];
              let monacoReceivedF7 = 0;
              const d1 = ed ? ed.onKeyDown((e) => { if (e.keyCode === monaco.KeyCode.F7) monacoReceivedF7++; }) : null;
              const d2 = refEd ? refEd.onKeyDown((e) => { if (e.keyCode === monaco.KeyCode.F7) monacoReceivedF7++; }) : null;
              const useRef = !!(refEd && refEd.hasTextFocus());
              const host = useRef ? refEd : ed;
              const target = (host && host.getDomNode() && host.getDomNode().querySelector('textarea')) || document.activeElement || window;
              const ev = new KeyboardEvent('keydown', { key: 'F7', code: 'F7', keyCode: 118, which: 118, bubbles: true, cancelable: true });
              try {
                Object.defineProperty(ev, 'keyCode', { get: () => 118 });
                Object.defineProperty(ev, 'which', { get: () => 118 });
              } catch (_) {}
              target.dispatchEvent(ev);
              if (d1) d1.dispose();
              if (d2) d2.dispose();
              return JSON.stringify({ monacoReceivedF7, dispatchedTarget: useRef ? 'refEd' : 'ed', defaultPrevented: !!ev.defaultPrevented });
            })()
            """#
            js(script) { [weak self] r in
                let meta = Self.parseJSJSONObject(r)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.emitRefToggleState(extra: meta, done: done)
                }
            }
            return true
        case "f7composing":
            let script = #"""
            (() => {
              const ed = monaco.editor.getEditors()[0];
              const target = (ed && ed.getDomNode() && ed.getDomNode().querySelector('textarea')) || document.activeElement || window;
              window.dispatchEvent(new CompositionEvent('compositionstart', { data: '中' }));
              const composingDuring = !!cl.refState().imeComposing;
              const ev1 = new KeyboardEvent('keydown', { key: 'F7', code: 'F7', keyCode: 118, which: 118, bubbles: true, cancelable: true });
              try {
                Object.defineProperty(ev1, 'keyCode', { get: () => 118 });
                Object.defineProperty(ev1, 'which', { get: () => 118 });
              } catch (_) {}
              target.dispatchEvent(ev1);
              window.dispatchEvent(new CompositionEvent('compositionend', { data: '中' }));
              const composingAfter = !!cl.refState().imeComposing;
              const ev2 = new KeyboardEvent('keydown', { key: 'F7', code: 'F7', keyCode: 229, which: 229, isComposing: true, bubbles: true, cancelable: true });
              try {
                Object.defineProperty(ev2, 'keyCode', { get: () => 229 });
                Object.defineProperty(ev2, 'which', { get: () => 229 });
                Object.defineProperty(ev2, 'isComposing', { get: () => true });
              } catch (_) {}
              target.dispatchEvent(ev2);
              return JSON.stringify({
                composingDuring,
                composingAfter,
                ev1Prevented: !!ev1.defaultPrevented,
                ev2Prevented: !!ev2.defaultPrevented,
              });
            })()
            """#
            js(script) { [weak self] r in
                let meta = Self.parseJSJSONObject(r)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.emitRefToggleState(extra: meta, done: done)
                }
            }
            return true
        case "f7repeat":
            let script = #"""
            (() => {
              const eds = monaco.editor.getEditors();
              const ed = eds[0], refEd = eds[1];
              let monacoReceivedF7 = 0;
              const d1 = ed ? ed.onKeyDown((e) => { if (e.keyCode === monaco.KeyCode.F7) monacoReceivedF7++; }) : null;
              const d2 = refEd ? refEd.onKeyDown((e) => { if (e.keyCode === monaco.KeyCode.F7) monacoReceivedF7++; }) : null;
              const target = (ed && ed.getDomNode() && ed.getDomNode().querySelector('textarea')) || document.activeElement || window;
              const ev = new KeyboardEvent('keydown', { key: 'F7', code: 'F7', keyCode: 118, which: 118, repeat: true, bubbles: true, cancelable: true });
              try {
                Object.defineProperty(ev, 'keyCode', { get: () => 118 });
                Object.defineProperty(ev, 'which', { get: () => 118 });
                Object.defineProperty(ev, 'repeat', { get: () => true });
              } catch (_) {}
              target.dispatchEvent(ev);
              if (d1) d1.dispose();
              if (d2) d2.dispose();
              return JSON.stringify({ monacoReceivedF7, defaultPrevented: !!ev.defaultPrevented, evRepeat: !!ev.repeat });
            })()
            """#
            js(script) { [weak self] r in
                let meta = Self.parseJSJSONObject(r)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.emitRefToggleState(extra: meta, done: done)
                }
            }
            return true
        case "f7reverse":
            let script = #"""
            (() => {
              const ed = monaco.editor.getEditors()[0];
              let reversedEdKeyDownF7Count = 0;
              let monacoF7Bindings = [];
              try {
                const ks = ed && ed._standaloneKeybindingService;
                const list = ks && typeof ks.getKeybindings === 'function' ? ks.getKeybindings() : [];
                for (const item of list) {
                  const resolved = item && item.resolvedKeybinding;
                  const label = resolved && typeof resolved.getLabel === 'function' ? resolved.getLabel() : '';
                  const cmd = item && item.command ? String(item.command) : '';
                  if (typeof label === 'string' && label.trim() === 'F7') {
                    monacoF7Bindings.push(cmd || label);
                  }
                }
              } catch (_) {}
              const d = ed ? ed.onKeyDown((e) => { if (e.keyCode === monaco.KeyCode.F7) reversedEdKeyDownF7Count++; }) : null;
              cl._setF7InterceptForTest(false);
              let reversedDefaultPrevented = false;
              try {
                const target = (ed && ed.getDomNode() && ed.getDomNode().querySelector('textarea')) || document.activeElement || window;
                const ev = new KeyboardEvent('keydown', { key: 'F7', code: 'F7', keyCode: 118, which: 118, bubbles: true, cancelable: true });
                try {
                  Object.defineProperty(ev, 'keyCode', { get: () => 118 });
                  Object.defineProperty(ev, 'which', { get: () => 118 });
                } catch (_) {}
                target.dispatchEvent(ev);
                reversedDefaultPrevented = !!ev.defaultPrevented;
              } finally {
                cl._setF7InterceptForTest(true);
                if (d) d.dispose();
              }
              return JSON.stringify({ reversedEdKeyDownF7Count, monacoF7Bindings, reversedDefaultPrevented, interceptRestored: true });
            })()
            """#
            js(script) { [weak self] r in
                let meta = Self.parseJSJSONObject(r)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.emitRefToggleState(extra: meta, done: done)
                }
            }
            return true
        case "refclosebtn":
            let script = #"""
            (() => {
              const btn = document.getElementById('ref-close');
              if (!btn) return JSON.stringify({ buttonFound: false });
              btn.click();
              return JSON.stringify({ buttonFound: true });
            })()
            """#
            js(script) { [weak self] r in
                let meta = Self.parseJSJSONObject(r)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self else { return }
                    self.emitRefToggleState(extra: meta, done: done)
                }
            }
            return true
        default:
            return false
        }
    }

    private func handleRefTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {
        if act.hasPrefix("refopen=") {
            let p = String(act.dropFirst("refopen=".count))
            _ = openRefFile(p, persist: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                done("refActive=\(self.refActive) refFile=\(self.refFile ?? "nil") status=\(self.status.stringValue)")
            }
            return true
        }
        if act == "refpaste" || act.hasPrefix("refpaste=") {
            let name = act.hasPrefix("refpaste=") ? String(act.dropFirst("refpaste=".count)) : nil
            _ = openRefFromClipboard(pasteboardName: name)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                done("refActive=\(self.refActive) refFromClipboard=\(self.refFromClipboard) status=\(self.status.stringValue)")
            }
            return true
        }
        switch act {
        case "refclose":
            closeRef(clearSaved: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                done("refActive=\(self.refActive) status=\(self.status.stringValue)")
            }
            return true
        case "refcheck":
            checkRefStillExists()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                done("refActive=\(self.refActive) refFile=\(self.refFile ?? "nil") status=\(self.status.stringValue)")
            }
            return true
        case "refstate":
            moreKey = ""; rebuildMore(level: barLevel)
            let moreHasRef = moreMenu.items.contains { $0.title == L("對照範例") || $0.title == L("對照") }
            let saved = appDefaults.string(forKey: refKey) ?? "nil"
            js("JSON.stringify(cl.refState())") { [weak self] r in
                guard let self else { return }
                done("refActive=\(self.refActive)\nrefFile=\(self.refFile ?? "nil")\nrefFromClipboard=\(self.refFromClipboard)\nsavedRefKey=\(saved)\nfile=\(self.file ?? "nil")\ndirty=\(self.dirty)\npendingRecovery=\(self.pendingRecovery != nil)\nbarLevel=\(self.barLevel)\nrefPopupHidden=\(self.refPopup.isHidden)\nmoreHasRef=\(moreHasRef)\nstatus=\(self.status.stringValue)\njs=\(r.map { "\($0)" } ?? "nil")")
            }
            return true
        case "webfocus":   // 測試：原生第一回應者交給編輯器網頁（網頁隨後會收到 window focus；之後等 ≥1.2 秒再做別的）
            window?.makeFirstResponder(web)
            done("firstResponderIsWeb=\(window?.firstResponder === web)")
            return true
        case "webblur":    // 測試：原生第一回應者放開（網頁失焦，模擬切去別的 App 的那一半）
            window?.makeFirstResponder(nil)
            done("firstResponderIsWeb=\(window?.firstResponder === web)")
            return true
        case "refkeys":
            // 前置條件由探針依序做：webfocus → 等 ≥1.2 秒（讓網頁的 window focus 先處理完）→ js=cl.focusRef()；
            // 這裡不再自己 focusRef／換第一回應者，免得網頁隨後的 window focus 又把焦點導回右邊、按鍵就打到右邊（舊版探針誤測）
            js("(() => { const r = monaco.editor.getEditors()[1]; if (!r) return; r.trigger('keyboard', 'editor.action.save', null); })();") { [weak self] _ in
                guard let self else { return }
                if let w = self.window {
                    let events: [(NSEvent.ModifierFlags, String, UInt16)] = [
                        (.command, "s", 1),
                        ([], "\u{F70C}", 101), // F9
                        ([], "\u{F70D}", 109), // F10
                    ]
                    for (mods, ch, code) in events {
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code) {
                            NSApp.sendEvent(e)
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self else { return }
                    self.js("JSON.stringify(cl.refState())") { r in
                        done("status=\(self.status.stringValue) dirty=\(self.dirty) js=\(r.map { "\($0)" } ?? "nil")")
                    }
                }
            }
            return true
        case "refalttab":
            handleAppDidBecomeActive()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                self.js("JSON.stringify(cl.refState())") { r in
                    done("js=\(r.map { "\($0)" } ?? "nil")")
                }
            }
            return true
        default:
            return false
        }
    }
}

/// 聊天跟程式碼區中間那條：可以左右拖
final class CodeLabDivider: NSView {
    var onDrag: ((CGFloat) -> Void)?   // 視窗座標的 x
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.midX - 0.5, y: 0, width: 1, height: bounds.height).fill()
    }
    override func mouseDragged(with e: NSEvent) { onDrag?(e.locationInWindow.x) }
}
