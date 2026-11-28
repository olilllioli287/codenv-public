import AppKit

// 打開 App（包括 ⌘ Q 之後再開）時，把版面裡每一格聊天的 Claude 先開起來，不送訊息。
// 原本要等那格送出第一則才開 claude，沒開的格子別的聊天室就聯絡不到（ListAgents 看不到）。
// claude 用聊天室的名字開（ChatSession.nameProvider → --name），重開後名字不變。

extension MainWindowController {
    func reconnectPlaced() {
        guard Prefs.shared.reconnectOnLaunch else { return }
        var ids: [UUID] = []
        // 總指揮模式：只預熱目前 Session 的目前 Window＋獨立視窗，其他 Session 的 Window 等切過去才開（九個總指揮常駐會吃掉數 GB）
        let commander = Prefs.shared.sidebarMode == "commander"
        let cur = store.currentSessionLayout
        for s in store.sessions {
            for w in s.windows {
                if commander, !(w.detached || (s.id == cur?.id && w.id == (s.current ?? s.windows.first { !$0.detached }?.id))) { continue }
                for id in w.root?.leaves ?? [] where !ids.contains(id) { ids.append(id) }
            }
        }
        let convs = ids.compactMap { store.conversation($0) }.filter { $0.terminal != true && !$0.isBrowser && $0.draft != true && !store.isArchived($0) }
        // 一格隔一秒，不要同時開一堆 claude
        for (i, c) in convs.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + Double(i)) { [weak self] in
                // 等的這幾秒裡可能被改了模型、封存、換成終端機：用現在的資料，不是啟動時抓的舊副本
                guard let self, let now = self.store.conversation(c.id), now.terminal != true, now.draft != true, !self.store.isArchived(now),
                      let p = self.workspace.pane(for: now) as? ChatPane else { return }
                p.warmStart(until: Date().addingTimeInterval(600))
            }
        }
    }
}

/// wake --commander 專用的總指揮歸屬解析結果：不改變 teamInfo／commanderSessionID 對既有呼叫者的行為；
/// 只接受真的被某總指揮 session 明確涵蓋（不兜底到第一個總指揮），同深度歧義 fail-closed。
enum WakeCommanderSessionResolution: Equatable {
    case matched(SessionLayout)
    case ambiguous([SessionLayout])
    case none
}

/// codenv-todo wake --commander 的目標解析結果（純邏輯，供 MainWindowController 與單測共用）
enum WakeCommanderResolution: Equatable {
    /// 呼叫者本身就是其所屬 team 的總指揮聊天室
    case alreadySelf(caller: Conversation, session: SessionLayout)
    /// 解析出呼叫者所屬 team 的上層總指揮聊天室
    case target(caller: Conversation, session: SessionLayout, chief: Conversation)
    /// 找不到呼叫者、不屬於任何 team，或上層總指揮無法喚醒
    case failure(String)
}

/// 總指揮聊天室的執行狀態快照（純資料，供 MainWindowController 組裝與單測驗證）
struct WakeCommanderProcessSnapshot: Equatable {
    /// 總指揮聊天室設定的 model（nil 或不含 ":" 為 Claude；含 ":" 為非 Claude 引擎）
    var model: String?
    /// workspace.panes[chief.id] 是否存在對應的 ChatPane
    var hasPane: Bool
    /// 該 ChatPane 的 session.isRunning 是否為 true
    var paneIsRunning: Bool
    /// 該 ChatPane 目前持有的程序 PID（若有）
    var panePID: Int32?
    /// Claude 登錄檔（sessions/<pid>.json，沿用 ClaudeSessions 現有行為，與 wakeStart／liveElsewhere 一致）查到的存活程序
    var liveRegistrationPID: Int32?
    /// 登錄檔裡的名字（ListAgents 看到的名稱）
    var liveRegistrationName: String?
}

