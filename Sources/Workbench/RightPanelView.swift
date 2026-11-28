import SwiftUI
import Combine
import AppKit

// 右欄統一容器（總指揮模式用）：頂端一排「小圖示＋兩字標籤」的分頁，列高 32 點，整體壓扁。
//   視窗：開著的 Window（含獨立視窗）＋這個總指揮的聊天室（叫出來）＋正在跑＋Ports 膠囊
//   檔案：目前專案的檔案樹、檔名／內容搜尋（rg）
//   Git：目前專案的 git 狀態、差異、Worktree（不提供 commit）
//   歷史：這個總指揮底下所有聊天室的全文搜尋
//   看板：嵌入原本的協作看板（目標／往來／發現）
// 最下面的桌寵空位由 WindowHost 畫（PetSlotView），這裡不管。

enum RightTab: String, CaseIterable, Identifiable {
    case windows, files, git, history, board
    var id: String { rawValue }
    var label: String {
        switch self {
        case .windows: return L("視窗")
        case .files: return L("檔案")
        case .git: return "Git"
        case .history: return L("歷史")
        case .board: return L("看板")
        }
    }
    var icon: String {
        switch self {
        case .windows: return "macwindow.on.rectangle"
        case .files: return "folder"
        case .git: return "arrow.triangle.branch"
        case .history: return "clock"
        case .board: return "bubble.left.and.bubble.right"
        }
    }
    /// 測試參數用的名字（--right-tab）
    static func named(_ s: String) -> RightTab? {
        switch s.lowercased() {
        case "視窗", "windows": return .windows
        case "檔案", "files": return .files
        case "git": return .git
        case "歷史", "history": return .history
        case "看板", "board": return .board
        default: return nil
        }
    }
}

final class RightPanelModel: ObservableObject {
    static let shared = RightPanelModel()

    /// 視窗分頁裡單擊選取的聊天室（紫框保持；按 i 開「聊天室資訊」）
    @Published var selectedChat: UUID?
    /// 正在開著「聊天室資訊」表單的聊天室
    @Published var infoChat: UUID?
    @Published var tab: RightTab {
        didSet { appDefaults.set(tab.rawValue, forKey: "rightPanelTab") }
    }
    /// 「聊天室」那塊顯示成關聯圖（false＝列表），記住使用者的選擇
    @Published var chatGraph: Bool {
        didSet { appDefaults.set(chatGraph, forKey: "rightPanelChatGraph") }
    }
    @Published var dividerHeight: CGFloat {
        didSet {
            guard dividerHeight != oldValue else { return }
            appDefaults.set(Double(dividerHeight), forKey: Prefs.rightPanelDividerHeightKey)
        }
    }
    /// 最下面的桌寵空位要不要留（右欄本身的開關是 F4＝PetSlot.enabled）
    @Published var petSlotOn: Bool {
        didSet { appDefaults.set(petSlotOn, forKey: "rightPanelPet"); NotificationCenter.default.post(name: PetSlot.changed, object: nil) }
    }
    /// 右欄整條開著（跟 PetSlot.enabled 同步，左側協作圖示的亮燈用）
    @Published private(set) var panelOn = PetSlot.enabled
    private var panelObserver: NSObjectProtocol?

    /// 右欄的寬度（拖左緣調整，記起來）
    var width: CGFloat {
        get { let w = appDefaults.double(forKey: "rightPanelWidth"); return w >= 240 ? CGFloat(w) : 330 }
        set { appDefaults.set(Double(min(640, max(240, newValue))), forKey: "rightPanelWidth") }
    }

    let files = FileTreeModel()
    let search = FileSearchModel()
    let git = GitPanelModel()
    let history = HistorySearchModel()
    private(set) var projectPath: String?
    private var testGitRoot: String?
    private var testGitRepos: [String]?
    private var selectionSyncBag = Set<AnyCancellable>()
    private var lastSyncedActive: UUID?
    private var lastSyncedSession: UUID?
    private var hasSyncedSelection = false

    /// 依 Store 目前現用聊天室同步右欄／關聯圖選取（紫框）：
    /// 僅在初次綁定、現用聊天室改變或切換 Session 時重算紫框（在圖裡就移到該節點，不在圖裡或為 nil 就清掉）；
    /// 兩者皆未變時保留使用者在圖上手動點選的節點，避免無關版面操作重設選取。
    func syncSelection(from store: Store, force: Bool = false) {
        let active = store.selected
        let session = store.currentSession
        let next: UUID?
        if force || !hasSyncedSelection {
            next = GraphSelection.nodeID(forActive: active, in: RPData.graphConversationNodeIDs(store))
        } else {
            next = GraphSelection.syncedSelection(
                currentSelection: selectedChat,
                previousActive: lastSyncedActive,
                active: active,
                previousSession: lastSyncedSession,
                session: session,
                in: RPData.graphConversationNodeIDs(store)
            )
        }
        hasSyncedSelection = true
        lastSyncedActive = active
        lastSyncedSession = session
        if selectedChat != next { selectedChat = next }
    }

    /// 綁定現用聊天室變化的單一來源（`Store.selectionSynced`），讓關聯圖紫框自動跟著切。
    func bindSelection(to store: Store) {
        selectionSyncBag.removeAll()
        hasSyncedSelection = false
        lastSyncedActive = nil
        lastSyncedSession = nil
        store.selectionSynced
            .sink { [weak self, weak store] _ in
                guard let self, let store else { return }
                self.syncSelection(from: store)
            }
            .store(in: &selectionSyncBag)
        syncSelection(from: store, force: true)
    }

    func unbindSelection() {
        selectionSyncBag.removeAll()
        hasSyncedSelection = false
        lastSyncedActive = nil
        lastSyncedSession = nil
    }

    private init() {
        tab = RightTab(rawValue: appDefaults.string(forKey: "rightPanelTab") ?? "") ?? .windows
        petSlotOn = appDefaults.object(forKey: "rightPanelPet") as? Bool ?? true
        chatGraph = appDefaults.bool(forKey: "rightPanelChatGraph")
        let storedDivider = appDefaults.object(forKey: Prefs.rightPanelDividerHeightKey) as? Double
        dividerHeight = min(AppDefaults.rightPanelDividerMaximumHeight, max(AppDefaults.rightPanelDividerMinimumHeight, CGFloat(storedDivider ?? Double(AppDefaults.rightPanelDividerDefaultHeight))))
        panelObserver = NotificationCenter.default.addObserver(forName: PetSlot.changed, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if self.panelOn != PetSlot.enabled { self.panelOn = PetSlot.enabled }
        }
    }

    /// 目前專案換了：檔案樹、git 都跟著換
    func syncProject(_ path: String?, commanderRoot: Bool = false, extraRepos: [String] = []) {
        let effectivePath = testGitRoot ?? path
        let pathChanged = effectivePath != projectPath
        if pathChanged {
            projectPath = effectivePath
            files.setRoot(effectivePath)
            search.clear()
        }
        git.setContext(effectivePath, commanderRoot: testGitRoot != nil || commanderRoot,
                       extraRepos: testGitRepos ?? extraRepos)
    }

    func configureGitRelatedTest(root: String, extraRepos: [String]) {
        testGitRoot = URL(fileURLWithPath: root).standardizedFileURL.path
        testGitRepos = extraRepos.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        syncProject(projectPath, commanderRoot: true, extraRepos: extraRepos)
    }

    var boardShown: Bool { panelOn && tab == .board }
}

// MARK: 資料

