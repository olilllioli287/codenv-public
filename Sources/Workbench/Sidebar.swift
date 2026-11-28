import SwiftUI

// 左側欄，照 Codex 的樣子：最左邊一條圖示列；旁邊是標題、新對話、專案（資料夾底下列對話）、最近項目

struct SidebarActions {
    var newConversation: () -> Void
    var addProject: () -> Void
    var openSettings: () -> Void
    var deleteConversation: (UUID) -> Void
    var removeProject: (UUID) -> Void
    var switchMode: (UUID, Bool) -> Void
    var compact: (UUID) -> Void
    var handoff: (UUID) -> Void = { _ in }
    var toggleSidebar: () -> Void = {}
    /// 程式碼學習專區的「新的練習」：選資料夾、在這一組開新聊天室
    var newCodeLab: () -> Void = {}
    var newBrowser: () -> Void = {}
    /// 對話右鍵「換工作資料夾…」（MoveFolder.swift）
    var changeFolder: (UUID) -> Void = { _ in }
    var about: (UUID) -> Void = { _ in }
    /// 最左邊的「協作」圖示：開關右邊的協作看板（CollabBoard.swift）
    var toggleCollab: () -> Void = {}
    /// 對話右鍵「排程…」（Schedule.swift）
    var schedule: (UUID) -> Void = { _ in }
    /// 右鍵「在沙盒裡跑（nono）」開關
    var toggleSandbox: (UUID) -> Void = { _ in }
    /// 私人版「回報 codenv 問題進看板」（BugReport.swift）
    var reportBug: () -> Void = {}
}