/// 總指揮喚醒前的狀態判斷結果（純邏輯）
enum WakeCommanderRunningDecision: Equatable {
    /// 非 Claude 總指揮，不需要喚醒
    case nonClaude(engine: String)
    /// 程序已在線（含 workspace.panes 內執行中，或 pane 不在 workspace.panes 但登錄檔仍有存活程序），不得重開
    case alreadyOnline(pid: Int32?, registeredName: String?, paneInWorkspace: Bool)
    /// 確認未在線，需要啟動喚醒
    case needsWake
}

/// codenv-todo wake --commander 的執行環境依賴（便於隔離測試「已在線不重開」等邏輯，不碰真實程序）
struct WakeCommanderRuntime {
    var processSnapshot: (Conversation) -> WakeCommanderProcessSnapshot
    var isPlaced: (UUID) -> Bool
    var startWake: (Conversation, @escaping ([String: Any]) -> Void) -> Void
}

extension Store {
    static let wakeRefHint = "喚醒後一律重新 ListAgents 取 ref，不要沿用舊的"

    /// 純函式判斷總指揮是否已在線或不需要喚醒（MainWindowController 與單測共用）：
    /// - 非 Claude（model 含 ":"）→ `.nonClaude`
    /// - pane 在 workspace.panes 且 `paneIsRunning == true` → `.alreadyOnline(paneInWorkspace: true)`
    /// - 程序在跑（登錄檔查得到存活 PID）但 pane 不在 workspace.panes（或 pane 未跑）→ `.alreadyOnline(paneInWorkspace: false)`，不得誤判離線而重開（與既有 wakeStart/liveElsewhere 防重開邏輯一致）
    /// - 真的沒開 → `.needsWake`
    static func evaluateWakeCommanderState(_ snapshot: WakeCommanderProcessSnapshot) -> WakeCommanderRunningDecision {
        if let model = snapshot.model, model.contains(":"),
           let engine = model.split(separator: ":", maxSplits: 1).first {
            return .nonClaude(engine: String(engine))
        }
        if snapshot.hasPane, snapshot.paneIsRunning {
            let pid = snapshot.panePID
            let regName: String?
            if let livePID = snapshot.liveRegistrationPID, let pid, livePID == pid,
               let name = snapshot.liveRegistrationName, !name.isEmpty {
                regName = name
            } else {
                regName = nil
            }
            return .alreadyOnline(pid: pid, registeredName: regName, paneInWorkspace: true)
        }
        if let livePID = snapshot.liveRegistrationPID {
            let regName = (snapshot.liveRegistrationName?.isEmpty == false) ? snapshot.liveRegistrationName : nil
            return .alreadyOnline(pid: livePID, registeredName: regName, paneInWorkspace: false)
        }
        return .needsWake
    }

    /// 聊天室明確隸屬的分組（不採用 fallbackGroupID 誤撿最後一個無關分組；僅在存在頂層「其他」組時落到「其他」）。
    private func explicitWakeGroup(of c: Conversation) -> UUID? {
        guard !groups.isEmpty else { return nil }
        if let g = c.groupID, group(g) != nil { return g }
        if let g = project(c.projectID)?.groupID, group(g) != nil { return g }
        return groups.first { $0.name == Store.otherGroupName && $0.parentID == nil }?.id
    }

    private func wakeGroupDepth(_ id: UUID) -> Int {
        var depth = 0
        var cur: UUID? = id
        var seen = Set<UUID>()
        while let gid = cur, let grp = group(gid), seen.insert(gid).inserted {
            cur = grp.parentID
            depth += 1
        }
        return depth
    }