enum RPState: Equatable {
    case working, waiting, idle, asleep, background(Int), stuck(Int)
    var rawValue: String {
        switch self {
        case .working: return "working"
        case .waiting: return "waiting"
        case .idle: return "idle"
        case .asleep: return "asleep"
        case .background(let count): return "background:\(count)"
        case .stuck(let minutes): return "stuck:\(minutes)"
        }
    }
    var label: String {
        switch self {
        case .working: return L("工作中")
        case .waiting: return L("等你")
        case .idle: return L("待命")
        case .asleep: return L("休眠")
        case .background(let count): return L("等背景任務（\(count)）")
        case .stuck(let minutes): return L("可能卡住（\(minutes) 分鐘沒輸出）")
        }
    }
    var color: Color {
        switch self {
        case .working: return .green
        case .waiting: return .orange
        case .idle: return Color.blue.opacity(0.75)
        case .asleep: return Color.gray.opacity(0.4)
        case .background(_): return .orange
        case .stuck(_): return .orange
        }
    }
}

struct RPWindowRow: Identifiable {
    let id: UUID
    let title: String
    let subtitle: String
    let status: String      // current（顯示中）、detached（獨立視窗，顯示中）、background
}

struct RPChatRow: Identifiable {
    let id: UUID
    let title: String
    let state: RPState
    let memory: UInt64?
    let context: Int?
    let placed: Bool
    let chief: Bool
}

struct RPChatSection: Identifiable {
    let name: String?
    let rows: [RPChatRow]
    /// 區：group id（沒有＝沒分區的那一段）、第幾層（0＝第一層區）、上面每一層區的 id（收合用）、這個區含底下所有區的聊天室數
    var key: String? = nil
    var depth = 0
    var ancestors: [String] = []
    var total = 0
    var id: String { key ?? name ?? "·" }
}

struct RPChats {
    var sessionID: UUID?
    var isCommander = false
    var sections: [RPChatSection] = []
    var archived: [RPChatRow] = []
    var count: Int { sections.reduce(0) { $0 + $1.rows.count } }
}

enum RPData {
    private static var graphTestStates: [UUID: RPState] = [:]

    /// --graph-op state 僅在 --state-dir 測試實例覆寫關聯圖狀態；不影響正式狀態計算。
    static func setGraphTestState(_ state: RPState?, for id: UUID) {
        guard CommandLine.arguments.contains("--state-dir") else { return }
        graphTestStates[id] = state
    }

    static func graphState(_ id: UUID, store: Store, workspace: Workspace) -> RPState {
        if CommandLine.arguments.contains("--state-dir"), let state = graphTestStates[id] { return state }
        return self.state(id, store: store, workspace: workspace)
    }

    /// 狀態點：只查 workspace.panes[id]，不呼叫 pane(for:)（那會把聊天室開起來）
    static func state(_ id: UUID, store: Store, workspace: Workspace) -> RPState {
        if store.status[id] == .working, let minutes = CommanderStuck.shared.minutes(id) { return .stuck(minutes) }
        switch store.status[id] ?? .idle {
        case .working: return .working
        case .waiting: return .waiting
        case .idle: break
        }
        if let p = workspace.panes[id] {
            let backgroundCount = SessionActivity.shared.running(id).filter(\.background).count
            if backgroundCount > 0 { return .background(backgroundCount) }
            if let c = p as? ChatPane { return c.session.isRunning ? .idle : .asleep }
            return .idle
        }
        let backgroundCount = SessionActivity.shared.running(id).filter(\.background).count
        if backgroundCount > 0 { return .background(backgroundCount) }
        return .asleep
    }

    static func windows(_ store: Store) -> [RPWindowRow] {
        guard let s = store.currentSessionLayout else { return [] }
        return s.windows.map { w in
            let names = (w.root?.leaves ?? []).map { store.conversation($0)?.title ?? L("空格") }
            let status = w.detached ? "detached" : (s.current == w.id ? "current" : "background")
            return RPWindowRow(id: w.id, title: store.displayName(w), subtitle: names.isEmpty ? L("（空的）") : names.joined(separator: " · "), status: status)
        }
    }

    static func chats(_ store: Store, workspace: Workspace) -> RPChats {
        guard let s = store.currentSessionLayout else { return RPChats() }
        var out = RPChats(sessionID: s.id, isCommander: s.groups != nil)
        guard s.groups != nil else { return out }
        let mem = MemoryMonitor.shared.perConversation
        let ctx = ContextMonitor.shared.tokens
        func row(_ c: Conversation) -> RPChatRow {
            RPChatRow(id: c.id, title: c.title, state: state(c.id, store: store, workspace: workspace), memory: mem[c.id], context: ctx[c.id],
                      placed: store.locate(c.id) != nil, chief: s.chief == c.id)
        }
        let list = store.conversations(inCommander: s).filter { !$0.isBrowser && !$0.isGadget && $0.draft != true }
        let live = list.filter { !store.isArchived($0) }
        out.archived = list.filter { store.isArchived($0) }.map(row)
        // 總指揮置頂；沒分區的（直接放在總指揮涵蓋的組裡）一段；每個區（任意層）一段，樹狀前序，可收合
        let nodes = store.areaNodes(s)
        let multi = store.commanderIsMulti(s)
        var byArea: [UUID?: [RPChatRow]] = [:]
        for c in live { byArea[store.areaID(of: c, in: nodes), default: []].append(row(c)) }
        let root = byArea[nil] ?? []
        let chiefRows = root.filter { $0.chief } + nodes.flatMap { byArea[$0.group.id] ?? [] }.filter { $0.chief }
        let rest = root.filter { !$0.chief }
        if !chiefRows.isEmpty { out.sections.append(RPChatSection(name: nil, rows: chiefRows, key: "·chief")) }
        if !rest.isEmpty {
            // multi：直接掛在總指揮底下、不屬於任何子專案的放「未分子專案」，不漏掉；single 不加標題
            out.sections.append(RPChatSection(name: multi && !nodes.isEmpty ? L("未分子專案") : nil, rows: rest, key: multi && !nodes.isEmpty ? "·unassigned" : "·root"))
        }
        var parentOf: [UUID: UUID?] = [:]
        for n in nodes { parentOf[n.group.id] = n.parent }
        func ancestors(_ id: UUID) -> [String] {
            var out: [String] = []
            var cur = parentOf[id] ?? nil
            while let c = cur { out.insert(c.uuidString, at: 0); cur = parentOf[c] ?? nil }
            return out
        }
        func subtreeCount(_ id: UUID) -> Int {
            (byArea[id] ?? []).filter { !$0.chief }.count + nodes.filter { $0.parent == id }.reduce(0) { $0 + subtreeCount($1.group.id) }
        }
        for n in nodes {
            let rows = (byArea[n.group.id] ?? []).filter { !$0.chief }
            out.sections.append(RPChatSection(name: n.group.name, rows: rows, key: n.group.id.uuidString, depth: n.depth - 1,
                                              ancestors: ancestors(n.group.id), total: subtreeCount(n.group.id)))
        }
        return out
    }

    struct ChatHeaderSummary {
        var sessionID: UUID?
        var isCommander = false
        var count = 0
    }

    /// 關聯圖顯示時的輕量摘要：只取 sessionID、是否總指揮與未封存聊天室數量，避免重跑整份 RPData.chats。
    static func chatHeaderSummary(_ store: Store) -> ChatHeaderSummary {
        guard let s = store.currentSessionLayout else { return ChatHeaderSummary() }
        guard s.groups != nil else { return ChatHeaderSummary(sessionID: s.id, isCommander: false, count: 0) }
        let count = store.conversations(inCommander: s).reduce(0) { acc, c in
            (!c.isBrowser && !c.isGadget && c.draft != true && !store.isArchived(c)) ? acc + 1 : acc
        }
        return ChatHeaderSummary(sessionID: s.id, isCommander: true, count: count)
    }

    static func historyTargets(_ store: Store) -> [HistorySearchModel.Target] {
        guard let sess = store.currentSessionLayout, sess.groups != nil else { return [] }
        return store.conversations(inCommander: sess).compactMap { c in
            guard !c.isBrowser, c.modelCategory == "claude" else { return nil }
            let p = store.workingDirectory(for: c)
            return .init(id: c.id, title: c.title, url: Store.claudeTranscript(c.claudeSession, path: p))
        }
    }