struct SidebarView: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var store: Store
    @ObservedObject private var prefs = Prefs.shared
    let workspace: Workspace
    let actions: SidebarActions
    @ObservedObject private var activity = SessionActivity.shared
    @ObservedObject private var schedules = ScheduleStore.shared
    @ObservedObject private var update = UpdateCheck.shared
    @State private var renaming: Conversation?
    @State private var renameText = ""
    @State private var renamingGroup: ConvGroup?
    @State private var addingGroup = false
    @State private var addingParent: UUID?      // 新增子組：加在哪一組底下（nil＝最上層）
    @State private var topTargeted = false      // 把組拖到「分類」標題上＝移到最上層
    @State private var groupRenameText = ""
    /// 上面那顆封存按鈕：開著才在各組最下面列出封存的對話（記在 appDefaults）
    @State private var showArchived = appDefaults.bool(forKey: "sidebarShowArchived")
    @State private var dropGroup: UUID?     // 正被拖到上面的那一組（標題亮起來）
    /// 右鍵「掛網頁…」：要掛在哪段聊天室、網址
    @State private var addingWebFor: UUID?
    @State private var webURLText = ""
    @State private var renamingCommander: SessionLayout?
    @State private var creatingCommander = false
    @State private var deletingCommander: SessionLayout?
    @State private var commanderRenameText = ""
    /// 最左邊圖示列選的是哪一區：home＝首頁（各組）、codelab＝程式碼學習專區
    /// （跟著 store.area：兩區各有自己的 Session／Window，換區由 Store.switchArea 做）
    private var mode: String { store.area }

    var body: some View {
        HStack(spacing: 0) {
            IconRail(mode: Binding(get: { store.area }, set: { store.switchArea($0) }), openSettings: actions.openSettings, toggleCollab: actions.toggleCollab, reportBug: actions.reportBug)
            Divider().opacity(0.4)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    // 兩區標題同一種寫法：短英文、同字級（codelab＝程式碼學習專區；組名本身照舊是「程式碼學習專區」）
                    Text(mode == "codelab" ? "codelab" : "codenv").font(InterfaceFont.swiftUIFont(size: 20 * s, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.7)
                    Spacer()
                    if mode != "codelab" {
                        UnattendedModePill()
                    }
                    // 收起側欄的按鈕拿掉了：只靠 F3（或選單的 ⌃ ⌘ S）
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)

                if let r = update.available {
                    Button(action: { update.showPopup(r) }) {
                        Label {
                            Text(L("有新版 \(r.version)")).font(InterfaceFont.swiftUIFont(size: 12 * s))
                        } icon: {
                            Image(systemName: "arrow.down.circle.fill").font(.system(size: 12 * s))
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 16).padding(.bottom, 8)
                    .help(L("看這版的說明、下載或略過"))
                }

                if mode == "codelab" {
                    SidebarButton(icon: "chevron.left.forwardslash.chevron.right", title: L("新的練習"), action: actions.newCodeLab)
                        .padding(.horizontal, 8)
                        .help(L("開一個新的練習聊天室（程式放 \(Edition.display(Edition.practiceFolder))）：左邊 AI、右邊寫程式和執行"))
                    codeLabList
                } else if prefs.sidebarMode == "commander" {
                    commanderList
                } else {
                SidebarButton(icon: "square.and.pencil", title: L("新對話"), action: actions.newConversation)
                    .padding(.horizontal, 8)
                    .help(L("新對話（⌘ N）"))

                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        sectionHeader(store.groups.isEmpty ? L("專案") : L("分類"), trailing: AnyView(HStack(spacing: 10) {
                            if !store.groups.isEmpty {
                                let folded = store.allGroupsCollapsed
                                Button(action: { store.setAllGroups(expanded: folded) }) {
                                    Image(systemName: folded ? "chevron.down.2" : "chevron.up.2")
                                }
                                .buttonStyle(.plain).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                                .help(folded ? L("全部展開") : L("全部收起（也可以 ⌥ 點任一組的名字）"))
                            }
                            Button(action: { showArchived.toggle(); appDefaults.set(showArchived, forKey: "sidebarShowArchived") }) {
                                Image(systemName: showArchived ? "archivebox.fill" : "archivebox")
                            }
                            .buttonStyle(.plain).foregroundStyle(showArchived ? Color.accentColor : Color(nsColor: Theme.secondaryTextColor))
                            .help(showArchived ? L("收起封存的對話") : L("顯示封存的對話（一個禮拜沒碰的，灰字列在各組最下面）"))
                            Button(action: { NSApp.sendAction(#selector(AppDelegate.showOrganizer), to: nil, from: nil) }) { Image(systemName: "list.bullet.rectangle") }
                                .buttonStyle(.plain).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).help(L("整理對話（⌘ ⇧ L）：一張表看全部，多選一次改組、封存、刪除"))
                            Button(action: { NSApp.sendAction(#selector(AppDelegate.showImporter), to: nil, from: nil) }) { Image(systemName: "square.and.arrow.down") }
                                .buttonStyle(.plain).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).help(L("從 Claude Code 匯入對話（⌘ ⇧ I）：在 iTerm／tmux 開過的"))
                            Button(action: actions.addProject) { Image(systemName: "plus") }
                                .buttonStyle(.plain).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).help(L("新增專案（選一個資料夾）"))
                        }))
                        .background(RoundedRectangle(cornerRadius: 7).fill(topTargeted ? Color.accentColor.opacity(0.25) : .clear))
                        .onDrop(of: [.text], isTargeted: $topTargeted) { items in
                            // 把組拖到「分類」這一行＝移到最上層
                            Self.loadGroupDrop(items) { id in store.setGroupParent(id, to: nil) }
                        }
                        if store.projects.isEmpty {
                            Text(L("按 ＋ 選一個資料夾當專案")).font(.callout).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.horizontal, 16).padding(.vertical, 4)
                        }
                        // 程式碼學習專區不算（它放在最左邊的圖示列）：除了它之外沒有別的組時，首頁照樣直接列專案；
                        // 不然只建了學習專區的人，首頁會整個空掉（專案和對話都看不到）
                        let labID = store.groups.first(where: { $0.name == Store.codeLabGroupName })?.id
                        if store.groups.allSatisfy({ $0.id == labID }) {
                            ForEach(store.projects.filter { $0.groupID == nil || $0.groupID != labID }) { p in projectBlock(p) }
                        } else {
                            // 程式碼學習專區放在最左邊的圖示列，首頁不列
                            ForEach(store.topGroups.filter { $0.name != Store.codeLabGroupName }) { g in groupBlock(g, depth: 0) }
                        }

                        let recent = store.recent.filter { prefs.webFeaturesEnabled || !$0.isBrowser }
                        if !recent.isEmpty {
                            sectionHeader(L("最近項目")).padding(.top, 14)
                            ForEach(recent) { c in
                                ConversationRow(title: c.title, selected: store.selected == c.id, indent: false,
                                                status: store.status[c.id], unread: store.unread.contains(c.id), scheduled: schedules.has(c.id), interruptedAt: c.interruptedAt) { store.open(c.id) }
                                    .onDrag { Self.dragItem(c.id) }
                                    .contextMenu { conversationMenu(c) }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 16)
                }
                }
                // 最下面固定一塊全機活動摘要：兩區、兩種清單模式都在
                SidebarFooter(store: store)
            }
        }
        .frame(minWidth: 250)
        .background(Color(nsColor: colorScheme == .dark ? .controlBackgroundColor : Theme.lightPanelBackground))
        // 打開的聊天室在哪一區，側欄就切到哪一區：改由 Store 做（目前的 Session 屬於哪區就是哪區，followSessionArea），
        // 不看選到的對話在哪一組——不然 codelab 那套裡擺了首頁的對話，點它會整套跳走
        .alert(addingGroup ? (addingParent.map { L("新增子組（在「\(store.groupPath($0))」底下）") } ?? L("新增一組")) : L("重新命名這一組"), isPresented: Binding(get: { renamingGroup != nil || addingGroup }, set: { if !$0 { renamingGroup = nil; addingGroup = false } })) {
            TextField(L("名稱"), text: $groupRenameText)
            Button(L("好")) {
                if addingGroup { if !groupRenameText.trimmingCharacters(in: .whitespaces).isEmpty { store.addGroup(named: groupRenameText, parent: addingParent) } }
                else if let g = renamingGroup { store.renameGroup(g.id, to: groupRenameText) }
                renamingGroup = nil; addingGroup = false
            }
            Button(L("取消"), role: .cancel) { renamingGroup = nil; addingGroup = false }
        }
        .alert(L("掛一個網頁"), isPresented: Binding(get: { addingWebFor != nil }, set: { if !$0 { addingWebFor = nil } })) {
            TextField(L("網址（https://…）"), text: $webURLText)
            Button(L("掛上去")) {
                var u = webURLText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !u.isEmpty, !u.contains("://") { u = "https://" + u }
                if let c = addingWebFor, !u.isEmpty, let g = store.addGadget(GadgetKind.of(u), url: u, to: c) { store.openGadget(g.id) }
                addingWebFor = nil
            }
            Button(L("取消"), role: .cancel) { addingWebFor = nil }
        }
        .alert(L("重新命名對話"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L("名稱"), text: $renameText)
            Button(L("好")) { if let r = renaming { store.rename(r.id, to: renameText, byUser: true) }; renaming = nil }
            Button(L("取消"), role: .cancel) { renaming = nil }
        }
        .sheet(isPresented: $creatingCommander) { CommanderCreateForm(store: store) }
        .alert(L("刪除總指揮"), isPresented: Binding(get: { deletingCommander != nil }, set: { if !$0 { deletingCommander = nil } })) {
            Button(L("刪除總指揮"), role: .destructive) {
                if let d = deletingCommander { store.deleteCommander(d.id) }
                deletingCommander = nil
            }
            Button(L("取消"), role: .cancel) { deletingCommander = nil }
        } message: {
            Text(L("只會移除「\(deletingCommander?.name ?? "")」這個總指揮。底下的聊天室和分組都不會刪，切回原本的樹狀清單照樣看得到；它涵蓋的分組之後歸到「\(store.commanderFallbackName(excluding: deletingCommander?.id))」總指揮。"))
        }
        .alert(L("重新命名總指揮"), isPresented: Binding(get: { renamingCommander != nil }, set: { if !$0 { renamingCommander = nil } })) {
            TextField(L("名稱"), text: $commanderRenameText)
            Button(L("好")) {
                if let session = renamingCommander { store.renameSession(session.id, to: commanderRenameText) }
                renamingCommander = nil
            }
            Button(L("取消"), role: .cancel) { renamingCommander = nil }
        }
    }

    /// 首頁總指揮是 Session，點選時只切版面；讀程序狀態絕不呼叫 pane(for:)。
    private var commanderList: some View {
        // ChatSession 的程序存活狀態不一定伴隨 Store.status 改變，定期只讀已存在的 Pane。
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    sectionHeader(L("總指揮"), trailing: AnyView(
                        Button(action: { creatingCommander = true }) { Image(systemName: "plus") }
                            .buttonStyle(.plain).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                            .help(L("新增總指揮"))
                            .accessibilityIdentifier("commander-add")))
                    let commanders = store.sessions.filter { $0.area == nil && $0.groups != nil }
                    if commanders.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L("尚未建立總指揮")).font(InterfaceFont.swiftUIFont(size: 12 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                            Text(L("總指揮管一批分組，左欄列出底下的聊天室，並有一個總指揮聊天室負責派工。")).font(InterfaceFont.swiftUIFont(size: 11 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                            Button(L("新增總指揮")) { creatingCommander = true }
                                .accessibilityIdentifier("commander-add-empty")
                            Text(L("想用原本的樹狀清單：設定 → 外觀 → 左欄。")).font(InterfaceFont.swiftUIFont(size: 11 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                        }.padding(12)
                    }
                    let topGroups = store.topGroups.filter { $0.name != Store.codeLabGroupName }
                    let activeIDs = activity.activeIDs
                    ForEach(commanders) { session in
                        let covered = store.conversations(inCommander: session)
                        let chiefInterrupted = session.chief.flatMap { store.conversation($0) }.map { !store.isArchived($0) && $0.interruptedAt != nil } ?? false
                        let interrupted = chiefInterrupted || InterruptedIndicatorPresentation.aggregate(covered, archived: store.isArchived)
                        CommanderRow(name: session.name,
                                     chief: session.chief.flatMap { store.conversation($0)?.title } ?? L("尚未指定總指揮聊天室"),
                                     count: covered.count, running: commanderIsRunning(covered, activeIDs: activeIDs), working: covered.contains { store.status[$0.id] == .working }, interrupted: interrupted, nameColor: session.nameColor, probeSessionID: session.id, selected: store.currentSession == session.id) {
                            store.scope = nil
                            store.selectSession(session.id)
                            if let shown = store.selected { store.clearInterrupted(shown) }
                        }
                        .onDrag { Self.commanderDragItem(session.id) }
                        .modifier(CommanderReorderDrop(target: session.id, store: store))
                        .help(L("涵蓋 \(covered.count) 段聊天室（含子組與封存）"))
                        .contextMenu { commanderMenu(session, covered: covered, topGroups: topGroups) }
                    }
                    let others = store.sessions.filter { $0.area == nil && $0.groups == nil }
                    if !others.isEmpty {
                        sectionHeader(L("其他版面")).padding(.top, 8)
                        ForEach(others) { session in
                            CommanderRow(name: session.name, nameColor: session.nameColor, probeSessionID: session.id, selected: store.currentSession == session.id) {
                                store.scope = nil
                                store.selectSession(session.id)
                                if let shown = store.selected { store.clearInterrupted(shown) }
                            }
                            .contextMenu { otherLayoutMenu(session) }
                        }
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 10)
            }
        }
    }

    static let commanderDragPrefix = "codenv-commander:"
    private static func commanderDragItem(_ id: UUID) -> NSItemProvider {
        CommanderReorderDrop.dragging = (id, Date())
        ReorderDrop.dragging = nil
        GroupDrop.dragging = nil
        NotificationCenter.default.post(name: DropOverlay.began, object: nil)
        return NSItemProvider(object: (commanderDragPrefix + id.uuidString) as NSString)
    }

    private func commanderIsRunning(_ covered: [Conversation], activeIDs: Set<UUID>) -> Bool {
        covered.contains { c in
            if let pane = workspace.panes[c.id] as? ChatPane, pane.session.isRunning { return true }
            if let pane = workspace.panes[c.id] as? TerminalPane, pane.hasRunningProcess { return true }
            return activeIDs.contains(c.id)
        }
    }

    @ViewBuilder
    private func commanderMenu(_ session: SessionLayout, covered: [Conversation], topGroups: [ConvGroup]) -> some View {
        Button(L("改名")) { renamingCommander = session; commanderRenameText = session.name }
        Button(L("刪除總指揮…"), role: .destructive) { deletingCommander = session }
        Divider()
        nameColorMenu(session)
        Menu(L("總指揮類型")) {
            let inferred = store.inferredKind(session)
            Button((session.commanderKind == nil ? "✓ " : "") + L("自動（依群組：\(inferred == "multi" ? L("多個子專案") : L("單一專案"))）")) { store.setCommanderKind(session.id, nil) }
            Button((session.commanderKind == "single" ? "✓ " : "") + L("單一專案（整個總指揮是一個專案）")) { store.setCommanderKind(session.id, "single") }
            Button((session.commanderKind == "multi" ? "✓ " : "") + L("多個子專案（底下的子群組各是一個專案）")) { store.setCommanderKind(session.id, "multi") }
        }
        Menu(L("換總指揮聊天室")) {
            let chats = covered.filter { Store.isChat($0) }
            if chats.isEmpty { Text(L("沒有對話")) }
            ForEach(chats) { c in
                Button(action: { store.setCommanderChief(session.id, to: c.id) }) {
                    if session.chief == c.id { Label(c.title, systemImage: "checkmark") }
                    else { Text(c.title) }
                }
            }
        }
        Menu(L("編輯涵蓋的組")) {
            ForEach(topGroups) { g in
                Toggle(g.name, isOn: Binding(get: {
                    store.sessions.first { $0.id == session.id }?.groups?.contains(g.id) == true
                }, set: { included in
                    store.setCommanderGroup(session.id, group: g.id, included: included)
                }))
            }
        }
    }

    /// 「其他版面」列專屬右鍵選單：只提供「名稱顏色」，不露出刪除總指揮等總指揮專屬項目。
    @ViewBuilder
    private func otherLayoutMenu(_ session: SessionLayout) -> some View {
        nameColorMenu(session)
    }

    @ViewBuilder
    private func nameColorMenu(_ session: SessionLayout) -> some View {
        Menu(L("名稱顏色")) {
            let items = CommanderRowMenuSpec.colorItems(currentKey: session.nameColor)
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Button((item.checked ? "✓ " : "") + item.title) {
                    store.setSessionNameColor(session.id, item.key)
                }
            }
        }
    }

    /// 程式碼學習專區：只列這一組的聊天室（草稿也列，這裡就是它的家）
    @ViewBuilder
    private var codeLabList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let g = store.groups.first(where: { $0.name == Store.codeLabGroupName }) {
                    let all = store.conversations(inGroup: g.id).filter { prefs.webFeaturesEnabled || !$0.isBrowser }
                    let active = all.filter { !store.isArchived($0) }
                    let archived = showArchived ? all.filter { store.isArchived($0) } : []
                    sectionHeader(L("練習"), trailing: AnyView(
                        Button(action: { showArchived.toggle(); appDefaults.set(showArchived, forKey: "sidebarShowArchived") }) {
                            Image(systemName: showArchived ? "archivebox.fill" : "archivebox")
                        }
                        .buttonStyle(.plain).foregroundStyle(showArchived ? Color.accentColor : Color(nsColor: Theme.secondaryTextColor))
                        .help(showArchived ? L("收起封存的練習") : L("顯示封存的練習"))))
                    if active.isEmpty && archived.isEmpty {
                        Text(L("還沒有練習。按上面的「新的練習」開一個。"))
                            .font(InterfaceFont.swiftUIFont(size: 13 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.horizontal, 12).padding(.vertical, 6)
                    }
                    ForEach(active) { c in
                        ConversationRow(title: c.title, selected: store.selected == c.id, indent: false,
                                        status: store.status[c.id], unread: store.unread.contains(c.id), scheduled: schedules.has(c.id), interruptedAt: c.interruptedAt, compact: true) { store.open(c.id) }
                            .help(folderHint(c))
                            .onDrag { Self.dragItem(c.id) }
                            .modifier(ReorderDrop(target: c.id, store: store))
                            .contextMenu { conversationMenu(c) }
                    }
                    ForEach(archived) { c in
                        ConversationRow(title: c.title, selected: store.selected == c.id, indent: false, interruptedAt: c.interruptedAt, dimmed: true, compact: true) { store.open(c.id) }
                            .help(folderHint(c))
                            .onDrag { Self.dragItem(c.id) }
                            .contextMenu { conversationMenu(c) }
                    }
                } else {
                    Button(L("建立程式碼學習專區")) { store.addGroup(named: Store.codeLabGroupName) }
                        .padding(12)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private func projectBlock(_ p: Project) -> some View {
        let all = store.conversations(in: p.id).filter { $0.draft != true && (prefs.webFeaturesEnabled || !$0.isBrowser) }   // 草稿只列在「最近項目」
        let convs = all.filter { !store.isArchived($0) }
        let archived = all.filter { store.isArchived($0) }
        ProjectRow(name: p.name, expanded: p.expanded, selected: store.selectedProject == p.id && store.selected == nil) {
            if let i = store.projects.firstIndex(where: { $0.id == p.id }) { store.projects[i].expanded.toggle() }
            store.selectedProject = p.id
        }
        .contextMenu {
            Button(L("在這個專案開新對話")) { store.newConversation(in: p.id) }
            Button(L("在 Finder 中顯示")) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: p.path) }
            Divider()
            Button(L("從側欄和 claude 選單清單移除（不會刪資料夾）"), role: .destructive) { actions.removeProject(p.id) }
        }
        if p.expanded {
            if convs.isEmpty && archived.isEmpty {
                Text(L("沒有對話")).font(InterfaceFont.swiftUIFont(size: 14 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.leading, 40).padding(.vertical, 5)
            }
            ForEach(Self.sideItems(convs, windowFrames: store.windowFrames)) { item in sideItem(item, depth: 0) }
            // 一個禮拜沒碰的：按上面的封存按鈕才列出來，灰色字
            if showArchived {
                ForEach(archived) { c in
                    ConversationRow(title: c.title, selected: store.selected == c.id, indent: true, interruptedAt: c.interruptedAt, dimmed: true) { store.open(c.id) }
                        .onDrag { Self.dragItem(c.id) }
                        .contextMenu { conversationMenu(c) }
                }
            }
        }
    }

    /// 拖對話到右邊的畫面：拖到某格的邊緣就從那邊切開
    static func dragItem(_ id: UUID) -> NSItemProvider {
        ReorderDrop.dragging = (id, Date())
        GroupDrop.dragging = nil   // 上一次拖組沒放到側欄上（取消）：不要被當成還在拖組
        ChatTextView.dropLog("側欄開始拖：\(id.uuidString.prefix(8))", nil)
        NotificationCenter.default.post(name: DropOverlay.began, object: nil)
        return NSItemProvider(object: (DropOverlay.prefix + id.uuidString) as NSString)
    }

    @ViewBuilder
    private func conversationMenu(_ c: Conversation) -> some View {
        Button(L("重新命名…")) { renameText = c.title; renaming = c }
        if Store.isChat(c) {
            Button((c.commanderMayRename == true ? "✓ " : "") + L("讓總指揮改名")) { store.setCommanderMayRename(c.id, c.commanderMayRename != true) }
        }
        if Store.isChat(c) {
            Menu(L("MCP（下次啟動生效）")) {
                ForEach(McpMode.allCases, id: \.self) { m in
                    Button((McpMode.from(c.mcp) == m ? "✓ " : "") + m.label) { store.setMcp(c.id, m) }
                }
            }
        }
        if c.isBrowser {
            // 瀏覽器格子：沒有聊天介面／終端機／壓縮／交接／排程
        } else if c.terminal == true {
            Button(L("回到聊天介面")) { actions.switchMode(c.id, false) }
        } else {
            if c.sandbox != true { Button(L("用終端機打開（聊天介面還沒做的功能）")) { actions.switchMode(c.id, true) } }
        }
        if c.terminal != true && !c.isBrowser {
            Button(L("壓縮這段對話（/compact）…")) { actions.compact(c.id) }
            Button(L("交接")) { actions.handoff(c.id) }
        }
        if prefs.webFeaturesEnabled {
            if c.isBrowser {
                // 原本列在側欄的瀏覽器格子：改成掛在同一串的某段聊天室上，就不再佔聊天室清單的位置
                let chats = store.siblings(of: c).filter { !$0.isBrowser }
                if !chats.isEmpty {
                    Menu(L("改成掛件，掛在…")) {
                        ForEach(chats) { t in Button(t.title) { store.attachBrowser(c.id, to: t.id) } }
                    }
                }
            } else {
                Menu(L("掛件")) {
                    Button(L("掛 Gemini")) { if let g = store.addGadget(.gemini, to: c.id) { store.openGadget(g.id) } }
                    Button(L("掛 NotebookLM")) { if let g = store.addGadget(.notebooklm, to: c.id) { store.openGadget(g.id) } }
                    Button(L("掛網頁…")) { webURLText = ""; addingWebFor = c.id }
                    if c.bundle != nil {
                        Divider()
                        Button(L("離開掛件框")) { store.setBundle(c.id, nil) }
                    }
                }
            }
        }
        Button(store.isArchived(c) ? L("取消封存") : L("封存")) { store.setArchived(c.id, !store.isArchived(c)) }
        Button(L("移到最上面")) { store.shift(c.id, by: -10_000) }
        Button(L("上移")) { store.shift(c.id, by: -1) }
        Button(L("下移")) { store.shift(c.id, by: 1) }
        Button(L("換工作資料夾…")) { actions.changeFolder(c.id) }
        if !c.isBrowser { Button(L("關於…")) { actions.about(c.id) } }
        if c.terminal != true && !c.isBrowser { Button(schedules.has(c.id) ? L("排程…（有）") : L("排程…")) { actions.schedule(c.id) } }
        if c.terminal != true && !c.isBrowser && NonoSandbox.available { Button((c.sandbox == true ? "✓ " : "") + L("Claude 在沙盒裡跑（nono；! 指令不含）")) { actions.toggleSandbox(c.id) } }
        if !store.groups.isEmpty {
            Menu(L("移到…")) {
                ForEach(store.groupTree(), id: \.group.id) { t in
                    Button((store.groupOf(c) == t.group.id ? "✓ " : "") + String(repeating: "　", count: t.depth) + t.group.name) { store.move(c.id, toGroup: t.group.id) }
                }
            }
        }
        Divider()
        Button(L("刪除對話（Claude 的紀錄還在）"), role: .destructive) { actions.deleteConversation(c.id) }
    }

    // MARK: 分組（A 組、B 組…）：組 → 資料夾 → 對話；一個禮拜沒碰的收在組最下面的「封存」

    /// 組的標題拖曳：內容是「codenv-group:<id>」
    static let groupDragPrefix = "codenv-group:"
    /// 放下的東西如果是組，把 id 交給 f
    static func loadGroupDrop(_ items: [NSItemProvider], _ f: @escaping (UUID) -> Void) -> Bool {
        guard let item = items.first else { return false }
        _ = item.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String, s.hasPrefix(groupDragPrefix), let id = UUID(uuidString: String(s.dropFirst(groupDragPrefix.count))) else { return }
            DispatchQueue.main.async { f(id) }
        }
        return true
    }

    @ViewBuilder
    private func groupBlock(_ g: ConvGroup, depth: Int) -> some View {
        let children = store.childGroups(of: g.id).filter { $0.name != Store.codeLabGroupName }
        let all = store.conversations(inGroup: g.id).filter { $0.draft != true && (prefs.webFeaturesEnabled || !$0.isBrowser) }   // 草稿只列在「最近項目」
        let active = all.filter { !store.isArchived($0) }
        let allArchived = all.filter { store.isArchived($0) }
        // 上面的封存按鈕＝各組都列；組標題左邊的封存圖示＝只列這一組的
        let archived = showArchived || g.archiveOpen ? allArchived : []
        GroupHeader(name: g.name, count: active.count, expanded: g.expanded, targeted: dropGroup == g.id, depth: depth,
                    archivedCount: allArchived.count, archiveOpen: showArchived || g.archiveOpen,
                    onArchive: {
                        store.toggleGroupArchive(g.id)
                        if store.group(g.id)?.archiveOpen == true, !g.expanded { store.toggleGroup(g.id) }   // 收著的組順便打開，才看得到
                    }) {
            // ⌥ 點：全部一起收起／展開（跟 Finder 一樣）
            if NSEvent.modifierFlags.contains(.option) { store.setAllGroups(expanded: !g.expanded) } else { store.toggleGroup(g.id) }
        }
            .onDrag {
                ChatTextView.dropLog("側欄開始拖組：\(g.name)", nil)
                GroupDrop.dragging = (g.id, Date())
                ReorderDrop.dragging = nil
                return NSItemProvider(object: (Self.groupDragPrefix + g.id.uuidString) as NSString)
            }
            // 拖組到標題上緣／下緣＝排到前面／後面（藍線）；中間＝放進這一組（整個亮起來）。展開又有子組的，下緣也算放進去（線會夾在標題和子組中間，看不出是哪個）
            .modifier(GroupDrop(target: g.id, depth: depth, edgeAfter: !g.expanded || children.isEmpty, store: store,
                                targeted: groupTargeted(g), nest: { dropOnGroup(g, $0) }))
            .contextMenu {
                Button(L("在這一組開新對話")) { store.newConversation(inGroup: g.id) }
                Divider()
                Button(L("全部收起")) { store.setAllGroups(expanded: false) }
                Button(L("全部展開")) { store.setAllGroups(expanded: true) }
                Divider()
                Button(L("整理對話…")) { NSApp.sendAction(#selector(AppDelegate.showOrganizer), to: nil, from: nil) }
                Divider()
                Button(L("重新命名這一組…")) { groupRenameText = g.name; renamingGroup = g }
                Button(L("新增一組…")) { groupRenameText = ""; addingParent = nil; addingGroup = true }
                Button(L("在這一組底下新增子組…")) { groupRenameText = ""; addingParent = g.id; addingGroup = true }
                Menu(L("放進…")) {
                    ForEach(store.groupTree().filter { !store.isGroup($0.group.id, within: g.id) && $0.group.name != Store.codeLabGroupName }, id: \.group.id) { t in
                        Button((g.parentID == t.group.id ? "✓ " : "") + String(repeating: "　", count: t.depth) + t.group.name) { store.setGroupParent(g.id, to: t.group.id) }
                    }
                }
                if g.parentID != nil { Button(L("移到最上層")) { store.setGroupParent(g.id, to: nil) } }
                Divider()
                Button(g.parentID == nil ? L("刪除這一組（對話會回到「其他」，子組往上提，不會刪）") : L("刪除這一組（對話和子組回到上一層，不會刪）"), role: .destructive) { store.removeGroup(g.id) }
            }
        if g.expanded {
            // 子組先列（像 Finder 資料夾在前），再列這一組自己的對話
            ForEach(children) { c in AnyView(groupBlock(c, depth: depth + 1)) }
            if active.isEmpty && archived.isEmpty && children.isEmpty {
                Text(L("沒有對話")).font(InterfaceFont.swiftUIFont(size: 14 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).padding(.leading, 36 + CGFloat(depth) * 16 * s).padding(.vertical, 4)
                    // 空資料夾拖到「沒有對話」這行也要放得進去（以前只有標題收）
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .onDrop(of: [.text], isTargeted: groupTargeted(g)) { dropOnGroup(g, $0) }
            }
            // 資料夾那一行、封存那一行都太佔位置。組底下直接列對話（在哪個資料夾滑鼠停著看）
            // 封存的平常不列，按上面的封存按鈕才在各組最下面用灰字列出來
            ForEach(Self.sideItems(active, windowFrames: store.windowFrames)) { item in sideItem(item, depth: depth) }
            ForEach(archived) { c in
                ConversationRow(title: c.title, selected: store.selected == c.id, indent: true, interruptedAt: c.interruptedAt, dimmed: true) { store.open(c.id) }
                    .padding(.leading, CGFloat(depth) * 16 * s)
                    .help(folderHint(c) + "\n" + L("（封存：一個禮拜沒碰。打開就會回到上面）"))
                    .onDrag { Self.dragItem(c.id) }
                    .contextMenu { conversationMenu(c) }
            }
        }
    }

    /// 組的標題亮起來：拖到標題上，或拖到空組的「沒有對話」上
    private func groupTargeted(_ g: ConvGroup) -> Binding<Bool> {
        Binding(get: { dropGroup == g.id }, set: { dropGroup = $0 ? g.id : (dropGroup == g.id ? nil : dropGroup) })
    }

    /// 拖到組上放開：側欄的對話＝移到這一組；另一組＝變成這一組的子組
    private func dropOnGroup(_ g: ConvGroup, _ items: [NSItemProvider]) -> Bool {
        guard let item = items.first else { return false }
        _ = item.loadObject(ofClass: NSString.self) { obj, _ in
            if let s = obj as? String, s.hasPrefix(Self.groupDragPrefix), let gid = UUID(uuidString: String(s.dropFirst(Self.groupDragPrefix.count))) {
                DispatchQueue.main.async {
                    ChatTextView.dropLog("側欄組套組：\(store.group(gid)?.name ?? "?") → \(g.name)", nil)
                    if gid != g.id { store.setGroupParent(gid, to: g.id) }
                }
                return
            }
            if let s = obj as? String, s.hasPrefix(Self.bundleDragPrefix), let b = UUID(uuidString: String(s.dropFirst(Self.bundleDragPrefix.count))) {
                DispatchQueue.main.async {
                    ChatTextView.dropLog("側欄搬掛件框 → \(g.name)", nil)
                    store.moveBundle(b, toGroup: g.id)
                }
                return
            }
            guard let s = obj as? String, s.hasPrefix(DropOverlay.prefix), let id = UUID(uuidString: String(s.dropFirst(DropOverlay.prefix.count))) else { return }
            DispatchQueue.main.async {
                ChatTextView.dropLog("側欄移組：\(store.conversation(id)?.title ?? "?") → \(g.name)", nil)
                store.move(id, toGroup: g.id)
                ReorderDrop.dragging = nil
            }
        }
        return true
    }

    // MARK: 掛件框（Bundles.swift）

    /// 側欄一串對話裡的一項：單獨一段，或一個掛件框（框裡的照順序排在第一段出現的位置）
    enum SideItem: Identifiable {
        case conv(Conversation)
        case bundle(UUID, [Conversation])
        var id: UUID { switch self { case .conv(let c): return c.id; case .bundle(let b, _): return b } }
    }
    static func sideItems(_ list: [Conversation], windowFrames: [UUID: (window: UUID, name: String)] = [:]) -> [SideItem] {
        // 只攤平成普通聊天室列；掛件框與具名 Window 框的資料原樣留著。
        if !Prefs.shared.webFeaturesEnabled { return list.filter { !$0.isBrowser && !$0.isGadget }.map { .conv($0) } }
        // 框的編號：自己的掛件框（Conversation.bundle），或取過名字的 Window（Store.windowFrames，已經在掛件框裡的不搶）
        func key(_ c: Conversation) -> UUID? { c.bundle ?? windowFrames[c.id]?.window }
        var seen = Set<UUID>(), out: [SideItem] = []
        for c in list {
            if let b = key(c) {
                if seen.insert(b).inserted { out.append(.bundle(b, list.filter { key($0) == b })) }
            } else { out.append(.conv(c)) }
        }
        return out
    }

    @ViewBuilder
    private func sideItem(_ item: SideItem, depth: Int) -> some View {
        switch item {
        case .conv(let c):
            activeRow(c, indent: true).padding(.leading, CGFloat(depth) * 16 * s)
        case .bundle(let b, let members):
            BundleBox(bundle: b, gadgets: store.gadgets(of: b),
                      shownGadgets: Set((store.currentWindow?.root?.leaves ?? []).filter { !PaneSlide.shared.isLeaving($0) }), depth: depth,
                      windowTitle: store.windowName(ofBundle: b),
                      onOpen: { store.openGadget($0) },
                      onRemoveGadget: { store.removeConversation($0) },
                      onDissolve: { store.dissolveBundle(b) },
                      onDropConversation: { id in
                          if let last = store.bundleMembers(b).last, last.id != id { store.reorder(id, after: last.id) } else { store.setBundle(id, b) }
                      },
                      dragItem: {
                          GroupDrop.dragging = nil
                          ReorderDrop.dragging = nil
                          return NSItemProvider(object: (Self.bundleDragPrefix + b.uuidString) as NSString)
                      }) {
                ForEach(members) { c in activeRow(c, indent: false) }
            }
        }
    }

    /// 一段沒封存的對話（組、資料夾、掛件框裡共用）
    private func activeRow(_ c: Conversation, indent: Bool) -> some View {
        ConversationRow(title: c.title, selected: store.selected == c.id, indent: indent,
                        status: store.status[c.id], unread: store.unread.contains(c.id), scheduled: schedules.has(c.id), interruptedAt: c.interruptedAt) { store.open(c.id) }
            .help(folderHint(c))
            .onDrag { Self.dragItem(c.id) }
            .modifier(ReorderDrop(target: c.id, store: store))
            .contextMenu { conversationMenu(c) }
    }

    /// 掛件列的拖曳內容：「codenv-bundle:<框>」
    static let bundleDragPrefix = "codenv-bundle:"

    private func folderHint(_ c: Conversation) -> String {
        guard let p = store.project(c.projectID) else { return c.title }
        return L("\(c.title)\n資料夾：\(ClaudeEnvs.tilde(p.path))")
    }

    @ViewBuilder
    private func folderMenu(_ p: Project) -> some View {
        Button(L("在這個資料夾開新對話")) { store.newConversation(in: p.id) }
        Button(L("在 Finder 中顯示")) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: p.path) }
        Menu(L("這個資料夾的新對話預設放在…")) {
            ForEach(store.groupTree(), id: \.group.id) { t in Button((p.groupID == t.group.id ? "✓ " : "") + String(repeating: "　", count: t.depth) + t.group.name) { store.setDefaultGroup(p.id, to: t.group.id) } }
        }
        Divider()
        Button(L("從側欄和 claude 選單清單移除（不會刪資料夾）"), role: .destructive) { actions.removeProject(p.id) }
    }

    private func sectionHeader(_ title: String, trailing: AnyView? = nil) -> some View {
        HStack {
            Text(title).font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .medium)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            Spacer()
            if let trailing { trailing }
        }
        .padding(.horizontal, 8)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }
}

/// 側欄與隔離探針共用的燈號呈現決策。
enum InterruptedIndicatorPresentation {
    static let darkColor = "#F5A623"
    static let lightColor = "#D98200"
    static let shape = "hollow"
    static let pulsing = false
    static let diameter: CGFloat = 8
    static let stroke: CGFloat = 1.5
    static let tooltip = L("休眠時被中斷，還沒做完")
    static func commander(working: Bool, interrupted: Bool, running: Bool) -> String {
        working ? "working" : interrupted ? "interrupted" : running ? "running" : "sleeping"
    }
    static func aggregate(_ conversations: [Conversation], archived: (Conversation) -> Bool) -> Bool {
        conversations.contains { !archived($0) && $0.interruptedAt != nil }
    }
    static func row(marked: Bool, archived: Bool, status: ChatStatus?, unread: Bool) -> [String] {
        var slots: [String] = []
        if marked && !archived { slots.append("ring") }
        slots.append("title")
        if status == .waiting { slots.append("waiting") }
        else if status == .working { slots.append("working") }
        else if unread { slots.append("unread") }
        return slots
    }
}

/// 休眠時被主動中斷、還沒做完的琥珀色空心環（§8.1 / §8.2 / §8.5）
private struct InterruptedRing: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme

    private var ringColor: Color {
        let hex = colorScheme == .dark ? InterruptedIndicatorPresentation.darkColor : InterruptedIndicatorPresentation.lightColor
        let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
        return Color(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                     green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    var body: some View {
        Circle()
            .strokeBorder(ringColor, lineWidth: InterruptedIndicatorPresentation.shape == "hollow" ? InterruptedIndicatorPresentation.stroke : 0)
            .frame(width: InterruptedIndicatorPresentation.diameter * s, height: InterruptedIndicatorPresentation.diameter * s)
            .help(InterruptedIndicatorPresentation.tooltip)
            .animation(InterruptedIndicatorPresentation.pulsing ? .easeInOut.repeatForever() : nil, value: colorScheme)
    }
}

private struct CommanderRowMetricsPreferenceKey: PreferenceKey {
    static var defaultValue = CommanderRowLayoutMetrics()
    static func reduce(value: inout CommanderRowLayoutMetrics, nextValue: () -> CommanderRowLayoutMetrics) {
        let next = nextValue()
        if let m = next.layoutMode { value.layoutMode = m }
        if let f = next.rowFrame { value.rowFrame = f }
        if let f = next.nameFrame { value.nameFrame = f }
        if let f = next.chiefFrame { value.chiefFrame = f }
        if let f = next.countFrame { value.countFrame = f }
        if let f = next.indicatorFrame { value.indicatorFrame = f }
        if let w = next.chiefAvailableWidth { value.chiefAvailableWidth = w }
    }
}

/// 總指揮列：名稱、聊天室副標、涵蓋數量與程序燈號；一般版面只顯示名稱。
/// 寬度夠時維持一行（壓扁偏好），放不下完整名稱＋副標＋數量時自動改為兩行。
struct CommanderRow: View {
    @Environment(\.uiScale) private var s
    @Environment(\.commanderRowProbe) private var probe
    let name: String
    var chief: String? = nil
    var count: Int? = nil
    var running = false
    var working = false       // 涵蓋的聊天室有在工作中：綠點呼吸閃爍
    var interrupted = false   // 總指揮自己或任一未封存子聊天室在休眠時被中斷
    var nameColor: String? = nil
    var probeSessionID: UUID? = nil
    let selected: Bool
    var action: () -> Void
    @State private var hover = false

    private var nameForegroundColor: Color {
        CommanderNameColor.resolvedColor(for: nameColor)
    }

    private var indicatorState: String {
        InterruptedIndicatorPresentation.commander(working: working, interrupted: interrupted, running: running)
    }

    private var indicatorWidth: CGFloat {
        indicatorState == "interrupted" ? InterruptedIndicatorPresentation.diameter * s : 6 * s
    }

    @ViewBuilder
    private var indicatorSymbol: some View {
        if indicatorState == "working" {
            PulseDot(color: .green, size: 6 * s)
        } else if indicatorState == "interrupted" {
            InterruptedRing()
        } else {
            Circle()
                .fill(running ? Color.green : Color(nsColor: Theme.secondaryTextColor).opacity(0.35))
                .frame(width: 6 * s, height: 6 * s)
        }
    }

    @ViewBuilder
    private func countLabel(_ value: Int) -> some View {
        Text("\(value)")
            .font(InterfaceFont.swiftUIFont(size: 11 * s))
            .monospacedDigit()
            .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            .lineLimit(1)
            .fixedSize()
            .background(probeReader { frame in CommanderRowLayoutMetrics(countFrame: frame) })
    }

    @ViewBuilder
    private func probeReader(_ make: @escaping (CGRect) -> CommanderRowLayoutMetrics) -> some View {
        if probe != nil && probeSessionID != nil {
            GeometryReader { g in
                Color.clear.preference(key: CommanderRowMetricsPreferenceKey.self, value: make(g.frame(in: .named("commander-row"))))
            }
        }
    }

    var body: some View {
        HStack {
            // 燈號放在 ViewThatFits 外面（外層 HStack(alignment: .top)），並垂直置中於第一行名稱高度
            HStack(alignment: .top, spacing: 7 * s) {
                if chief != nil {
                    Text("A")
                        .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .hidden()
                        .frame(width: indicatorWidth)
                        .overlay {
                            indicatorSymbol
                                .background(probeReader { frame in CommanderRowLayoutMetrics(indicatorFrame: frame) })
                        }
                }
                if let chief {
                    ViewThatFits(in: .horizontal) {
                        // 一行分支：名稱與副標皆以完整寬度參與判斷，放得下時維持單行壓扁呈現
                        HStack(spacing: 7 * s) {
                            Text(name)
                                .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                                .foregroundStyle(nameForegroundColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .background(probeReader { frame in CommanderRowLayoutMetrics(layoutMode: "single-line", nameFrame: frame) })
                            Text(chief)
                                .font(InterfaceFont.swiftUIFont(size: 11 * s))
                                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .background(probeReader { frame in CommanderRowLayoutMetrics(chiefFrame: frame, chiefAvailableWidth: frame.width) })
                            Spacer(minLength: 4)
                            if let count { countLabel(count) }
                        }
                        // 兩行分支：第一行名稱＋數量，第二行副標自然對齊名稱左緣
                        VStack(alignment: .leading, spacing: 2 * s) {
                            HStack(spacing: 7 * s) {
                                Text(name)
                                    .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                                    .foregroundStyle(nameForegroundColor)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .background(probeReader { frame in CommanderRowLayoutMetrics(layoutMode: "two-line", nameFrame: frame) })
                                Spacer(minLength: 4)
                                if let count { countLabel(count) }
                            }
                            Text(chief)
                                .font(InterfaceFont.swiftUIFont(size: 11 * s))
                                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .background(probeReader { frame in CommanderRowLayoutMetrics(chiefFrame: frame) })
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(probeReader { frame in CommanderRowLayoutMetrics(chiefAvailableWidth: frame.width) })
                    }
                } else {
                    HStack(spacing: 7 * s) {
                        Text(name)
                            .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                            .foregroundStyle(nameForegroundColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .background(probeReader { frame in CommanderRowLayoutMetrics(layoutMode: "plain", nameFrame: frame) })
                        Spacer(minLength: 4)
                        if let count { countLabel(count) }
                    }
                }
            }
            .padding(.horizontal, 8 * s).padding(.vertical, 3 * s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(selected ? 0.12 : (hover ? 0.06 : 0))))
            .background(probeReader { frame in CommanderRowLayoutMetrics(rowFrame: frame) })
            .coordinateSpace(name: "commander-row")
            .contentShape(Rectangle())
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .accessibilityAddTraits(.isButton)
        .onHover { hover = $0 }
        .onPreferenceChange(CommanderRowMetricsPreferenceKey.self) { metrics in
            if let probe, let sid = probeSessionID {
                probe.record(sid, metrics: metrics)
            }
        }
    }
}

/// 總指揮列自己的拖放排序：只有拖自本清單的列才接受，插入線顯示前／後位置。
private struct CommanderReorderDrop: ViewModifier {
    static var dragging: (id: UUID, at: Date)?
    let target: UUID
    let store: Store
    @State private var below: Bool? = nil
    @State private var height: CGFloat = 30

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { g in
                Color.clear.onAppear { height = g.size.height }
                    .onChange(of: g.size.height) { _, newHeight in height = newHeight }
            })
            .overlay(alignment: below == true ? .bottom : .top) {
                Rectangle().fill(Color.accentColor).frame(height: 2).padding(.horizontal, 8)
                    .opacity(below == nil ? 0 : 1).allowsHitTesting(false)
            }
            .onDrop(of: [.text], delegate: Delegate(target: target, store: store, height: height, below: $below))
    }

    private struct Delegate: DropDelegate {
        let target: UUID
        let store: Store
        let height: CGFloat
        @Binding var below: Bool?

        private var draggedID: UUID? {
            guard let drag = CommanderReorderDrop.dragging,
                  Date().timeIntervalSince(drag.at) < 60, drag.id != target else { return nil }
            return drag.id
        }

        func validateDrop(info: DropInfo) -> Bool { draggedID != nil }
        func dropUpdated(info: DropInfo) -> DropProposal? {
            guard draggedID != nil else { below = nil; return nil }
            below = info.location.y > height / 2
            return DropProposal(operation: .move)
        }
        func dropExited(info: DropInfo) { below = nil }
        func performDrop(info: DropInfo) -> Bool {
            let isBelow = info.location.y > height / 2
            below = nil
            guard let id = draggedID,
                  let targetIndex = store.sessions.filter({ $0.area == nil && $0.groups != nil }).firstIndex(where: { $0.id == target }) else {
                CommanderReorderDrop.dragging = nil
                return false
            }
            CommanderReorderDrop.dragging = nil
            let expected = SidebarView.commanderDragPrefix + id.uuidString
            verifyOwnDrag(info.itemProviders(for: [.text]), expect: expected) {
                store.moveCommander(id, to: targetIndex + (isBelow ? 1 : 0))
            }
            return true
        }
    }
}

/// 最左邊的圖示列
struct IconRail: View {
    @Environment(\.uiScale) private var s
    @Binding var mode: String
    var openSettings: () -> Void
    var toggleCollab: () -> Void = {}
    var reportBug: () -> Void = {}
    @ObservedObject private var collab = CollabBoardModel.shared
    @ObservedObject private var rightPanel = RightPanelModel.shared
    var body: some View {
        let boardOn = collab.open || rightPanel.boardShown
        VStack(spacing: 14) {
            RailIcon(name: "house.fill", help: L("首頁"), active: mode != "codelab") { mode = "home" }
            RailIcon(name: "chevron.left.forwardslash.chevron.right", help: L("程式碼學習專區：左邊 Claude、右邊寫程式和執行"), active: mode == "codelab") { mode = "codelab" }
            Spacer()
            // 點協作圖示彈出「待你處理」收件匣（完整看板從收件匣右上角進）；有東西時右上角亮數字，0 就不顯示
            RailIcon(name: "bubble.left.and.bubble.right", help: L("待你處理（收件匣）；完整看板在裡面"), active: boardOn || collab.inboxOpen) { collab.inboxOpen.toggle() }
                .overlay(alignment: .topTrailing) {
                    let waiting = collab.waitingOnYou
                    if waiting > 0 {
                        Text("\(waiting)").font(InterfaceFont.swiftUIFont(size: 9.5 * s, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4.5).frame(minWidth: 15, minHeight: 15)
                            .background(Capsule().fill(Color.accentColor)).offset(x: 2, y: -2).allowsHitTesting(false)
                    } else if !boardOn && !collab.warnings.isEmpty {
                        Circle().fill(Color.orange).frame(width: 8, height: 8).offset(x: -4, y: 4).allowsHitTesting(false)   // 兩個 Claude 來回太多次
                    }
                }
                .popover(isPresented: $collab.inboxOpen, arrowEdge: .trailing) {
                    Scaled { InboxView(openFullBoard: { collab.inboxOpen = false; toggleCollab() }) }
                }
            if BugReport.available {
                RailIcon(name: "ladybug", help: L("回報 codenv 問題進看板"), active: false, action: reportBug)
            }
            RailIcon(name: "gearshape", help: L("設定（⌘ ,）"), active: false, action: openSettings)
        }
        .padding(.top, 44)
        .padding(.bottom, 14)
        .frame(width: 52)
    }
}

struct RailIcon: View {
    @Environment(\.uiScale) private var s
    let name: String
    let help: String
    let active: Bool
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 17 * s))
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(active ? 0.12 : (hover ? 0.07 : 0))))
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? Color.primary : Color(nsColor: Theme.secondaryTextColor))
        .help(help)
        .onHover { hover = $0 }
    }
}