    /// wake --commander 專用歸屬解析（不影響既有 teamInfo／commanderSessionID）：
    /// - 僅依聊天室明確分組（`c.groupID` → `project.groupID` → 頂層「其他」組）與總指揮 session 的 `groups` 涵蓋關係解析（最深涵蓋勝出）；
    ///   同深度符合多個總指揮回 `.ambiguous`（fail-closed）；孤立分組／完全未歸組／程式碼學習專區回 `.none`（不兜底到第一個總指揮）。
    /// - 不以 `session.chief == c.id` 短路，確保 chief 被搬離原分組範圍（但 `session.chief` 尚未清除）時仍依實際分組判定。
    func resolveWakeCommanderSession(of conversationID: UUID) -> WakeCommanderSessionResolution {
        guard let c = conversation(conversationID), !c.isGadget else { return .none }
        guard let g = explicitWakeGroup(of: c) else { return .none }
        if let lab = groups.first(where: { $0.name == Store.codeLabGroupName && $0.parentID == nil }),
           isGroup(g, within: lab.id) {
            return .none
        }
        var bestDepth = -1
        var matched: [SessionLayout] = []
        for s in sessions where s.area == nil && s.groups != nil {
            for r in s.groups ?? [] where isGroup(g, within: r) {
                let d = wakeGroupDepth(r)
                if d > bestDepth {
                    bestDepth = d
                    matched = [s]
                } else if d == bestDepth, !matched.contains(where: { $0.id == s.id }) {
                    matched.append(s)
                }
            }
        }
        if matched.count > 1 { return .ambiguous(matched) }
        if let only = matched.first { return .matched(only) }
        return .none
    }

    /// 依呼叫者 conv（CODENV_CONVERSATION）與 team 結構解析應喚醒的上層總指揮聊天室；不接受任何外部對象名。
    /// 僅對真的被某總指揮明確涵蓋的聊天室放行，孤立組／未歸組／同深度歧義皆 fail-closed（不改動既有 teamInfo／commanderSessionID）。
    func resolveWakeCommander(caller rawCaller: String?) -> WakeCommanderResolution {
        guard let caller = conversation(callerPrefix: rawCaller) else {
            return .failure("找不到呼叫者聊天室（要在 codenv 的聊天室裡跑）")
        }
        guard Store.isChat(caller) else {
            return .failure("目前呼叫者不是可喚醒總指揮的聊天室")
        }
        guard !isArchived(caller) else {
            return .failure("已封存的聊天室不能喚醒總指揮")
        }
        let session: SessionLayout
        switch resolveWakeCommanderSession(of: caller.id) {
        case .matched(let matched):
            session = matched
        case .ambiguous(let candidates):
            let names = candidates.map(\.name).joined(separator: "、")
            return .failure("team 歸屬不明確（同時符合：\(names)）")
        case .none:
            return .failure("找不到你所屬的總指揮（你不屬於任何總指揮 team）")
        }
        guard let chiefID = session.chief else {
            return .failure("所屬總指揮「\(session.name)」尚未指定總指揮聊天室")
        }
        if chiefID == caller.id {
            return .alreadySelf(caller: caller, session: session)
        }
        guard let chief = conversation(chiefID) else {
            return .failure("找不到所屬總指揮「\(session.name)」的總指揮聊天室")
        }
        guard case .matched(let chiefSession) = resolveWakeCommanderSession(of: chief.id),
              chiefSession.id == session.id else {
            return .failure("總指揮聊天室已不在此 team 範圍內")
        }
        guard Store.isChat(chief) else {
            return .failure("總指揮「\(chief.title)」是終端機、瀏覽器或草稿，無法喚醒")
        }
        guard !isArchived(chief) else {
            return .failure("總指揮「\(chief.title)」已經封存，無法喚醒")
        }
        return .target(caller: caller, session: session, chief: chief)
    }