    /// 全文索引搜尋的範圍：這個總指揮底下所有聊天室（含非 Claude 的；瀏覽器格子沒有對話紀錄）
    static func historyConvs(_ store: Store) -> [UUID] {
        guard let sess = store.currentSessionLayout, sess.groups != nil else { return [] }
        return store.conversations(inCommander: sess).filter { !$0.isBrowser }.map(\.id)
    }

    static func shortBytes(_ b: UInt64) -> String {
        let mb = Double(b) / 1_048_576
        return mb >= 1024 ? String(format: "%.1fG", mb / 1024) : String(format: "%.0fM", mb)
    }

    static func abbreviate(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}

extension Store {
    /// 右欄「目前專案」：目前聚焦格的聊天室資料夾；空格或沒有就退回目前 Session 總指揮聊天室的資料夾
    func rightPanelProject() -> (name: String, path: String)? {
        // single 總指揮：檔案／Git 固定看總指揮的專案資料夾；multi 跟著目前點的聊天室（它所在的子專案）
        if let s = currentSessionLayout, s.groups != nil, !commanderIsMulti(s), let p = commanderProjectPath(s) { return p }
        if let f = currentWindow?.focused, let c = conversation(f), let p = project(c.projectID) { return (p.name, workingDirectory(for: c)) }
        if let ch = currentSessionLayout?.chief, let c = conversation(ch), let p = project(c.projectID) { return (p.name, p.path) }
        return nil
    }

    /// 只有右欄正顯示總指揮主聊天室使用的資料夾時，才把非 repo 資料夾展開成相關 repo 清單。
    func rightPanelIsCommanderRoot() -> Bool {
        guard let session = currentSessionLayout,
              let chief = session.chief,
              let chiefConversation = conversation(chief),
              let chiefProject = project(chiefConversation.projectID),
              let shownProject = rightPanelProject() else { return false }
        return URL(fileURLWithPath: chiefProject.path).standardizedFileURL.path ==
            URL(fileURLWithPath: shownProject.path).standardizedFileURL.path
    }

    /// 右欄點 Window：一般的切過去；獨立視窗叫到前景
    func focusWindowFromPanel(_ wid: UUID) {
        guard let (si, wi) = windowPosition(wid) else { return }
        scope = nil
        windowSelected = false
        let a = sessions[si].area ?? "home"
        if !sessions[si].windows[wi].detached, area != a { switchArea(a) }
        makeCurrent(si, wi)
    }
}

// MARK: 容器

enum RightTabBarLayout {
    static let tabItemSpacing: CGFloat = 3
    static let tabHorizontalPadding: CGFloat = 8
    static let pawBaseWidth: CGFloat = 26

    static func pawButtonWidth(uiScale: CGFloat) -> CGFloat {
        pawBaseWidth * max(0.5, uiScale)
    }

    /// 計算每個分頁同時顯示「圖示＋文字」時，整條分頁列所需的最小寬度。
    /// 分頁列由各分頁等寬平分剩餘空間，最寬那格放得下才顯示文字，窄時自動縮成純圖示＋tooltip。
    static func minimumWidthForLabels(
        tabs: [RightTab] = RightTab.allCases,
        uiScale: CGFloat,
        font: NSFont? = nil
    ) -> CGFloat {
        guard !tabs.isEmpty else { return pawButtonWidth(uiScale: uiScale) }
        let scale = max(0.5, uiScale)
        let resolvedFont = font
            ?? InterfaceFont.font(size: 11 * scale)
            ?? NSFont.systemFont(ofSize: 11 * scale, weight: .semibold)
        var maxTabWidth: CGFloat = 0
        for tab in tabs {
            let iconW = NSImage(systemSymbolName: tab.icon, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11 * scale, weight: .regular))?
                .size.width ?? (14 * scale)
            let labelW = NSAttributedString(string: tab.label, attributes: [.font: resolvedFont]).size().width
            let tabW = ceil(iconW) + tabItemSpacing + ceil(labelW) + tabHorizontalPadding
            if tabW > maxTabWidth { maxTabWidth = tabW }
        }
        return ceil(maxTabWidth * CGFloat(tabs.count) + pawButtonWidth(uiScale: scale))
    }

    static func showsLabels(
        barWidth: CGFloat,
        uiScale: CGFloat,
        tabs: [RightTab] = RightTab.allCases,
        font: NSFont? = nil
    ) -> Bool {
        guard barWidth > 0 else { return false }
        return barWidth >= minimumWidthForLabels(tabs: tabs, uiScale: uiScale, font: font)
    }
}