struct SidebarButton: View {
    @Environment(\.uiScale) private var s
    let icon: String
    let title: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 15 * s)).frame(width: 22 * s)   // 跟著字級放大：寬的圖示（</>）才不會擠出框、看起來沒對齊
                Text(title)
                Spacer()
            }
            .font(InterfaceFont.swiftUIFont(size: 15 * s))
            .padding(.horizontal, 8).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hover ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct ProjectRow: View {
    @Environment(\.uiScale) private var s
    let name: String
    let expanded: Bool
    let selected: Bool
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: expanded ? "folder" : "folder.fill").font(.system(size: 15 * s)).frame(width: 18).foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                Text(name).lineLimit(1)
                Spacer()
            }
            .font(InterfaceFont.swiftUIFont(size: 15 * s))
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(selected ? 0.1 : (hover ? 0.06 : 0))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct ConversationRow: View {
    @Environment(\.uiScale) private var s
    let title: String
    let selected: Bool
    let indent: Bool
    var status: ChatStatus? = nil
    var unread = false
    var scheduled = false       // 有開著的排程：標題旁一個小時鐘
    var interruptedAt: Date? = nil
    var dimmed = false          // 封存裡的：灰色字
    var compact = false         // 壓扁一行（跟總指揮清單同款：13 點字、列高約 22、圓角 5）；程式碼學習專區用
    var action: () -> Void
    @State private var hover = false
    // 不用 Button：macOS 的 Button 按下就自己追滑鼠，外面掛的 onDrag 永遠開始不了（側欄拖不動的原因）。
    // 改成點一下＝onTapGesture、按住拖＝onDrag，兩個各管各的
    var body: some View {
            HStack {
                if InterruptedIndicatorPresentation.row(marked: interruptedAt != nil, archived: dimmed, status: status, unread: unread).contains("ring") { InterruptedRing() }
                Text(title).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(dimmed ? Color(nsColor: Theme.secondaryTextColor).opacity(0.7) : Color.primary)
                if scheduled { Image(systemName: "clock").font(.system(size: 10 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).help(L("有排程")) }
                Spacer()
                // 狀態：工作中轉圈、等你回覆是藍色小標籤、做完沒看過是小藍點（跟 Codex 一樣一次只顯示一種）
                if InterruptedIndicatorPresentation.row(marked: interruptedAt != nil, archived: dimmed, status: status, unread: unread).contains("waiting") {
                    Text(L("等你")).font(InterfaceFont.swiftUIFont(size: 11 * s, weight: .medium)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.blue))
                } else if InterruptedIndicatorPresentation.row(marked: interruptedAt != nil, archived: dimmed, status: status, unread: unread).contains("working") {
                    ProgressView().controlSize(.mini)
                } else if InterruptedIndicatorPresentation.row(marked: interruptedAt != nil, archived: dimmed, status: status, unread: unread).contains("unread") {
                    Circle().fill(Color.blue).frame(width: 7, height: 7)
                }
            }
            .font(InterfaceFont.swiftUIFont(size: (compact ? 13 : 15) * s))
            .padding(.leading, indent ? 28 : 8).padding(.trailing, 8).padding(.vertical, (compact ? 3 : 6) * s)
            .background(RoundedRectangle(cornerRadius: compact ? 5 : 7).fill(Color.primary.opacity(selected ? 0.12 : (hover ? 0.06 : 0))))
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .accessibilityAddTraits(.isButton)
            .onHover { hover = $0 }
    }
}