    /// 執行 wake --commander：驗證身分 → 若自己就是總指揮回「你就是總指揮」→ 以純函式判斷非 Claude／已在線不重開 → 否則啟動喚醒。
    func executeWakeCommander(
        caller rawCaller: String?,
        runtime: WakeCommanderRuntime,
        done: @escaping ([String: Any]) -> Void
    ) {
        switch resolveWakeCommander(caller: rawCaller) {
        case .failure(let error):
            done(["ok": false, "error": error])
        case .alreadySelf(let caller, let session):
            done([
                "ok": true,
                "selfCommander": true,
                "alreadyRunning": true,
                "name": caller.title,
                "commander": session.name,
                "id": String(caller.id.uuidString.prefix(8)).lowercased(),
                "placed": runtime.isPlaced(caller.id),
                "note": "你就是總指揮"
            ])
        case .target(_, let session, let chief):
            let shortID = String(chief.id.uuidString.prefix(8)).lowercased()
            let decision = Self.evaluateWakeCommanderState(runtime.processSnapshot(chief))
            switch decision {
            case .nonClaude(let engine):
                return done([
                    "ok": true,
                    "name": chief.title,
                    "commander": session.name,
                    "id": shortID,
                    "engine": engine,
                    "note": "非 Claude 聊天室不需要喚醒，用 codenv-todo send"
                ])
            case .alreadyOnline(let pid, let registeredName, _):
                let placed = runtime.isPlaced(chief.id)
                let displayName = (registeredName?.isEmpty == false ? registeredName! : chief.title)
                var reply: [String: Any] = [
                    "ok": true,
                    "alreadyRunning": true,
                    "name": displayName,
                    "commander": session.name,
                    "id": shortID,
                    "placed": placed,
                    "note": pid.map { "已在線（程序 \($0)\(placed ? "" : "，不在版面上")），不重開" } ?? "已在線，不重開",
                    "refHint": Self.wakeRefHint
                ]
                if let pid { reply["pid"] = Int(pid) }
                return done(reply)
            case .needsWake:
                runtime.startWake(chief) { result in
                    guard result["ok"] as? Bool == true else { return done(result) }
                    var out = result
                    out["alreadyRunning"] = (out["alreadyRunning"] as? Bool) ?? false
                    out["commander"] = session.name
                    out["id"] = shortID
                    out["refHint"] = Self.wakeRefHint
                    if (out["name"] as? String ?? "").isEmpty {
                        out["name"] = chief.title
                    }
                    done(out)
                }
            }
        }
    }
}

extension MainWindowController {
    /// codenv-todo wake --commander：只喚醒呼叫者所屬 team 的上層總指揮（不收名字參數；已在線直接回「已在線」不重開）。
    func wakeCommander(caller: String?, done: @escaping ([String: Any]) -> Void) {
        let runtime = WakeCommanderRuntime(
            processSnapshot: { [weak self] chief in
                let isNonClaude = chief.model?.contains(":") == true
                let pane = isNonClaude ? nil : (self?.workspace.panes[chief.id] as? ChatPane)
                let registration = isNonClaude ? nil : ClaudeSessions.registration(of: chief.claudeSession)
                return WakeCommanderProcessSnapshot(
                    model: chief.model,
                    hasPane: pane != nil,
                    paneIsRunning: pane?.session.isRunning == true,
                    panePID: pane?.session.pid,
                    liveRegistrationPID: registration?.pid,
                    liveRegistrationName: registration?.name
                )
            },
            isPlaced: { [weak self] id in self?.store.locate(id) != nil },
            startWake: { [weak self] chief, finish in
                guard let self else { return finish(["ok": false, "error": "codenv 關閉中"]) }
                self.wakeConversation(chief, done: finish)
            }
        )
        store.executeWakeCommander(caller: caller, runtime: runtime, done: done)
    }

    /// codenv-todo wake <名字>：把那段聊天室的 claude 開起來（不送訊息），等到登錄檔（sessions/<pid>.json）出現、名字對了才回成功；最多等 20 秒。
    /// 不在版面上的也開，但不擺進版面（Workspace.woken 讓它不被 releaseUnplaced 收掉）；終端機、瀏覽器、草稿、封存的不開
    func wake(name raw: String, caller: String? = nil, done: @escaping ([String: Any]) -> Void) {
        wake(name: raw, caller: caller, watchRequest: AutoWatchRequest(mode: .off), scoped: false, done: done)
    }