struct RightPanelView: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var store: Store
    let workspace: Workspace
    var pause: (CollabPair) -> Void = { _ in }
    @ObservedObject private var model = RightPanelModel.shared

    var body: some View {
        let project = store.rightPanelProject()
        VStack(spacing: 0) {
            tabBar
            Divider()
            Group {
                switch model.tab {
                case .windows: RPWindowsTab(store: store, workspace: workspace)
                case .files: RPFilesTab(store: store, model: model)
                case .git: RPGitTab(store: store, model: model)
                case .history: RPHistoryTab(store: store, model: model)
                case .board:
                    CollabBoardView(openConversation: { id in store.show(id) }, pause: pause, embedded: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: colorScheme == .dark ? .controlBackgroundColor : Theme.lightPanelBackground))
        .onAppear { syncRightPanelProject(project?.path) }
        .onChange(of: project?.path) { _, new in syncRightPanelProject(new) }
        .onChange(of: store.relatedGitRepos) { _, _ in syncRightPanelProject(project?.path) }
        .onChange(of: store.rightPanelIsCommanderRoot()) { _, _ in syncRightPanelProject(project?.path) }
    }

    private func syncRightPanelProject(_ path: String?) {
        model.syncProject(path, commanderRoot: store.rightPanelIsCommanderRoot(), extraRepos: store.relatedGitRepos)
    }

    private var tabBar: some View {
        GeometryReader { proxy in
            let showLabels = RightTabBarLayout.showsLabels(barWidth: proxy.size.width, uiScale: s)
            HStack(spacing: 0) {
                ForEach(RightTab.allCases) { t in
                    Button { model.tab = t } label: {
                        HStack(spacing: showLabels ? RightTabBarLayout.tabItemSpacing : 0) {
                            Image(systemName: t.icon).font(.system(size: 11 * s))
                            if showLabels {
                                Text(t.label)
                                    .font(InterfaceFont.swiftUIFont(size: 11 * s, weight: model.tab == t ? .semibold : .regular))
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        .foregroundStyle(model.tab == t ? Color.accentColor : Color(nsColor: Theme.secondaryTextColor))
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .overlay(alignment: .bottom) {
                            if model.tab == t { Rectangle().fill(Color.accentColor).frame(height: 2) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(t.label)
                    .accessibilityLabel(t.label)
                }
                Button { model.petSlotOn.toggle() } label: {
                    Image(systemName: "pawprint\(model.petSlotOn ? ".fill" : "")").font(.system(size: 10 * s))
                        .foregroundStyle(model.petSlotOn ? Color.accentColor : Color(nsColor: Theme.secondaryTextColor))
                        .frame(width: RightTabBarLayout.pawButtonWidth(uiScale: s))
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.petSlotOn ? L("收起最下面的桌寵空位") : L("留一塊桌寵空位在最下面"))
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .frame(height: 32 * s)
    }
}

// MARK: 共用小元件

struct RPProjectBar: View {
    @Environment(\.uiScale) private var s
    let project: (name: String, path: String)?
    var refresh: (() -> Void)?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "folder.fill").font(.system(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            if let project {
                Text(project.name).font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .semibold)).lineLimit(1)
                Text(RPData.abbreviate(project.path)).font(InterfaceFont.swiftUIFont(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).lineLimit(1).truncationMode(.head)
            } else {
                Text(L("沒有目前專案")).font(InterfaceFont.swiftUIFont(size: 11 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            }
            Spacer(minLength: 2)
            if let refresh {
                Button(action: refresh) { Image(systemName: "arrow.clockwise").font(.system(size: 10 * s)) }
                    .buttonStyle(.plain).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).help(L("重新整理"))
            }
        }
        .padding(.horizontal, 10).frame(height: 24 * s)
        .help(project?.path ?? "")
    }
}

/// 列的淡底色：滑鼠停著＝淡、剛單擊＝短暫加深（macOS 清單 hover 的感覺）
struct RPRowHighlight: View {
    let flash: Bool
    let hover: Bool
    var selected = false
    var body: some View {
        let a: Double = flash ? 0.2 : (selected ? 0.1 : (hover ? 0.07 : 0))
        return ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(a))
            // 單擊選取：紫色外框保持（跟版面上紫框那格同一個色）
            if selected { RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: Store.bundleAccent), lineWidth: 2) }
        }.padding(.horizontal, 4)
    }
}

struct RPSmallButton: View {
    @Environment(\.uiScale) private var s
    let title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(InterfaceFont.swiftUIFont(size: 10.5 * s)).lineLimit(1).fixedSize().padding(.horizontal, 6).padding(.vertical, 1.5)
                .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
    }
}

// MARK: 視窗

struct RPWindowsTab: View {
    @Environment(\.uiScale) private var s
    @ObservedObject var store: Store
    let workspace: Workspace
    @ObservedObject private var mem = MemoryMonitor.shared
    @ObservedObject private var ctx = ContextMonitor.shared
    @ObservedObject private var activity = SessionActivity.shared
    @ObservedObject private var ports = PortsMonitor.shared
    @ObservedObject private var colab = ColabMonitor.shared
    @ObservedObject private var stuck = CommanderStuck.shared
    @StateObject private var progress = RunningActivityProgressModel()
    @State private var colabOpen = false
    @State private var archivedOpen = false
    @State private var runOpen: Bool?
    @State private var portsOpen = false
    @State private var collapsedSections: Set<String> = []
    @State private var hoverRow: UUID?       // 滑鼠停在哪一列：整列淡底色
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @ObservedObject private var panelModel = RightPanelModel.shared
    @FocusState private var listFocused: Bool
    @State private var windowBox = WindowGrabber.Box()
    @State private var dividerDragStart: CGFloat?
    @State private var panelHeight: CGFloat = 0
    @State private var panelWidth: CGFloat = 0
    @State private var graphLayoutOpen = false
    private let tick = Timer.publish(every: 10, on: .main, in: .common).autoconnect()
    private let progressTick = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        let showGraph = panelModel.chatGraph && (store.currentSessionLayout?.groups != nil)
        let graphHeader = showGraph ? RPData.chatHeaderSummary(store) : nil
        let chats: RPChats? = showGraph ? nil : RPData.chats(store, workspace: workspace)
        let chatCount = graphHeader?.count ?? chats?.count ?? 0
        let isCommander = graphHeader?.isCommander ?? chats?.isCommander ?? false
        let sessionID = graphHeader?.sessionID ?? chats?.sessionID
        let effectiveWidth = panelWidth > 0 ? panelWidth : panelModel.width
        VStack(spacing: 0) {
            running
                .frame(height: upperRegionHeight, alignment: .top)
                .clipped()
            divider
            header(L("聊天室 (\(chatCount))"), trailing: isCommander ? AnyView(modeToggle(isCommander)) : nil)
            if isCommander && !panelModel.chatGraph && RightPanelLayout.showsColumnHeaders(panelWidth: effectiveWidth, uiScale: s) { columns }
            if showGraph {
                ChatGraphRepresentable(store: store, workspace: workspace,
                                       onSummon: { id in if let sid = sessionID { store.summonConversation(id, inSession: sid) } },
                                       onInfo: { openInfo($0) }, onLayoutRequested: { graphLayoutOpen = true })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topTrailing) {
                        Button { graphLayoutOpen = true } label: { Image(systemName: "gearshape") .frame(width: 26, height: 26) }
                            .buttonStyle(.plain).help(L("關聯圖版面"))
                            .padding(6)
                            .popover(isPresented: $graphLayoutOpen, arrowEdge: .top) {
                                GraphLayoutControls(store: store, sessionID: sessionID)
                            }
                    }
            } else if let chats {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !chats.isCommander {
                        Text(L("這一區沒有總指揮")).font(InterfaceFont.swiftUIFont(size: 11 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    ForEach(chats.sections) { sec in
                        let hidden = sec.ancestors.contains { collapsedSections.contains($0) }
                        let collapsed = sec.key.map { collapsedSections.contains($0) } ?? false
                        if !hidden {
                            if let name = sec.name {
                                Button {
                                    let k = sec.key ?? name
                                    if collapsedSections.contains(k) { collapsedSections.remove(k) } else { collapsedSections.insert(k) }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.system(size: 8 * s, weight: .semibold))
                                        Text(collapsed ? "\(name) (\(sec.rows.count + sec.total))" : name).font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold))
                                        Spacer()
                                    }
                                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.leading, 10 + CGFloat(sec.depth) * 10).padding(.trailing, 10).padding(.top, 5).padding(.bottom, 1).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            if !collapsed {
                                ForEach(sec.rows) { chatRow($0, session: chats.sessionID, indent: sec.name == nil ? 0 : CGFloat(sec.depth) * 10) }
                            }
                        }
                    }
                    if !chats.archived.isEmpty {
                        Button { archivedOpen.toggle() } label: {
                            HStack(spacing: 4) {
                                Image(systemName: archivedOpen ? "chevron.down" : "chevron.right").font(.system(size: 8 * s, weight: .semibold))
                                Text(L("已封存 (\(chats.archived.count))")).font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                                Spacer()
                            }
                            .foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if archivedOpen { ForEach(chats.archived) { chatRow($0, session: chats.sessionID, indent: 0).opacity(0.6) } }
                    }
                }
                .padding(.bottom, 6)
                // 右欄有焦點時按 i：打開選取那列的「聊天室資訊」
                .focusable()
                .focused($listFocused)
                .focusEffectDisabled()
            }
            }
            Divider()
            portsBar
        }
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { panelHeight = proxy.size.height; panelWidth = proxy.size.width }
                .onChange(of: proxy.size.height) { _, new in panelHeight = new }
                .onChange(of: proxy.size.width) { _, new in panelWidth = new }
        })
        .background(WindowGrabber(box: windowBox))
        .sheet(item: Binding(get: { panelModel.infoChat.map { InfoTarget(id: $0) } }, set: { if $0 == nil { panelModel.infoChat = nil } })) { t in
            ChatInfoForm(store: store, id: t.id) { panelModel.infoChat = nil; listFocused = true }
        }
        .onAppear { ports.refresh(force: true) }
        .onReceive(tick) { _ in if NSApp.isActive { ports.refresh() } }
    }

    // 按 i 的處理在 MainWindowController.installChatInfoKey（AppKit 監聽：焦點在右欄裡、不在輸入框時才收）
    private struct InfoTarget: Identifiable { let id: UUID }
    private func openInfo(_ id: UUID) {
        ChatInfoCard.shared.cancel()
        panelModel.selectedChat = id
        panelModel.infoChat = id
    }

    private var upperRegionHeight: CGFloat {
        let available = max(0, panelHeight - portsBarHeight)
        let minimumLower: CGFloat = 110
        let maximum = max(AppDefaults.rightPanelDividerMinimumHeight, min(AppDefaults.rightPanelDividerMaximumHeight, available - minimumLower - RightPanelLayout.dividerHitHeight - 48))
        return min(maximum, max(AppDefaults.rightPanelDividerMinimumHeight, panelModel.dividerHeight))
    }

    private var portsBarHeight: CGFloat { 26 * s }

    private var divider: some View {
        Rectangle().fill(Color(nsColor: Theme.separatorColor(for: NSApp.effectiveAppearance)))
            .overlay(Rectangle().fill(Color(nsColor: Theme.separatorColor(for: NSApp.effectiveAppearance))).frame(height: 1))
            .frame(height: RightPanelLayout.dividerHitHeight)
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    if dividerDragStart == nil { dividerDragStart = panelModel.dividerHeight }
                    let available = max(0, panelHeight - portsBarHeight)
                    let maximum = max(AppDefaults.rightPanelDividerMinimumHeight, min(AppDefaults.rightPanelDividerMaximumHeight, available - 110 - RightPanelLayout.dividerHitHeight - 48))
                    panelModel.dividerHeight = min(maximum, max(AppDefaults.rightPanelDividerMinimumHeight, (dividerDragStart ?? panelModel.dividerHeight) + value.translation.height))
                }
                .onEnded { _ in dividerDragStart = nil })
            .accessibilityIdentifier("rightPanelDivider")
    }

    /// 列表／關聯圖切換（記住選擇）
    private func modeToggle(_ on: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach([false, true], id: \.self) { g in
                Button { panelModel.chatGraph = g } label: {
                    Image(systemName: g ? "point.3.connected.trianglepath.dotted" : "list.bullet").font(.system(size: 10 * s))
                        .foregroundStyle(panelModel.chatGraph == g ? Color.accentColor : Color(nsColor: Theme.secondaryTextColor))
                        .frame(width: 20 * s, height: 16 * s)
                        .background(RoundedRectangle(cornerRadius: 4).fill(panelModel.chatGraph == g ? Color.accentColor.opacity(0.15) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(g ? L("關聯圖") : L("列表"))
            }
        }
        .frame(width: RightPanelLayout.toggleButtonsWidth * s, height: 16 * s, alignment: .trailing)
        .accessibilityIdentifier("rightPanelModeToggle")
    }

    private var columns: some View {
        HStack(spacing: RightPanelLayout.columnSpacing * s) {
            Text(L("記憶體")).lineLimit(1).frame(width: RightPanelLayout.memoryColumnWidth * s, alignment: .trailing).accessibilityIdentifier("rightPanelMemoryHeader")
            Text(L("上下文")).lineLimit(1).frame(width: RightPanelLayout.contextColumnWidth * s, alignment: .trailing).accessibilityIdentifier("rightPanelContextHeader")
        }
        .font(InterfaceFont.swiftUIFont(size: 9.5 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
        .padding(.trailing, RightPanelLayout.chatColumnTrailingInset)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func header(_ t: String, trailing: AnyView? = nil) -> some View {
        HStack(spacing: 0) {
            Text(t).font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            if trailing != nil { Spacer().frame(width: RightPanelLayout.toggleButtonsWidth * s) }
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
        .overlay(alignment: .trailing) { trailing?.padding(.trailing, 10) }
    }

    // 正在跑（沿用 ActivityBlock）：有任務才展開
    @ViewBuilder private var running: some View {
        let ids = RunningActivitySummary.visibleChatIDs(store)
        let aggregated = RunningActivitySummary.aggregatedEntries(store: store)
        let n = RunningActivitySummary.activeChatCount(ids, store: store) + aggregated.count
        let open = runOpen ?? (n > 0)
        VStack(alignment: .leading, spacing: 0) {
            Button { runOpen = !open } label: {
                HStack(spacing: 4) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8 * s, weight: .semibold))
                    Text(L("正在跑 (\(n))")).font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(n > 0 ? Color.green : Color(nsColor: Theme.secondaryTextColor))
                .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ScrollView(.vertical) { ActivityBlock(store: store, progress: progress, aggregated: aggregated).padding(.horizontal, 10).padding(.bottom, 4) }
                    .frame(maxHeight: .infinity, alignment: .top)
                    .onAppear { progress.refresh(RunningActivitySummary.ownEntries(store: store) + RunningActivitySummary.aggregatedEntries(store: store)) }
                    .onReceive(progressTick) { _ in
                        progress.refresh(RunningActivitySummary.ownEntries(store: store) + RunningActivitySummary.aggregatedEntries(store: store))
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func chatRow(_ r: RPChatRow, session: UUID?, indent: CGFloat = 0) -> some View {
        HStack(spacing: 5 * s) {
            Group {
                if r.state == .working { PulseDot(color: r.state.color, size: 7 * s) }
                else { Circle().fill(r.state.color).frame(width: 7 * s, height: 7 * s) }
            }.help(r.state.label)
            if r.chief { Image(systemName: "star.fill").font(.system(size: 8 * s)).foregroundStyle(.orange) }
            Text(r.title).font(InterfaceFont.swiftUIFont(size: 12 * s, weight: r.placed ? .medium : .regular)).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(r.placed ? Color.primary : Color(nsColor: Theme.secondaryTextColor))
            Spacer(minLength: 2)
            // 滑過去才出現的小 ⓘ：點了打開「聊天室資訊」
            if hoverRow == r.id || panelModel.selectedChat == r.id {
                Button { openInfo(r.id) } label: { Image(systemName: "info.circle").font(.system(size: 11 * s)) }
                    .buttonStyle(.plain).foregroundStyle(hoverRow == r.id ? Color.primary.opacity(0.7) : Color(nsColor: Theme.secondaryTextColor).opacity(0.5))
                    .help(L("聊天室資訊（選取後按 i）"))
            }
            Text(r.memory.map(RPData.shortBytes) ?? "—").frame(width: RightPanelLayout.memoryColumnWidth * s, alignment: .trailing)
                .help(L("記憶體"))
                .accessibilityIdentifier("rightPanelMemoryValue")
            Text(r.context.map(ContextMonitor.text) ?? "—").frame(width: RightPanelLayout.contextColumnWidth * s, alignment: .trailing)
                .help(L("上下文"))
                .accessibilityIdentifier("rightPanelContextValue")
        }
        .font(InterfaceFont.swiftUIFont(size: 10.5 * s)).monospacedDigit().foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
        .padding(.leading, 10 + indent).padding(.trailing, RightPanelLayout.chatColumnTrailingInset).padding(.vertical, 2)
        .frame(minHeight: 20 * s)
        // 不要「叫出來」按鈕；滑鼠移到那一列整列淡底色、單擊選取（紫框保持）、雙擊叫出來（右鍵選單裡還有「叫出來」）；
        // 停 1.5 秒浮出資訊卡
        .background(RPRowHighlight(flash: false, hover: hoverRow == r.id, selected: panelModel.selectedChat == r.id))
        .contentShape(Rectangle())
        .onHover { inside in
            hoverRow = inside ? r.id : (hoverRow == r.id ? nil : hoverRow)
            if inside { ChatInfoCard.shared.hoverBegan(r.id, store: store, workspace: workspace, window: windowBox.window) }
            else { ChatInfoCard.shared.hoverEnded(r.id) }
        }
        .onTapGesture(count: 2) { if let session { store.summonConversation(r.id, inSession: session) } }
        .simultaneousGesture(TapGesture().onEnded {
            panelModel.selectedChat = r.id
            listFocused = true
            ChatInfoCard.shared.cancel()
        })
        .help("\(r.title) · \(r.state.label)")
        // 右鍵：叫出來、移到別的組、封存（總指揮版面找不到）
        .contextMenu {
            Button(L("叫出來")) { if let session { store.summonConversation(r.id, inSession: session) } }
            Button(L("聊天室資訊…")) { openInfo(r.id) }
            Button(L("重新命名…")) { renameText = r.title; renamingID = r.id }
            if let c = store.conversation(r.id), !r.chief, let sess = store.currentSessionLayout, !store.areaNodes(sess).isEmpty {
                Menu(L("移到區…")) {
                    let nodes = store.areaNodes(sess)
                    if let root = store.areaRoot(sess) {
                        Button((store.areaID(of: c, in: nodes) == nil ? "✓ " : "") + L("（總指揮本身）")) { store.move(c.id, toGroup: root) }
                    }
                    ForEach(nodes, id: \.group.id) { n in
                        Button((store.groupOf(c) == n.group.id ? "✓ " : "") + String(repeating: "　", count: n.depth - 1) + n.group.name) { store.move(c.id, toGroup: n.group.id) }
                    }
                }
            }
            if let c = store.conversation(r.id), !store.groups.isEmpty {
                Menu(L("移到…")) {
                    ForEach(store.groupTree(), id: \.group.id) { t in
                        Button((store.groupOf(c) == t.group.id ? "✓ " : "") + String(repeating: "　", count: t.depth) + t.group.name) { store.move(c.id, toGroup: t.group.id) }
                    }
                }
                Button(store.isArchived(c) ? L("取消封存") : L("封存")) { store.setArchived(c.id, !store.isArchived(c)) }
            }
            if let c = store.conversation(r.id), Store.isChat(c) {
                Menu(L("MCP（下次啟動生效）")) {
                    ForEach(McpMode.allCases, id: \.self) { m in
                        Button((McpMode.from(c.mcp) == m ? "✓ " : "") + m.label) { store.setMcp(c.id, m) }
                    }
                }
            }
            if let c = store.conversation(r.id), !r.chief {
                Button((c.commanderMayRename == true ? "✓ " : "") + L("讓總指揮改名")) { store.setCommanderMayRename(c.id, c.commanderMayRename != true) }
            }
        }
        .alert(L("重新命名對話"), isPresented: Binding(get: { renamingID == r.id }, set: { if !$0 && renamingID == r.id { renamingID = nil } })) {
            TextField(L("名稱"), text: $renameText)
            Button(L("好")) { store.rename(r.id, to: renameText, byUser: true); renamingID = nil }
            Button(L("取消"), role: .cancel) { renamingID = nil }
        }
        .onAppear {
            if r.context == nil, let c = store.conversation(r.id) { ctx.load(c, path: store.workingDirectory(for: c)) }
        }
    }

    private var portsBar: some View {
        HStack {
            Button { portsOpen.toggle(); if portsOpen { ports.refresh(force: true) } } label: {
                HStack(spacing: 4) {
                    Image(systemName: "network").font(.system(size: 9.5 * s))
                    Text("Ports (\(ports.entries.count))").font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                }
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Capsule().fill(Color(nsColor: Theme.secondaryTextColor).opacity(0.16)))
                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            }
            .buttonStyle(.plain)
            .popover(isPresented: $portsOpen, arrowEdge: .top) { portsList }
            .help(L("監聽中的連接埠（lsof，10 秒更新一次）"))
            if !colab.machines.isEmpty {
                Button { colabOpen.toggle(); if colabOpen { colab.reload(force: true) } } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cloud").font(.system(size: 9.5 * s))
                        Text("Colab (\(colab.machines.count))").font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(Color.orange)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $colabOpen, arrowEdge: .top) { ColabPopover() }
                .help(L("開著的 Colab 機器（開著就會一直扣運算單元）"))
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
    }

    private var portsList: some View {
        VStack(alignment: .leading, spacing: 2) {
            if ports.entries.isEmpty {
                Text(L("沒有監聽中的連接埠")).font(InterfaceFont.swiftUIFont(size: 11)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(ports.entries) { e in
                        HStack(spacing: 8) {
                            Text(verbatim: ":\(e.port)").font(InterfaceFont.swiftUIFont(size: 11, design: .monospaced)).frame(width: 54, alignment: .leading)
                            Text(e.name).font(InterfaceFont.swiftUIFont(size: 11)).lineLimit(1)
                            if e.ours { Text("codenv").font(InterfaceFont.swiftUIFont(size: 9.5)).padding(.horizontal, 4).background(Capsule().fill(Color.accentColor.opacity(0.2))).foregroundStyle(Color.accentColor) }
                            Spacer(minLength: 8)
                            Text(verbatim: "pid \(e.pid)").font(InterfaceFont.swiftUIFont(size: 10)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                        }
                        .help(e.address)
                    }
                }
            }
            .frame(maxHeight: 240)
        }
        .padding(10).frame(minWidth: 260)
    }
}

// MARK: 檔案

struct RPFilesTab: View {
    @Environment(\.uiScale) private var s
    @ObservedObject var store: Store
    @ObservedObject var model: RightPanelModel
    @ObservedObject private var tree: FileTreeModel
    @ObservedObject private var search: FileSearchModel
    @State private var query = ""
    @State private var contentMode = false
    @State private var pending: DispatchWorkItem?

    init(store: Store, model: RightPanelModel) {
        self.store = store
        self.model = model
        tree = model.files
        search = model.search
    }

    var body: some View {
        VStack(spacing: 0) {
            RPProjectBar(project: store.rightPanelProject(), refresh: { tree.reload() })
            Divider().opacity(0.5)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").font(.system(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                TextField(contentMode ? L("搜尋檔案內容") : L("搜尋檔名"), text: $query)
                    .textFieldStyle(.plain).font(InterfaceFont.swiftUIFont(size: 11.5 * s))
                    .onSubmit { run(now: true) }
                if search.running { ProgressView().controlSize(.mini) }
                else if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 10 * s)) }.buttonStyle(.plain).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)) }
                Picker("", selection: $contentMode) {
                    Text(L("檔名")).tag(false)
                    Text(L("內容")).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.mini).frame(width: 84 * s)
            }
            .padding(.horizontal, 10).frame(height: 26 * s)
            Divider().opacity(0.5)
            if query.trimmingCharacters(in: .whitespaces).isEmpty { treeList } else { results }
        }
        .onChange(of: query) { _, _ in run(now: false) }
        .onChange(of: contentMode) { _, _ in run(now: true) }
    }

    private func run(now: Bool) {
        pending?.cancel()
        let w = DispatchWorkItem { search.search(query, content: contentMode, root: model.projectPath) }
        pending = w
        if now { w.perform() } else { DispatchQueue.main.asyncAfter(deadline: .now() + (contentMode ? 0.6 : 0.25), execute: w) }
    }

    private var treeList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if tree.rows.isEmpty {
                    Text(model.projectPath == nil ? L("沒有目前專案") : L("這個資料夾是空的")).font(InterfaceFont.swiftUIFont(size: 11 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(10)
                }
                ForEach(tree.rows) { n in
                    HStack(spacing: 4) {
                        Spacer().frame(width: CGFloat(n.depth) * 11 * s)
                        Image(systemName: n.isDir ? (tree.isExpanded(n) ? "chevron.down" : "chevron.right") : "doc")
                            .font(.system(size: 8.5 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).frame(width: 10 * s)
                        Text(n.name).font(InterfaceFont.swiftUIFont(size: 11.5 * s)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).frame(height: 20 * s)
                    .contentShape(Rectangle())
                    .onTapGesture { if n.isDir { tree.toggle(n) } else { NSWorkspace.shared.open(URL(fileURLWithPath: n.path)) } }
                    .contextMenu {
                        Button(L("在 Finder 顯示")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: n.path)]) }
                        if !n.isDir { Button(L("打開")) { NSWorkspace.shared.open(URL(fileURLWithPath: n.path)) } }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var results: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !search.note.isEmpty { Text(search.note).font(InterfaceFont.swiftUIFont(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.horizontal, 10).padding(.top, 4) }
                if search.hits.isEmpty && !search.running {
                    Text(L("沒有符合的")).font(InterfaceFont.swiftUIFont(size: 11 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(10)
                }
                ForEach(search.hits) { h in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 4) {
                            Text((h.rel as NSString).lastPathComponent).font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .medium)).lineLimit(1)
                            if let l = h.line { Text(verbatim: ":\(l)").font(InterfaceFont.swiftUIFont(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)) }
                            Text((h.rel as NSString).deletingLastPathComponent).font(InterfaceFont.swiftUIFont(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).lineLimit(1).truncationMode(.head)
                            Spacer(minLength: 0)
                        }
                        if let t = h.text { Text(t).font(InterfaceFont.swiftUIFont(size: 10.5 * s, design: .monospaced)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).lineLimit(1).truncationMode(.tail) }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 2.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: h.path)) }
                    .contextMenu { Button(L("在 Finder 顯示")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: h.path)]) } }
                    .help(h.rel)
                }
            }
        }
    }
}