/// 組的標題列
struct GroupHeader: View {
    @Environment(\.uiScale) private var s
    let name: String
    let count: Int
    let expanded: Bool
    var targeted = false        // 有對話拖到這一組上面：亮起來（放下＝移到這一組）
    var depth = 0               // 第幾層（子組往右縮）
    /// 最左邊的封存圖示：點了只展開／收起這一組封存的對話
    var archivedCount = 0
    var archiveOpen = false
    var onArchive: (() -> Void)? = nil
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        // 不用 Button：Button 會把滑鼠吃掉，組的標題就拖不動（跟對話那一列同樣的問題）
        Group {
            HStack(spacing: 8) {
                if let onArchive {
                    Image(systemName: archiveOpen ? "archivebox.fill" : "archivebox").font(.system(size: 11 * s))
                        .foregroundStyle(archiveOpen ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color(nsColor: Theme.secondaryTextColor)))
                        .frame(width: 16 * s, height: 16 * s).contentShape(Rectangle())
                        .onTapGesture { if archivedCount > 0 || archiveOpen { onArchive() } }
                        .help(archivedCount > 0 ? (archiveOpen ? L("收起這一組封存的對話") : L("展開這一組封存的對話（\(archivedCount) 段）")) : L("這一組沒有封存的對話"))
                }
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 10 * s, weight: .bold)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)).frame(width: 12)
                Text(name).font(InterfaceFont.swiftUIFont(size: 15 * s, weight: .semibold))
                if count > 0 { Text("\(count)").font(InterfaceFont.swiftUIFont(size: 12 * s)).foregroundStyle(Color(nsColor: Theme.secondaryTextColor)) }
                Spacer()
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .padding(.leading, CGFloat(depth) * 16 * s)
            .background(RoundedRectangle(cornerRadius: 7).fill(targeted ? Color.accentColor.opacity(0.25) : Color.primary.opacity(hover ? 0.06 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.accentColor, lineWidth: targeted ? 1.5 : 0))
            .contentShape(Rectangle())
        }
        .onTapGesture(perform: action)
        .accessibilityAddTraits(.isButton)
        .onHover { hover = $0 }
        .padding(.top, 6)
    }
}