    func wake(name raw: String, caller: String? = nil, watchRequest: AutoWatchRequest, scoped: Bool = false, done: @escaping ([String: Any]) -> Void) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return done(["ok": false, "error": "要寫聊天室的名字（側欄上的名字）"]) }
        var hits: [Conversation]
        if let lead = store.areaLeadContext(caller: caller) {
            let (target, error) = store.areaLeadTarget(name, context: lead)
            guard let target else { return done(["ok": false, "error": error ?? "目標不在區長管理範圍內"]) }
            hits = [target]
        } else {
            hits = store.conversations.filter { $0.title == name && !$0.isGadget }
        }
        // 同名的有封存的（舊的交接過、改過名又撞名）：只看沒封存的；剩一段就是它（使用者的「discord」有兩段，11/7）
        if hits.count > 1 { let live = hits.filter { !store.isArchived($0) }; if !live.isEmpty { hits = live } }
        // 還是同名：優先叫跟呼叫者同一個總指揮的那段（A 總指揮叫「x」＝A 底下那段，不是 B 底下那段）
        if hits.count > 1, let me = store.conversation(callerPrefix: caller),
           let mine = store.commander(of: me.id)?.id {
            let same = hits.filter { store.commander(of: $0.id)?.id == mine }
            if same.count == 1 { hits = same }
        }
        guard !hits.isEmpty else { return done(["ok": false, "error": "找不到叫「\(name)」的聊天室（名字要跟側欄上一樣）"]) }
        guard hits.count == 1, let c = hits.first else {
            let ids = hits.map { String($0.id.uuidString.prefix(8)).lowercased() }.joined(separator: "、")
            return done(["ok": false, "error": "有 \(hits.count) 個聊天室都叫「\(name)」（\(ids)），先在 codenv 裡改成不同的名字再喚醒"])
        }
        guard Store.isChat(c) else { return done(["ok": false, "error": "「\(name)」是終端機、瀏覽器或草稿，不喚醒"]) }
        guard !store.isArchived(c) else { return done(["ok": false, "error": "「\(name)」已經封存，不喚醒"]) }

        let isNonClaude = c.model?.contains(":") == true
        let callerConv = store.conversation(callerPrefix: caller)
        let isolatedTestState = AutoWatchPolicy.isIsolatedTestState()
        let targetWorkDir = c.worktreePath ?? store.project(c.projectID)?.path
        var pendingWatchPlan: (assigner: Conversation, params: ResolvedAutoWatchParams)? = nil

        switch watchRequest.mode {
        case .off:
            break
        case .explicit:
            if scoped {
                return done(["ok": false, "error": "沙盒聊天室不能建立或操作派工監看"])
            }
            if isNonClaude {
                return done(["ok": false, "error": "非 Claude 聊天室不需要喚醒，請改用 codenv-todo send --watch"])
            }
            guard let assigner = store.resolveAutoWatchAssigner(caller: callerConv, target: c) else {
                return done(["ok": false, "error": "只有所屬總指揮或區長能對同組管理範圍內的下層建立派工監看"])
            }
            switch AutoWatchPolicy.validateParams(watchRequest, isWake: true, targetWorkDir: targetWorkDir, isolated: isolatedTestState) {
            case .success(let resolved):
                pendingWatchPlan = (assigner, resolved)
            case .failure(let err):
                return done(["ok": false, "error": err.message])
            }
        case .default:
            if !scoped && !isNonClaude,
               let assigner = store.resolveAutoWatchAssigner(caller: callerConv, target: c),
               case .success(let resolved) = AutoWatchPolicy.validateParams(watchRequest, isWake: true, targetWorkDir: targetWorkDir, isolated: isolatedTestState) {
                pendingWatchPlan = (assigner, resolved)
            }
        }

        let canRevokeOldWatch = !scoped && !isNonClaude && watchRequest.mode == .off
            && store.resolveAutoWatchAssigner(caller: callerConv, target: c) != nil

        wakeConversation(c) { reply in
            var out = reply
            if out["ok"] as? Bool == true, out["engine"] == nil {
                if let plan = pendingWatchPlan {
                    if let entry = BrowserServer.shared.watchTokens.issue(
                        assignerID: plan.assigner.id,
                        targetID: c.id,
                        targetTitle: c.title,
                        ttl: plan.params.ttl,
                        grace: plan.params.grace,
                        startGrace: plan.params.startGrace,
                        interval: plan.params.interval,
                        watchFile: plan.params.watchFile
                    ) {
                        out["targetID"] = c.id.uuidString.lowercased()
                        out["assignerID"] = plan.assigner.id.uuidString.lowercased()
                        out["watchID"] = entry.watchID
                        out["watchToken"] = entry.token
                        out["appInstanceID"] = BrowserServer.shared.appInstanceID
                        out["isolatedTestState"] = isolatedTestState
                        out["watchTTL"] = Int(plan.params.ttl)
                        out["watchGrace"] = Int(plan.params.grace)
                        out["watchStartGrace"] = Int(plan.params.startGrace)
                        out["watchInterval"] = Int(plan.params.interval)
                        if let wf = plan.params.watchFile { out["watchFile"] = wf }
                        if let root = targetWorkDir, !root.isEmpty { out["watchAllowedRoot"] = root }
                    } else {
                        EventLog.log("自動監看", "無法核發監看權杖（target=\(c.title)），本次喚醒未掛上自動監看")
                        out["watchError"] = "無法產生監看權杖，本次喚醒未掛上自動監看"
                    }
                } else if canRevokeOldWatch {
                    let revoked = BrowserServer.shared.watchTokens.revokeAll(forTarget: c.id)
                    if !revoked.isEmpty {
                        out["revokedWatchIDs"] = revoked.map(\.watchID)
                    }
                }
            }
            done(out)
        }
    }

    private func wakeConversation(_ c: Conversation, done: @escaping ([String: Any]) -> Void) {
        guard let p = workspace.pane(for: c) as? ChatPane else { return done(["ok": false, "error": "開不出這格"]) }
        if let model = c.model, model.contains(":"), let engine = model.split(separator: ":", maxSplits: 1).first {
            return done(["ok": true, "name": c.title, "id": String(c.id.uuidString.prefix(8)).lowercased(), "engine": String(engine), "note": "非 Claude 聊天室不需要喚醒，用 codenv-todo send"])
        }
        workspace.woken.insert(c.id)
        if let why = p.wakeStart() { workspace.woken.remove(c.id); return done(["ok": false, "error": why]) }
        let deadline = Date().addingTimeInterval(20)
        func poll() {
            if let r = ClaudeSessions.registration(of: c.claudeSession), r.pid == p.session.pid {
                return done(["ok": true, "name": r.name, "pid": Int(r.pid), "placed": store.locate(c.id) != nil])
            }
            if !p.session.isRunning {   // 程序開了馬上又結束：不用等到逾時
                workspace.woken.remove(c.id)
                return done(["ok": false, "error": "claude 程序開了又結束了，原因看 codenv 那格的紀錄"])
            }
            if Date() > deadline {
                let alive = p.session.isRunning
                if !alive || store.locate(c.id) == nil { workspace.woken.remove(c.id) }   // 逾時：不在版面上的別一直標著「喚醒中」，不然 releaseUnplaced 永遠不收
                return done(["ok": false, "error": alive ? "claude 程序開了（\(p.session.pid.map(String.init) ?? "?")），但 20 秒內登錄檔（sessions/<pid>.json）沒出現，ListAgents 可能還找不到" : "claude 程序開了又結束了，原因看 codenv 那格的紀錄"])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { poll() }
        }
        poll()
    }
}