// MARK: Git

struct RPGitTab: View {
    @Environment(\.uiScale) private var s
    @ObservedObject var store: Store
    @ObservedObject var model: RightPanelModel
    @ObservedObject private var git: GitPanelModel
    @State private var wtOpen: Bool?
    private let tick = Timer.publish(every: 8, on: .main, in: .common).autoconnect()

    init(store: Store, model: RightPanelModel) {
        self.store = store
        self.model = model
        git = model.git
    }

    var body: some View {
        let displayProject: (name: String, path: String)? = {
            guard let path = git.focusedRelatedRepoPath else { return store.rightPanelProject() }
            return (URL(fileURLWithPath: path).lastPathComponent, path)
        }()
        VStack(spacing: 0) {
            RPProjectBar(project: displayProject, refresh: { git.refresh() })
            Divider().opacity(0.5)
            if git.isRelatedOverview {
                relatedOverview
            } else if model.projectPath == nil {
                hint(L("沒有目前專案"))
            } else if git.isRepo == false {
                hint(L("這個資料夾不是 git 專案"))
            } else if git.isRepo == nil {
                hint(L("讀取中…"))
            } else {
                if git.focusedRelatedRepoPath != nil { relatedBackLine }
                branchLine
                worktrees
                changeList
                if git.selected != nil { Divider(); diffView }
            }
            Spacer(minLength: 0)
        }
        .onAppear { git.refresh() }
        .onReceive(tick) { _ in if NSApp.isActive { git.refresh() } }
    }