/// 組裡的資料夾小標題
struct FolderSubRow: View {
    @Environment(\.uiScale) private var s
    let name: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder").font(.system(size: 11 * s))
            Text(name).font(InterfaceFont.swiftUIFont(size: 12 * s))
            Spacer()
        }
        .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
        .padding(.leading, 28).padding(.top, 4).padding(.bottom, 1)
    }
}

/// 拖到組的標題上：拖的是另一組時，上緣／下緣排到前面／後面（出現一條提示線），中間放進這一組；拖的是對話一律放進這一組
struct GroupDrop: ViewModifier {
    /// 正在拖哪一組（拖曳內容要非同步讀，排序時直接用這個）
    static var dragging: (id: UUID, at: Date)?
    let target: UUID
    let depth: Int
    let edgeAfter: Bool         // 下緣能不能排到後面
    let store: Store
    @Binding var targeted: Bool
    let nest: ([NSItemProvider]) -> Bool
    @State private var edge: Bool? = nil   // nil＝沒有要排序；false＝上緣、true＝下緣
    @State private var height: CGFloat = 36
    @Environment(\.uiScale) private var s

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { g in Color.clear.onAppear { height = g.size.height }.onChange(of: g.size.height) { _, h in height = h } })
            .overlay(alignment: edge == true ? .bottom : .top) {
                Rectangle().fill(Color.accentColor).frame(height: 2).padding(.leading, 8 + CGFloat(depth) * 16 * s).opacity(edge == nil ? 0 : 1)
            }
            .onDrop(of: [.text], delegate: Delegate(m: self, edge: $edge, targeted: $targeted))
    }

    private struct Delegate: DropDelegate {
        let m: GroupDrop
        @Binding var edge: Bool?
        @Binding var targeted: Bool
        /// 一分鐘內從側欄開始拖的組才算
        private var draggedGroup: UUID? {
            guard let d = GroupDrop.dragging, Date().timeIntervalSince(d.at) < 60, d.id != m.target else { return nil }
            return d.id
        }
        /// 上緣（標題上面 6 點的空隙也算）／下緣各三成；拖的不是組就沒有邊
        private func zone(_ info: DropInfo) -> Bool? {
            guard draggedGroup != nil else { return nil }
            let y = info.location.y
            if y < m.height * 0.35 { return false }
            if m.edgeAfter, y > m.height * 0.72 { return true }
            return nil
        }
        func dropUpdated(info: DropInfo) -> DropProposal? {
            edge = zone(info)
            targeted = edge == nil
            return DropProposal(operation: .move)
        }
        func dropExited(info: DropInfo) { edge = nil; targeted = false }
        func performDrop(info: DropInfo) -> Bool {
            let z = zone(info)
            edge = nil; targeted = false
            guard let g = draggedGroup, let after = z else {
                GroupDrop.dragging = nil
                return m.nest(info.itemProviders(for: [.text]))
            }
            GroupDrop.dragging = nil
            let store = m.store, target = m.target
            verifyOwnDrag(info.itemProviders(for: [.text]), expect: SidebarView.groupDragPrefix + g.uuidString) {
                ChatTextView.dropLog("側欄排組：\(store.group(g)?.name ?? "?") → \(after ? "排到後面" : "排到前面")：\(store.group(target)?.name ?? "?")", nil)
                if after { store.reorderGroup(g, after: target) } else { store.reorderGroup(g, before: target) }
            }
            return true
        }
    }
}