extension ChatPane {
    /// 先把 claude 開起來（接回原本的對話），不送訊息。沒有紀錄檔的（還沒聊過）、本機模型的不開。
    /// 正在別處跑的（claude 的執行登記查得到）不開；只看「紀錄檔 3 分鐘內被寫過」那條不算：⌘ Q 馬上重開時，寫的人就是剛結束的自己。
    /// until：舊的 claude 還活著（例如 App 被砍時它正在做一輪事，要做完才會結束）就每 3 秒再看一次，等它結束再開，直到這個時間為止；
    /// 以前只看一次，剛好撞到舊的還沒走就永遠不開，要等使用者在那格打一句話才會重新出現在 ListAgents
    func warmStart(until deadline: Date? = nil) {
        // 不是 Claude 的聊天室（本機大模型會把模型載進記憶體）不預先開；跟 wakeStart 同一套判斷
        guard !session.isRunning, session.forkFrom == nil, session.localEndpoint == nil,
              session.agyModel == nil, session.codexModel == nil, session.copilotModel == nil, session.mlxModel == nil, session.appleModel == nil,
              Store.claudeHasSession(session.claudeSession, path: session.directory) else { return }
        if let l = liveElsewhere(), l.kind != "recent" {
            if let deadline, Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.warmStart(until: deadline) }
            }
            return
        }
        session.start()
        ownSessionStarted()
    }

    /// 喚醒（codenv-todo wake）：只把這段的 claude 程序開起來，不送任何訊息、不改模型和權限模式。
    /// 回傳 nil＝開了或本來就在跑；不然是原因。沒有紀錄檔（還沒聊過）的也開（用這段的編號開新的，不花模型回合）
    func wakeStart() -> String? {
        let s = session
        if s.agyModel != nil || s.codexModel != nil || s.copilotModel != nil || s.mlxModel != nil || s.appleModel != nil || s.localEndpoint != nil {
            return L("這段用的不是 Claude，沒有 Claude 程序可以喚醒")
        }
        if s.isRunning { return nil }
        if s.forkFrom != nil { return L("這段對話正在等「接手」複製，先在 codenv 裡處理") }
        if let l = liveElsewhere(), l.kind != "recent" { return L("這段對話正在別處進行（程序 \(l.pid)），不重複開") }
        guard s.start() else { return L("claude 開不起來（看 codenv 那格的錯誤訊息）") }
        ownSessionStarted()
        return nil
    }
}