    private func hint(_ t: String) -> some View {
        Text(t).font(InterfaceFont.swiftUIFont(size: 11 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).frame(maxWidth: .infinity).padding(.top, 16)
    }

    private var relatedOverview: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(L("相關的 repo")).font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .semibold))
                Spacer(minLength: 0)
                Button(action: addRelatedRepo) {
                    Image(systemName: "plus").font(.system(size: 10 * s, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help(L("加入額外 repo 資料夾"))
                Menu {
                    if store.relatedGitRepos.isEmpty {
                        Text(L("沒有額外 repo"))
                    } else {
                        ForEach(store.relatedGitRepos, id: \.self) { path in
                            Button(L("移除 \(URL(fileURLWithPath: path).lastPathComponent)")) {
                                store.removeRelatedGitRepo(path: path)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 11 * s))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(L("管理額外 repo"))
                if git.loading { ProgressView().controlSize(.mini) }
            }
            .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            .padding(.horizontal, 10).frame(height: 25 * s)

            if git.relatedRepos.isEmpty {
                hint(git.loading ? L("讀取相關 repo…") : L("沒有找到相關 repo"))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(git.relatedRepos) { repo in relatedRepoRow(repo) }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private func relatedRepoRow(_ repo: GitPanelModel.RelatedRepo) -> some View {
        Button { git.showRelatedRepo(repo.path) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(repo.rowText)
                    .font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(repo.worktreeHeaderText)
                    .font(InterfaceFont.swiftUIFont(size: 9.5 * s, weight: .semibold))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                ForEach(repo.worktrees) { tree in
                    HStack(spacing: 4) {
                        Image(systemName: tree.isCurrent ? "circle.fill" : "circle")
                            .font(.system(size: 5 * s))
                            .foregroundStyle(tree.isCurrent ? Color.green : Color(nsColor: Theme.secondaryTextColor))
                        Text(repo.worktreeRowText(tree))
                            .font(InterfaceFont.swiftUIFont(size: 9 * s))
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: Theme.secondaryTextColor).opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            ForEach(repo.extraPaths, id: \.self) { path in
                Button(L("從相關 repo 移除 \(URL(fileURLWithPath: path).lastPathComponent)")) {
                    store.removeRelatedGitRepo(path: path)
                }
            }
        }
        .help(repo.path)
        .accessibilityIdentifier("git-related-repo-\(repo.id)")
    }

    private var relatedBackLine: some View {
        HStack {
            Button { git.showRelatedRepo(nil) } label: {
                Label {
                    Text(L("相關 repo")).font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold))
                } icon: {
                    Image(systemName: "chevron.left").font(.system(size: 10.5 * s, weight: .semibold))
                }
            }
            .buttonStyle(.plain)
            Spacer()
            if git.loading { ProgressView().controlSize(.mini) }
        }
        .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
        .padding(.horizontal, 10).frame(height: 22 * s)
    }

    private func addRelatedRepo() {
        let panel = NSOpenPanel()
        panel.title = L("加入額外 repo")
        panel.prompt = L("加入")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let path = panel.url?.path else { return }
            DispatchQueue.main.async {
                store.addRelatedGitRepo(path: path)
            }
        }
    }

    private var branchLine: some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            Text(git.branch).font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Text(git.changes.isEmpty ? L("乾淨") : L("\(git.changes.count) 項變更")).font(InterfaceFont.swiftUIFont(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            Spacer()
            if git.loading { ProgressView().controlSize(.mini) }
        }
        .padding(.horizontal, 10).frame(height: 22 * s)
    }

    @ViewBuilder private var worktrees: some View {
        let open = wtOpen ?? (git.worktrees.count > 1)
        VStack(alignment: .leading, spacing: 0) {
            Button { wtOpen = !open } label: {
                HStack(spacing: 4) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8 * s, weight: .semibold))
                    Text("Worktree (\(git.worktrees.count))").font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.horizontal, 10).frame(height: 20 * s).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ForEach(git.worktrees) { t in
                    HStack(spacing: 5) {
                        Image(systemName: t.isCurrent ? "circle.fill" : "circle").font(.system(size: 6 * s)).foregroundStyle(t.isCurrent ? Color.green : Color(nsColor: Theme.secondaryTextColor))
                        Text(t.branch).font(InterfaceFont.swiftUIFont(size: 11 * s, weight: t.isCurrent ? .semibold : .regular)).lineLimit(1)
                        Text(RPData.abbreviate(t.path)).font(InterfaceFont.swiftUIFont(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 18).frame(height: 18 * s)
                    .contentShape(Rectangle())
                    .onTapGesture { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: t.path)]) }
                    .help(t.path)
                }
            }
        }
    }

    private var changeList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                section(L("已暫存"), .staged)
                section(L("未暫存"), .unstaged)
                section(L("未追蹤"), .untracked)
            }
        }
        .frame(maxHeight: git.selected == nil ? .infinity : 150 * s)
    }

    @ViewBuilder private func section(_ title: String, _ kind: GitPanelModel.Kind) -> some View {
        let items = git.changes.filter { $0.kind == kind }
        if !items.isEmpty {
            Text("\(title) (\(items.count))").font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                .padding(.horizontal, 10).padding(.top, 5).padding(.bottom, 1)
            ForEach(items) { c in
                HStack(spacing: 6) {
                    Text(c.code).font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .bold, design: .monospaced)).foregroundStyle(color(c.code)).frame(width: 10 * s)
                    Text((c.path as NSString).lastPathComponent).font(InterfaceFont.swiftUIFont(size: 11.5 * s)).lineLimit(1)
                    Text((c.path as NSString).deletingLastPathComponent).font(InterfaceFont.swiftUIFont(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10).frame(height: 19 * s)
                .background(git.selected?.id == c.id ? Color.accentColor.opacity(0.15) : .clear)
                .contentShape(Rectangle())
                .onTapGesture { git.select(c) }
                .help(c.path)
            }
        }
    }

    private func color(_ code: String) -> Color {
        switch code {
        case "A", "?": return .green
        case "D": return .red
        case "R", "C": return .purple
        default: return .orange
        }
    }

    private var diffView: some View {
        let lines = Array(git.diff.split(separator: "\n", omittingEmptySubsequences: false).prefix(3000))
        return VStack(spacing: 0) {
            HStack {
                Text(git.selected?.path ?? "").font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold)).lineLimit(1).truncationMode(.head)
                Spacer()
                Button { git.selected = nil } label: { Image(systemName: "xmark").font(.system(size: 9 * s)) }.buttonStyle(.plain).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            }
            .padding(.horizontal, 10).frame(height: 20 * s)
            if !git.diffNote.isEmpty { Text(git.diffNote).font(InterfaceFont.swiftUIFont(size: 10.5 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.horizontal, 10).padding(.top, 4) }
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                        let t = String(l)
                        Text(t.isEmpty ? " " : t).font(InterfaceFont.swiftUIFont(size: 10.5 * s, design: .monospaced)).fixedSize()
                            .foregroundStyle(lineColor(t))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(lineBackground(t))
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func lineColor(_ t: String) -> Color {
        if t.hasPrefix("+++") || t.hasPrefix("---") { return .secondary }
        if t.hasPrefix("+") { return Color(nsColor: .systemGreen) }
        if t.hasPrefix("-") { return Color(nsColor: .systemRed) }
        if t.hasPrefix("@@") { return Color(nsColor: .systemCyan) }
        if t.hasPrefix("diff ") || t.hasPrefix("index ") { return .secondary }
        return .primary
    }

    private func lineBackground(_ t: String) -> Color {
        if t.hasPrefix("+++") || t.hasPrefix("---") { return .clear }
        if t.hasPrefix("+") { return Color.green.opacity(0.10) }
        if t.hasPrefix("-") { return Color.red.opacity(0.10) }
        return .clear
    }
}