/// 放下時確認拖進來的東西真的是側欄自己拖出去的那一項（內容是我們放的那串字）：
/// 開始拖後取消、一分鐘內從別的 App 拖文字過來，不會被當成排序。內容要非同步讀，符合才執行 then（主執行緒）
func verifyOwnDrag(_ providers: [NSItemProvider], expect: String, then: @escaping () -> Void) {
    guard let p = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
    _ = p.loadObject(ofClass: NSString.self) { obj, _ in
        guard let s = obj as? String, s == expect else { return }
        DispatchQueue.main.async(execute: then)
    }
}

/// 把別的對話拖到這一列上：放在上半排到它前面、下半排到它後面（上緣或下緣出現一條提示線）
struct ReorderDrop: ViewModifier {
    /// 正在拖哪一段（開始拖的時候記下來；拖曳內容要非同步讀，放下時直接用這個）
    static var dragging: (id: UUID, at: Date)?
    let target: UUID
    let store: Store
    @State private var below: Bool? = nil   // nil＝沒在上面
    @State private var height: CGFloat = 30

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { g in Color.clear.onAppear { height = g.size.height }.onChange(of: g.size.height) { _, h in height = h } })
            .overlay(alignment: below == true ? .bottom : .top) {
                Rectangle().fill(Color.accentColor).frame(height: 2).padding(.leading, 36).opacity(below == nil ? 0 : 1)
            }
            .onDrop(of: [.text], delegate: Delegate(target: target, store: store, height: height, below: $below))
    }

    private struct Delegate: DropDelegate {
        let target: UUID
        let store: Store
        let height: CGFloat
        @Binding var below: Bool?
        /// 一分鐘內從側欄開始拖的才算（別的 App 拖文字進來不理）
        private var dragged: UUID? {
            guard let d = ReorderDrop.dragging, Date().timeIntervalSince(d.at) < 60, d.id != target else { return nil }
            return d.id
        }
        func validateDrop(info: DropInfo) -> Bool { dragged != nil }
        func dropUpdated(info: DropInfo) -> DropProposal? {
            guard dragged != nil else { return nil }
            below = info.location.y > height / 2
            return DropProposal(operation: .move)
        }
        func dropExited(info: DropInfo) { below = nil }
        func performDrop(info: DropInfo) -> Bool {
            let after = info.location.y > height / 2
            below = nil
            guard let id = dragged else {
                ChatTextView.dropLog("側欄排序：沒有正在拖的對話（target \(target.uuidString.prefix(8))）", nil)
                return false
            }
            ReorderDrop.dragging = nil
            let store = self.store, target = self.target
            verifyOwnDrag(info.itemProviders(for: [.text]), expect: DropOverlay.prefix + id.uuidString) {
                ChatTextView.dropLog("側欄排序：\(store.conversation(id)?.title ?? "?") → \(after ? "排到後面" : "排到前面")：\(store.conversation(target)?.title ?? "?")", nil)
                if after { store.reorder(id, after: target) } else { store.reorder(id, before: target) }
            }
            return true
        }
    }
}