extension MainWindowController {
    /// codenv-todo show <目標編號>：打開右邊協作看板、切到目標分頁、展開那個目標並捲過去（Hub 的「到 codenv 處理」用）。
    /// 編號可以只寫開頭幾碼；activate＝把 codenv 視窗叫到前面（使用者在 Hub 按按鈕時要；測試時關掉不搶焦點）
    func showGoal(_ raw: String, activate: Bool, done: @escaping ([String: Any]) -> Void) {
        let want = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !want.isEmpty else { return done(["ok": false, "error": "要寫目標編號（codenv-todo goal ls 看）"]) }
        let goals = CollabBoardModel.loadTodos().1
        let exact = goals.filter { $0.id.lowercased() == want }
        let hits = exact.count == 1 ? exact : goals.filter { $0.id.lowercased().hasPrefix(want) }
        guard !hits.isEmpty else { return done(["ok": false, "error": "找不到目標 \(want)（codenv-todo goal ls 看編號）"]) }
        guard hits.count == 1, let g = hits.first else { return done(["ok": false, "error": "有 \(hits.count) 個目標的編號開頭是 \(want)，多寫幾碼"]) }
        guard ["proposed", "active", "done"].contains(g.status) else { return done(["ok": false, "error": "目標 \(g.id) 的狀態是 \(g.status)，看板上不顯示"]) }
        let m = CollabBoardModel.shared
        m.tab = "goals"
        if m.collapsed.contains(g.id) { m.toggleCollapsed(g.id) }
        openCollabBoard()      // 總指揮模式：打開右欄並選看板
        if activate {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        // 看板停在「往來」「發現」時，目標清單不在畫面上、捲不過去，藍框也收不掉：先切回「目標」（agy Argon 11/6）
        m.tab = "goals"
        m.refresh()
        // 等看板畫出來（剛打開時、或剛切分頁時目標卡片還不在）再捲
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            m.focusGoal = nil
            m.focusGoal = g.id
            done(["ok": true, "goal": g.id, "title": g.title, "status": g.status])
        }
    }
}