// MARK: 歷史

struct RPHistoryTab: View {
    @Environment(\.uiScale) private var s
    @ObservedObject var store: Store
    @ObservedObject var model: RightPanelModel
    @ObservedObject private var history: HistorySearchModel
    @State private var query = ""
    @State private var hoverHit: UUID?
    @State private var flashHit: UUID?

    init(store: Store, model: RightPanelModel) {
        self.store = store
        self.model = model
        history = model.history
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").font(.system(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                TextField(L("搜尋這個總指揮的所有對話"), text: $query).textFieldStyle(.plain).font(InterfaceFont.swiftUIFont(size: 11.5 * s))
                    .onSubmit { start() }
                if history.running {
                    Button(L("取消")) { history.stop() }.buttonStyle(.plain).font(InterfaceFont.swiftUIFont(size: 10.5 * s)).foregroundStyle(Color.accentColor)
                } else {
                    RPSmallButton(title: L("搜尋")) { start() }
                }
            }
            .padding(.horizontal, 10).frame(height: 28 * s)
            Divider().opacity(0.5)
            HStack(spacing: 5) {
                if history.running { ProgressView().controlSize(.mini) }
                Text(status).font(InterfaceFont.swiftUIFont(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                Spacer()
            }
            .padding(.horizontal, 10).frame(height: 18 * s)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(history.hits) { h in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text(h.title).font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .semibold)).lineLimit(1)
                                Spacer(minLength: 2)
                            }
                            Text("\(h.role == "user" ? "› " : "‹ ")\(h.snippet)").font(InterfaceFont.swiftUIFont(size: 10.5 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).lineLimit(2)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(RPRowHighlight(flash: flashHit == h.id, hover: hoverHit == h.id))
                        .contentShape(Rectangle())
                        .onHover { inside in hoverHit = inside ? h.id : (hoverHit == h.id ? nil : hoverHit) }
                        .onTapGesture(count: 2) { summon(h.conversation) }
                        .simultaneousGesture(TapGesture().onEnded {
                            withAnimation(.easeOut(duration: 0.08)) { flashHit = h.id }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { withAnimation(.easeOut(duration: 0.15)) { if flashHit == h.id { flashHit = nil } } }
                        })
                        Divider().opacity(0.3)
                    }
                }
            }
        }
    }

    private var status: String {
        if history.total == 0 && !history.running { return query.isEmpty ? L("輸入關鍵字，Enter 搜尋") : "" }
        if history.running && history.usingIndex { return L("搜尋中…第一次要建索引（約一分鐘，在背景跑）") }
        let n = history.hits.count
        let head = history.indexed ? L("找到 \(n) 筆 · 全文索引 \(history.total) 個聊天室") : L("找到 \(n) 筆 · 已看 \(history.scanned)/\(history.total) 個聊天室")
        return head + (n >= HistorySearchModel.limit ? L("（只列前 200 筆）") : "")
    }

    private func start() { history.search(query, targets: RPData.historyTargets(store), convs: RPData.historyConvs(store)) }

    private func summon(_ id: UUID) {
        if let sid = store.currentSessionLayout?.id { store.summonConversation(id, inSession: sid) }
    }
}

// MARK: 測試：--dump-right

extension RightPanelModel {
    func dump(store: Store, workspace: Workspace) -> [String: Any] {
        let chats = RPData.chats(store, workspace: workspace)
        func chat(_ r: RPChatRow) -> [String: Any] {
            ["title": r.title, "state": r.state.rawValue, "memory": r.memory.map { Int($0) } ?? NSNull(), "context": r.context ?? NSNull(),
             "placed": r.placed, "chief": r.chief]
        }
        var o: [String: Any] = [
            "tab": tab.rawValue, "panelOn": PetSlot.enabled, "petSlot": petSlotOn,
            "project": store.rightPanelProject().map { ["name": $0.name, "path": $0.path] } ?? NSNull(),
            "session": store.currentSessionLayout?.name ?? NSNull(),
        ]
        switch tab {
        case .windows:
            o["windows"] = RPData.windows(store).map { ["title": $0.title, "subtitle": $0.subtitle, "status": $0.status] }
            o["chats"] = chats.sections.map { ["group": $0.name ?? NSNull(), "depth": $0.depth, "rows": $0.rows.map(chat)] as [String: Any] }
            o["chatMode"] = RightPanelModel.shared.chatGraph ? "graph" : "list"
            o["archived"] = chats.archived.map(chat)
            o["ports"] = PortsMonitor.shared.entries.map { ["port": $0.port, "name": $0.name, "pid": Int($0.pid), "ours": $0.ours] as [String: Any] }
        case .files:
            o["tree"] = files.rows.prefix(80).map { String(repeating: "  ", count: $0.depth) + ($0.isDir ? "▸ " : "") + $0.name }
            o["searchHits"] = search.hits.prefix(40).map { "\($0.rel)\($0.line.map { ":\($0)" } ?? "") \($0.text ?? "")" }
            o["searchNote"] = search.note
        case .git:
            o["isRepo"] = git.isRepo.map { $0 as Any } ?? NSNull()
            o["branch"] = git.branch
            o["changes"] = git.changes.map { "\($0.kind.rawValue) \($0.code) \($0.path)" }
            o["worktrees"] = git.worktrees.map { "\($0.branch) \($0.path)\($0.isCurrent ? " *" : "")" }
            o["selected"] = git.selected?.path ?? NSNull()
            o["diffLines"] = git.diff.split(separator: "\n", omittingEmptySubsequences: false).count
        case .history:
            o["hits"] = history.hits.prefix(40).map { "\($0.title) [\($0.role)] \($0.snippet)" }
            o["scanned"] = history.scanned; o["total"] = history.total; o["indexed"] = history.indexed
        case .board:
            o["boardTab"] = CollabBoardModel.shared.tab
            o["goals"] = CollabBoardModel.shared.goals.count
        }
        return o
    }
}
